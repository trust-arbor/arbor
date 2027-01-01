defmodule Arbor.Actions do
  @moduledoc """
  Capability-gated execution, code binding and invocation outcomes.

  Hosts supply an action catalogue, resource metadata and explicit compiled
  providers. Catalogue queries live in `Arbor.Actions.Catalog`; optional safe
  notifications live in `Arbor.Actions.Observations`.

  Startup is passive. Execution without the required composition returns
  `{:error, :runtime_unconfigured}` before effects. Changing a selected provider
  requires rebuilding the package. Pure scope and binding encoders remain usable.
  """

  use Boundary,
    top_level?: true,
    deps: [
      Arbor.Contracts,
      Arbor.Contracts.ActionRuntime,
      Logger,
      Arbor.Contracts.Security,
      Arbor.Common.CapabilityProviders.ActionCapabilityURI,
      Arbor.Common.LoadedModuleIdentity,
      Arbor.Common.SafePath,
      Arbor.Common.SafeAtom,
      Arbor.Common.SensitiveData,
      Jason
    ],
    exports: [Catalog, Observations, Taint, Egress, ActionAuthorization, Composition]

  alias Arbor.Actions.Catalog
  alias Arbor.Actions.Egress
  alias Arbor.Actions.Observations
  alias Arbor.Actions.Runtime.Config
  alias Arbor.Actions.Runtime.PolicySnapshot
  alias Arbor.Actions.Taint
  alias Arbor.Actions.TaintEnforcement
  alias Arbor.Actions.TaintEvents
  alias Arbor.Common.SafePath
  alias Arbor.Common.SensitiveData
  alias Arbor.Contracts.Security.AuthContext
  alias Arbor.Contracts.Security.Classification
  alias Arbor.Contracts.Security.SignedRequest
  alias Arbor.Contracts.Tool.CallFailure

  @behaviour Arbor.Common.CapabilityProviders.ActionCapabilityURI

  @approval_preview_limit 500
  @legacy_runtime_action_descriptor_keys ~w(
    beam_sha256
    effect_class
    egress_declared
    egress_destination_resolver
    egress_tier_resolver
    module
    name
    resource_uri
  )
  @runtime_action_descriptor_keys Enum.sort([
                                    "execution_idempotency"
                                    | @legacy_runtime_action_descriptor_keys
                                  ])
  @execution_idempotency_classes [
    :idempotent,
    :idempotent_with_key,
    :side_effecting,
    :read_only
  ]
  @active_execution_binding_key {__MODULE__, :active_execution_binding}
  @active_action_authorization_key {__MODULE__, :active_action_authorization}
  @action_authorization_resource_key {__MODULE__, :action_authorization_resource}
  @active_effect_admission_key {__MODULE__, :active_effect_admission}
  @interrupted_detail_limit 500

  defmodule ActionAuthorization do
    @moduledoc false
    @enforce_keys [:principal_id, :action_module, :owner, :ref]
    defstruct @enforce_keys
  end

  @approval_payload_keys [
    :content,
    "content",
    :body,
    "body",
    :payload,
    "payload",
    :data,
    "data",
    :patch,
    "patch",
    :diff,
    "diff",
    :script,
    "script",
    :stdin,
    "stdin"
  ]

  @sensitive_approval_keys ~w(
    access_token
    api_key
    auth_token
    authorization
    bearer
    client_secret
    cookie
    credential
    credentials
    password
    passwd
    private_key
    pwd
    refresh_token
    secret
    signed_request
    token
  )

  # ===========================================================================
  # Public API — Authorized execution (for agent callers)
  # ===========================================================================

  @doc """
  Execute an action with authorization check.

  Verifies the agent has the canonical facade capability (e.g. `arbor://fs/read`)
  before running the action. Use this for agent-initiated action execution
  where authorization should be enforced.

  ## Parameters

  - `agent_id` - The agent's ID for capability lookup
  - `action_module` - The action module to execute
  - `params` - Parameters to pass to the action
  - `context` - Execution context (default: %{})

  ## Returns

  - `{:ok, result}` - Action executed successfully
  - `{:error, :unauthorized}` - Agent lacks the required capability
  - `{:ok, :pending_approval, proposal_id}` - Requires escalation approval
  - `{:error, reason}` - Other execution errors

  ## Examples

      {:ok, result} = Arbor.Actions.authorize_and_execute(
        "agent_001",
        Arbor.Actions.File.Read,
        %{path: "/tmp/file.txt"}
      )
  """
  @spec authorize_and_execute(String.t(), module(), map(), map()) ::
          {:ok, any()}
          | {:ok, :pending_approval, String.t()}
          | {:error, :unauthorized | {:taint_blocked, atom(), atom(), atom()} | term()}
  def authorize_and_execute(agent_id, action_module, params, context \\ %{})

  def authorize_and_execute(agent_id, action_module, params, context)
      when is_binary(agent_id) and is_map(context) do
    authorize_and_execute_with_receipt(agent_id, action_module, params, context).result
  end

  def authorize_and_execute(_agent_id, _action_module, _params, _context),
    do: {:error, :invalid_authorization_principal}

  @doc """
  Execute through the ordinary admission boundary and return its source-generated
  invocation ID alongside the exact result. This is an observation receipt, not
  an authorization or success acknowledgment. A nil ID means required audit never
  admitted the callback (or audit is explicitly disabled); callers requiring durable
  evidence must re-read the invocation through Historian. A later outcome-write
  failure does not retract an effect that already completed.
  """
  def authorize_and_execute_with_receipt(agent_id, action_module, params, context \\ %{})

  def authorize_and_execute_with_receipt(agent_id, action_module, params, context)
      when is_binary(agent_id) and is_map(context) do
    case runtime_preflight(agent_id) do
      :ok -> authorize_with_receipt_configured(agent_id, action_module, params, context)
      {:error, _} = error -> %{result: error, invocation_id: nil}
    end
  end

  def authorize_and_execute_with_receipt(_agent_id, _action_module, _params, _context),
    do: %{result: {:error, :invalid_authorization_principal}, invocation_id: nil}

  # A configured runtime retains audit -> memory admission -> principal ordering.
  # Only an unavailable composition uses the pure principal short circuit.
  defp runtime_preflight(agent_id) do
    case Config.check_all() do
      :ok ->
        :ok

      {:error, _} = unavailable ->
        case validate_authorization_principal(agent_id) do
          :ok -> unavailable
          {:error, _} = invalid -> invalid
        end
    end
  end

  defp authorize_with_receipt_configured(agent_id, action_module, params, context) do
    audit = %{
      principal_id: agent_id,
      surface: :action,
      tool: action_module,
      execution_id: Map.get(context, :execution_id),
      session_id: Map.get(context, :session_id),
      task_id: Map.get(context, :task_id),
      provider_call_id: Map.get(context, :provider_call_id),
      destination: Egress.egress_destination_for(action_module, params, context)
    }

    key = {__MODULE__, :invocation_receipt, make_ref()}

    try do
      result =
        provider!(:invocation_audit).run(audit, fn ->
          Process.put(key, provider!(:invocation_audit).current_id())
          authorize_and_execute_admitted(agent_id, action_module, params, context)
        end)

      %{result: result, invocation_id: Process.get(key)}
    after
      Process.delete(key)
    end
  end

  @doc """
  Execute through the ordinary admission boundary (`authorize_and_execute/4`)
  and classify a failed call by how far it got.

  Returns `%{result: result, effect_admitted: boolean, outcome: outcome}`.
  `effect_admitted` is true once admission entered the action's `run/2`, so
  its effect may have started. `outcome` is:

    * `nil` — the call returned `{:ok, _}` or `{:ok, :pending_approval, id}`.
    * `:refused` — the call failed before admission entered `run/2`; the
      action did not run.
    * `:failed` — the action ran and returned `{:error, reason}`.
    * `:unknown` — the action ran and there is no trustworthy answer: it
      raised, threw or exited, or its error reports a timeout.

  A raise, throw or exit inside the call does not escape. It is returned as
  `{:error, {:action_interrupted, kind, detail}}` with a bounded `detail`; a
  required invocation audit still records the call as interrupted. The
  action's own return value never produces `:refused`: only the admission
  boundary decides that nothing ran. See `Arbor.Contracts.Tool.CallFailure`.
  """
  @spec authorize_and_execute_with_outcome(String.t(), module(), map(), map()) :: %{
          result: {:ok, any()} | {:ok, :pending_approval, String.t()} | {:error, term()},
          effect_admitted: boolean(),
          outcome: nil | :refused | :failed | :unknown
        }
  def authorize_and_execute_with_outcome(agent_id, action_module, params, context \\ %{}) do
    admission_key = {__MODULE__, :effect_admitted, make_ref()}

    try do
      # Remote call on purpose: authorize_and_execute/4 stays the single
      # observable entry point (call tracing in security regression tests).
      result =
        with_process_binding(@active_effect_admission_key, admission_key, fn ->
          __MODULE__.authorize_and_execute(agent_id, action_module, params, context)
        end)

      admitted? = Process.get(admission_key) == true
      %{result: result, effect_admitted: admitted?, outcome: call_outcome(result, admitted?)}
    catch
      kind, reason ->
        require Logger

        admitted? = Process.get(admission_key) == true
        detail = interrupted_detail(kind, reason, __STACKTRACE__)

        Logger.warning(
          "[Arbor.Actions] #{inspect(action_module)} interrupted " <>
            "(effect_admitted=#{admitted?}): #{detail}"
        )

        %{
          result: {:error, {:action_interrupted, kind, detail}},
          effect_admitted: admitted?,
          outcome: if(admitted?, do: :unknown, else: :refused)
        }
    after
      Process.delete(admission_key)
    end
  end

  defp call_outcome({:ok, :pending_approval, _proposal_id}, _admitted?), do: nil
  defp call_outcome({:ok, _result}, _admitted?), do: nil
  defp call_outcome(_result, false), do: :refused

  defp call_outcome({:error, reason}, true) do
    if CallFailure.timeout_reason?(reason), do: :unknown, else: :failed
  end

  defp call_outcome(_result, true), do: :unknown

  defp interrupted_detail(kind, reason, stacktrace) do
    detail =
      case kind do
        :error -> Exception.message(Exception.normalize(:error, reason, stacktrace))
        _other -> "#{kind}: #{inspect(reason, limit: 20, printable_limit: 200)}"
      end

    String.slice(detail, 0, @interrupted_detail_limit)
  rescue
    _exception -> "#{kind}"
  end

  # Marks the innermost authorize_and_execute_with_outcome/4 frame. A nested
  # action call without its own frame marks the enclosing one, which is
  # already admitted because the enclosing action is running.
  defp mark_effect_admitted do
    case Process.get(@active_effect_admission_key) do
      {__MODULE__, :effect_admitted, reference} = key when is_reference(reference) ->
        Process.put(key, true)

      _other ->
        :ok
    end
  end

  defp authorize_and_execute_admitted(agent_id, action_module, params, context) do
    with :ok <- provider!(:memory_write).check(action_module, params, context),
         :ok <- validate_authorization_principal(agent_id),
         {:ok, bound_context} <- bind_authenticated_principal(context, agent_id),
         :ok <- require_authenticated_principal(action_module, agent_id, bound_context),
         {:ok, bound_context} <-
           bind_action_authorization_resource(action_module, params, bound_context) do
      with_execution_binding(action_module, bound_context, fn ->
        do_authorize_and_execute(agent_id, action_module, params, bound_context)
      end)
    end
  end

  @doc false
  @spec authorized_principal(map(), module()) :: {:ok, String.t()} | {:error, term()}
  def authorized_principal(context, action_module)
      when is_map(context) and is_atom(action_module) do
    envelope = Map.get(context, :action_authorization)
    active = Process.get(@active_action_authorization_key)

    case {envelope, active, Map.fetch(context, :agent_id), Map.fetch(context, "agent_id")} do
      {%ActionAuthorization{
         principal_id: principal_id,
         action_module: ^action_module,
         owner: owner,
         ref: reference
       } = authorization, authorization, {:ok, principal_id}, :error}
      when owner == self() and is_reference(reference) and is_binary(principal_id) and
             principal_id != "" ->
        {:ok, principal_id}

      _other ->
        {:error, :action_principal_authority_required}
    end
  end

  def authorized_principal(_context, _action_module),
    do: {:error, :action_principal_authority_required}

  @doc false
  @spec unauthorized_message(term()) :: String.t()
  def unauthorized_message(reason), do: "Unauthorized: #{inspect(reason)}"

  defp validate_authorization_principal(agent_id) when is_binary(agent_id) do
    if String.trim(agent_id) == "",
      do: {:error, :invalid_authorization_principal},
      else: :ok
  end

  defp validate_authorization_principal(_agent_id),
    do: {:error, :invalid_authorization_principal}

  defp require_authenticated_principal(action_module, agent_id, context) do
    if authenticated_principal_required?(action_module) do
      if match?(%SignedRequest{agent_id: ^agent_id}, Map.get(context, :signed_request)),
        do: :ok,
        else: {:error, :authenticated_principal_required}
    else
      :ok
    end
  end

  defp bind_action_authorization_resource(action_module, params, context) do
    result =
      if Code.ensure_loaded?(action_module) and
           function_exported?(action_module, :authorization_resource, 1) do
        action_module.authorization_resource(params)
      else
        {:ok, canonical_uri_for(action_module, params)}
      end

    case result do
      {:ok, resource} when is_binary(resource) ->
        if provider!(:resources).valid_resource?(resource),
          do: {:ok, Map.put(context, @action_authorization_resource_key, resource)},
          else: {:error, :invalid_action_authorization_resource}

      {:error, _reason} = error ->
        error

      _other ->
        {:error, :invalid_action_authorization_resource}
    end
  end

  defp authenticated_principal_required?(action_module) when is_atom(action_module) do
    Code.ensure_loaded?(action_module) and
      function_exported?(action_module, :requires_authenticated_principal?, 0) and
      action_module.requires_authenticated_principal?() == true
  end

  defp with_action_authorization(principal_id, action_module, context, fun) do
    authorization = %ActionAuthorization{
      principal_id: principal_id,
      action_module: action_module,
      owner: self(),
      ref: make_ref()
    }

    authorized_context =
      context
      |> Map.delete("action_authorization")
      |> Map.put(:action_authorization, authorization)

    with_process_binding(@active_action_authorization_key, authorization, fn ->
      fun.(authorized_context)
    end)
  end

  defp with_process_binding(key, value, fun) do
    previous = Process.get(key, :__arbor_missing_process_binding__)
    Process.put(key, value)

    try do
      fun.()
    after
      case previous do
        :__arbor_missing_process_binding__ -> Process.delete(key)
        previous -> Process.put(key, previous)
      end
    end
  end

  defp do_authorize_and_execute(agent_id, action_module, params, context) do
    case reject_unexposed_pipeline_internal(action_module, context) do
      :ok ->
        do_authorize_and_execute_authorized(agent_id, action_module, params, context)

      {:error, _} = err ->
        err
    end
  end

  # Pipeline-internal actions are graph syscalls. Ordinary MCP/agent tool
  # surfaces must not execute them; Engine-pinned execution sets a current-node
  # `:allow_pipeline_internal` or singular `:pinned_action_binding`. The plural
  # binding index constrains code identity but does not grant node exposure.
  defp reject_unexposed_pipeline_internal(action_module, context) do
    if Catalog.pipeline_internal_action?(action_module) and
         not pipeline_internal_allowed?(context) do
      {:error, :pipeline_internal_not_exposed}
    else
      :ok
    end
  end

  defp pipeline_internal_allowed?(context) when is_map(context) do
    Map.get(context, :allow_pipeline_internal) == true or
      Map.get(context, "allow_pipeline_internal") == true or
      not is_nil(Map.get(context, :pinned_action_binding))
  end

  defp pipeline_internal_allowed?(_), do: false

  defp do_authorize_and_execute_authorized(agent_id, action_module, params, context) do
    # Keep the source handle out of action parameters, action-visible context,
    # outcomes and checkpoints. Nested synchronous facade calls inherit it only
    # for this stack; always restore the prior owner, including on exceptions.
    key = {__MODULE__, :conversation_source}
    previous = Process.get(key, :absent)

    case Map.fetch(context, :conversation_source) do
      {:ok, source} -> Process.put(key, {:present, source})
      :error -> :ok
    end

    try do
      # An action that an approved one starts is an invocation of its own. Nobody
      # was asked about it, so it must not borrow the approval around it.
      provider!(:approval_receipts).run_unapproved(fn ->
        do_authorize_and_execute_in_source(
          agent_id,
          action_module,
          params,
          Map.delete(context, :conversation_source)
        )
      end)
    after
      if previous == :absent, do: Process.delete(key), else: Process.put(key, previous)
    end
  end

  defp do_authorize_and_execute_in_source(agent_id, action_module, params, context) do
    case provider!(:special_admission).classify(action_module) do
      :ordinary ->
        do_authorize_ordinary_action(agent_id, action_module, params, context)

      :special ->
        provider!(:special_admission).execute(
          action_module,
          agent_id,
          params,
          context,
          fn admitted_context ->
            execute_authorized_action(agent_id, action_module, params, admitted_context)
          end
        )

      _ ->
        {:error, :runtime_unconfigured}
    end
  end

  defp do_authorize_ordinary_action(agent_id, action_module, params, context) do
    # Extract signing data for action-level auth, but keep it in context
    # so facade-level auth (e.g., File.authorize_file_op) can also use it.
    signed_request = Map.get(context, :signed_request)
    capability_grant_request = Map.get(context, :capability_grant_request)

    # The JIT request is consumed only by this admission boundary. Action code
    # receives neither the session authority nor the one-use request envelope.
    clean_context = Map.delete(context, :capability_grant_request)

    # Use canonical facade URI when available; otherwise use the canonical
    # singular action namespace (`arbor://action/<category>/<name>`).
    resource = Map.fetch!(context, @action_authorization_resource_key)

    # Build auth opts for the signed_request, if any.
    #
    # Two proof shapes share this context key:
    #
    # 1. **Gateway-preverified** (`%AuthContext{identity_verified: true}`) — the
    #    HTTP edge (SignedRequestAuth / MCP signer proxy) already verified
    #    Ed25519 + identity + single-use nonce. Payload is
    #    `method\\npath\\nbody`, not an action URI. Re-running Verifier would
    #    hit `:replayed_nonce`; binding `expected_resource` to the action URI
    #    would hit `:resource_mismatch`. Mark identity_verified so
    #    AuthDecision skips re-verify (same pattern as `Arbor.Agent.auth_opts/1`).
    #
    # 2. **Nested action under an already-verified parent** — parent
    #    `authorize_and_execute` marks `%AuthContext{identity_verified: true}`
    #    before calling `run/2`. Nested syscalls reuse the same signed_request;
    #    re-binding expected_resource to the nested URI would hit
    #    `:resource_mismatch` / `:replayed_nonce`. Only honor a real
    #    AuthContext struct for this agent whose signed_request pairs with the
    #    one on the call — never a bare `%{identity_verified: true}` map a
    #    caller could inject.
    #
    # 3. **Resource-bound** (payload is `arbor://…`) — first verification at
    #    this layer; enable verify_identity and bind expected_resource.
    identity_already_verified? =
      auth_context_identity_verified?(clean_context, agent_id, signed_request)

    auth_opts =
      cond do
        match?(%SignedRequest{}, signed_request) and identity_already_verified? ->
          [signed_request: signed_request, identity_verified: true]

        not is_nil(signed_request) ->
          [signed_request: signed_request, verify_identity: true, expected_resource: resource]

        true ->
          []
      end

    # For fs actions, plumb `:file_path` through to Trust.authorize so
    # the synthesis path in `Security.authorization_resource_uri/2` can
    # turn the bare `arbor://fs/<op>` resource into the path-embedded
    # form. Without this, path-scoped caps (like the per-run identity
    # caps minted from `.caps.json` for the scheduler pipelines) don't
    # match the bare URI in `uri_matches?/2`.
    # Surfaced 2026-06-06 by the morning-digest LLM pipelines.
    auth_opts =
      auth_opts ++ authorization_file_opts(action_module, resource, params, clean_context)

    # Egress classification (2026-06-14 URI-addressing-vs-classification
    # decision): resolve the action's effect class + runtime egress tier and
    # thread them into auth_opts so the egress gate in AuthDecision can fire,
    # then emit observability telemetry for boundary-crossing egress. The gate
    # itself is inert unless `:arbor_capabilities, :egress_gate_enforcing` is on —
    # this resolves + observes regardless, so the gate can land dark.
    #
    # Only a declared class is passed on. Without one, Trust takes the class from
    # the risk profile of the address; `:read` for "nothing declared" would hide
    # that `shell_execute` starts a process.
    effect_class = Egress.declared_effect_class(action_module)
    egress_tier = Egress.egress_tier_for(action_module, params, clean_context)
    egress_destination = Egress.egress_destination_for(action_module, params, clean_context)
    operation_taint = Map.get(clean_context, :taint)

    approval_argument_digest =
      case provider!(:approval_receipts).argument_digest(params) do
        {:ok, digest} -> digest
        _ -> nil
      end

    auth_opts =
      auth_opts
      |> maybe_put_auth_scope(:capability_grant_request, capability_grant_request)
      |> maybe_put_auth_scope(:effect_class, effect_class)
      |> maybe_put_autonomous(action_module, clean_context)
      |> Keyword.put(:operation_taint, operation_taint)
      |> Keyword.put(:egress_tier, egress_tier)
      |> Keyword.put(:egress_taint, egress_taint_for(operation_taint))
      |> Keyword.put(:egress_destination, egress_destination)
      |> maybe_put_auth_scope(:task_id, context_value(clean_context, :task_id))
      |> maybe_put_auth_scope(:session_id, context_value(clean_context, :session_id))
      |> maybe_put_auth_scope(:argument_digest, approval_argument_digest)
      # Receipts are minted for the atom `:execute`. The approval prompt's
      # operation name is a separate fact; putting the receipt verb in
      # `:approval_action` overwrote `file.write` with `:execute`.
      |> Keyword.put(:receipt_action, :execute)
      |> Keyword.put(:approval_action, Catalog.action_module_to_name(action_module))
      |> maybe_put_conversation_source()
      |> maybe_put_approved_invocation(clean_context)
      |> Keyword.put(
        :approval_context,
        approval_context_for_action(
          action_module,
          resource,
          params,
          clean_context,
          effect_class,
          egress_tier,
          egress_destination,
          operation_taint
        )
      )

    maybe_observe_egress(action_module, egress_tier, clean_context)

    held_taint_policies = granted_taint_policies(agent_id, resource, auth_opts)

    case authorize_with_self_scope(
           action_module,
           agent_id,
           resource,
           params,
           clean_context,
           auth_opts
         ) do
      result
      when result == {:ok, :authorized} or
             (is_tuple(result) and elem(result, 0) == :ok and elem(result, 1) == :authorized) ->
        # Authorized — identity verified at this layer.
        # Mark auth_context as verified so facade auth skips re-verification.
        clean_context =
          case Map.get(clean_context, :auth_context) do
            %AuthContext{} = auth_context ->
              Map.put(
                clean_context,
                :auth_context,
                provider!(:verified_context).mark_verified(auth_context)
              )

            _other ->
              clean_context
          end

        # Asked twice: authorizing uses up a one-use capability, and it can
        # also be what grants the capability.
        clean_context =
          put_taint_policy(
            clean_context,
            held_taint_policies ++ granted_taint_policies(agent_id, resource, auth_opts)
          )

        # The receipt is used up. An action that starts another one with its own
        # context would present it again and be refused instead of asked about.
        clean_context = Map.drop(clean_context, [:approved_invocation, "approved_invocation"])

        # Check taint before executing
        case TaintEnforcement.check(action_module, params, clean_context) do
          :ok ->
            with :ok <- note_outside_content(action_module, agent_id) do
              result =
                run_invocation(agent_id, resource, auth_opts, fn ->
                  execute_authorized_action(agent_id, action_module, params, clean_context)
                end)

              TaintEnforcement.maybe_emit_propagated(action_module, clean_context, result)
              result
            end

          {:error, {:taint_blocked, param, level, role}} = taint_error ->
            TaintEvents.emit_taint_blocked(action_module, param, level, role, clean_context)
            taint_error

          # A control param with a `requires:` sanitization but no sanitization
          # evidence (bare-atom taint) fails closed. Pre-taint-bridge this was
          # unreachable (nothing fed taint); the bridge makes it reachable (e.g.
          # :derived LLM output -> a requires: control param), so handle it as a
          # clean block rather than crashing on an unmatched case clause. The
          # sanitizer-node path that lets sanitized data through is Phase 4.
          {:error, {:missing_sanitization, param, _missing}} = sanit_error ->
            TaintEvents.emit_taint_blocked(
              action_module,
              param,
              :unsanitized,
              :control,
              clean_context
            )

            sanit_error
        end

      {:ok, :pending_approval, proposal_id} ->
        {:ok, :pending_approval, proposal_id}

      # Trust preserves its historical refusal-shaped pending result. Native
      # executors need the original request ID to await a human answer; pending
      # still means no effect was admitted, never authorization to execute.
      {:error, {:pending_approval, proposal_id}} when is_binary(proposal_id) ->
        {:ok, :pending_approval, proposal_id}

      # An egress-gate block (e.g. untrusted data to an external provider)
      # keeps its reason so the caller can tell it from a missing capability.
      # The compute-node LLM path already explains egress blocks; the reason
      # is a tier/taint class, not sensitive detail (ported 2026-10-11 from
      # claude/friendly-gates-52e320).
      {:error, {:egress_blocked, _tier, _reason}} = egress_blocked ->
        egress_blocked

      {:error, _reason} ->
        {:error, :unauthorized}
    end
  end

  # Trust asks before the riskier actions of an agent that nobody watches once the
  # agent has read something from outside. This is where it learns about that, before
  # the content is there. If it cannot be written down, the action does not run.
  defp note_outside_content(action_module, agent_id) do
    if Taint.reads_outside_content?(action_module) do
      with {:error, reason} <- provider!(:trust).note_outside_content(agent_id),
           do: {:error, {:outside_content_not_recorded, reason}}
    else
      :ok
    end
  end

  # An action checks its own resource again while it runs (the file facade, the
  # memory facade), and those checks have no receipt to show. When a person has
  # approved this invocation, they count as answered for as long as it runs.
  defp run_invocation(agent_id, resource, auth_opts, fun) do
    case Keyword.fetch(auth_opts, :approved_invocation) do
      {:ok, receipt} ->
        with {:ok, uri} <-
               provider!(:authority).normalize_authorization_resource_uri(resource, auth_opts) do
          digest = Keyword.get(auth_opts, :argument_digest)

          provider!(:approval_receipts).run_approved(
            receipt,
            agent_id,
            uri,
            :execute,
            digest,
            fun
          )
        end

      :error ->
        fun.()
    end
  end

  defp execute_authorized_action(agent_id, action_module, params, context) do
    # Issue the process-scoped principal envelope after Trust authorization so
    # actions can consume authorized_principal/2. Direct run/2 cannot forge it.
    # authenticated_principal_required?/1 remains the SignedRequest gate for
    # actions such as Shell.Execute; it does not opt out of this envelope.
    with_action_authorization(agent_id, action_module, context, fn authorized_context ->
      with :ok <- provider!(:invocation_audit).admit_effect() do
        execute_admitted_action(action_module, params, authorized_context)
      end
    end)
  end

  defp bind_authenticated_principal(context, agent_id) do
    atom_id = Map.fetch(context, :agent_id)
    string_id = Map.fetch(context, "agent_id")

    case {atom_id, string_id} do
      {:error, :error} ->
        {:ok, Map.put(context, :agent_id, agent_id)}

      {{:ok, ^agent_id}, :error} ->
        {:ok, context}

      {:error, {:ok, ^agent_id}} ->
        {:ok, context |> Map.delete("agent_id") |> Map.put(:agent_id, agent_id)}

      _other ->
        asserted =
          [atom_id, string_id]
          |> Enum.flat_map(fn
            {:ok, value} -> [value]
            :error -> []
          end)

        {:error, {:principal_context_mismatch, agent_id, asserted}}
    end
  end

  defp with_execution_binding(action_module, context, fun) when is_function(fun, 0) do
    {active, inherited?} = active_execution_binding()

    case context_execution_binding(context) do
      {:ok, nil} when is_nil(active) ->
        fun.()

      {:ok, nil} ->
        {:error, {:execution_binding_rejected, :nested_action_binding_removed}}

      {:ok, binding} when is_nil(active) ->
        case verify_bound_action_module(action_module, binding.action_bindings) do
          :ok -> with_active_execution_binding(binding, fun)
          {:error, reason} -> {:error, {:execution_binding_rejected, reason}}
        end

      {:ok, binding} when binding == active ->
        case verify_bound_action_module(action_module, binding.action_bindings) do
          :ok when inherited? -> with_active_execution_binding(binding, fun)
          :ok -> fun.()
          {:error, reason} -> {:error, {:execution_binding_rejected, reason}}
        end

      {:ok, binding} ->
        with :ok <- verify_child_execution_binding(active, binding),
             :ok <- verify_bound_action_module(action_module, binding.action_bindings) do
          with_active_execution_binding(binding, fun)
        else
          {:error, reason} -> {:error, {:execution_binding_rejected, reason}}
        end

      {:error, reason} ->
        {:error, {:execution_binding_rejected, reason}}
    end
  end

  defp active_execution_binding do
    case Process.get(@active_execution_binding_key) do
      nil ->
        case inherited_execution_binding() do
          nil -> {nil, false}
          binding -> {binding, true}
        end

      binding ->
        {binding, false}
    end
  end

  # Elixir tasks carry their caller chain in process metadata. Consult active
  # callers so a bound composite cannot shed its manifest merely by moving a
  # nested facade call into Task.async/Task.async_stream and dropping context.
  defp inherited_execution_binding do
    callers = List.wrap(Process.get(:"$callers"))
    ancestors = List.wrap(Process.get(:"$ancestors"))

    Enum.find_value(callers ++ ancestors, &process_execution_binding/1)
  end

  defp process_execution_binding(pid) when is_pid(pid) do
    case Process.info(pid, :dictionary) do
      {:dictionary, dictionary} ->
        case List.keyfind(dictionary, @active_execution_binding_key, 0) do
          {@active_execution_binding_key, binding} when is_map(binding) -> binding
          _other -> nil
        end

      _other ->
        nil
    end
  rescue
    _exception -> nil
  end

  defp process_execution_binding(_other), do: nil

  defp with_active_execution_binding(binding, fun) do
    previous = Process.get(@active_execution_binding_key)
    Process.put(@active_execution_binding_key, binding)

    try do
      fun.()
    after
      if is_nil(previous) do
        Process.delete(@active_execution_binding_key)
      else
        Process.put(@active_execution_binding_key, previous)
      end
    end
  end

  defp context_execution_binding(context) when is_map(context) do
    manifest = context_value(context, :execution_manifest)
    manifest_digest = context_value(context, :execution_manifest_digest)
    action_bindings = context_value(context, :pinned_action_bindings)
    action_bindings_digest = context_value(context, :pinned_action_bindings_digest)
    authority_binding_digest = context_value(context, :execution_authority_binding_digest)

    authority_parent_binding_digest =
      context_value(context, :execution_authority_parent_binding_digest)

    values = [manifest, manifest_digest, action_bindings, action_bindings_digest]
    lineage_values = [authority_binding_digest, authority_parent_binding_digest]

    cond do
      Enum.all?(values ++ lineage_values, &is_nil/1) ->
        {:ok, nil}

      Enum.all?(values, &is_nil/1) ->
        {:error, :invalid_action_binding_context}

      true ->
        with true <- execution_binding_json_clean?(manifest),
             true <- valid_execution_manifest_digest?(manifest_digest),
             true <- execution_binding_json_clean?(action_bindings),
             true <- valid_execution_manifest_digest?(action_bindings_digest),
             :ok <-
               validate_execution_binding_lineage(
                 authority_binding_digest,
                 authority_parent_binding_digest
               ),
             {:ok, ^manifest_digest} <- execution_binding_digest(manifest),
             {:ok, ^action_bindings_digest} <- execution_binding_digest(action_bindings),
             {:ok, manifest_action_bindings} <- action_bindings_from_manifest(manifest),
             true <- manifest_action_bindings == action_bindings do
          {:ok,
           %{
             execution_manifest: manifest,
             execution_manifest_digest: manifest_digest,
             action_bindings: action_bindings,
             action_bindings_digest: action_bindings_digest,
             authority_binding_digest: authority_binding_digest,
             authority_parent_binding_digest: authority_parent_binding_digest
           }}
        else
          false -> {:error, :invalid_action_binding_context}
          {:ok, _other_digest} -> {:error, :execution_binding_digest_mismatch}
          {:error, _reason} = error -> error
        end
    end
  end

  defp context_execution_binding(_context), do: {:error, :invalid_action_binding_context}

  defp action_bindings_from_manifest(%{"actions" => actions}) when is_list(actions) do
    Enum.reduce_while(actions, {:ok, %{}}, fn
      %{"name" => name} = binding, {:ok, index} when is_binary(name) and name != "" ->
        if Map.has_key?(index, name) do
          {:halt, {:error, {:duplicate_action_binding, name}}}
        else
          {:cont, {:ok, Map.put(index, name, binding)}}
        end

      _binding, _acc ->
        {:halt, {:error, :invalid_action_bindings}}
    end)
  end

  defp action_bindings_from_manifest(_manifest), do: {:error, :invalid_execution_manifest}

  # Authority digests are opaque lineage tokens here so arbor_actions does not
  # acquire an upward dependency on the orchestrator's authorization struct.
  defp validate_execution_binding_lineage(nil, nil), do: :ok

  defp validate_execution_binding_lineage(binding_digest, nil) do
    if valid_execution_manifest_digest?(binding_digest),
      do: :ok,
      else: {:error, :invalid_execution_binding_lineage}
  end

  defp validate_execution_binding_lineage(binding_digest, parent_binding_digest) do
    if valid_execution_manifest_digest?(binding_digest) and
         valid_execution_manifest_digest?(parent_binding_digest) and
         binding_digest != parent_binding_digest do
      :ok
    else
      {:error, :invalid_execution_binding_lineage}
    end
  end

  defp verify_child_execution_binding(active, child) do
    with :ok <- verify_child_execution_binding_lineage(active, child),
         :ok <- verify_child_action_binding_subset(active.action_bindings, child.action_bindings) do
      :ok
    end
  end

  defp verify_child_execution_binding_lineage(active, child) do
    active_digest = active.authority_binding_digest
    child_digest = child.authority_binding_digest
    child_parent_digest = child.authority_parent_binding_digest

    cond do
      is_nil(active_digest) or is_nil(child_digest) or is_nil(child_parent_digest) ->
        {:error, :nested_action_binding_lineage_missing}

      child_parent_digest != active_digest or child_digest == active_digest ->
        {:error, :nested_action_binding_lineage_mismatch}

      true ->
        :ok
    end
  end

  defp verify_child_action_binding_subset(parent_bindings, child_bindings) do
    child_bindings
    |> Enum.sort_by(fn {name, _binding} -> name end)
    |> Enum.reduce_while(:ok, fn {name, child_binding}, :ok ->
      case Map.fetch(parent_bindings, name) do
        {:ok, parent_binding} ->
          if compatible_action_binding?(parent_binding, child_binding),
            do: {:cont, :ok},
            else: {:halt, {:error, {:nested_action_binding_changed, name}}}

        :error ->
          {:halt, {:error, {:nested_action_binding_expanded, name}}}
      end
    end)
  end

  defp verify_bound_action_module(action_module, bindings) do
    with {:ok, actual} <- runtime_descriptor(action_module),
         action_name = actual["name"],
         {:ok, expected} <- fetch_action_binding(bindings, action_name),
         keys = runtime_action_descriptor_keys(expected),
         expected_runtime = Map.take(expected, keys),
         actual_runtime = Map.take(actual, keys),
         :ok <-
           compare_runtime_action_binding(action_name, expected_runtime, actual_runtime, keys) do
      :ok
    end
  end

  defp fetch_action_binding(bindings, action_name) do
    case Map.fetch(bindings, action_name) do
      {:ok, binding} when is_map(binding) -> {:ok, binding}
      _other -> {:error, {:missing_action_binding, action_name}}
    end
  end

  defp compare_runtime_action_binding(action_name, expected, actual, keys) do
    if expected == actual do
      :ok
    else
      fields =
        keys
        |> Enum.reject(&(Map.get(expected, &1) == Map.get(actual, &1)))
        |> Enum.sort()

      {:error, {:action_binding_mismatch, action_name, fields}}
    end
  end

  defp runtime_action_descriptor_keys(binding) do
    # Admission ownership is a safety declaration. Unlike the optional legacy
    # replay field, its omission can never project it out of the actual code.
    keys =
      if Map.has_key?(binding, "execution_idempotency"),
        do: @runtime_action_descriptor_keys,
        else: @legacy_runtime_action_descriptor_keys

    Enum.sort(["authorization_admission_owner" | keys])
  end

  defp compatible_action_binding?(expected, actual)
       when is_map(expected) and is_map(actual) do
    if Map.has_key?(expected, "execution_idempotency"),
      do: expected == actual,
      else: expected == Map.delete(actual, "execution_idempotency")
  end

  defp compatible_action_binding?(_expected, _actual), do: false

  defp valid_execution_manifest_digest?(digest) when is_binary(digest),
    do: Regex.match?(~r/\A[0-9a-f]{64}\z/, digest)

  defp valid_execution_manifest_digest?(_digest), do: false

  defp execution_binding_json_clean?(map) when is_map(map) and not is_struct(map) do
    Enum.all?(map, fn
      {key, value} when is_binary(key) -> execution_binding_json_clean?(value)
      _other -> false
    end)
  end

  defp execution_binding_json_clean?(list) when is_list(list),
    do: Enum.all?(list, &execution_binding_json_clean?/1)

  defp execution_binding_json_clean?(value)
       when is_binary(value) or is_number(value) or is_boolean(value) or is_nil(value),
       do: true

  defp execution_binding_json_clean?(_value), do: false

  @doc """
  Execute an action through action admission.

  Only the currently active, process-owned action frame (the admission
  envelope `authorize_and_execute/4` issues for this exact action module and
  principal) enters the already-authorized implementation directly.
  Every other call, including a nested call from inside a running action, goes
  through `authorize_and_execute/4` as `context.agent_id`. A missing principal
  or a non-map context is refused before any action code runs.
  """
  @spec execute_action(module(), map(), map()) ::
          {:ok, any()} | {:ok, :pending_approval, String.t()} | {:error, term()}
  def execute_action(action_module, params, context \\ %{})

  def execute_action(action_module, params, context) when is_map(context) do
    case authorized_principal(context, action_module) do
      {:ok, _principal} ->
        execute_admitted_action(action_module, params, context)

      {:error, _reason} ->
        authorize_and_execute(Map.get(context, :agent_id), action_module, params, context)
    end
  end

  def execute_action(_action_module, _params, _context),
    do: {:error, :invalid_authorization_principal}

  # Runs an action that admission already authorized: either the frame
  # execute_authorized_action/4 just issued, or the active frame above.
  defp execute_admitted_action(action_module, params, context) do
    with :ok <- provider!(:memory_write).check(action_module, params, context) do
      with_execution_binding(action_module, context, fn ->
        do_execute_action(action_module, params, context)
      end)
    end
  end

  defp do_execute_action(action_module, params, context) do
    Observations.emit_started(action_module, params)
    mark_effect_admitted()

    case action_module.run(params, context) do
      {:ok, :pending_approval, proposal_id} ->
        # Bubble up pending approval from facade-level authorization
        {:ok, :pending_approval, proposal_id}

      {:ok, result} ->
        Observations.emit_completed(action_module, result)
        {:ok, result}

      {:error, reason} = error ->
        Observations.emit_failed(action_module, reason)
        error
    end
  end

  # ===========================================================================
  # Public API — Action discovery
  # ===========================================================================

  @doc "Declared effect admission owner from actual loaded action code; never an authority grant."
  def authorization_admission_owner(action) when is_binary(action) do
    with {:ok, module} <- Catalog.name_to_module(action),
         do: authorization_admission_owner(module)
  end

  def authorization_admission_owner(module) when is_atom(module) do
    with {:module, ^module} <- Code.ensure_loaded(module) do
      if function_exported?(module, :authorization_admission_owner, 0) do
        case module.authorization_admission_owner() do
          :actions_facade -> {:ok, :actions_facade}
          _ -> {:error, :invalid_action_admission_owner}
        end
      else
        {:ok, :ordinary}
      end
    else
      _ -> {:error, :invalid_action_admission_owner}
    end
  rescue
    _ -> {:error, :invalid_action_admission_owner}
  catch
    _, _ -> {:error, :invalid_action_admission_owner}
  end

  def authorization_admission_owner(_), do: {:error, :invalid_action_admission_owner}

  @doc """
  Return the loaded execution identity for an action module.

  The descriptor is deterministic and JSON-clean. It binds the action's exact
  Jido name and loaded BEAM to the coarse authorization resource and static
  effect/egress declarations used by the security layer. The code-path object
  bytes must match the module code currently loaded by the VM; hot-reload drift
  and modules without retrievable BEAM code fail closed.

  This descriptor identifies executable code. It does not grant authority to
  execute the action.
  """
  @spec runtime_descriptor(module()) :: {:ok, map()} | {:error, atom()}
  def runtime_descriptor(action_module) when is_atom(action_module) do
    with {:module, ^action_module} <- Code.ensure_loaded(action_module),
         :ok <- Config.check([:resources]),
         {:ok, action_name} <- runtime_action_name(action_module),
         {:ok, beam_sha256} <- loaded_beam_sha256(action_module),
         {:ok, effect_class} <- runtime_effect_class(action_module),
         {:ok, execution_idempotency} <-
           runtime_execution_idempotency(action_module, effect_class),
         {:ok, resource_uri} <- runtime_resource_uri(action_module),
         {:ok, admission_owner} <- authorization_admission_owner(action_module) do
      descriptor = %{
        "name" => action_name,
        "module" => Atom.to_string(action_module),
        "beam_sha256" => beam_sha256,
        "resource_uri" => resource_uri,
        "effect_class" => Atom.to_string(effect_class),
        "execution_idempotency" => Atom.to_string(execution_idempotency),
        "egress_declared" => effect_class == :network_egress,
        "egress_tier_resolver" => function_exported?(action_module, :egress_tier, 2),
        "egress_destination_resolver" => function_exported?(action_module, :egress_destination, 2)
      }

      descriptor =
        if admission_owner == :actions_facade,
          do: Map.put(descriptor, "authorization_admission_owner", "actions_facade"),
          else: descriptor

      {:ok, descriptor}
    else
      {:error, _reason} = error -> error
      _other -> {:error, :action_module_unavailable}
    end
  rescue
    _exception -> {:error, :action_descriptor_unavailable}
  catch
    _kind, _reason -> {:error, :action_descriptor_unavailable}
  end

  def runtime_descriptor(_action_module), do: {:error, :invalid_action_module}

  @doc """
  Return the replay class explicitly declared by an action module or name.

  Actions may implement `execution_idempotency/0` and return one of
  `:idempotent`, `:idempotent_with_key`, `:side_effecting`, or `:read_only`.
  Missing, malformed, unavailable, raising, and unresolved declarations all
  fail closed to `:side_effecting`.

  `execution_idempotency/2` prefers `execution_idempotency/1` when the action
  exports it, using static params as the classification input. Actions that
  only declare arity 0 keep that declaration.
  """
  @spec execution_idempotency(module() | String.t()) ::
          :idempotent | :idempotent_with_key | :side_effecting | :read_only
  def execution_idempotency(action_name) when is_binary(action_name) do
    case Catalog.name_to_module(action_name) do
      {:ok, action_module} -> execution_idempotency(action_module)
      {:error, _reason} -> :side_effecting
    end
  rescue
    _exception -> :side_effecting
  catch
    _kind, _reason -> :side_effecting
  end

  def execution_idempotency(action_module) when is_atom(action_module) do
    with {:ok, effect_class} <- runtime_effect_class(action_module),
         {:ok, class} <- runtime_execution_idempotency(action_module, effect_class) do
      class
    else
      _other -> :side_effecting
    end
  rescue
    _exception -> :side_effecting
  catch
    _kind, _reason -> :side_effecting
  end

  def execution_idempotency(_action), do: :side_effecting

  @spec execution_idempotency(module() | String.t(), map()) ::
          :idempotent | :idempotent_with_key | :side_effecting | :read_only
  def execution_idempotency(action_name, params) when is_binary(action_name) and is_map(params) do
    case Catalog.name_to_module(action_name) do
      {:ok, action_module} -> execution_idempotency(action_module, params)
      {:error, _reason} -> :side_effecting
    end
  rescue
    _exception -> :side_effecting
  catch
    _kind, _reason -> :side_effecting
  end

  def execution_idempotency(action_module, params)
      when is_atom(action_module) and is_map(params) do
    with {:ok, effect_class} <- runtime_effect_class(action_module),
         {:ok, class} <- runtime_execution_idempotency(action_module, effect_class, params) do
      class
    else
      _other -> :side_effecting
    end
  rescue
    _exception -> :side_effecting
  catch
    _kind, _reason -> :side_effecting
  end

  def execution_idempotency(_action, _params), do: :side_effecting

  @doc """
  Return deterministic nested action names this module may invoke internally.

  Composite actions optionally declare `execution_dependencies/0` returning a
  list of action modules (preferred so refactors stay compiler-visible). The
  facade normalizes declarations to sorted, unique, JSON-clean Jido action
  names. Missing declarations normalize to `[]`. Invalid shapes, non-module
  entries, or modules without a resolvable action name fail closed.
  """
  @spec execution_dependencies(module()) :: {:ok, [String.t()]} | {:error, atom()}
  def execution_dependencies(action_module) when is_atom(action_module) do
    with {:module, ^action_module} <- Code.ensure_loaded(action_module) do
      if function_exported?(action_module, :execution_dependencies, 0) do
        normalize_execution_dependencies(action_module.execution_dependencies())
      else
        {:ok, []}
      end
    else
      _other -> {:error, :action_module_unavailable}
    end
  rescue
    _exception -> {:error, :invalid_execution_dependencies}
  catch
    _kind, _reason -> {:error, :invalid_execution_dependencies}
  end

  def execution_dependencies(_action_module), do: {:error, :invalid_action_module}

  defp normalize_execution_dependencies(dependencies) when is_list(dependencies) do
    dependencies
    |> Enum.reduce_while({:ok, []}, fn
      module, {:ok, names} when is_atom(module) ->
        # Catalog inspection may visit a composite before a declared dependency
        # has been loaded; ensure_loaded then resolve the Jido name. Unavailable
        # modules and modules without a resolvable name fail closed.
        case dependency_action_name(module) do
          {:ok, name} -> {:cont, {:ok, [name | names]}}
          {:error, _reason} -> {:halt, {:error, :invalid_execution_dependencies}}
        end

      _other, _acc ->
        {:halt, {:error, :invalid_execution_dependencies}}
    end)
    |> case do
      {:ok, names} -> {:ok, names |> Enum.uniq() |> Enum.sort()}
      {:error, _reason} = error -> error
    end
  end

  defp normalize_execution_dependencies(_dependencies),
    do: {:error, :invalid_execution_dependencies}

  defp dependency_action_name(module) when is_atom(module) do
    with {:module, ^module} <- Code.ensure_loaded(module),
         {:ok, name} <- runtime_action_name(module) do
      {:ok, name}
    else
      _other -> {:error, :invalid_execution_dependencies}
    end
  end

  @doc "Compute a deterministic SHA-256 digest for JSON-clean execution-binding data."
  @spec execution_binding_digest(map()) :: {:ok, String.t()} | {:error, atom()}
  def execution_binding_digest(value) when is_map(value) do
    with true <- execution_binding_json_clean?(value),
         {:ok, encoded} <- value |> canonicalize_execution_binding() |> Jason.encode() do
      {:ok, encoded |> then(&:crypto.hash(:sha256, &1)) |> Base.encode16(case: :lower)}
    else
      _other -> {:error, :invalid_execution_binding_data}
    end
  rescue
    _exception -> {:error, :invalid_execution_binding_data}
  catch
    _kind, _reason -> {:error, :invalid_execution_binding_data}
  end

  def execution_binding_digest(_value), do: {:error, :invalid_execution_binding_data}

  defp canonicalize_execution_binding(map) when is_map(map) and not is_struct(map) do
    map
    |> Enum.sort_by(fn {key, _value} -> key end)
    |> Enum.map(fn {key, value} -> {key, canonicalize_execution_binding(value)} end)
    |> Jason.OrderedObject.new()
  end

  defp canonicalize_execution_binding(list) when is_list(list),
    do: Enum.map(list, &canonicalize_execution_binding/1)

  defp canonicalize_execution_binding(value), do: value

  defp runtime_action_name(action_module) do
    with true <- function_exported?(action_module, :to_tool, 0),
         tool when is_map(tool) <- action_module.to_tool(),
         name when is_binary(name) <- Map.get(tool, :name) || Map.get(tool, "name"),
         true <- String.valid?(name) and String.trim(name) != "" do
      {:ok, name}
    else
      _other -> {:error, :action_name_unavailable}
    end
  end

  defp loaded_beam_sha256(action_module) do
    case Arbor.Common.LoadedModuleIdentity.sha256(action_module) do
      {:ok, digest} -> {:ok, digest}
      {:error, :loaded_object_code_mismatch} -> {:error, :action_loaded_code_mismatch}
      {:error, _reason} -> {:error, :action_beam_unavailable}
    end
  end

  defp runtime_effect_class(action_module) do
    effect_class = Egress.effect_class_for(action_module)

    if effect_class in Classification.effect_classes(),
      do: {:ok, effect_class},
      else: {:error, :invalid_effect_class}
  end

  defp runtime_execution_idempotency(action_module, effect_class, params \\ :arity_0) do
    class = declared_execution_idempotency(action_module, params)

    if effect_class != :read and class in [:idempotent, :read_only] do
      {:error, :execution_idempotency_effect_class_conflict}
    else
      {:ok, class}
    end
  end

  defp declared_execution_idempotency(action_module, :arity_0) do
    with {:module, ^action_module} <- Code.ensure_loaded(action_module),
         true <- function_exported?(action_module, :execution_idempotency, 0),
         class <- action_module.execution_idempotency(),
         true <- class in @execution_idempotency_classes do
      class
    else
      _other -> :side_effecting
    end
  rescue
    _exception -> :side_effecting
  catch
    _kind, _reason -> :side_effecting
  end

  defp declared_execution_idempotency(action_module, params) when is_map(params) do
    with {:module, ^action_module} <- Code.ensure_loaded(action_module) do
      if function_exported?(action_module, :execution_idempotency, 1) do
        class = action_module.execution_idempotency(params)

        if class in @execution_idempotency_classes, do: class, else: :side_effecting
      else
        declared_execution_idempotency(action_module, :arity_0)
      end
    else
      _other -> :side_effecting
    end
  rescue
    _exception -> :side_effecting
  catch
    _kind, _reason -> :side_effecting
  end

  defp runtime_resource_uri(action_module) do
    case canonical_uri_for(action_module, %{}) do
      uri when is_binary(uri) ->
        if String.valid?(uri) and String.trim(uri) != "" and not String.contains?(uri, <<0>>),
          do: {:ok, uri},
          else: {:error, :invalid_resource_uri}

      _other ->
        {:error, :invalid_resource_uri}
    end
  end

  @auth_scope_keys [:session_id, :task_id, :principal_scope]

  @doc """
  The capability scope of the current call, taken from the executor context.

  JIT-minted capabilities are bound to the session/task they were minted in;
  `Security.authorize/4` rejects them with `:scope_mismatch` unless the same
  scope is presented. The action layer already does this; facades called from
  inside an action must forward it too, or a minted capability can never
  satisfy a facade gate (found live 2026-08-25: parent minted, facade refused).
  """
  @spec auth_scope(map()) :: keyword()
  def auth_scope(context) when is_map(context) do
    Enum.flat_map(@auth_scope_keys, fn key ->
      case Map.get(context, key) || Map.get(context, to_string(key)) do
        nil -> []
        value -> [{key, value}]
      end
    end)
  end

  def auth_scope(_), do: []

  # Trust authorizes (and mints) the canonical parent URI. When the action is
  # SELF-scoped, the facade will accept that parent as covering the agent's own
  # child resource (`Security.authorize_self_scoped/6`) — so a child-specific
  # trust rule (`arbor://memory/read/<agent> => :block`) must be honoured HERE,
  # or a parent `:auto` would silently override it (2026-08-25).
  defp authorize_with_self_scope(action_module, agent_id, resource, params, context, auth_opts) do
    scoped =
      if function_exported?(action_module, :self_scoped_resource, 2),
        do: action_module.self_scoped_resource(params, context),
        else: nil

    with true <- is_binary(scoped),
         :block <- provider!(:policy).effective_mode(agent_id, scoped, []) do
      require Logger

      Logger.warning(
        "[Actions] #{inspect(action_module)} blocked by self-scope rule on #{scoped} for #{agent_id}"
      )

      provider!(:authority).record_authorization(agent_id, scoped, {:denied, :policy_denied})
      {:error, :unauthorized}
    else
      _ -> provider!(:trust).authorize(agent_id, resource, :execute, auth_opts)
    end
  rescue
    # Fail closed (2026-10-11 cross-library review F-027): if the self-scope
    # rule cannot be evaluated, the child-specific `:block` cannot be honoured,
    # so the parent authorization must not run.
    _ ->
      provider!(:authority).record_authorization(
        agent_id,
        resource,
        {:denied, :policy_unavailable}
      )

      {:error, :unauthorized}
  end

  @doc """
  Execute a batch of action specs with authorization.

  Each spec should be a map with `"type"` (action name) and `"params"` keys.
  Returns a list of `{spec, result}` tuples where result is `{:ok, value}` or `{:error, reason}`.
  It is `{:ok, :pending_approval, request_id}` for an action that a person was asked
  about. It did not run; see `execute_approved/4`.

  A batch is what a model decided to do while nobody watched, so the actions run with
  `autonomous: true` in their context (see `Arbor.Trust.authorize/4`).

  ## Options

    * `:agent_id` (required) — the agent executing the actions
    * `:context` (optional) — authenticated parent execution context from which a
      child context is derived; must be a plain map and defaults to `%{}`

  ## Examples

      results = Arbor.Actions.execute_batch(
        [%{"type" => "file.read", "params" => %{"path" => "/tmp/test.txt"}}],
        agent_id: "agent_abc"
      )
      # => [{spec, {:ok, %{content: "..."}}}]
  """
  @spec execute_batch([map()], keyword()) :: [
          {map(), {:ok, any()} | {:ok, :pending_approval, String.t()} | {:error, term()}}
        ]
  def execute_batch(action_specs, opts \\ []) do
    agent_id = Keyword.fetch!(opts, :agent_id)
    context = Keyword.get(opts, :context, %{})
    child_context = batch_child_context!(context)

    Enum.map(List.wrap(action_specs), fn spec ->
      result =
        contain_batch_crash(fn ->
          with {:ok, {module, params}} <- batch_call(spec),
               do: authorize_and_execute(agent_id, module, params, child_context)
        end)

      {spec, result}
    end)
  end

  @doc """
  Run a call of `execute_batch/2` that a person was asked about, now that it is approved.

  `request_id` is the one the batch returned, `spec` and `context` are what it was
  given. Trust reads the answer itself and hands out a receipt for one use, for the
  address in the question and for these arguments. So this returns an error if the
  request was not approved, and if it was about something else. Everything else about
  the call is authorized again.

  Call it once per answer. Trust does not count how often a receipt is asked for.
  """
  @spec execute_approved(map(), String.t(), String.t(), map()) :: {:ok, any()} | {:error, term()}
  def execute_approved(spec, request_id, agent_id, context) when is_binary(request_id) do
    child_context = batch_child_context!(context)

    contain_batch_crash(fn ->
      with :ok <- approved_preflight(spec, agent_id),
           {:ok, {module, params}} <- batch_call(spec),
           :ok <- validate_authorization_principal(agent_id),
           {:ok, resource} <-
             asked_resource(module, params, Map.put(child_context, :agent_id, agent_id)),
           {:ok, receipt} <- approval_receipt(request_id, agent_id, resource, params) do
        approved_context = Map.put(child_context, :approved_invocation, receipt)

        case authorize_and_execute(agent_id, module, params, approved_context) do
          {:ok, :pending_approval, _request_id} -> {:error, :still_requires_approval}
          result -> result
        end
      end
    end)
  end

  defp approved_preflight(spec, _agent_id) when not is_map(spec),
    do: {:error, :invalid_action_spec}

  defp approved_preflight(_spec, agent_id), do: runtime_preflight(agent_id)

  @doc """
  How many milliseconds a call waits for a person to approve it. After that it does not run.
  """
  @spec approval_wait_ms() :: pos_integer()
  def approval_wait_ms, do: 15 * 60 * 1000

  @doc """
  The action and the parameters that `execute_batch/2` runs for a spec.

  Two specs with the same call do the same, even if the model has worded them
  differently.
  """
  @spec batch_call(term()) :: {:ok, {module(), map()}} | {:error, term()}
  def batch_call(spec) when is_map(spec) do
    type = Map.get(spec, "type") || Map.get(spec, :type, "")

    case Catalog.name_to_module(to_string(type)) do
      {:ok, module} -> {:ok, {module, normalize_batch_params(spec, module)}}
      {:error, :unknown_action} -> {:error, {:unknown_action, type}}
      {:error, :runtime_unconfigured} = error -> error
    end
  end

  def batch_call(_spec), do: {:error, :invalid_action_spec}

  @doc """
  The address that a person is asked about for a call.

  For a file action that is the resource of the operation with the file in it.
  """
  @spec asked_resource(module(), map(), map()) :: {:ok, String.t()} | {:error, term()}
  def asked_resource(action_module, params, context) do
    with :ok <- Config.check([:resources, :authority]),
         {:ok, bound_context} <-
           bind_action_authorization_resource(action_module, params, context) do
      resource = Map.fetch!(bound_context, @action_authorization_resource_key)

      provider!(:authority).normalize_authorization_resource_uri(
        resource,
        authorization_file_opts(action_module, resource, params, context)
      )
    end
  end

  defp approval_receipt(request_id, agent_id, resource, params) do
    source = if String.starts_with?(request_id, "irq"), do: :interaction, else: :consensus

    provider!(:trust).issue_approval_receipt(
      source,
      request_id,
      %{agent_id: agent_id, principal_id: agent_id, resource_uri: resource, decision: :approve},
      params
    )
  end

  defp contain_batch_crash(fun) do
    fun.()
  rescue
    e -> {:error, {:action_crashed, Exception.message(e)}}
  catch
    :exit, reason -> {:error, {:action_crashed, inspect(reason)}}
  end

  # LLM JSON (ProcessResults) produces string-keyed params. Action run/2 clauses
  # match atom keys from the Jido schema. Heartbeats then FunctionClauseError'd
  # inside the batch, SessionMemory.bridge swallowed it to [], and the followup
  # prompt was the 18-char "No action results."
  defp normalize_batch_params(spec, module) do
    nested = Map.get(spec, "params") || Map.get(spec, :params) || %{}
    nested = if is_map(nested) and not is_struct(nested), do: nested, else: %{}

    lifted =
      spec
      |> Map.drop([
        "type",
        :type,
        "params",
        :params,
        "name",
        :name,
        "reasoning",
        :reasoning,
        "description",
        :description
      ])
      |> Map.merge(nested)

    Arbor.Common.SafeAtom.atomize_keys(lifted, batch_schema_keys(module))
  end

  defp batch_schema_keys(module) do
    if function_exported?(module, :schema, 0) do
      Keyword.keys(module.schema())
    else
      []
    end
  end

  # Batch-selected children inherit authenticated identity/provenance and the
  # complete manifest constraint, never the parent node's current-action or
  # one-use approval elevation.
  # authorize_and_execute/4 rebinds both transient authorization fields for the
  # selected child after principal consistency checks.
  defp batch_child_context!(context) when is_map(context) and not is_struct(context) do
    context
    |> Map.drop([
      :allow_pipeline_internal,
      "allow_pipeline_internal",
      :pinned_action_binding,
      "pinned_action_binding",
      :action_authorization,
      "action_authorization",
      :approved_invocation,
      "approved_invocation",
      "autonomous",
      @action_authorization_resource_key
    ])
    |> Map.put(:autonomous, true)
  end

  defp batch_child_context!(_context) do
    raise ArgumentError, ":context must be a plain map"
  end

  defp approval_context_for_action(
         action_module,
         resource,
         params,
         context,
         effect_class,
         egress_tier,
         egress_destination,
         operation_taint
       ) do
    {target_type, target} =
      approval_target(action_module, resource, params, context, egress_destination)

    %{
      requested_resource_uri: resource,
      action: Catalog.action_module_to_name(action_module),
      action_module: inspect(action_module),
      target: target,
      target_type: target_type,
      payload_preview: approval_payload_preview(params),
      params: sanitize_approval_params(params),
      provenance: approval_provenance(context),
      risk_hints:
        approval_risk_hints(
          target_type,
          target,
          context,
          effect_class,
          egress_tier,
          egress_destination,
          operation_taint
        )
    }
    |> compact_approval_map()
  end

  defp approval_target(action_module, resource, params, context, egress_destination) do
    cond do
      command = param_value(params, :command) ->
        {:command, truncate_approval_value(command)}

      script = param_value(params, :script) ->
        {:script, truncate_approval_value(script)}

      file_path = resolved_approval_file_path(action_module, resource, params, context) ->
        {:file_path, file_path}

      egress_destination ->
        {:egress_destination, truncate_approval_value(egress_destination)}

      path = param_value(params, :path) || param_value(params, :file_path) ->
        {:path, truncate_approval_value(path)}

      true ->
        {:resource_uri, resource}
    end
  end

  defp resolved_approval_file_path(action_module, resource, params, context) do
    with [file_path: path] when is_binary(path) <-
           authorization_file_opts(action_module, resource, params, context) do
      case context_value(context, :workspace) do
        workspace when is_binary(workspace) ->
          case SafePath.resolve_within(path, workspace) do
            {:ok, safe_path} -> safe_path
            {:error, _reason} -> Path.expand(path)
          end

        _ ->
          if Path.type(path) == :absolute, do: path, else: Path.expand(path)
      end
    else
      _ -> nil
    end
  end

  defp approval_payload_preview(params) when is_map(params) do
    @approval_payload_keys
    |> Enum.find_value(fn key ->
      case Map.get(params, key) do
        nil -> nil
        value -> approval_preview(value, key)
      end
    end)
  end

  defp approval_payload_preview(_params), do: nil

  defp approval_preview(value, key) when is_binary(value) do
    preview =
      if sensitive_approval_key?(key) do
        "[REDACTED]"
      else
        truncate_approval_value(value)
      end

    %{
      kind: to_string(key),
      bytes: byte_size(value),
      truncated: byte_size(value) > @approval_preview_limit,
      preview: preview
    }
  end

  defp approval_preview(value, key) do
    value
    |> inspect(limit: 50)
    |> approval_preview(key)
  end

  defp approval_provenance(context) when is_map(context) do
    %{
      session_id: context_value(context, :session_id),
      turn_id: context_value(context, :turn_id),
      task_id: context_value(context, :task_id),
      node_id: context_value(context, :node_id),
      pipeline_id: context_value(context, :pipeline_id),
      engagement_id: context_value(context, :engagement_id),
      goal_id: context_value(context, :goal_id),
      trace_id: context_value(context, :trace_id)
    }
    |> compact_approval_map()
  end

  defp approval_provenance(_context), do: %{}

  defp approval_risk_hints(
         target_type,
         target,
         context,
         effect_class,
         egress_tier,
         egress_destination,
         operation_taint
       ) do
    workspace = context_value(context, :workspace)

    %{
      workspace: workspace,
      in_workspace: approval_in_workspace?(target_type, target, workspace),
      effect_class: effect_class,
      operation_taint: operation_taint,
      egress_tier: egress_tier,
      egress_destination: egress_destination,
      external: Classification.external_egress?(egress_tier)
    }
    |> compact_approval_map()
  end

  defp approval_in_workspace?(:file_path, path, workspace)
       when is_binary(path) and is_binary(workspace) do
    case SafePath.resolve_within(path, workspace) do
      # macOS resolves `/var` to `/private/var`. A lexical prefix check then
      # reports a contained file as outside the workspace.
      {:ok, _resolved} ->
        true

      {:error, _} ->
        expanded_path = Path.expand(path)
        expanded_workspace = Path.expand(workspace)

        expanded_path == expanded_workspace or
          String.starts_with?(expanded_path, expanded_workspace <> "/")
    end
  end

  defp approval_in_workspace?(_target_type, _target, _workspace), do: nil

  defp sanitize_approval_params(params) when is_map(params) do
    params
    |> Enum.map(fn {key, value} -> {key, sanitize_approval_value(key, value)} end)
    |> Map.new()
  end

  defp sanitize_approval_params(_params), do: nil

  defp sanitize_approval_value(key, value) do
    if sensitive_approval_key?(key) do
      "[REDACTED]"
    else
      sanitize_approval_value(value)
    end
  end

  defp sanitize_approval_value(value) when is_binary(value), do: truncate_approval_value(value)

  defp sanitize_approval_value(value)
       when is_atom(value) or is_number(value) or is_boolean(value),
       do: value

  defp sanitize_approval_value(nil), do: nil

  defp sanitize_approval_value(value) when is_list(value) do
    value
    |> Enum.take(20)
    |> Enum.map(&sanitize_approval_value/1)
  end

  defp sanitize_approval_value(value) when is_map(value) do
    value
    |> Enum.take(20)
    |> Enum.map(fn {key, nested_value} -> {key, sanitize_approval_value(key, nested_value)} end)
    |> Map.new()
  end

  defp sanitize_approval_value(value), do: inspect(value, limit: 20)

  defp sensitive_approval_key?(key) do
    key =
      key
      |> to_string()
      |> String.downcase()
      |> String.replace("-", "_")
      |> String.replace(" ", "_")

    key in @sensitive_approval_keys or
      String.ends_with?(key, "_token") or
      String.ends_with?(key, "_secret") or
      String.ends_with?(key, "_password") or
      String.ends_with?(key, "_credential") or
      String.ends_with?(key, "_credentials")
  end

  defp param_value(params, key) when is_map(params) do
    Map.get(params, key) || Map.get(params, to_string(key))
  end

  defp param_value(_params, _key), do: nil

  defp context_value(context, key) when is_map(context) do
    Map.get(context, key) || Map.get(context, to_string(key))
  end

  defp context_value(_context, _key), do: nil

  defp truncate_approval_value(value) when is_binary(value) do
    value
    |> SensitiveData.redact_secrets()
    |> truncate_approval_text()
  end

  defp truncate_approval_value(value), do: inspect(value, limit: 50)

  defp truncate_approval_text(value) when byte_size(value) > @approval_preview_limit do
    String.slice(value, 0, @approval_preview_limit) <> "..."
  end

  defp truncate_approval_text(value), do: value

  defp compact_approval_map(map) do
    map
    |> Enum.reject(fn {_key, value} -> is_nil(value) or value == %{} end)
    |> Map.new()
  end

  @doc """
  Authorize a facade-level operation for the explicit principal in context.

  Used by action modules that don't have a dedicated facade with `authorize_and_*`
  functions. Calls `Arbor.Trust.authorize/4` with the given canonical URI for
  `context.agent_id`.

  A missing principal or missing authority never means system permission:

    * a missing, empty or non-binary `:agent_id`, or a non-map context, is
      `{:error, :invalid_authorization_principal}`;
    * unavailable Trust or Security authorization, or a raise or exit during
      the check, is `{:error, :authorization_unavailable}`;
    * an unexpected Trust result is `{:error, :invalid_authorization_result}`;
    * pending approval stays a refusal, `{:error, {:pending_approval, id}}`.

  ## Examples

      with :ok <- Actions.authorize_facade_op(context, "arbor://comms/send") do
        # proceed with operation
      end
  """
  @spec authorize_facade_op(map(), String.t()) :: :ok | {:error, term()}
  def authorize_facade_op(context, resource_uri) when is_map(context) do
    with agent_id when is_binary(agent_id) <- Map.get(context, :agent_id),
         :ok <- validate_authorization_principal(agent_id),
         :ok <- Config.check([:trust, :authority]),
         true <- trust_authorization_available?() do
      case provider!(:trust).authorize(
             agent_id,
             resource_uri,
             :execute,
             auth_opts_from_context(context)
           ) do
        {:ok, :authorized} -> :ok
        {:ok, :pending_approval, proposal_id} -> {:error, {:pending_approval, proposal_id}}
        {:error, reason} -> {:error, {:unauthorized, reason}}
        _other -> {:error, :invalid_authorization_result}
      end
    else
      {:error, :runtime_unconfigured} = error -> error
      false -> {:error, :authorization_unavailable}
      _invalid_principal -> {:error, :invalid_authorization_principal}
    end
  rescue
    _ -> {:error, :authorization_unavailable}
  catch
    _, _ -> {:error, :authorization_unavailable}
  end

  def authorize_facade_op(_context, _resource_uri), do: {:error, :invalid_authorization_principal}

  # The Security facade comes from the Config seam (default `Arbor.Security`),
  # so a test can model an unavailable capability store without stopping the
  # shared one. Anything but a literal `true` counts as unavailable.
  defp trust_authorization_available? do
    with {:ok, _trust} <- Config.module(:trust),
         {:ok, authority} <- Config.module(:authority) do
      authority.capability_authorization_available?() == true
    else
      _ -> false
    end
  end

  defp auth_opts_from_context(context) when is_map(context) do
    case Map.get(context, :taint) || Map.get(context, "taint") do
      nil -> []
      taint -> [operation_taint: taint]
    end
  end

  defp auth_opts_from_context(_context), do: []

  # P0-1: TaintEnforcement.check reads :taint_policy from the context. The
  # caller can set a stricter policy there, but not a laxer one than the
  # configured default or a `taint_policy` constraint on the agent's own
  # capability for this resource.
  defp put_taint_policy(context, granted) do
    default = provider!(:policy).default_taint_policy()
    requested = Map.get(context, :taint_policy)

    Map.put(context, :taint_policy, TaintEnforcement.strictest([default, requested | granted]))
  end

  defp granted_taint_policies(agent_id, resource, auth_opts) do
    with {:ok, uri} <-
           provider!(:authority).normalize_authorization_resource_uri(resource, auth_opts),
         {:ok, capabilities} <- provider!(:authority).list_capabilities(agent_id) do
      for %{constraints: %{taint_policy: policy}} = capability <- capabilities,
          provider!(:authority).capability_authorizes?(capability, uri, auth_opts),
          do: policy
    else
      _ -> [:strict]
    end
  end

  defp maybe_put_approved_invocation(opts, context) when is_map(context) do
    case Map.get(context, :approved_invocation) || Map.get(context, "approved_invocation") do
      nil -> opts
      approved_invocation -> Keyword.put(opts, :approved_invocation, approved_invocation)
    end
  end

  defp maybe_put_approved_invocation(opts, _context), do: opts

  # Parent authorize_and_execute marks AuthContext via mark_verified/1 before
  # calling run/2. Nested authorize_and_execute calls must honor that mark so
  # they don't re-verify a single-use nonce against a different resource URI.
  #
  # Constrained to the real struct + principal match + signed_request pairing
  # so a plain map `%{identity_verified: true}` cannot skip verification.
  defp auth_context_identity_verified?(context, agent_id, signed_request)
       when is_map(context) and is_binary(agent_id) do
    case Map.get(context, :auth_context) || Map.get(context, "auth_context") do
      %AuthContext{
        identity_verified: true,
        principal_id: ^agent_id,
        signed_request: %SignedRequest{agent_id: ^agent_id} = verified_request
      } ->
        match?(%SignedRequest{agent_id: ^agent_id}, signed_request) and
          signed_request == verified_request

      _ ->
        false
    end
  end

  defp auth_context_identity_verified?(_context, _agent_id, _signed_request), do: false

  # The egress gate fails closed on a nil/unknown `:egress_taint` (Imp review
  # D3, 2026-09-27). On this path a context without `:taint` means the caller
  # attached no provenance label, which has always been decided as clean here;
  # say so explicitly instead of leaving the security kernel to guess. Callers
  # carrying untrusted inputs must thread `:taint` into the context (ToolLoop
  # and ExecHandler already do when their inputs are labeled).
  defp egress_taint_for(nil), do: :trusted
  defp egress_taint_for(taint), do: taint

  # Egress observability (2026-06-14 decision): emit a security signal whenever
  # an action's egress crosses the trust boundary (external_provider /
  # external_peer). Fires regardless of enforcement so the gate can land dark
  # and gather data first. `gate_intent` records what the gate would do.
  defp maybe_observe_egress(action_module, egress_tier, context) do
    if Classification.external_egress?(egress_tier) do
      on_prem? = provider!(:policy).gate_on_premises_egress() == true
      intent = Classification.gate_intent(egress_tier, on_prem?)
      TaintEvents.emit_egress_observed(action_module, egress_tier, intent, context)
    end

    :ok
  end

  defp maybe_put_auth_scope(opts, _key, nil), do: opts
  defp maybe_put_auth_scope(opts, key, value), do: Keyword.put(opts, key, value)

  # `context.autonomous` says that a model chose this call while nobody watched. The
  # value is passed on as it is: Trust refuses one that is not a boolean.
  defp maybe_put_autonomous(opts, action_module, context) do
    if Egress.fetches_only?(action_module),
      do: opts,
      else: maybe_put_auth_scope(opts, :autonomous, context_value(context, :autonomous))
  end

  defp maybe_put_conversation_source(opts) do
    case Process.get({__MODULE__, :conversation_source}, :absent) do
      {:present, source} -> Keyword.put(opts, :conversation_source, source)
      :absent -> opts
    end
  end

  @impl true
  def canonical_uri_for(module, params),
    do: provider!(:resources).canonical_uri_for(module, params)

  def capability_uri_prefixes, do: provider!(:resources).capability_uri_prefixes()

  def action_namespace_capability_profiles,
    do: provider!(:resources).action_namespace_capability_profiles()

  def channel_authority_operation(module),
    do: provider!(:resources).channel_authority_operation(module)

  def execution_policy_snapshot, do: PolicySnapshot.capture()

  defp authorization_file_opts(module, resource, params, context),
    do: provider!(:resources).authorization_file_opts(module, resource, params, context)

  defp provider!(role), do: Config.module!(role)
end
