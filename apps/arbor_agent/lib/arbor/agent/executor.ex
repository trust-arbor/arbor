defmodule Arbor.Agent.Executor do
  @moduledoc """
  Executes intents from the Mind and returns percepts.

  The Executor is the "Body" side of the Mind-Body architecture. It is the
  imperative shell around `Arbor.Agent.Executor.DecideCore`: it gathers
  sender/reflex/auth verdicts, calls `decide/2`, and interprets the effect
  (`execute` / `skip` / `block` / `ask` / `reject_sender`).

  `:ask` parks the intent (does not fail it) and waits on
  `Arbor.Comms.await_interaction_response/3` in a linked-off waiter so the
  GenServer stays free to process other intents.

  A heartbeat runs its actions itself. For one that a person has to approve first, it
  leaves the waiting and the running to `run_in_background/3`.

  ## States

  - `:running` — actively processing intents
  - `:paused` — subscribed but queueing intents without processing
  - `:stopped` — not processing, no subscription

  ## Example

      {:ok, pid} = Executor.start("agent-1")
      :ok = Executor.pause("agent-1")
      :ok = Executor.resume("agent-1")
      :ok = Executor.stop("agent-1")
  """

  use GenServer

  alias Arbor.Agent.Config
  alias Arbor.Agent.Executor.{ActionDispatch, DecideCore}
  alias Arbor.Contracts.Comms.ApprovalAnswer
  alias Arbor.Contracts.Memory.{Intent, Percept}
  alias Arbor.Contracts.Security.SandboxLevel

  @max_background_calls 5
  @max_remembered_deliveries 500
  @max_intent_age_ms :timer.minutes(30)
  @store_retry_ms 30_000

  require Logger

  @type state :: %{
          agent_id: String.t(),
          status: :running | :paused | :stopped,
          sandbox_level: atom(),
          intent_subscription: String.t() | nil,
          pending_intents: :queue.queue(),
          current_intent: Intent.t() | nil,
          awaiting_approval: map(),
          approval_timeout_ms: pos_integer(),
          background_calls: %{reference() => term()},
          delivered: [String.t()],
          unsaved: %{
            String.t() => {:completed | {:failed | :blocked, String.t()} | nil, Percept.t() | nil}
          },
          store_retry_ms: pos_integer(),
          stats: map()
        }

  # -- Public API --

  @doc """
  Start an executor for the given agent.
  """
  @spec start(String.t(), keyword()) :: {:ok, pid()} | {:error, term()}
  def start(agent_id, opts \\ []) do
    GenServer.start(__MODULE__, {agent_id, opts}, name: via(agent_id))
  end

  @doc """
  Start an executor linked to the calling process (for supervision).
  """
  @spec start_link(String.t(), keyword()) :: {:ok, pid()} | {:error, term()}
  def start_link(agent_id, opts \\ []) do
    GenServer.start_link(__MODULE__, {agent_id, opts}, name: via(agent_id))
  end

  @doc """
  Pause intent processing. Intents are queued but not executed.
  """
  @spec pause(String.t()) :: :ok | {:error, :not_running | :not_found}
  def pause(agent_id) do
    call(agent_id, :pause)
  end

  @doc """
  Resume intent processing from paused state.
  """
  @spec resume(String.t()) :: :ok | {:error, :not_paused | :not_found}
  def resume(agent_id) do
    call(agent_id, :resume)
  end

  @doc """
  Stop the executor.
  """
  @spec stop(String.t()) :: :ok
  def stop(agent_id) do
    case GenServer.whereis(via(agent_id)) do
      nil -> :ok
      pid -> GenServer.stop(pid, :normal)
    end
  end

  @doc """
  Get executor status and stats.
  """
  @spec status(String.t()) :: {:ok, map()} | {:error, :not_found}
  def status(agent_id) do
    call(agent_id, :status)
  end

  @doc """
  Submit an intent for execution (used when Bridge is not yet wired).
  """
  @spec execute(String.t(), Intent.t()) :: :ok | {:error, :not_found}
  def execute(agent_id, %Intent{} = intent) do
    case GenServer.whereis(via(agent_id)) do
      nil -> {:error, :not_found}
      pid -> GenServer.cast(pid, {:intent, intent})
    end
  end

  @doc """
  Run `fun` in a process that lives no longer than this Executor.

  A heartbeat uses this for a call that a person has to approve: `fun` waits for the
  answer and then runs the call. Once the agent is stopped, neither happens.

  `call` says what `fun` is going to do. While it runs, the same call is refused, and
  `background_calls/1` lists it. At most #{@max_background_calls} calls run at a time, so
  that a model cannot fill the list of questions.
  """
  @spec run_in_background(String.t(), term(), (-> any())) ::
          :ok | {:error, :not_found | :already_running | :too_many_calls}
  def run_in_background(agent_id, call, fun) when is_function(fun, 0) do
    call(agent_id, {:run_in_background, call, fun})
  end

  @doc "The calls that `run_in_background/3` has not finished."
  @spec background_calls(String.t()) :: [term()]
  def background_calls(agent_id) do
    case call(agent_id, :background_calls) do
      calls when is_list(calls) -> calls
      {:error, :not_found} -> []
    end
  end

  @doc "How old a stored command may be when it starts. What was planned earlier is out of date."
  @spec max_intent_age_ms() :: pos_integer()
  def max_intent_age_ms, do: @max_intent_age_ms

  # -- GenServer Callbacks --

  @impl true
  def init({agent_id, opts}) do
    sandbox_level = SandboxLevel.coerce(Keyword.get(opts, :sandbox_level))

    Logger.info("[Executor] Starting for agent #{agent_id}, sandbox=#{sandbox_level}")

    state = %{
      agent_id: agent_id,
      status: :running,
      sandbox_level: sandbox_level,
      intent_subscription: nil,
      pending_intents: :queue.new(),
      current_intent: nil,
      awaiting_approval: %{},
      approval_timeout_ms:
        Keyword.get(opts, :approval_timeout_ms, Arbor.Actions.approval_wait_ms()),
      background_calls: %{},
      delivered: [],
      unsaved: %{},
      store_retry_ms: Keyword.get(opts, :store_retry_ms, @store_retry_ms),
      stats: %{
        intents_received: 0,
        intents_executed: 0,
        intents_blocked: 0,
        intents_parked: 0,
        intents_dropped: 0,
        total_duration_ms: 0,
        started_at: DateTime.utc_now()
      }
    }

    # Subscribe to intents via Bridge (non-fatal if unavailable)
    state = subscribe_to_intents(state)
    Logger.debug("[Executor] Subscription result: #{inspect(state.intent_subscription)}")

    safe_emit(:agent, :executor_started, %{
      agent_id: agent_id
    })

    {:ok, state, {:continue, :settle_interrupted}}
  end

  @impl true
  def handle_continue(:settle_interrupted, state), do: {:noreply, settle_interrupted(state)}

  @impl true
  def handle_call(:pause, _from, %{status: :running} = state) do
    safe_emit(:agent, :executor_paused, %{agent_id: state.agent_id})
    {:reply, :ok, %{state | status: :paused}}
  end

  def handle_call(:pause, _from, state) do
    {:reply, {:error, :not_running}, state}
  end

  @impl true
  def handle_call(:resume, _from, %{status: :paused} = state) do
    safe_emit(:agent, :executor_resumed, %{agent_id: state.agent_id})
    state = %{state | status: :running}
    state = drain_pending(state)
    {:reply, :ok, state}
  end

  def handle_call(:resume, _from, state) do
    {:reply, {:error, :not_paused}, state}
  end

  @impl true
  def handle_call(:status, _from, state) do
    info = %{
      agent_id: state.agent_id,
      status: state.status,
      pending_count: :queue.len(state.pending_intents),
      awaiting_count: map_size(awaiting_approval(state)),
      background_count: map_size(background_calls_in(state)),
      stats: state.stats
    }

    {:reply, {:ok, info}, state}
  end

  def handle_call(:background_calls, _from, state) do
    {:reply, Map.values(background_calls_in(state)), state}
  end

  def handle_call({:run_in_background, call, fun}, _from, state) do
    running = background_calls_in(state)

    cond do
      call in Map.values(running) ->
        {:reply, {:error, :already_running}, state}

      map_size(running) >= @max_background_calls ->
        {:reply, {:error, :too_many_calls}, state}

      true ->
        {pid, monitor} = spawn_monitor(fun)
        end_with_this_process(pid)
        {:reply, :ok, Map.put(state, :background_calls, Map.put(running, monitor, call))}
    end
  end

  # H3: Authorize intent source before processing. The intent's source_agent
  # must hold a capability for arbor://agent/intent/{target_agent_id}.
  @impl true
  def handle_cast({:intent, %Intent{} = intent}, state) do
    state = update_in(state, [:stats, :intents_received], &(&1 + 1))

    safe_emit(:agent, :intent_received, %{
      agent_id: state.agent_id,
      intent_id: intent.id,
      action: intent.action
    })

    sender_verdict = authorize_intent_sender(intent, state)

    case sender_verdict do
      {:error, reason} ->
        Logger.warning(
          "[Executor] Intent sender unauthorized: #{inspect(reason)} " <>
            "for intent #{intent.id} targeting #{state.agent_id}"
        )

        {:noreply, process_intent(intent, state, sender_verdict)}

      :ok ->
        case state.status do
          :running ->
            {:noreply, deliver_intent(intent, state)}

          :paused ->
            pending = :queue.in(intent, state.pending_intents)
            {:noreply, %{state | pending_intents: pending}}

          :stopped ->
            {:noreply, state}
        end
    end
  end

  def handle_cast({:approval_resolved, intent_id, request_id, result}, state)
      when is_binary(intent_id) do
    {:noreply, resolve_approval(state, intent_id, request_id, result)}
  end

  @impl true
  def handle_info({:DOWN, mon, :process, _pid, reason}, state) do
    if Map.has_key?(background_calls_in(state), mon) do
      if reason != :normal,
        do: Logger.warning("[Executor] a background call crashed: #{inspect(reason)}")

      {:noreply, Map.update!(state, :background_calls, &Map.delete(&1, mon))}
    else
      {:noreply, waiter_down(state, mon, reason)}
    end
  end

  def handle_info(:settle_interrupted, state), do: {:noreply, settle_interrupted(state)}

  def handle_info({:store_outcome, intent_id}, state) do
    case unsaved(state) do
      %{^intent_id => outcome} -> {:noreply, store_outcome(state, intent_id, outcome)}
      _stored -> {:noreply, state}
    end
  end

  def handle_info(_msg, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state) do
    Enum.each(Map.values(awaiting_approval(state)), fn parked ->
      if is_pid(parked.waiter_pid), do: Process.exit(parked.waiter_pid, :shutdown)
    end)

    if state.intent_subscription do
      safe_call(fn -> Arbor.Memory.Intents.unsubscribe(state.intent_subscription) end)
    end

    :ok
  end

  # -- Private --

  # H3: Authorize the source of an intent. If the intent names a source_agent
  # (struct field or metadata), verify it holds arbor://agent/intent/{target}.
  # Missing source is treated as self-generated.
  defp authorize_intent_sender(%Intent{} = intent, state) do
    source = intent_source_agent(intent)

    if is_nil(source) or source == state.agent_id do
      :ok
    else
      resource = "arbor://agent/intent/#{state.agent_id}"

      case safe_call(fn -> Arbor.Security.authorize(source, resource, :send) end) do
        {:ok, :authorized} -> :ok
        {:error, reason} -> {:error, reason}
        _ -> {:error, :security_unavailable}
      end
    end
  end

  defp intent_source_agent(%Intent{} = intent) do
    metadata = intent.metadata || %{}

    Map.get(intent, :source_agent) ||
      Map.get(metadata, :source_agent) ||
      Map.get(metadata, "source_agent")
  end

  # An earlier run of this agent was stopped while it ran these commands, and nobody will
  # say how they ended. A young one runs again: `route_pending_intentions/2` unlocks it. An
  # old one must not, but as long as it is locked the mind cannot plan another one like it.
  # So block it and tell the mind.
  defp settle_interrupted(state) do
    case safe_call(fn -> Arbor.Memory.Intents.locked_intents(state.agent_id) end) do
      {:ok, locked} ->
        in_hand = Map.merge(unsaved(state), awaiting_approval(state))

        interrupted =
          for {intent, status} <- locked,
              earlier_run?(status, state) and not Map.has_key?(in_hand, intent.id),
              do: intent

        {old, young} = Enum.split_with(interrupted, &too_old?/1)
        if young != [], do: settle_later(state)
        Enum.reduce(old, state, &handle_blocked(&1, interruption(&1), &2))

      _unavailable ->
        settle_later(state)
        state
    end
  end

  defp settle_later(state),
    do: Process.send_after(self(), :settle_interrupted, store_retry_ms(state))

  defp earlier_run?(%{locked_at: %DateTime{} = locked_at}, state),
    do: DateTime.before?(locked_at, state.stats.started_at)

  defp earlier_run?(_no_time, _state), do: true

  defp too_old?(%Intent{created_at: created_at}),
    do: DateTime.diff(DateTime.utc_now(), created_at, :millisecond) > @max_intent_age_ms

  defp interruption(%Intent{} = intent) do
    {:interrupted,
     "the agent stopped while it ran #{intent.action || intent.type}, the result is unknown"}
  end

  # Delivery is at-least-once: ExecutorIntegration.route_pending_intentions
  # re-routes any IntentStore lock older than its stale timeout, and that
  # includes intents parked here for approval and acts still running. The
  # Executor is the effect boundary, so it admits a store-managed intent only
  # while the store still says it is :locked (routed and unfinished), and never
  # re-admits an intent it has parked. A duplicate is dropped, not failed: the
  # original attempt still owns the outcome (M0, D4).
  defp deliver_intent(%Intent{} = intent, state) do
    case admit_delivery(intent, state) do
      :deliver ->
        delivered = Enum.take([intent.id | delivered(state)], @max_remembered_deliveries)
        process_intent(intent, Map.put(state, :delivered, delivered))

      {:drop, reason} ->
        Logger.debug("[Executor] dropped duplicate delivery of #{intent.id}: #{inspect(reason)}")

        safe_emit(:agent, :intent_delivery_dropped, %{
          agent_id: state.agent_id,
          intent_id: intent.id,
          reason: inspect(reason)
        })

        update_in(state, [:stats, :intents_dropped], &((&1 || 0) + 1))
    end
  end

  defp admit_delivery(%Intent{id: intent_id}, state) do
    cond do
      Map.has_key?(awaiting_approval(state), intent_id) -> {:drop, :awaiting_approval}
      Map.has_key?(unsaved(state), intent_id) -> {:drop, :outcome_not_stored_yet}
      true -> store_delivery_verdict(state, intent_id)
    end
  end

  defp store_delivery_verdict(state, intent_id) do
    case safe_call(fn -> Arbor.Memory.Intents.get_intent(state.agent_id, intent_id) end) do
      {:ok, _stored, %{status: :locked}} ->
        :deliver

      {:ok, _stored, %{status: status}} ->
        {:drop, {:stale_delivery, status}}

      # Pruned while it ran here, or a direct submission (tests) that never
      # entered the store.
      {:error, :not_found} ->
        if intent_id in delivered(state), do: {:drop, :already_delivered}, else: :deliver

      # Unverifiable. Every production delivery is store-managed and stays
      # :locked durably, so the stale-lock sweep re-routes it once the store is
      # readable again; executing blind could repeat a side effect.
      _unavailable ->
        {:drop, :intent_status_unavailable}
    end
  end

  defp process_intent(%Intent{} = intent, state, sender_verdict \\ :ok) do
    start_time = System.monotonic_time(:millisecond)
    state = %{state | current_intent: intent}

    reflex_verdict =
      case safe_reflex_check(build_reflex_context(intent)) do
        {:blocked, _reflex, _reason} = blocked -> blocked
        _ -> :ok
      end

    # A rejected sender never reaches the authorizer: Trust.authorize can open a
    # human approval request, and a forged intent must not be able to prompt
    # one on this agent's behalf. DecideCore rejects the sender first anyway.
    {canonical_uri, auth_verdict} =
      case sender_verdict do
        {:error, _reason} -> {nil, nil}
        _ok -> gather_auth(intent, state)
      end

    snapshot = %{
      agent_id: state.agent_id,
      sandbox_level: state.sandbox_level,
      sender_verdict: sender_verdict,
      reflex_verdict: reflex_verdict,
      auth_verdict: auth_verdict,
      canonical_uri: canonical_uri
    }

    apply_decision(DecideCore.decide(intent, snapshot), intent, state, start_time, false)
  end

  defp apply_decision({:reject_sender, reason}, intent, state, _start_time, _from_approval) do
    handle_blocked(intent, {:sender_unauthorized, reason}, state)
  end

  defp apply_decision({:block, reason}, intent, state, _start_time, _from_approval) do
    handle_blocked(intent, reason, state)
  end

  defp apply_decision({:ask, _resource, _meta}, intent, state, _start_time, true) do
    # Ceiling still :ask after a granted approval — do not loop. The one-shot
    # ceiling bypass lives in hitl-approve-once-ceiling-bypass.md.
    handle_blocked(intent, :still_requires_approval, state)
  end

  defp apply_decision({:ask, resource, meta}, intent, state, start_time, false) do
    handle_ask(intent, resource, meta, state, start_time)
  end

  defp apply_decision({:skip, _reason}, intent, state, start_time, _from_approval) do
    finalize_result(intent, state, start_time, mental_result(intent))
  end

  defp apply_decision(
         {:execute, action, params, sandbox},
         intent,
         state,
         start_time,
         from_approval
       ) do
    Logger.info("Executor: dispatching action=#{inspect(action)} sandbox=#{sandbox}")

    result =
      ActionDispatch.dispatch(action, params, state.agent_id, %{
        sandbox_level: state.sandbox_level
      })

    case result do
      {:ok, :pending_approval, id} ->
        apply_decision(
          {:ask, canonical_uri_for(intent), %{approval_id: id}},
          intent,
          state,
          start_time,
          from_approval
        )

      other ->
        finalize_result(intent, drop_awaiting(state, intent.id), start_time, other)
    end
  end

  defp apply_decision(_other, intent, state, _start_time, _from_approval) do
    handle_blocked(intent, :invalid_decision, state)
  end

  defp mental_result(%Intent{type: :think} = intent), do: {:ok, %{thought: intent.reasoning}}
  defp mental_result(%Intent{type: :wait}), do: {:ok, %{status: :waiting}}
  defp mental_result(%Intent{type: :reflect} = intent), do: {:ok, %{reflection: intent.reasoning}}
  defp mental_result(%Intent{type: :internal} = intent), do: {:ok, %{internal: intent.params}}
  defp mental_result(%Intent{}), do: {:error, :unknown_intent_type}

  defp finalize_result(%Intent{} = intent, state, start_time, result) do
    duration_ms = System.monotonic_time(:millisecond) - start_time

    {outcome, data, error} =
      case result do
        {:ok, result_data} -> {:success, result_data, nil}
        {:error, reason} -> {:failure, %{}, reason}
      end

    percept =
      Percept.new(:action_result, outcome,
        intent_id: intent.id,
        data: named(data, intent),
        error: error,
        duration_ms: duration_ms
      )

    safe_call(fn -> Arbor.Memory.Intents.emit_percept(state.agent_id, percept) end)

    # An execution failure still returns the intent to :pending for automatic retry
    # (IntentStore blocks it once retries are exhausted). Replacing automatic retry
    # with a mind decision is M1's Intention/Act split.
    outcome_to_store = if outcome == :success, do: :completed, else: {:failed, "execution failed"}
    state = store_outcome(state, intent.id, {outcome_to_store, percept})
    forward_percept_to_action_cycle(state.agent_id, percept)

    safe_emit(:agent, :intent_executed, %{
      agent_id: state.agent_id,
      intent_id: intent.id,
      outcome: outcome,
      duration_ms: duration_ms
    })

    state
    |> update_in([:stats, :intents_executed], &(&1 + 1))
    |> update_in([:stats, :total_duration_ms], &(&1 + duration_ms))
    |> Map.put(:current_intent, nil)
  end

  # The mind is told which command it was, and never by a field of the result, which can
  # hold words from outside. A result that is no map stands beside the name.
  defp named(data, intent) when is_map(data) and not is_struct(data) do
    data
    |> Map.delete("action_type")
    |> Map.put(:action_type, to_string(intent.action || intent.type))
  end

  defp named(data, intent), do: named(%{result: data}, intent)

  # Does not touch `awaiting_approval`: a stranger can send a command with the ID of one
  # that waits there.
  defp handle_blocked(%Intent{} = intent, reason, state) do
    percept = blocked_percept(intent, reason)

    safe_call(fn -> Arbor.Memory.Intents.emit_percept(state.agent_id, percept) end)
    state = block_stored_intent(state, intent, reason, percept)

    # Forward blocked percept to ActionCycleServer for Mind awareness
    forward_percept_to_action_cycle(state.agent_id, percept)

    safe_emit(:agent, :intent_blocked, %{
      agent_id: state.agent_id,
      intent_id: intent.id,
      reason: reason
    })

    state
    |> update_in([:stats, :intents_blocked], &(&1 + 1))
    |> Map.put(:current_intent, nil)
  end

  # A refused intent is blocked, not failed: retrying the same act cannot
  # succeed, so it must not return to :pending for automatic re-routing (M0,
  # D5); what happens next is the mind's decision. A sender rejection leaves the
  # store alone — that intent came from an unauthorized principal, so it must
  # not be able to block (or otherwise mutate) a stored intent by reusing its id.
  # Its percept is stored without the id, or it would count as the result of that intent.
  defp block_stored_intent(state, _intent, {:sender_unauthorized, _reason}, percept) do
    percept = %{percept | intent_id: nil}
    safe_call(fn -> Arbor.Memory.Intents.record_percept(state.agent_id, percept) end)
    state
  end

  defp block_stored_intent(state, %Intent{id: intent_id}, reason, percept) do
    outcome = {:blocked, store_reason("blocked: " <> inspect(reason))}
    store_outcome(state, intent_id, {outcome, percept})
  end

  # A stranger chose the name of the command, so the mind does not get to read it.
  defp blocked_percept(intent, {:sender_unauthorized, _reason} = reason),
    do: Percept.blocked(intent.id, inspect(reason))

  defp blocked_percept(intent, reason) do
    percept = Percept.blocked(intent.id, inspect(reason))
    %{percept | data: named(percept.data, intent)}
  end

  # While the store does not know the outcome, the intent stays locked and is delivered
  # again. Remember the outcome until it is stored, so that the command does not run twice,
  # and the percept, so that the mind hears of it.
  defp store_outcome(state, intent_id, {outcome, percept}) do
    percept = unless_stored(percept, &Arbor.Memory.Intents.record_percept(state.agent_id, &1))
    outcome = unless_stored(outcome, &tell_store(state.agent_id, intent_id, &1))

    if percept || outcome do
      Process.send_after(self(), {:store_outcome, intent_id}, store_retry_ms(state))
      Map.put(state, :unsaved, Map.put(unsaved(state), intent_id, {outcome, percept}))
    else
      Map.put(state, :unsaved, Map.delete(unsaved(state), intent_id))
    end
  end

  defp unless_stored(nil, _store), do: nil

  defp unless_stored(value, store) do
    case safe_call(fn -> store.(value) end) do
      unknown
      when unknown in [nil, {:error, :store_unavailable}, {:error, :commit_outcome_unknown}] ->
        value

      # Stored, or an intent that the store does not have or has finished.
      _settled ->
        nil
    end
  end

  defp tell_store(agent_id, id, :completed),
    do: Arbor.Memory.Intents.complete_intent(agent_id, id)

  defp tell_store(agent_id, id, {:failed, why}),
    do: Arbor.Memory.Intents.fail_intent(agent_id, id, why)

  defp tell_store(agent_id, id, {:blocked, why}),
    do: Arbor.Memory.Intents.block_intent(agent_id, id, why)

  # IntentStore rejects failure reasons over 4 KiB as invalid requests; an
  # oversized inspect/1 must not silently leave the intent locked.
  @max_store_reason_bytes 4_000

  defp store_reason(reason) when byte_size(reason) <= @max_store_reason_bytes, do: reason

  defp store_reason(reason) do
    reason
    |> binary_part(0, @max_store_reason_bytes)
    |> String.chunk(:valid)
    |> Enum.filter(&String.valid?/1)
    |> Enum.join()
  end

  defp handle_ask(%Intent{} = intent, resource, meta, state, start_time) do
    request_id = Map.get(meta, :approval_id) || Map.get(meta, "approval_id")
    awaiting = awaiting_approval(state)

    cond do
      not valid_approval_id?(request_id) ->
        handle_blocked(intent, :missing_approval_id, state)

      Map.has_key?(awaiting, intent.id) ->
        handle_blocked(intent, :still_requires_approval, drop_awaiting(state, intent.id))

      true ->
        park_for_approval(intent, resource, request_id, awaiting, state, start_time)
    end
  end

  defp park_for_approval(intent, resource, request_id, awaiting, state, start_time) do
    {waiter_pid, waiter_mon} = spawn_approval_waiter(state, intent.id, request_id)

    parked = %{
      intent: intent,
      request_id: request_id,
      resource: resource,
      waiter_pid: waiter_pid,
      waiter_mon: waiter_mon,
      started_at_mono: start_time
    }

    percept =
      Percept.new(:action_result, :partial,
        intent_id: intent.id,
        data:
          named(
            %{status: :awaiting_approval, resource: resource, approval_id: request_id},
            intent
          )
      )

    safe_call(fn -> Arbor.Memory.Intents.emit_percept(state.agent_id, percept) end)
    safe_call(fn -> Arbor.Memory.Intents.record_percept(state.agent_id, percept) end)
    forward_percept_to_action_cycle(state.agent_id, percept)

    safe_emit(:agent, :intent_awaiting_approval, %{
      agent_id: state.agent_id,
      intent_id: intent.id,
      resource: resource,
      approval_id: request_id
    })

    state
    |> Map.put(:awaiting_approval, Map.put(awaiting, intent.id, parked))
    |> update_in([:stats, :intents_parked], &((&1 || 0) + 1))
    |> Map.put(:current_intent, nil)
  end

  defp valid_approval_id?(id) when is_binary(id) and id != "", do: true
  defp valid_approval_id?(_), do: false

  defp spawn_approval_waiter(_state, _intent_id, request_id)
       when not is_binary(request_id) or request_id == "" do
    {nil, nil}
  end

  defp spawn_approval_waiter(state, intent_id, request_id) do
    executor_pid = self()
    agent_id = state.agent_id
    timeout = Map.get(state, :approval_timeout_ms, Arbor.Actions.approval_wait_ms())

    spawn_monitor(fn ->
      result = await_approval(request_id, agent_id, timeout)
      GenServer.cast(executor_pid, {:approval_resolved, intent_id, request_id, result})
    end)
  end

  defp await_approval(request_id, agent_id, timeout) do
    mod = Config.executor_interaction_await()

    if function_exported?(mod, :await_interaction_response, 3) do
      mod.await_interaction_response(request_id, agent_id, timeout: timeout)
    else
      {:error, :comms_unavailable}
    end
  rescue
    e -> {:error, {:await_failed, Exception.message(e)}}
  catch
    :exit, reason -> {:error, {:await_failed, reason}}
  end

  defp resolve_approval(state, intent_id, request_id, result) do
    case Map.get(awaiting_approval(state), intent_id) do
      %{request_id: ^request_id, intent: intent, waiter_mon: mon} = parked ->
        if is_reference(mon), do: Process.demonitor(mon, [:flush])
        record_approval_answer(state.agent_id, request_id, parked.resource, result)

        state = drop_awaiting(state, intent_id)
        start_time = Map.get(parked, :started_at_mono, System.monotonic_time(:millisecond))

        if approval_granted?(result) do
          retry_after_approval(intent, state, start_time)
        else
          handle_blocked(intent, {:approval_denied, refusal(result)}, state)
        end

      _other ->
        state
    end
  end

  # The reason goes into the prompt, and an answer also holds what the mind must not read,
  # for example a phone number.
  defp refusal({:ok, response, metadata}) do
    case ApprovalAnswer.normalize(response, metadata) do
      {:ok, _refused, note} when note != "" -> "a person refused it: #{note}"
      _ -> "a person refused it"
    end
  end

  defp refusal({:ok, response}), do: refusal({:ok, response, %{}})
  defp refusal({:error, :timeout}), do: "no answer came in time"
  defp refusal(_no_answer), do: "no answer can come any more"

  defp record_approval_answer(agent_id, request_id, resource, {:ok, response, metadata}) do
    case ApprovalAnswer.normalize(response, metadata) do
      {:ok, :approve} -> record_answer_decision(agent_id, request_id, resource, :approve)
      {:ok, decision, _note} -> record_answer_decision(agent_id, request_id, resource, decision)
      _ -> :ok
    end
  end

  defp record_approval_answer(agent_id, request_id, resource, {:ok, response}),
    do: record_approval_answer(agent_id, request_id, resource, {:ok, response, %{}})

  defp record_approval_answer(_agent_id, _request_id, _resource, _result), do: :ok

  defp record_answer_decision(agent_id, request_id, resource, decision) do
    Arbor.Trust.record_approval_answer(:interaction, request_id, %{
      agent_id: agent_id,
      principal_id: agent_id,
      resource_uri: resource,
      decision: decision
    })
  rescue
    _ -> :ok
  catch
    :exit, _ -> :ok
  end

  defp retry_after_approval(%Intent{} = intent, state, start_time) do
    reflex_verdict =
      case safe_reflex_check(build_reflex_context(intent)) do
        {:blocked, _reflex, _reason} = blocked -> blocked
        _ -> :ok
      end

    {canonical_uri, auth_verdict} = gather_auth(intent, state)

    snapshot = %{
      agent_id: state.agent_id,
      sandbox_level: state.sandbox_level,
      sender_verdict: :ok,
      reflex_verdict: reflex_verdict,
      auth_verdict: auth_verdict,
      canonical_uri: canonical_uri
    }

    apply_decision(DecideCore.decide(intent, snapshot), intent, state, start_time, true)
  end

  defp waiter_down(state, mon, reason) do
    parked =
      Enum.find(awaiting_approval(state), fn {_id, entry} -> entry.waiter_mon == mon end)

    case parked do
      {intent_id, %{intent: intent}} when reason not in [:normal, :shutdown] ->
        handle_blocked(intent, {:approval_waiter_down, reason}, drop_awaiting(state, intent_id))

      _ ->
        state
    end
  end

  defp approval_granted?({:ok, response, _meta}), do: granted_response?(response)
  defp approval_granted?({:ok, response}), do: granted_response?(response)
  defp approval_granted?(_), do: false

  defp granted_response?(response)
       when response in [:approved, :approve, :allow, "approved", "approve", "allow"],
       do: true

  defp granted_response?({:approved, _}), do: true
  defp granted_response?({:approve, _}), do: true
  defp granted_response?(_), do: false

  defp awaiting_approval(state), do: Map.get(state, :awaiting_approval, %{})
  defp delivered(state), do: Map.get(state, :delivered, [])
  defp unsaved(state), do: Map.get(state, :unsaved, %{})
  defp store_retry_ms(state), do: Map.get(state, :store_retry_ms, @store_retry_ms)
  defp background_calls_in(state), do: Map.get(state, :background_calls, %{})

  # Whatever ends this process also ends the call. There is no link, because a call
  # that crashes must not take the Executor with it.
  defp end_with_this_process(pid) do
    executor = self()

    spawn(fn ->
      executor_monitor = Process.monitor(executor)
      call_monitor = Process.monitor(pid)

      receive do
        {:DOWN, ^executor_monitor, _type, _pid, _reason} -> Process.exit(pid, :kill)
        {:DOWN, ^call_monitor, _type, _pid, _reason} -> :ok
      end
    end)
  end

  defp drop_awaiting(state, intent_id) do
    Map.put(state, :awaiting_approval, Map.delete(awaiting_approval(state), intent_id))
  end

  defp gather_auth(%Intent{type: type}, _state)
       when type in [:think, :reflect, :wait, :internal] do
    {nil, nil}
  end

  defp gather_auth(%Intent{} = intent, state) do
    resource = canonical_uri_for(intent)

    # Trust.authorize mints under policy then applies ApprovalGuard, so a
    # mintable-but-unheld URI can still return pending_approval. Security.authorize
    # only checks already-held caps and would skip the park path.
    # Sender already verified. Skip identity re-verification — autonomous
    # agents do not carry a signed_request in the heartbeat context.
    verdict =
      case safe_call(fn ->
             Config.executor_authorizer().authorize(
               state.agent_id,
               resource,
               :execute,
               verify_identity: false
             )
           end) do
        {:ok, :authorized} = authorized -> authorized
        {:ok, :pending_approval, _id} = pending -> pending
        {:error, reason} -> {:error, reason}
        _ -> {:error, :security_unavailable}
      end

    {resource, verdict}
  end

  defp canonical_uri_for(%Intent{action: action}) do
    case ActionDispatch.resolve_action_module(action) do
      {:ok, module} -> Arbor.Actions.canonical_uri_for(module, %{})
      :error -> "arbor://agent/action/#{action}"
    end
  end

  defp build_reflex_context(%Intent{action: action, params: params}) do
    context = %{}
    context = if action, do: Map.put(context, :action, action), else: context

    context =
      if params[:command], do: Map.put(context, :command, params[:command]), else: context

    if params[:path], do: Map.put(context, :path, params[:path]), else: context
  end

  defp drain_pending(state) do
    case :queue.out(state.pending_intents) do
      {:empty, _} ->
        state

      {{:value, intent}, rest} ->
        state = %{state | pending_intents: rest}
        state = deliver_intent(intent, state)
        drain_pending(state)
    end
  end

  defp subscribe_to_intents(state) do
    # Capture the Executor's PID - the handler runs in a spawned async process
    # so self() inside the handler would return the wrong PID
    executor_pid = self()

    Logger.debug("[Executor] Subscribing to intents for #{state.agent_id}")

    handler = build_intent_handler(executor_pid)

    result =
      safe_call(fn -> Arbor.Memory.Intents.subscribe_to_intents(state.agent_id, handler) end)

    Logger.debug("[Executor] Subscription result: #{inspect(result)}")

    case result do
      {:ok, sub_id} -> %{state | intent_subscription: sub_id}
      _ -> state
    end
  end

  defp build_intent_handler(executor_pid) do
    # Bridge.subscribe_to_intents extracts the Intent from the signal
    # and passes the Intent struct directly to this handler.
    fn %Intent{} = intent ->
      Logger.debug("[Executor] Received intent: #{intent.id}")
      GenServer.cast(executor_pid, {:intent, intent})
    end
  end

  defp safe_reflex_check(context) do
    safe_call(fn -> Arbor.Security.check_reflex(context) end) || :ok
  end

  defp safe_emit(category, type, data) do
    safe_call(fn -> Arbor.Signals.emit(category, type, data) end)
  end

  # Safely call an external service. Returns the result or nil on failure.
  defp safe_call(fun) do
    fun.()
  rescue
    e ->
      Logger.debug("Executor safe_call rescued: #{Exception.message(e)}")
      nil
  catch
    :exit, reason ->
      Logger.debug("Executor safe_call caught exit: #{inspect(reason)}")
      nil
  end

  # Forward execution results to ActionCycleServer so the Mind can process them.
  # Converts Percept struct to a plain map (ActionCycleServer expects maps).
  # No-op since ActionCycleServer stopped being started (M0); deleted in M3.
  defp forward_percept_to_action_cycle(agent_id, %Percept{} = percept) do
    action_cycle = Arbor.Agent.ActionCycleSupervisor

    if Code.ensure_loaded?(action_cycle) do
      case apply(action_cycle, :lookup, [agent_id]) do
        {:ok, pid} ->
          percept_map =
            percept
            |> Map.from_struct()
            |> Map.update(:created_at, nil, fn
              %DateTime{} = dt -> DateTime.to_iso8601(dt)
              other -> other
            end)

          send(pid, {:percept, percept_map})

        :error ->
          :ok
      end
    end
  rescue
    _ -> :ok
  catch
    :exit, _ -> :ok
  end

  defp via(agent_id) do
    {:via, Registry, {Arbor.Agent.ExecutorRegistry, agent_id}}
  end

  defp call(agent_id, msg) do
    case GenServer.whereis(via(agent_id)) do
      nil -> {:error, :not_found}
      pid -> GenServer.call(pid, msg)
    end
  end
end
