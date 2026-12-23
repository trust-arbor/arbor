defmodule Arbor.Trust.ApprovalGuard do
  @moduledoc """
  Trust-policy approval gate for authorized capabilities.

  This module lives in the policy layer. It decides whether a capability the
  principal already holds may run automatically, must be escalated, or is denied
  by the current trust profile.

  A capability that trust minted under `:ask` is marked `requires_approval`, so
  the security kernel asks about it before this guard is reached.
  `before_kernel/3` gives the kernel the reason to show, and stops a use that the
  policy denies by now, so that nobody is asked for nothing.
  """

  alias Arbor.Contracts.Security.Capability
  alias Arbor.Security
  alias Arbor.Security.ApprovalReceipts
  alias Arbor.Trust.ApprovalContext
  alias Arbor.Trust.Config
  alias Arbor.Trust.Observation

  require Logger

  # Security regression (2026-10-11 cross-library review F-015): this list is a
  # FLOOR. A resolved `:auto` mode (e.g. from an operator `security_ceilings`
  # override) must still be gated for these classes, and the match is
  # segment-aware so `arbor://shellx` does not inherit the lock. Trust
  # mutation joins the list: it is the only path by which an agent could
  # raise its own autonomy, so it must never be unattended.
  @always_locked_uri_classes [
    "arbor://shell",
    "arbor://governance",
    "arbor://code/hot_load",
    "arbor://trust/write",
    "arbor://trust/auto_promote"
  ]

  @doc """
  Check whether a valid capability use is approved by trust policy.
  """
  @spec check(map(), String.t(), String.t(), keyword()) ::
          :ok | {:ok, :pending_approval, String.t()} | {:error, term()}
  def check(capability, principal_id, resource_uri, opts \\ []) do
    cond do
      enabled?() ->
        check_with_policy(capability, principal_id, resource_uri, opts)

      # The kernel asked about the marked capability, and this is the answer.
      approved_invocation?(principal_id, resource_uri, opts) ->
        :ok

      true ->
        Security.maybe_escalate(capability, principal_id, resource_uri, opts)
    end
  end

  @doc """
  Prepare the options with which the kernel authorizes a grant that trust minted
  under `:ask` (`Arbor.Trust.PolicyEnforcer.ask_grant?/1`).
  """
  @spec before_kernel(String.t(), String.t(), keyword()) ::
          {:ok, keyword()} | {:error, :policy_denied}
  def before_kernel(principal_id, resource_uri, opts) do
    if denied?(principal_id, resource_uri, opts) do
      deny(principal_id, resource_uri)
    else
      # An answered request comes back through here and through `check/4`.
      if is_nil(opt(opts, :approved_invocation)) and
           not ApprovalReceipts.running_approved?(principal_id, resource_uri),
         do: emit_gated(principal_id, resource_uri)

      reason = policy_reason(principal_id, resource_uri, opts)
      {:ok, escalation_opts(opts, :trust_policy, reason, principal_id, resource_uri)}
    end
  end

  @doc "Whether trust-policy approval gating is enabled."
  @spec enabled?() :: boolean()
  def enabled?, do: Config.approval_guard_enabled?()

  @doc false
  def check_notice_publication(capability, principal_id, resource_uri) do
    # Same confirmation and ceiling decision as the ordinary guard, without
    # private payload-bearing proposal, log or approval signal emission. This
    # finite mailbox feature has no human approval route yet.
    policy = Config.policy_module()

    mode =
      if Code.ensure_loaded?(policy) and
           function_exported?(policy, :notice_confirmation_mode, 2),
         do: apply(policy, :notice_confirmation_mode, [principal_id, resource_uri]),
         else: :deny

    cond do
      mode == :deny -> {:error, :policy_denied}
      Capability.requires_approval?(capability) -> {:error, :notice_approval_required}
      mode == :auto -> :ok
      mode == :gated and approved_in_advance?(capability, principal_id, resource_uri) -> :ok
      true -> {:error, :notice_approval_required}
    end
  rescue
    _ -> {:error, :policy_denied}
  catch
    _, _ -> {:error, :policy_denied}
  end

  @doc """
  Whether `check/4` would pass without asking anybody.

  Has none of the effects of `check/4`: no question, no signal.
  """
  @spec permits?(map(), String.t(), String.t(), keyword()) :: boolean()
  def permits?(capability, principal_id, resource_uri, opts \\ []) do
    if enabled?() do
      mode = policy_mode(principal_id, resource_uri, opts)
      decide(mode, capability, principal_id, resource_uri, opts) in [:approved, :unattended]
    else
      approved_invocation?(principal_id, resource_uri, opts) or
        not Capability.requires_approval?(capability)
    end
  end

  @doc "Whether the policy denies `resource_uri`, whatever capability the principal holds."
  @spec denied?(String.t(), String.t(), keyword()) :: boolean()
  def denied?(principal_id, resource_uri, opts \\ []),
    do: enabled?() and get_confirmation_mode(principal_id, resource_uri, opts) == :deny

  @doc "Whether a freeze of the principal's trust applies to `resource_uri`."
  @spec frozen?(String.t(), String.t()) :: boolean()
  def frozen?(principal_id, resource_uri),
    do: enabled?() and policy_frozen?(principal_id, resource_uri)

  defp check_with_policy(capability, principal_id, resource_uri, opts) do
    mode = policy_mode(principal_id, resource_uri, opts)
    if mode == :gated, do: emit_gated(principal_id, resource_uri)

    case decide(mode, capability, principal_id, resource_uri, opts) do
      :deny ->
        deny(principal_id, resource_uri)

      :approved ->
        :ok

      :unattended ->
        if mode == :auto do
          safe_emit_signal(:approval_auto, %{
            principal_id: principal_id,
            resource_uri: resource_uri
          })
        end

        :ok

      {:ask, gate, reason} ->
        capability
        |> require_approval()
        |> Security.maybe_escalate(
          principal_id,
          resource_uri,
          escalation_opts(opts, gate, reason, principal_id, resource_uri)
        )
    end
  end

  # Floor: an always-locked class can never resolve to unattended `:auto`,
  # whatever the profile or an operator ceiling override says (F-015).
  defp policy_mode(principal_id, resource_uri, opts) do
    mode = get_confirmation_mode(principal_id, resource_uri, opts)
    if mode == :auto and always_locked?(resource_uri), do: :gated, else: mode
  end

  # The gate and the reason of an `:ask` are what the person is shown.
  defp decide(:deny, _capability, _principal_id, _resource_uri, _opts), do: :deny

  defp decide(mode, capability, principal_id, resource_uri, opts) do
    cond do
      approved_invocation?(principal_id, resource_uri, opts) ->
        :approved

      Capability.requires_approval?(capability) ->
        {:ask, :capability_constraint, :capability_requires_approval}

      mode == :auto or approved_in_advance?(capability, principal_id, resource_uri) ->
        :unattended

      true ->
        {:ask, :trust_policy, policy_reason(principal_id, resource_uri, opts)}
    end
  end

  # A freeze suspends what an operator approved before it.
  defp approved_in_advance?(capability, principal_id, resource_uri) do
    pre_approved_bypasses_ceiling?(capability, resource_uri) and
      not policy_frozen?(principal_id, resource_uri)
  end

  defp policy_reason(principal_id, resource_uri, opts) do
    cond do
      policy_frozen?(principal_id, resource_uri) -> :trust_frozen
      after_outside_content?(principal_id, resource_uri, opts) -> :outside_content
      true -> :policy_gated
    end
  end

  # This only words the question. That there is one was decided before.
  defp after_outside_content?(principal_id, resource_uri, opts),
    do: Map.has_key?(ApprovalContext.build(principal_id, resource_uri, opts), :outside_content_at)

  # A policy module of the host need not know about freezes.
  defp policy_frozen?(principal_id, resource_uri) do
    policy = Config.policy_module()

    Code.ensure_loaded?(policy) and function_exported?(policy, :frozen?, 2) and
      apply(policy, :frozen?, [principal_id, resource_uri])
  rescue
    _ -> true
  catch
    _, _ -> true
  end

  defp deny(principal_id, resource_uri) do
    Logger.info("Policy denied access for #{principal_id} to #{resource_uri}",
      principal_id: principal_id,
      resource_uri: resource_uri
    )

    safe_emit_signal(:approval_denied, %{
      principal_id: principal_id,
      resource_uri: resource_uri
    })

    {:error, :policy_denied}
  end

  defp emit_gated(principal_id, resource_uri) do
    safe_emit_signal(:approval_gated, %{
      principal_id: principal_id,
      resource_uri: resource_uri
    })
  end

  defp get_confirmation_mode(principal_id, resource_uri, opts) do
    confirmation_mode_for(principal_id, resource_uri, opts, true)
  end

  defp confirmation_mode_for(principal_id, resource_uri, opts, report?) do
    policy = Config.policy_module()

    cond do
      Code.ensure_loaded?(policy) and function_exported?(policy, :confirmation_mode, 3) ->
        apply(policy, :confirmation_mode, [principal_id, resource_uri, opts])

      Code.ensure_loaded?(policy) and function_exported?(policy, :effective_mode, 3) ->
        policy
        |> apply(:effective_mode, [principal_id, resource_uri, opts])
        |> mode_to_confirmation()

      Code.ensure_loaded?(policy) and function_exported?(policy, :confirmation_mode, 2) ->
        apply(policy, :confirmation_mode, [principal_id, resource_uri])

      true ->
        if report?, do: warn_trust_unavailable(principal_id, resource_uri, :not_loaded)
        :gated
    end
  rescue
    e ->
      if report?, do: warn_trust_unavailable(principal_id, resource_uri, {:raised, e})
      :gated
  catch
    :exit, reason ->
      if report?, do: warn_trust_unavailable(principal_id, resource_uri, {:exit, reason})
      :gated
  end

  defp mode_to_confirmation(:block), do: :deny
  defp mode_to_confirmation(:ask), do: :gated
  defp mode_to_confirmation(:allow), do: :auto
  defp mode_to_confirmation(:auto), do: :auto
  defp mode_to_confirmation(_mode), do: :gated

  defp require_approval(capability) do
    %{capability | constraints: Map.put(capability.constraints || %{}, :requires_approval, true)}
  end

  # Attach the trust-side explanation (matched rule, ceiling, capability
  # risk profile) so the human prompt can say *why* it is asking and *what is
  # at stake*. Display-only; the decision above was already made.
  defp escalation_opts(opts, gate, reason, principal_id, resource_uri) do
    opts
    |> Keyword.put_new(:gate, gate)
    |> Keyword.put_new(:reason, reason)
    |> Keyword.put_new_lazy(:trust_context, fn ->
      ApprovalContext.build(principal_id, resource_uri, opts)
    end)
  end

  # Either the answer to this very request, or a check that an approved action
  # makes on its own address while it runs.
  defp approved_invocation?(principal_id, resource_uri, opts) do
    receipt = opt(opts, :approved_invocation)
    digest = opt(opts, :argument_digest)
    action = receipt_action(opts)

    if is_nil(receipt) do
      ApprovalReceipts.running_approved?(principal_id, resource_uri)
    else
      is_map(receipt) and is_binary(digest) and
        ApprovalReceipts.confirm_consumed(
          receipt,
          principal_id,
          resource_uri,
          action,
          digest
        ) == :ok
    end
  rescue
    _ -> false
  catch
    _, _ -> false
  end

  # Receipts are bound to an atom (`:execute`). `:approval_action` is the
  # human-facing operation name (`"file.write"`) and must not retarget the
  # receipt. An explicit `:receipt_action` wins; an atom `:approval_action`
  # still works for callers that have not split the keys.
  defp receipt_action(opts) do
    case opt(opts, :receipt_action) do
      action when is_atom(action) and not is_nil(action) ->
        action

      _ ->
        case opt(opts, :approval_action) do
          action when is_atom(action) and not is_nil(action) -> action
          _ -> :execute
        end
    end
  end

  defp opt(opts, key) when is_list(opts) do
    case Keyword.fetch(opts, key) do
      {:ok, value} ->
        value

      :error ->
        string_key = Atom.to_string(key)

        case List.keyfind(opts, string_key, 0) do
          {^string_key, value} -> value
          _ -> nil
        end
    end
  end

  defp opt(opts, key) when is_map(opts) do
    case Map.fetch(opts, key) do
      {:ok, value} -> value
      :error -> Map.get(opts, Atom.to_string(key))
    end
  end

  defp opt(_opts, _key), do: nil

  defp pre_approved_bypasses_ceiling?(capability, requested_uri) do
    has_provenance?(capability) and
      uri_parameter_bounded?(capability.resource_uri) and
      not always_locked?(requested_uri)
  end

  defp has_provenance?(capability) do
    metadata = capability.metadata || %{}
    not is_nil(Map.get(metadata, :provenance) || Map.get(metadata, "provenance"))
  end

  defp uri_parameter_bounded?(uri) when is_binary(uri) do
    case String.split(uri, "/") do
      ["arbor:", "", _domain, _operation, leaf | _] when leaf not in ["**", "*"] -> true
      _ -> false
    end
  end

  defp uri_parameter_bounded?(_), do: false

  @doc "Whether `uri` belongs to a class whose use a person has to approve every time."
  @spec always_locked?(term()) :: boolean()
  def always_locked?(uri) when is_binary(uri) do
    Enum.any?(@always_locked_uri_classes, fn class ->
      uri == class or Arbor.Contracts.Security.CapabilityUri.prefix_match?(class, uri)
    end)
  end

  def always_locked?(_), do: true

  defp warn_trust_unavailable(principal_id, resource_uri, cause) do
    Logger.warning(
      "ApprovalGuard: Trust.Policy unavailable (#{inspect(cause)}) — failing CLOSED to " <>
        ":gated for #{principal_id} -> #{resource_uri}",
      principal_id: principal_id,
      resource_uri: resource_uri
    )
  end

  defp safe_emit_signal(type, data) do
    Observation.emit(:security, type, data)
  rescue
    _ -> :ok
  catch
    :exit, _ -> :ok
  end
end
