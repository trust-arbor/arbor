defmodule Arbor.LLM.OpenCodeZen.ProbeSessions do
  @moduledoc false

  # This process owns the complete temporary authorization graph. Only an
  # explicit host port can open a session. A restart loses all sessions and
  # tickets. Neither authorization evidence nor signed requests enter state.
  # Private ETS hides records from ordinary state/status inspection; it does
  # not defend against arbitrary code executing inside this BEAM process.
  use GenServer

  alias Arbor.LLM.Config
  alias Arbor.LLM.Deadline

  @max_candidate_ids 32
  @max_id_bytes 512
  @max_agent_bytes 256
  @max_session_ttl_ms 2_147_483_647
  @max_sessions 64
  @max_artifacts 512
  @artifact_ttl_ms 30_000
  @sweep_interval_ms 30_000
  @required_scope_key {__MODULE__, :required_scope}

  @doc false
  # This scope denies ordinary admission for a probe heartbeat even if the
  # session store restarts and loses its worker binding. It grants no access.
  def with_required_scope(fun) when is_function(fun, 0) do
    absent = make_ref()
    previous = Process.get(@required_scope_key, absent)
    Process.put(@required_scope_key, true)

    try do
      fun.()
    after
      if previous == absent,
        do: Process.delete(@required_scope_key),
        else: Process.put(@required_scope_key, previous)
    end
  end

  @doc false
  def required_scope?, do: Process.get(@required_scope_key) == true

  @doc false
  def child_spec(opts) do
    %{
      id: __MODULE__,
      start: {__MODULE__, :start_link, [opts]},
      type: :worker,
      restart: :permanent
    }
  end

  @doc false
  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, :ok, name: Keyword.get(opts, :name, __MODULE__))
  end

  @doc false
  def open(ids, evidence, server \\ __MODULE__) do
    with {:ok, normalized} <- normalize_candidate_ids(ids) do
      call_store(server, {:open, normalized, evidence})
    end
  end

  @doc false
  def bind_heartbeat(handle, agent_id, service_pid, server \\ __MODULE__)

  def bind_heartbeat(handle, agent_id, service_pid, server)
      when is_binary(handle) and is_binary(agent_id) and is_pid(service_pid) do
    call_store(server, {:bind, handle, agent_id, service_pid})
  end

  def bind_heartbeat(_, _, _, _), do: {:error, :invalid_probe_binding}

  @doc false
  def unbind_heartbeat(handle, agent_id, server \\ __MODULE__)

  def unbind_heartbeat(handle, agent_id, server)
      when is_binary(handle) and is_binary(agent_id) do
    call_store(server, {:unbind, handle, agent_id})
  end

  def unbind_heartbeat(_, _, _), do: {:error, :invalid_probe_binding}

  @doc false
  def activate_heartbeat(handle, agent_id, server \\ __MODULE__)

  def activate_heartbeat(handle, agent_id, server)
      when is_binary(handle) and is_binary(agent_id) do
    call_store(server, {:activate, handle, agent_id})
  end

  def activate_heartbeat(_, _, _), do: {:error, :invalid_probe_binding}

  @doc false
  def heartbeat_ready?(agent_id, server \\ __MODULE__)

  def heartbeat_ready?(agent_id, server) when is_binary(agent_id),
    do: call_store(server, {:heartbeat_ready?, agent_id})

  def heartbeat_ready?(_, _), do: {:error, :invalid_probe_binding}

  @doc false
  def delegate_worker(agent_id, worker_pid, server \\ __MODULE__)

  def delegate_worker(agent_id, worker_pid, server)
      when is_binary(agent_id) and is_pid(worker_pid) do
    call_store(server, {:delegate, agent_id, worker_pid})
  end

  def delegate_worker(_, _, _), do: {:error, :invalid_probe_worker}

  @doc false
  def close(handle, server \\ __MODULE__)

  def close(handle, server) when is_binary(handle),
    do: call_store(server, {:close, handle})

  def close(_, _), do: {:error, :invalid_probe_session}

  @doc false
  def validate(handle, server \\ __MODULE__)

  def validate(handle, server) when is_binary(handle),
    do: call_store(server, {:validate, handle})

  def validate(_, _), do: {:error, :invalid_probe_session}

  @doc false
  # A Client Deadline hop (Engine -> Client worker). Tickets are never caller
  # options; they are carried in the trusted lexical closure only.
  def mint_handoff(model_id, handle_or_nil \\ nil, server \\ __MODULE__)

  def mint_handoff(model_id, handle_or_nil, server)
      when is_binary(model_id) and (is_binary(handle_or_nil) or is_nil(handle_or_nil)) do
    call_store(server, {:mint_handoff, model_id, handle_or_nil})
  end

  def mint_handoff(_, _, _), do: {:error, :invalid_probe_model}

  @doc false
  def claim_handoff(ticket, model_id, server \\ __MODULE__)

  def claim_handoff(ticket, model_id, server)
      when is_binary(ticket) and is_binary(model_id) do
    call_store(server, {:claim_handoff, ticket, model_id})
  end

  def claim_handoff(_, _, _), do: {:error, :invalid_probe_handoff}

  @doc false
  # A ReqLLM Deadline hop (owner or Client worker -> final dispatch worker).
  def mint_dispatch(model_id, handle_or_nil \\ nil, server \\ __MODULE__)

  def mint_dispatch(model_id, handle_or_nil, server)
      when is_binary(model_id) and (is_binary(handle_or_nil) or is_nil(handle_or_nil)) do
    call_store(server, {:mint_dispatch, model_id, handle_or_nil})
  end

  def mint_dispatch(_, _, _), do: {:error, :invalid_probe_model}

  @doc false
  # Streaming is lazy: callers may refuse a probe stream without allocating a
  # proof that no transport worker can ever claim.
  def stream_admission(model_id, handle_or_nil \\ nil, server \\ __MODULE__)

  def stream_admission(model_id, handle_or_nil, server)
      when is_binary(model_id) and (is_binary(handle_or_nil) or is_nil(handle_or_nil)) do
    call_store(server, {:stream_admission, model_id, handle_or_nil})
  end

  def stream_admission(_, _, _), do: {:error, :invalid_probe_model}

  @doc false
  def claim_dispatch(proof, model_id, server \\ __MODULE__)

  def claim_dispatch(proof, model_id, server)
      when is_binary(proof) and is_binary(model_id) do
    call_store(server, {:claim_dispatch, proof, model_id})
  end

  def claim_dispatch(_, _, _), do: {:error, :invalid_probe_dispatch}

  @doc false
  def normalize_candidate_ids(ids) when is_list(ids) do
    case count_and_validate_ids(ids, [], 0) do
      {:ok, validated} -> {:ok, validated |> Enum.uniq() |> Enum.sort()}
      error -> error
    end
  end

  def normalize_candidate_ids(_), do: {:error, :invalid_probe_candidate_ids}

  @impl true
  def init(:ok) do
    Process.flag(:sensitive, true)
    schedule_sweep()

    table = :ets.new(__MODULE__, [:private, :set])
    true = :ets.insert(table, {:records, empty_records()})
    {:ok, %{table: table}}
  end

  @impl true
  def handle_call(request, {caller, _tag}, state) do
    case read_records(state) do
      {:ok, records} ->
        records = sweep_state(records)
        {reply, next} = execute(request, caller, records)
        true = :ets.insert(state.table, {:records, next})
        {:reply, reply, state}

      :error ->
        {:stop, :invalid_probe_storage, {:error, :probe_sessions_unavailable}, state}
    end
  end

  defp execute({:open, ids, evidence}, caller, state) do
    cond do
      map_size(state.sessions) >= @max_sessions ->
        {{:error, :probe_sessions_exhausted}, state}

      not Process.alive?(caller) ->
        {{:error, :probe_owner_unavailable}, state}

      true ->
        case authorize(caller, ids, evidence) do
          {:ok, ttl_ms, liveness} ->
            handle = mint_token(state.sessions)
            owner_ref = Process.monitor(caller)

            session = %{
              owner: caller,
              owner_ref: owner_ref,
              ids: MapSet.new(ids),
              liveness: liveness,
              expires_at: now_ms() + ttl_ms
            }

            next = put_in(state, [:sessions, handle], session)
            {{:ok, handle}, put_ref(next, owner_ref, {:owner, handle})}

          {:error, reason} ->
            {{:error, reason}, state}
        end
    end
  end

  defp execute({:bind, handle, agent_id, service_pid}, caller, state) do
    with {:ok, _session} <- owned_session(state, handle, caller),
         true <-
           (valid_agent_id?(agent_id) and Process.alive?(service_pid)) or
             {:error, :invalid_probe_binding},
         :ok <- binding_available(state, handle, agent_id) do
      next = drop_binding(state, agent_id)
      ref = Process.monitor(service_pid)
      binding = %{handle: handle, service: service_pid, ref: ref, ready: false}
      next = put_in(next, [:bindings, agent_id], binding)
      {:ok, put_ref(next, ref, {:service, agent_id})}
    else
      {:error, reason} -> {{:error, reason}, state}
    end
    |> normalize_execute_reply()
  end

  defp execute({:unbind, handle, agent_id}, caller, state) do
    with {:ok, _session} <- owned_session(state, handle, caller),
         %{handle: ^handle} <- Map.get(state.bindings, agent_id) do
      {:ok, drop_binding(state, agent_id)}
    else
      nil -> {{:error, :probe_binding_not_found}, state}
      {:error, reason} -> {{:error, reason}, state}
      _ -> {{:error, :probe_binding_not_found}, state}
    end
    |> normalize_execute_reply()
  end

  defp execute({:activate, handle, agent_id}, caller, state) do
    with {:ok, _session} <- owned_session(state, handle, caller),
         %{handle: ^handle, service: service} = binding <- Map.get(state.bindings, agent_id),
         true <- Process.alive?(service) or {:error, :probe_service_unavailable} do
      if binding.ready do
        {:ok, state}
      else
        next = put_in(state, [:bindings, agent_id], %{binding | ready: true})
        send(service, :probe_session_ready)
        {:ok, next}
      end
    else
      nil -> {{:error, :probe_binding_not_found}, state}
      {:error, reason} -> {{:error, reason}, state}
      _ -> {{:error, :probe_binding_not_found}, state}
    end
    |> normalize_execute_reply()
  end

  defp execute({:heartbeat_ready?, agent_id}, caller, state) do
    case Map.get(state.bindings, agent_id) do
      %{service: ^caller, ready: true} -> {:ready, state}
      %{service: ^caller, ready: false} -> {:pending, state}
      _ -> {{:error, :probe_service_not_authorized}, state}
    end
  end

  defp execute({:delegate, agent_id, worker_pid}, caller, state) do
    case Map.get(state.bindings, agent_id) do
      %{service: ^caller, ready: false} ->
        {{:error, :probe_service_not_ready}, state}

      %{service: ^caller, handle: handle, ready: true} when caller != worker_pid ->
        if Process.alive?(worker_pid) do
          next = drop_worker(state, worker_pid)
          ref = Process.monitor(worker_pid)
          worker = %{handle: handle, agent_id: agent_id, ref: ref}
          next = put_in(next, [:workers, worker_pid], worker)
          {:ok, put_ref(next, ref, {:worker, worker_pid})}
        else
          {{:error, :invalid_probe_worker}, state}
        end

      _ ->
        {{:error, :probe_service_not_authorized}, state}
    end
    |> normalize_execute_reply()
  end

  defp execute({:close, handle}, caller, state) do
    with {:ok, _session} <- owned_session(state, handle, caller) do
      {:ok, drop_session(state, handle)}
    else
      {:error, reason} -> {{:error, reason}, state}
    end
    |> normalize_execute_reply()
  end

  defp execute({:validate, handle}, caller, state) do
    case owned_session(state, handle, caller) do
      {:ok, _} -> {:ok, state}
      {:error, reason} -> {{:error, reason}, state}
    end
  end

  defp execute({:mint_handoff, model_id, handle}, caller, state),
    do: mint_artifact(:handoffs, model_id, handle, caller, state)

  defp execute({:mint_dispatch, model_id, handle}, caller, state),
    do: mint_artifact(:dispatches, model_id, handle, caller, state)

  defp execute({:stream_admission, model_id, handle}, caller, state) do
    case resolve_source(state, caller, handle, :dispatches, model_id) do
      {:ok, session_handle, _agent_id, _source_kind} ->
        case Map.get(state.sessions, session_handle) do
          %{ids: ids} ->
            if MapSet.member?(ids, model_id),
              do: {:probe, state},
              else: {{:error, :probe_model_not_authorized}, state}

          nil ->
            {{:error, :probe_session_expired}, state}
        end

      {:error, :not_a_probe} ->
        {:ordinary, state}

      {:error, reason} ->
        {{:error, reason}, state}
    end
  end

  defp execute({:claim_handoff, ticket, model_id}, caller, state) do
    case Map.get(state.handoffs, ticket) do
      %{model: ^model_id, origin: origin, handle: handle, agent_id: agent_id} = entry ->
        cond do
          not Map.has_key?(state.sessions, handle) ->
            {{:error, :probe_session_expired}, drop_artifact(state, :handoffs, ticket)}

          not deadline_child_of?(caller, origin) ->
            {{:error, :probe_handoff_wrong_worker}, state}

          not valid_source?(state, entry) ->
            {{:error, :probe_handoff_revoked}, drop_artifact(state, :handoffs, ticket)}

          true ->
            next = drop_artifact(state, :handoffs, ticket)
            next = drop_client(next, caller)
            ref = Process.monitor(caller)

            client = %{
              handle: handle,
              agent_id: agent_id,
              model: model_id,
              origin: origin,
              ref: ref
            }

            next = put_in(next, [:clients, caller], client)
            {:ok, put_ref(next, ref, {:client, caller})}
        end

      _ ->
        {{:error, :invalid_probe_handoff}, state}
    end
    |> normalize_execute_reply()
  end

  defp execute({:claim_dispatch, proof, model_id}, caller, state) do
    case Map.get(state.dispatches, proof) do
      %{model: ^model_id, claim: ^caller, handle: handle} ->
        ensure_live_session(state, handle)

      %{model: ^model_id, claim: nil, origin: origin, handle: handle} = entry ->
        cond do
          not Map.has_key?(state.sessions, handle) ->
            {{:error, :probe_session_expired}, drop_artifact(state, :dispatches, proof)}

          not deadline_child_of?(caller, origin) ->
            {{:error, :probe_dispatch_wrong_worker}, state}

          not valid_source?(state, entry) ->
            {{:error, :probe_dispatch_revoked}, drop_artifact(state, :dispatches, proof)}

          true ->
            case ensure_live_session(state, handle) do
              {:ok, live_state} ->
                ref = Process.monitor(caller)

                next =
                  put_in(live_state, [:dispatches, proof], %{
                    entry
                    | claim: caller,
                      claim_ref: ref
                  })

                {:ok, put_ref(next, ref, {:dispatch, proof})}

              refusal ->
                refusal
            end
        end

      _ ->
        {{:error, :invalid_probe_dispatch}, state}
    end
    |> normalize_execute_reply()
  end

  defp execute(_request, _caller, state), do: {{:error, :invalid_probe_operation}, state}

  defp normalize_execute_reply({:ok, state}), do: {:ok, state}
  defp normalize_execute_reply(other), do: other

  # Recheck the pinned host grant and identity on every dispatch, including a
  # second call by the worker that already claimed this proof. A failed check
  # tears down the whole session, so a later regrant cannot revive old proofs.
  defp ensure_live_session(state, handle) do
    case Map.get(state.sessions, handle) do
      %{liveness: {module, pin}} ->
        if host_session_live?(module, pin),
          do: {:ok, state},
          else: {{:error, :probe_session_revoked}, drop_session(state, handle)}

      _ ->
        {{:error, :probe_session_expired}, drop_session(state, handle)}
    end
  end

  defp host_session_live?(module, pin) do
    Code.ensure_loaded?(module) and function_exported?(module, :probe_session_live?, 1) and
      module.probe_session_live?(pin) == :ok
  rescue
    _ -> false
  catch
    _, _ -> false
  end

  defp mint_artifact(kind, model_id, handle, caller, state) do
    with {:ok, session_handle, agent_id, source_kind} <-
           resolve_source(state, caller, handle, kind, model_id),
         %{ids: ids, expires_at: expires_at} <- Map.get(state.sessions, session_handle),
         true <- MapSet.member?(ids, model_id) or {:error, :probe_model_not_authorized},
         true <-
           map_size(Map.fetch!(state, kind)) < @max_artifacts or
             {:error, :probe_artifacts_exhausted} do
      token = mint_token(Map.fetch!(state, kind))

      entry = %{
        handle: session_handle,
        agent_id: agent_id,
        source_kind: source_kind,
        model: model_id,
        origin: caller,
        expires_at: min(expires_at, now_ms() + @artifact_ttl_ms),
        claim: nil,
        claim_ref: nil
      }

      {{:ok, token}, put_in(state, [kind, token], entry)}
    else
      {:error, reason} -> {{:error, reason}, state}
      _ -> {{:error, :probe_session_expired}, state}
    end
  end

  defp resolve_source(state, caller, handle, _kind, _model_id) when is_binary(handle) do
    case owned_session(state, handle, caller) do
      {:ok, _} -> {:ok, handle, nil, :owner}
      {:error, reason} -> {:error, reason}
    end
  end

  defp resolve_source(state, caller, nil, kind, model_id) do
    cond do
      client = Map.get(state.clients, caller) ->
        if kind == :dispatches and client.model == model_id,
          do: {:ok, client.handle, client.agent_id, :client},
          else: {:error, :probe_model_not_authorized}

      worker = Map.get(state.workers, caller) ->
        {:ok, worker.handle, worker.agent_id, :worker}

      true ->
        {:error, :not_a_probe}
    end
  end

  defp owned_session(state, handle, caller) do
    case Map.get(state.sessions, handle) do
      %{owner: ^caller} = session -> {:ok, session}
      nil -> {:error, :probe_session_expired}
      _ -> {:error, :probe_owner_not_authorized}
    end
  end

  defp binding_available(state, handle, agent_id) do
    case Map.get(state.bindings, agent_id) do
      nil -> :ok
      %{handle: ^handle} -> :ok
      _ -> {:error, :probe_agent_already_bound}
    end
  end

  defp valid_source?(state, %{origin: origin, handle: handle, agent_id: agent_id} = entry) do
    Process.alive?(origin) and
      case entry.source_kind do
        :owner ->
          match?(%{owner: ^origin}, Map.get(state.sessions, handle))

        :worker ->
          match?(%{agent_id: ^agent_id, handle: ^handle}, Map.get(state.workers, origin)) and
            match?(%{handle: ^handle}, Map.get(state.bindings, agent_id))

        :client ->
          case Map.get(state.clients, origin) do
            %{agent_id: ^agent_id, handle: ^handle, model: model} ->
              model == entry.model and
                (agent_id == nil or
                   match?(%{handle: ^handle}, Map.get(state.bindings, agent_id)))

            _ ->
              false
          end
      end
  end

  # Deadline.run/3 either executes inline in its existing deadline worker or
  # links a new worker to a guard that monitors the original caller. A stolen
  # token from another process cannot be first-claimed as a generic bearer.
  defp deadline_child_of?(claimant, origin) do
    if claimant == origin do
      case Process.info(claimant, :dictionary) do
        {:dictionary, entries} ->
          case List.keyfind(entries, {Deadline, :worker_deadline}, 0) do
            {_, deadline_ms} -> is_integer(deadline_ms)
            nil -> false
          end

        _ ->
          false
      end
    else
      case Process.info(claimant, :links) do
        {:links, links} ->
          Enum.any?(links, fn guard ->
            if is_pid(guard) do
              case Process.info(guard, :monitors) do
                {:monitors, monitors} -> {:process, origin} in monitors
                _ -> false
              end
            else
              false
            end
          end)

        _ ->
          false
      end
    end
  end

  defp authorize(caller, ids, evidence) do
    module = Config.opencode_zen_probe_authorizer()

    if is_atom(module) and module not in [nil, true, false] and Code.ensure_loaded?(module) and
         function_exported?(module, :authorize_probe_session, 3) and
         function_exported?(module, :probe_session_live?, 1) do
      case module.authorize_probe_session(caller, ids, evidence) do
        {:ok, %{ttl_ms: ttl_ms, liveness_pin: pin}}
        when is_integer(ttl_ms) and ttl_ms > 0 and ttl_ms <= @max_session_ttl_ms and
               is_map(pin) and map_size(pin) > 0 ->
          {:ok, ttl_ms, {module, pin}}

        {:error, reason} ->
          {:error, reason}

        _ ->
          {:error, :invalid_probe_authorization}
      end
    else
      {:error, :probe_authorizer_unavailable}
    end
  rescue
    _ -> {:error, :probe_authorizer_unavailable}
  catch
    _, _ -> {:error, :probe_authorizer_unavailable}
  end

  defp count_and_validate_ids([], acc, count) when count > 0, do: {:ok, Enum.reverse(acc)}
  defp count_and_validate_ids([], _acc, _count), do: {:error, :invalid_probe_candidate_ids}

  defp count_and_validate_ids([id | rest], acc, count) when count < @max_candidate_ids do
    if valid_id?(id),
      do: count_and_validate_ids(rest, [id | acc], count + 1),
      else: {:error, :invalid_probe_candidate_ids}
  end

  defp count_and_validate_ids(_, _, _), do: {:error, :invalid_probe_candidate_ids}

  defp valid_id?(id) when is_binary(id) do
    id != "" and byte_size(id) <= @max_id_bytes and String.valid?(id) and
      String.trim(id) == id and not Regex.match?(~r/[\x00-\x1F\x7F]|\R/u, id)
  end

  defp valid_id?(_), do: false

  defp valid_agent_id?("agent_" <> suffix = id) do
    suffix != "" and byte_size(id) <= @max_agent_bytes and valid_id?(id)
  end

  defp valid_agent_id?(_), do: false

  defp call_store(server, request) do
    # Opening makes serial security-store reads plus a broker call bounded at
    # 30s; dispatch liveness makes five serial reads bounded at 5s each. Give
    # these paths room to complete. Queueing or a configurable host callback
    # can still exhaust the caller budget and fail closed. Other store
    # operations keep 5s.
    timeout =
      case request do
        {:open, _, _} -> 120_000
        {:claim_dispatch, _, _} -> 30_000
        _ -> 5_000
      end

    GenServer.call(server, request, timeout)
  catch
    :exit, _ -> {:error, :probe_sessions_unavailable}
  end

  @impl true
  def handle_info(:sweep, state) do
    schedule_sweep()

    case read_records(state) do
      {:ok, records} ->
        true = :ets.insert(state.table, {:records, sweep_state(records)})
        {:noreply, state}

      :error ->
        {:stop, :invalid_probe_storage, state}
    end
  end

  def handle_info({:DOWN, ref, :process, _pid, _reason}, state) do
    case read_records(state) do
      {:ok, records} ->
        next =
          case Map.get(records.refs, ref) do
            {:owner, handle} -> drop_session(records, handle)
            {:service, agent_id} -> drop_binding(records, agent_id)
            {:worker, pid} -> drop_worker(records, pid)
            {:client, pid} -> drop_client(records, pid)
            {:dispatch, proof} -> drop_artifact(records, :dispatches, proof)
            nil -> records
          end

        true = :ets.insert(state.table, {:records, next})
        {:noreply, state}

      :error ->
        {:stop, :invalid_probe_storage, state}
    end
  end

  def handle_info(_, state), do: {:noreply, state}

  @impl true
  def format_status(status) do
    Map.new(status, fn
      {:state, _state} ->
        {:state, %{records: :redacted}}

      {key, _} when key in [:message, :reason, :log] ->
        {key, "#Arbor.LLM.OpenCodeZen.ProbeSessions<redacted>"}

      entry ->
        entry
    end)
  end

  defp empty_records do
    %{
      sessions: %{},
      bindings: %{},
      workers: %{},
      clients: %{},
      handoffs: %{},
      dispatches: %{},
      refs: %{}
    }
  end

  # :sys.replace_state/2 may replace the locator with a hostile public table.
  # Only this process's private table may ever supply authorization records.
  defp read_records(%{table: table}) do
    if :ets.info(table, :owner) == self() and :ets.info(table, :protection) == :private do
      case :ets.lookup(table, :records) do
        [{:records, records}] when is_map(records) -> {:ok, records}
        _ -> :error
      end
    else
      :error
    end
  rescue
    ArgumentError -> :error
  end

  defp read_records(_), do: :error

  defp put_ref(state, ref, kind), do: put_in(state, [:refs, ref], kind)

  defp drop_session(state, handle) do
    state = update_in(state.sessions, &Map.delete(&1, handle))
    state = filter_records(state, :bindings, fn _key, entry -> entry.handle != handle end)
    state = filter_records(state, :workers, fn _key, entry -> entry.handle != handle end)
    state = filter_records(state, :clients, fn _key, entry -> entry.handle != handle end)
    state = filter_records(state, :handoffs, fn _key, entry -> entry.handle != handle end)
    state = filter_records(state, :dispatches, fn _key, entry -> entry.handle != handle end)
    refresh_refs(state)
  end

  defp drop_binding(state, agent_id) do
    state = update_in(state.bindings, &Map.delete(&1, agent_id))
    state = filter_records(state, :workers, fn _key, entry -> entry.agent_id != agent_id end)
    state = filter_records(state, :clients, fn _key, entry -> entry.agent_id != agent_id end)
    state = filter_records(state, :handoffs, fn _key, entry -> entry.agent_id != agent_id end)
    state = filter_records(state, :dispatches, fn _key, entry -> entry.agent_id != agent_id end)
    refresh_refs(state)
  end

  defp drop_worker(state, pid) do
    state = update_in(state.workers, &Map.delete(&1, pid))
    state = filter_records(state, :handoffs, fn _key, entry -> entry.origin != pid end)
    state = filter_records(state, :dispatches, fn _key, entry -> entry.origin != pid end)

    client_pids =
      for {client_pid, %{origin: ^pid}} <- state.clients, do: client_pid

    state = Enum.reduce(client_pids, state, &drop_client(&2, &1))
    refresh_refs(state)
  end

  defp drop_client(state, pid) do
    state = update_in(state.clients, &Map.delete(&1, pid))
    state = filter_records(state, :dispatches, fn _key, entry -> entry.origin != pid end)
    refresh_refs(state)
  end

  defp drop_artifact(state, kind, token) do
    state = update_in(state, [kind], &Map.delete(&1, token))
    refresh_refs(state)
  end

  defp filter_records(state, kind, keep?) do
    kept =
      state
      |> Map.fetch!(kind)
      |> Enum.filter(fn {key, value} -> keep?.(key, value) end)
      |> Map.new()

    Map.put(state, kind, kept)
  end

  defp refresh_refs(state) do
    refs =
      Enum.reduce(state.sessions, %{}, fn {handle, record}, acc ->
        Map.put(acc, record.owner_ref, {:owner, handle})
      end)
      |> then(fn acc ->
        Enum.reduce(state.bindings, acc, fn {agent_id, record}, refs ->
          Map.put(refs, record.ref, {:service, agent_id})
        end)
      end)
      |> then(fn acc ->
        Enum.reduce(state.workers, acc, fn {pid, record}, refs ->
          Map.put(refs, record.ref, {:worker, pid})
        end)
      end)
      |> then(fn acc ->
        Enum.reduce(state.clients, acc, fn {pid, record}, refs ->
          Map.put(refs, record.ref, {:client, pid})
        end)
      end)
      |> then(fn acc ->
        Enum.reduce(state.dispatches, acc, fn {token, record}, refs ->
          if record.claim_ref, do: Map.put(refs, record.claim_ref, {:dispatch, token}), else: refs
        end)
      end)

    Enum.each(Map.keys(state.refs) -- Map.keys(refs), &Process.demonitor(&1, [:flush]))
    %{state | refs: refs}
  end

  defp sweep_state(state) do
    now = now_ms()

    state =
      Enum.reduce(state.sessions, state, fn {handle, record}, acc ->
        if record.expires_at <= now or not Process.alive?(record.owner),
          do: drop_session(acc, handle),
          else: acc
      end)

    state =
      Enum.reduce(state.bindings, state, fn {agent_id, record}, acc ->
        if Process.alive?(record.service), do: acc, else: drop_binding(acc, agent_id)
      end)

    state =
      Enum.reduce(state.workers, state, fn {pid, _record}, acc ->
        if Process.alive?(pid), do: acc, else: drop_worker(acc, pid)
      end)

    state =
      Enum.reduce(state.clients, state, fn {pid, _record}, acc ->
        if Process.alive?(pid), do: acc, else: drop_client(acc, pid)
      end)

    state = filter_records(state, :handoffs, fn _key, entry -> entry.expires_at > now end)
    state = filter_records(state, :dispatches, fn _key, entry -> entry.expires_at > now end)
    refresh_refs(state)
  end

  defp mint_token(existing) do
    token = Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)
    if Map.has_key?(existing, token), do: mint_token(existing), else: token
  end

  defp schedule_sweep, do: Process.send_after(self(), :sweep, @sweep_interval_ms)
  defp now_ms, do: System.monotonic_time(:millisecond)
end
