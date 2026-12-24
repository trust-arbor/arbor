defmodule Arbor.Comms.InteractionRegistry do
  @moduledoc """
  Cluster-aware discovery for interaction requests with origin-node authority.

  `Arbor.Comms.InteractionRegistry.Authority` is the canonical lifecycle owner
  for interactions created on its node. Every response, abandonment, or expiry
  is routed back to that one GenServer and serialized there. Phoenix.Tracker is
  only an eventually-consistent discovery and audit mirror; it is never used as
  a compare-and-set authority.
  """

  use Phoenix.Tracker

  alias Arbor.Comms.InteractionRegistry.{Authority, Dispatcher, DurableStore, Routing}
  alias Arbor.Comms.InteractionRegistry.Supervisor, as: RegistrySupervisor
  alias Arbor.Contracts.Coding.PendingApprovalIdentity
  alias Arbor.Contracts.Comms.Interaction

  @topic "interactions"
  @terminal_topic "interactions:resolved"
  @rpc_timeout_ms 5_000

  @type terminal_status :: :responded | :abandoned | :expired
  @type admission_disposition :: :inserted | :existing
  @type timeout_capture :: %{
          optional(:operation_id) => String.t(),
          optional(:authority_epoch) => String.t(),
          authority_node: node(),
          authority_pid: pid(),
          request_id: String.t()
        }
  @type durable_receipt :: %{
          request_id: String.t(),
          operation_id: String.t(),
          owner_deadline_unix_ms: non_neg_integer()
        }

  @doc false
  @spec child_spec(keyword()) :: Supervisor.child_spec()
  def child_spec(opts) do
    Supervisor.child_spec({RegistrySupervisor, opts},
      id: __MODULE__,
      start: {__MODULE__, :start_link, [opts]}
    )
  end

  @doc "Start the interaction authority and its Tracker discovery mirror."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    case Process.whereis(__MODULE__) do
      pid when is_pid(pid) -> {:error, {:already_started, pid}}
      nil -> RegistrySupervisor.start_link(opts)
    end
  end

  @doc false
  @spec start_tracker(keyword()) :: GenServer.on_start()
  def start_tracker(opts) do
    pubsub = Keyword.get(opts, :pubsub_server, Arbor.Comms.PubSub)
    opts = Keyword.merge([name: __MODULE__, pubsub_server: pubsub], opts)
    Phoenix.Tracker.start_link(__MODULE__, opts, opts)
  end

  @doc """
  Record a new interaction under the trusted local authority.

  The authority node is assigned from the running node and mirrored by the
  authority process. Caller data cannot select or override it.
  """
  @spec put(Interaction.t(), keyword()) :: {:ok, Interaction.t()} | {:error, term()}
  def put(interaction, opts \\ [])

  def put(%Interaction{} = interaction, opts) when is_list(opts) do
    case admit(interaction, opts) do
      {:ok, _disposition, stored_interaction} -> {:ok, stored_interaction}
      {:error, _reason} = error -> error
    end
  end

  def put(_interaction, _opts), do: {:error, :invalid_options}

  @doc """
  Admit an interaction and return the stored interaction plus admission
  disposition. Durable adapter dispatch ownership is claimed separately by
  the supervised dispatcher, so either disposition may safely wake it.

  A newly persisted durable record whose initial Tracker projection failed
  retains `:inserted` for the first retry that repairs the projection.
  """
  @spec admit(Interaction.t(), keyword()) ::
          {:ok, admission_disposition(), Interaction.t()} | {:error, term()}
  def admit(interaction, opts \\ [])

  def admit(%Interaction{request_id: request_id} = interaction, opts) when is_list(opts) do
    with {:ok, _durability} <- requested_durability(opts) do
      case authority_for(request_id) do
        :not_found ->
          route_call(node(), :admit, [interaction, opts])

        {:ok, authority_node} ->
          route_call(authority_node, :admit, [interaction, opts])

        {:error, _reason} = error ->
          error
      end
    end
  end

  def admit(_interaction, _opts), do: {:error, :invalid_options}

  @doc false
  @spec admit_durable(Interaction.t(), non_neg_integer()) ::
          {:ok, admission_disposition(), Interaction.t(), durable_receipt()}
          | {:error, term()}
  def admit_durable(%Interaction{request_id: request_id} = interaction, owner_deadline_unix_ms)
      when is_integer(owner_deadline_unix_ms) and owner_deadline_unix_ms >= 0 do
    case authority_for(request_id) do
      :not_found ->
        route_call(node(), :admit_durable, [interaction, owner_deadline_unix_ms])

      {:ok, authority_node} ->
        route_call(authority_node, :admit_durable, [interaction, owner_deadline_unix_ms])

      {:error, _reason} = error ->
        error
    end
  end

  def admit_durable(_interaction, _owner_deadline_unix_ms), do: {:error, :invalid_options}

  @doc "Return backend and completed Authority hydration readiness."
  @spec durable_readiness() :: DurableStore.availability()
  def durable_readiness do
    with {:ok, details} <- DurableStore.readiness(),
         :ready <- Authority.durable_readiness(),
         :ready <- Dispatcher.readiness() do
      {:ok, details}
    else
      {:error, _reason} = error -> error
      _other -> {:error, :unavailable}
    end
  end

  @doc "Return whether node-restart durable interaction admission is available."
  @spec durable_ready?() :: boolean()
  def durable_ready?, do: match?({:ok, _details}, durable_readiness())

  @doc "Look up a canonically pending interaction by request ID."
  @spec get(String.t()) :: {:ok, Interaction.t()} | :not_found
  def get(request_id) when is_binary(request_id) do
    case with_authority(request_id, :pending, [request_id]) do
      {:ok, %Interaction{}} = found -> found
      _ -> :not_found
    end
  end

  @doc """
  Record that a channel turned away an answer before it reached the question.

  Records nothing if the ID names no open approval: then nobody tried to answer one.
  """
  @spec record_refused_answer(String.t(), String.t(), term()) :: :ok
  def record_refused_answer(request_id, principal_id, reason) do
    with {:ok, %Interaction{kind: :approval} = interaction} <- get(request_id),
         {:ok, identity} <- PendingApprovalIdentity.from_interaction(interaction) do
      uri = Authority.answer_uri(identity)
      Arbor.Security.record_authorization(principal_id, uri, {:denied, reason})
    else
      _no_open_approval -> :ok
    end
  end

  @doc """
  Route a response to the interaction's trusted authority node.

  The authority serializes the terminal transition and returns the original
  interaction to the router for response publication.
  """
  @spec resolve(String.t(), keyword()) ::
          {:ok, Interaction.t()}
          | {:error,
             {:already_terminal, terminal_status()}
             | :ambiguous_authority
             | :authority_unavailable}
          | :not_found
  def resolve(request_id, opts \\ []) when is_binary(request_id) do
    response = Keyword.get(opts, :response)
    metadata = Keyword.get(opts, :metadata, %{})
    metadata = if is_map(metadata), do: metadata, else: %{}

    with_authority(request_id, :respond, [request_id, response, metadata])
  end

  @doc false
  def respond_conversation(scope, %{request_id: request_id} = operation, actor_id, proof) do
    with_authority(request_id, :respond_conversation, [scope, operation, actor_id, proof])
  end

  def respond_conversation(_, _, _, _), do: {:error, :invalid_interaction_answer}

  @doc false
  def resolve_authenticated(request_id, response, metadata, actor_id, session_token)
      when is_binary(request_id) and is_map(metadata) do
    with_authority(request_id, :respond_authenticated, [
      request_id,
      response,
      metadata,
      actor_id,
      session_token
    ])
  end

  @doc """
  Atomically abandon a pending interaction with an explicit reason.

  Repeating abandonment is idempotent. If a response already won, the
  authority returns `{:error, {:already_terminal, :responded}}` and never
  changes the stored response.
  """
  @spec abandon(String.t(), atom() | String.t(), keyword()) ::
          {:ok, Interaction.t() | :already_abandoned}
          | {:error,
             {:already_terminal, terminal_status()}
             | :ambiguous_authority
             | :authority_unavailable}
          | :not_found
  def abandon(request_id, reason, _opts \\ [])
      when is_binary(request_id) and (is_atom(reason) or is_binary(reason)) do
    with_authority(request_id, :abandon, [request_id, reason])
  end

  @doc """
  Source-owned compare-and-settle for a pending approval interaction.

  Discovery `:not_found`, ambiguous authority, or unavailable authority are
  **not** proof of absence — they return `:current_identity_unavailable`.
  `already_absent` is emitted only when the uniquely located authority
  itself observes the request as terminal or absent.
  """
  @spec compare_and_settle_pending_approval(map()) ::
          {:ok, map(), :settled | :already_absent, Interaction.t() | nil} | {:error, term()}
  def compare_and_settle_pending_approval(fields) when is_map(fields) do
    with {:ok, _resource_id, expected_identity} <-
           PendingApprovalIdentity.normalize_settle_fields(fields),
         true <- expected_identity["source"] == "interaction",
         approval_id <- expected_identity["approval_id"] do
      case authority_for(approval_id) do
        {:ok, authority_node} ->
          case route_call(authority_node, :compare_and_settle_pending_approval, [fields]) do
            # Routed node down / authority process missing — not proof of absence.
            {:error, :authority_unavailable} ->
              {:error, :current_identity_unavailable}

            other ->
              other
          end

        :not_found ->
          # Tracker lag or authority outage — never invent already_absent.
          {:error, :current_identity_unavailable}

        {:error, :ambiguous_authority} ->
          {:error, :current_identity_unavailable}

        {:error, reason} ->
          {:error, reason}
      end
    else
      false -> {:error, :invalid_reconciliation_settle_fields}
      {:error, _reason} -> {:error, :invalid_reconciliation_settle_fields}
    end
  end

  def compare_and_settle_pending_approval(_fields),
    do: {:error, :invalid_reconciliation_settle_fields}

  @doc false
  @spec capture_timeout_authority(String.t(), non_neg_integer()) ::
          {:ok, timeout_capture(), :armed | {:terminal, map()}}
          | {:error, term()}
          | :not_found
  def capture_timeout_authority(request_id, timeout_ms)
      when is_binary(request_id) and is_integer(timeout_ms) and timeout_ms >= 0 do
    case authority_for(request_id) do
      {:ok, authority_node} ->
        case route_call(authority_node, :arm_timeout, [request_id, timeout_ms]) do
          {:ok, %{authority_pid: authority_pid, outcome: outcome} = receipt}
          when is_pid(authority_pid) and node(authority_pid) == authority_node ->
            capture = %{
              authority_node: authority_node,
              authority_pid: authority_pid,
              request_id: request_id
            }

            capture =
              capture
              |> maybe_put_capture(:operation_id, Map.get(receipt, :operation_id))
              |> maybe_put_capture(:authority_epoch, Map.get(receipt, :authority_epoch))

            {:ok, capture, outcome}

          {:ok, _invalid_authority_receipt} ->
            {:error, :authority_unavailable}

          other ->
            other
        end

      :not_found ->
        :not_found

      {:error, _reason} = error ->
        error
    end
  end

  @doc false
  @spec finalize_timeout(timeout_capture(), String.t()) ::
          {:ok, map()} | {:error, term()} | :not_found
  def finalize_timeout(
        %{
          authority_node: authority_node,
          authority_pid: authority_pid,
          request_id: request_id,
          operation_id: operation_id,
          authority_epoch: authority_epoch
        },
        request_id
      )
      when is_atom(authority_node) and is_pid(authority_pid) and
             node(authority_pid) == authority_node and is_binary(request_id) and
             is_binary(operation_id) and is_binary(authority_epoch) do
    Authority.finalize_timeout(authority_pid, request_id, operation_id, authority_epoch)
  end

  def finalize_timeout(
        %{
          authority_node: authority_node,
          authority_pid: authority_pid,
          request_id: request_id
        },
        request_id
      )
      when is_atom(authority_node) and is_pid(authority_pid) and
             node(authority_pid) == authority_node and is_binary(request_id) do
    Authority.finalize_timeout(authority_pid, request_id)
  end

  def finalize_timeout(_capture, _request_id), do: {:error, :invalid_timeout_capture}

  @doc false
  @spec reconcile_timeout_capture(timeout_capture(), String.t()) ::
          {:ok, :pending | {:terminal, map()}}
          | {:error, term()}
          | :not_found
  def reconcile_timeout_capture(
        %{
          authority_node: authority_node,
          authority_pid: authority_pid,
          request_id: request_id,
          operation_id: operation_id,
          authority_epoch: authority_epoch
        },
        request_id
      )
      when is_atom(authority_node) and is_pid(authority_pid) and
             node(authority_pid) == authority_node and is_binary(request_id) and
             is_binary(operation_id) and is_binary(authority_epoch) do
    with_authority(request_id, :reconcile_operation, [request_id, operation_id])
  end

  def reconcile_timeout_capture(_capture, _request_id),
    do: {:error, :invalid_timeout_capture}

  @doc false
  @spec observe_durable(
          String.t(),
          String.t(),
          String.t(),
          non_neg_integer()
        ) ::
          {:ok, :pending | {:terminal, map()}}
          | {:error, term()}
          | :not_found
  def observe_durable(request_id, agent_id, operation_id, owner_deadline_unix_ms)
      when is_binary(request_id) and is_binary(agent_id) and is_binary(operation_id) and
             is_integer(owner_deadline_unix_ms) and owner_deadline_unix_ms >= 0 do
    with_authority(request_id, :observe_durable, [
      request_id,
      agent_id,
      operation_id,
      owner_deadline_unix_ms
    ])
  end

  def observe_durable(_request_id, _agent_id, _operation_id, _owner_deadline_unix_ms),
    do: {:error, :invalid_options}

  @doc "Read original approval scope and its retained winning answer from the authority."
  @spec get_answered_approval(String.t()) :: {:ok, map()} | :not_found
  def get_answered_approval(request_id) when is_binary(request_id) do
    # Tracker is an eventually-consistent mirror. Under parallel test/load it
    # can miss or report an extra node, so authority_for/1 returns :not_found
    # or :ambiguous_authority while the local owner still has the answer.
    # Read the canonical GenServer first; discovery is only the fallback.
    case local_authority_call(:answered_approval, [request_id]) do
      {:ok, %{} = evidence} ->
        {:ok, evidence}

      _ ->
        case with_authority(request_id, :answered_approval, [request_id]) do
          {:ok, %{} = evidence} -> {:ok, evidence}
          _ -> :not_found
        end
    end
  end

  @doc "Return the authoritative first terminal transition for an interaction."
  @spec get_terminal(String.t()) :: {:ok, map()} | :not_found
  def get_terminal(request_id) when is_binary(request_id) do
    case with_authority(request_id, :terminal, [request_id]) do
      {:ok, %{} = terminal} -> {:ok, terminal}
      _ -> :not_found
    end
  end

  @doc """
  Look up a resolved response while it remains in the authority's bounded
  terminal retention window. Abandonment and expiry are not responses.
  """
  @spec get_resolved(String.t()) ::
          {:ok, %{response: term(), metadata: map(), resolved_at: integer()}} | :not_found
  def get_resolved(request_id) when is_binary(request_id) do
    case get_terminal(request_id) do
      {:ok,
       %{
         status: :responded,
         response: response,
         metadata: metadata,
         resolved_at: resolved_at
       }} ->
        {:ok, %{response: response, metadata: metadata, resolved_at: resolved_at}}

      _ ->
        :not_found
    end
  end

  @doc "List interactions that their authority still reports as pending."
  @spec list_pending() :: [Interaction.t()]
  def list_pending do
    __MODULE__
    |> Phoenix.Tracker.list(@topic)
    |> Enum.map(&elem(&1, 0))
    |> Enum.uniq()
    |> Enum.flat_map(fn request_id ->
      case get(request_id) do
        {:ok, interaction} -> [interaction]
        :not_found -> []
      end
    end)
  rescue
    _ -> []
  catch
    :exit, _ -> []
  end

  @doc "Pending interactions for a specific user, newest first."
  @spec list_pending_for_user(String.t()) :: [Interaction.t()]
  def list_pending_for_user(user_id) when is_binary(user_id) do
    list_pending()
    |> Enum.filter(fn %Interaction{user_id: pending_user} -> pending_user == user_id end)
    |> Enum.sort_by(& &1.submitted_at, {:desc, DateTime})
  end

  @doc false
  @spec authority_for(String.t()) :: {:ok, node()} | {:error, term()} | :not_found
  def authority_for(request_id) when is_binary(request_id) do
    authorities =
      request_id
      |> discovered_authorities()
      |> maybe_add_local_authority(request_id)
      |> Enum.uniq()

    case authorities do
      [authority_node] -> {:ok, authority_node}
      [] -> :not_found
      _ -> {:error, :ambiguous_authority}
    end
  end

  @doc "Reset local authority and Tracker mirror state (test-only)."
  @spec reset(keyword()) :: :ok
  def reset(_opts \\ []) do
    if Process.whereis(Authority), do: Authority.reset()

    # Remove entries owned by the pre-authority implementation, if any remain
    # during a live upgrade. Authority-owned entries were removed by reset/0.
    case Process.whereis(__MODULE__) do
      owner when is_pid(owner) ->
        for topic <- [@topic, @terminal_topic],
            {key, _meta} <- Phoenix.Tracker.list(__MODULE__, topic) do
          Phoenix.Tracker.untrack(__MODULE__, owner, topic, key)
        end

      nil ->
        :ok
    end

    Process.sleep(20)
    :ok
  rescue
    _ -> :ok
  catch
    :exit, _ -> :ok
  end

  @impl true
  def init(opts) do
    server = Keyword.fetch!(opts, :pubsub_server)
    {:ok, %{pubsub_server: server, node_name: Phoenix.PubSub.node_name(server)}}
  end

  @impl true
  def handle_diff(_diff, state), do: {:ok, state}

  defp local_authority_call(function, args) do
    if Process.whereis(Authority) do
      apply(Authority, function, args)
    else
      :not_found
    end
  rescue
    _ -> :not_found
  catch
    :exit, _ -> :not_found
  end

  defp with_authority(request_id, function, args) do
    case authority_for(request_id) do
      {:ok, authority_node} -> route_call(authority_node, function, args)
      :not_found -> :not_found
      {:error, _reason} = error -> error
    end
  end

  defp route_call(authority_node, function, args) do
    local_call = fn module, local_function, local_args ->
      if Process.whereis(module) do
        apply(module, local_function, local_args)
      else
        {:error, :authority_unavailable}
      end
    end

    Routing.dispatch(authority_node, function, args,
      timeout: @rpc_timeout_ms,
      local_call: local_call
    )
  rescue
    _ -> {:error, :authority_unavailable}
  catch
    :exit, _ -> {:error, :authority_unavailable}
  end

  defp discovered_authorities(request_id) do
    [@topic, @terminal_topic]
    |> Enum.flat_map(fn topic -> tracker_authorities(topic, request_id) end)
  rescue
    _ -> []
  catch
    :exit, _ -> []
  end

  defp tracker_authorities(topic, request_id) do
    __MODULE__
    |> Phoenix.Tracker.get_by_key(topic, request_id)
    |> Enum.flat_map(fn
      {owner, meta} when is_pid(owner) and is_map(meta) ->
        case map_value(meta, :authority_node) do
          authority_node when is_atom(authority_node) -> [authority_node]
          _ -> [node(owner)]
        end

      _ ->
        []
    end)
  end

  defp maybe_add_local_authority(authorities, request_id) do
    if Process.whereis(Authority) do
      case Authority.status(request_id) do
        {:ok, _status} -> [node() | authorities]
        _ -> authorities
      end
    else
      authorities
    end
  end

  defp map_value(map, key) when is_map(map) do
    case Map.fetch(map, key) do
      {:ok, value} -> value
      :error -> Map.get(map, Atom.to_string(key))
    end
  end

  defp requested_durability(opts) when is_list(opts) do
    if Keyword.keyword?(opts) do
      case Keyword.get(opts, :durability, :volatile) do
        :volatile -> {:ok, :volatile}
        :node_restart -> {:ok, :node_restart}
        _ -> {:error, :unsupported_durability}
      end
    else
      {:error, :invalid_options}
    end
  end

  defp requested_durability(_opts), do: {:error, :invalid_options}

  defp maybe_put_capture(capture, _key, value) when not is_binary(value), do: capture
  defp maybe_put_capture(capture, key, value), do: Map.put(capture, key, value)
end
