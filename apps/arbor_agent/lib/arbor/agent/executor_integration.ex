defmodule Arbor.Agent.ExecutorIntegration do
  @moduledoc """
  Helpers for wiring the Executor (Body) into the Claude agent's heartbeat.

  Converts heartbeat actions into Intents, routes them through the Executor
  via the Bridge, and processes percept results back into agent state.
  """

  alias Arbor.Agent.Executor
  alias Arbor.Contracts.Memory.Intent

  require Logger

  @doc """
  Start an Executor for the given agent.

  Returns `{:ok, pid}` or `{:error, reason}`. Non-fatal — the agent can
  run without an Executor (actions just won't go through reflex/capability
  checks).
  """
  @spec start_executor(String.t(), keyword()) :: {:ok, pid()} | {:error, term()}
  def start_executor(agent_id, opts \\ []) do
    executor_opts = Keyword.take(opts, [:sandbox_level])

    case Executor.start(agent_id, executor_opts) do
      {:ok, pid} ->
        Logger.info("Executor started for agent #{agent_id}")
        {:ok, pid}

      {:error, {:already_started, pid}} ->
        Logger.debug("Executor already running for #{agent_id}")
        {:ok, pid}

      {:error, reason} = error ->
        Logger.warning("Failed to start Executor: #{inspect(reason)}")
        error
    end
  rescue
    e ->
      Logger.warning("Executor start exception: #{Exception.message(e)}")
      {:error, {:exception, Exception.message(e)}}
  end

  @doc """
  Route a list of action maps through the Executor via Intent emission.

  Each action map should have:
  - `:type` — atom like `:shell_execute`, `:file_read`, etc.
  - `:params` — map of parameters
  - `:reasoning` — optional string explaining why

  Returns the list of emitted Intent IDs.
  """
  @spec route_actions(String.t(), [map()]) :: [String.t()]
  def route_actions(agent_id, actions) when is_list(actions) do
    Enum.map(actions, fn action ->
      intent = build_intent(action)

      # Record in IntentStore
      safe_call(fn -> Arbor.Memory.Intents.record_intent(agent_id, intent) end)

      # Emit via Bridge — Executor subscribes to these
      safe_call(fn -> Arbor.Memory.Intents.emit_intent(agent_id, intent) end)

      Logger.debug("Routed action #{action[:type]} as intent #{intent.id}",
        agent_id: agent_id
      )

      intent.id
    end)
  end

  @doc """
  Subscribe to percept results for the given agent.

  Percepts arrive asynchronously after the Executor processes intents.
  The callback receives the percept struct.
  """
  @spec subscribe_to_percepts(String.t(), pid()) :: {:ok, String.t()} | {:error, term()}
  def subscribe_to_percepts(agent_id, agent_pid) do
    safe_call(fn ->
      Arbor.Memory.Intents.subscribe_to_percepts(agent_id, &forward_percept(&1, agent_pid))
    end)
  end

  defp forward_percept(signal, agent_pid) do
    data = Map.get(signal, :data) || %{}
    percept = data[:percept] || data["percept"]

    if percept, do: send(agent_pid, {:percept_result, percept})

    :ok
  end

  @doc """
  Route pending intentions from IntentStore to the Executor.

  Implements pull-based routing:
  1. Drop work left over from an earlier run (`:max_age_ms`, default 30 minutes).
     The heartbeat prunes after it routes, so without this the first beat of an
     agent that was stopped would run its old commands. Routes nothing if it fails.
  2. Unlock stale intents (locked > 60s — likely crashed), unless they are older than
     `:max_age_ms`. The Executor blocks those that an earlier run left behind
  3. Peek pending intents (sorted by urgency, limit 3)
  4. Lock each intent
  5. Emit via Bridge for Executor to pick up

  Returns the list of routed intent IDs.
  """
  @spec route_pending_intentions(String.t(), keyword()) :: [String.t()]
  def route_pending_intentions(agent_id, opts \\ []) do
    max_age_ms = Keyword.get(opts, :max_age_ms, Executor.max_intent_age_ms())

    case safe_call(fn -> Arbor.Memory.Intents.prune_stale_intents(agent_id, max_age_ms) end) do
      count when is_integer(count) -> do_route_pending_intentions(agent_id, max_age_ms, opts)
      _error -> []
    end
  end

  defp do_route_pending_intentions(agent_id, max_age_ms, opts) do
    timeout_ms = Keyword.get(opts, :stale_timeout_ms, 60_000)
    limit = Keyword.get(opts, :limit, 3)

    unlocked =
      safe_call(fn ->
        Arbor.Memory.Intents.unlock_stale_intents(agent_id, timeout_ms, max_age_ms)
      end)

    if is_integer(unlocked) and unlocked > 0 do
      Logger.debug("Unlocked #{unlocked} stale intents", agent_id: agent_id)
    end

    pending =
      safe_call(fn -> Arbor.Memory.Intents.pending_intentions(agent_id, limit: limit) end) || []

    Enum.flat_map(pending, fn {intent, _status} ->
      lock_and_route_intent(agent_id, intent)
    end)
  end

  @doc "Run something for the agent that waits for a person, see `Executor.run_in_background/3`."
  defdelegate run_in_background(agent_id, call, fun), to: Executor

  @doc "What `run_in_background/3` has not finished."
  defdelegate background_calls(agent_id), to: Executor

  defp lock_and_route_intent(agent_id, intent) do
    case safe_call(fn -> Arbor.Memory.Intents.lock_intent(agent_id, intent.id) end) do
      {:ok, locked_intent} ->
        safe_call(fn -> Arbor.Memory.Intents.emit_intent(agent_id, locked_intent) end)

        Logger.debug("Routed pending intent #{intent.id} (#{intent.action})",
          agent_id: agent_id,
          goal_id: intent.goal_id
        )

        [intent.id]

      _ ->
        []
    end
  end

  # -- Private --

  defp build_intent(%{type: type} = action) do
    params = Map.get(action, :params, %{})
    reasoning = Map.get(action, :reasoning, "Heartbeat action: #{type}")

    case type do
      t when t in [:think, :reflect, :introspect] ->
        Intent.think(reasoning)

      :wait ->
        Intent.wait(reasoning)

      _ ->
        Intent.action(type, params, reasoning: reasoning)
    end
  end

  defp safe_call(fun) do
    fun.()
  rescue
    e ->
      Logger.debug("ExecutorIntegration safe_call rescued: #{Exception.message(e)}")
      nil
  catch
    :exit, reason ->
      Logger.debug("ExecutorIntegration safe_call caught exit: #{inspect(reason)}")
      nil
  end
end
