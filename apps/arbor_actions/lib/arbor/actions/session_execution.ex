defmodule Arbor.Actions.SessionExecution do
  @moduledoc """
  Session execution operations as Jido actions.

  These actions bridge action routing and execution with percept feedback to
  Arbor facades via runtime bridge.

  ## Actions

  | Action | Description |
  |--------|-------------|
  | `RouteActions` | Dispatch via execute_batch or route_pending_intentions |
  | `ExecuteActions` | Execute actions + create Percept structs + record in memory |

  ## Actions that need approval

  A heartbeat does not stop while a person is asked. The agent's Executor keeps the
  call, waits for the answer in the background and runs the call once it is approved.
  The result is recorded as a percept, and the next heartbeat finds it. When the agent
  is stopped, nothing runs any more.
  """

  alias Arbor.Actions.SessionMemory
  alias Arbor.Contracts.Comms.ApprovalAnswer
  alias Arbor.Contracts.Memory.Percept

  require Logger

  @doc false
  # `arbor_agent` depends on this library, so the agent's Executor is called at runtime.
  @spec call_executor(atom(), list(), term()) :: term()
  def call_executor(function, args, default),
    do: SessionMemory.bridge(Arbor.Agent.ExecutorIntegration, function, args, default)

  @doc false
  # Runs what a model has decided to do, one action after the other. The result of an
  # action that a person has to approve first is `{:waiting, request_id}`, or
  # `{:waiting, nil}` if the same call is waiting already.
  @spec run_actions([map()], String.t(), map()) :: [{map(), term()}]
  def run_actions(actions, agent_id, context) do
    context = if is_map(context) and not is_struct(context), do: context, else: %{}

    Enum.map(actions, fn spec -> {spec, run_action(spec, agent_id, context)} end)
  end

  defp run_action(spec, agent_id, context) do
    call = Arbor.Actions.batch_call(spec)

    if call in call_executor(:background_calls, [agent_id], []) do
      {:waiting, nil}
    else
      [{_spec, result}] =
        Arbor.Actions.execute_batch([spec], agent_id: agent_id, context: context)

      case result do
        {:ok, :pending_approval, request_id} ->
          leave_to_executor(call, spec, request_id, agent_id, context)

        result ->
          result
      end
    end
  rescue
    e ->
      Logger.warning("[SessionExecution] action raised: #{Exception.message(e)}")
      {:error, {:action_crashed, Exception.message(e)}}
  catch
    :exit, reason ->
      Logger.warning("[SessionExecution] action exited: #{inspect(reason)}")
      {:error, {:action_crashed, inspect(reason)}}
  end

  defp leave_to_executor(call, spec, request_id, agent_id, context) do
    finish = fn ->
      wait_ms = Arbor.Actions.approval_wait_ms()
      finish_when_answered(spec, request_id, agent_id, context, wait_ms)
    end

    case call_executor(
           :run_in_background,
           [agent_id, call, finish],
           {:error, :executor_unavailable}
         ) do
      :ok ->
        {:waiting, request_id}

      {:error, reason} ->
        # Nobody would act on the answer, so nobody should be asked for one.
        withdraw(request_id)
        {:error, {:approval_not_awaited, reason}}
    end
  end

  @doc false
  @spec finish_when_answered(map(), String.t(), String.t(), map(), pos_integer()) :: :ok
  def finish_when_answered(spec, request_id, agent_id, context, wait_ms) do
    result =
      case answer(request_id, agent_id, wait_ms) do
        {:ok, :approve} ->
          note_answer(spec, request_id, agent_id, context, :approve)
          Arbor.Actions.execute_approved(spec, request_id, agent_id, context)

        {:ok, decision, note} ->
          note_answer(spec, request_id, agent_id, context, decision)
          {:error, {:refused, note}}

        {:error, :timeout} ->
          withdraw(request_id)
          {:error, :not_answered}

        {:error, reason} ->
          {:error, {:approval_not_awaited, reason}}
      end

    record_percept(agent_id, percept(spec, result, %{approval_id: request_id}))
  end

  defp answer(request_id, agent_id, wait_ms) do
    if interaction?(request_id) do
      with {:ok, response, metadata} <-
             Arbor.Comms.await_interaction_response(request_id, agent_id, timeout: wait_ms),
           do: ApprovalAnswer.normalize(response, metadata)
    else
      case Arbor.Consensus.await(request_id, timeout: wait_ms) do
        {:ok, :approved} -> {:ok, :approve}
        {:ok, decision} -> ApprovalAnswer.normalize_consensus_decision(decision)
        {:error, reason} -> {:error, reason}
      end
    end
  catch
    :exit, reason -> {:error, {:exit, reason}}
  end

  # The history of answers, from which Trust suggests rules. It does not decide
  # whether the call may run.
  defp note_answer(spec, request_id, agent_id, context, decision) do
    context = Map.put(context, :agent_id, agent_id)
    source = if interaction?(request_id), do: :interaction, else: :consensus

    with {:ok, {module, params}} <- Arbor.Actions.batch_call(spec),
         {:ok, resource} <- Arbor.Actions.asked_resource(module, params, context) do
      Arbor.Trust.record_approval_answer(source, request_id, %{
        agent_id: agent_id,
        principal_id: agent_id,
        resource_uri: resource,
        decision: decision
      })
    end

    :ok
  rescue
    _ -> :ok
  catch
    :exit, _ -> :ok
  end

  defp withdraw(request_id) do
    if interaction?(request_id),
      do:
        SessionMemory.bridge(Arbor.Comms, :abandon_interaction, [request_id, :not_awaited], :ok),
      else: SessionMemory.bridge(Arbor.Consensus, :cancel, [request_id], :ok)
  end

  defp interaction?(request_id), do: String.starts_with?(request_id, "irq")

  @doc false
  # What the agent is told about an action.
  @spec percept(map(), term(), map()) :: Percept.t() | map()
  def percept(spec, result, extra \\ %{}) do
    action_type =
      if is_map(spec),
        do: Map.get(spec, "type") || Map.get(spec, :type, "unknown"),
        else: "unknown"

    {outcome, data, error} = outcome(result, action_type)
    fields = [data: data |> Map.merge(extra) |> Map.put(:action_type, action_type), error: error]

    SessionMemory.bridge(
      Percept,
      :new,
      [:action_result, outcome, fields],
      Map.new([id: generate_percept_id(), type: :action_result, outcome: outcome] ++ fields)
    )
  end

  defp outcome({:ok, result}, _type), do: {:success, %{result: truncate_result(result)}, nil}

  defp outcome({:waiting, request_id}, _type) do
    {:partial, %{status: :awaiting_approval, approval_id: request_id},
     "Waiting for a person to approve it. It runs on its own after that. Do not request it again."}
  end

  defp outcome({:error, :unauthorized}, type), do: blocked("unauthorized: #{type}")
  defp outcome({:error, {:refused, ""}}, _type), do: blocked("A person refused it.")

  defp outcome({:error, {:refused, note}}, _type),
    do: blocked("A person refused it: #{note}")

  defp outcome({:error, :not_answered}, _type),
    do: blocked("It needs approval, and nobody answered in time.")

  defp outcome({:error, {:approval_not_awaited, :too_many_calls}}, _type),
    do: blocked("It needs approval, and too many other calls are waiting for that.")

  defp outcome({:error, {:approval_not_awaited, reason}}, _type),
    do: blocked("It needs approval, and nothing can wait for that: #{inspect(reason)}")

  defp outcome({:error, reason}, _type), do: {:failure, %{}, reason}

  defp blocked(reason), do: {:blocked, %{reason: reason}, reason}

  @doc false
  @spec record_percept(String.t(), Percept.t() | map()) :: :ok
  def record_percept(agent_id, percept) do
    SessionMemory.bridge(Arbor.Memory.Intents, :record_percept, [agent_id, percept], :ok)
    :ok
  end

  defp truncate_result(result) when is_binary(result) and byte_size(result) > 4000 do
    String.slice(result, 0, 3997) <> "..."
  end

  defp truncate_result(result) when is_map(result) do
    Map.new(result, fn
      {k, v} when is_binary(v) and byte_size(v) > 4000 ->
        {k, String.slice(v, 0, 3997) <> "..."}

      {k, v} ->
        {k, v}
    end)
  end

  defp truncate_result(result), do: result

  defp generate_percept_id do
    "prc_" <> Base.encode32(:crypto.strong_rand_bytes(8), case: :lower, padding: false)
  end

  # ============================================================================
  # RouteActions
  # ============================================================================

  defmodule RouteActions do
    @moduledoc """
    Dispatch actions via execute_batch or route pending intentions.

    ## Parameters

    | Name | Type | Required | Description |
    |------|------|----------|-------------|
    | `agent_id` | string | yes | Agent ID |
    | `intent_source` | string | no | "intent_store" to route intents, default routes actions |
    | `actions` | list | no | Action specs to route |

    ## Returns

    `%{actions_routed: true}` or `%{intents_routed: true}`
    """
    use Jido.Action,
      name: "session_exec_route_actions",
      tags: ["pipeline_internal"],
      description: "Dispatch actions via execute_batch or route pending intentions",
      schema: [
        agent_id: [type: :string, required: true, doc: "Agent ID"],
        intent_source: [type: :string, required: false, doc: "intent_store or default"],
        actions: [type: {:list, :map}, required: false, doc: "Action specs to route"]
      ]

    alias Arbor.Actions.SessionExecution

    @impl true
    def run(params, context) do
      agent_id = params[:agent_id] || params["agent_id"] || params["session.agent_id"]

      unless agent_id do
        raise ArgumentError, "agent_id is required"
      end

      intent_source = params[:intent_source] || params["intent_source"]

      case intent_source do
        "intent_store" ->
          SessionExecution.call_executor(:route_pending_intentions, [agent_id], :ok)
          {:ok, %{intents_routed: true}}

        _ ->
          actions =
            List.wrap(params[:actions] || params["actions"] || params["session.actions"] || [])

          SessionExecution.run_actions(actions, agent_id, context)
          {:ok, %{actions_routed: true}}
      end
    end
  end

  # ============================================================================
  # ExecuteActions
  # ============================================================================

  defmodule ExecuteActions do
    @moduledoc """
    Execute actions with percept feedback — runs actions, creates Percept structs,
    records in memory, and sets has_action_results flag.

    ## Parameters

    | Name | Type | Required | Description |
    |------|------|----------|-------------|
    | `agent_id` | string | yes | Agent ID |
    | `actions` | list | no | Action specs to execute |
    | `tool_turn` | integer | no | Current tool turn counter |

    ## Returns

    Map with has_action_results, percepts list, and updated tool_turn.
    """
    use Jido.Action,
      name: "session_exec_execute_actions",
      tags: ["pipeline_internal"],
      description: "Execute actions and create percept feedback for the agent",
      schema: [
        agent_id: [type: :string, required: true, doc: "Agent ID"],
        actions: [type: {:list, :map}, required: false, doc: "Action specs"],
        tool_turn: [type: :integer, required: false, doc: "Current tool turn counter"]
      ]

    alias Arbor.Actions.SessionExecution

    @impl true
    def run(params, context) do
      agent_id = params[:agent_id] || params["agent_id"] || params["session.agent_id"]

      unless agent_id do
        raise ArgumentError, "agent_id is required"
      end

      actions =
        List.wrap(params[:actions] || params["actions"] || params["session.actions"] || [])

      tool_turn =
        parse_int(
          params[:tool_turn] || params["tool_turn"] || params["session.tool_turn"],
          0
        )

      if actions == [] do
        {:ok, %{has_action_results: false, percepts: [], tool_turn: tool_turn}}
      else
        # Each result is stored before the next action starts. A person can answer while
        # later actions still run, and "waits for an answer" must be older than what the
        # answer led to.
        percepts =
          Enum.map(actions, fn spec ->
            [{spec, result}] = SessionExecution.run_actions([spec], agent_id, context)
            percept = SessionExecution.percept(spec, result)
            SessionExecution.record_percept(agent_id, percept)
            percept_to_map(percept)
          end)

        Logger.info(
          "[SessionExecution] execute_actions: #{length(actions)} actions, #{length(percepts)} percepts"
        )

        {:ok,
         %{
           has_action_results: true,
           percepts: percepts,
           tool_turn: tool_turn + 1
         }}
      end
    end

    defp percept_to_map(%{__struct__: _} = percept) do
      percept
      |> Map.from_struct()
      |> Map.update(:created_at, nil, fn
        %DateTime{} = dt -> DateTime.to_iso8601(dt)
        other -> other
      end)
      |> Map.update(:error, nil, fn
        nil -> nil
        err when is_binary(err) -> err
        err -> inspect(err)
      end)
    end

    defp percept_to_map(map) when is_map(map), do: map

    defp parse_int(nil, default), do: default
    defp parse_int(v, _default) when is_integer(v), do: v

    defp parse_int(v, default) when is_binary(v) do
      case Integer.parse(v) do
        {n, _} -> n
        :error -> default
      end
    end

    defp parse_int(_, default), do: default
  end
end
