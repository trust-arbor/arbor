defmodule Arbor.AI.BudgetTracker do
  @moduledoc """
  Tracks API usage and cost across LLM backends.

  The BudgetTracker provides budget-aware routing by tracking spend per-backend
  and per-day. It enables the router to prefer zero-marginal-API-spend backends
  when budget is low
  and block paid backends when over budget.

  ## Features

  - Per-backend usage tracking (tokens, costs)
  - Daily budget enforcement with automatic reset at midnight
  - Configurable cost models for different providers and models
  - Optional file persistence for restart recovery

  ## Cost Model

  Backends are classified into three cost tiers:
  - **Local**: Local/self-hosted backends (ollama, lmstudio)
  - **Subscription**: CLI tools paid via subscription; their allowance is not an API
    spend ceiling and is tracked separately when observed
  - **API**: Direct API access with per-token pricing

  A zero recorded API cost means only that this tracker did not record marginal
  API spend. It does not mean that a route is economically free.

  ## Configuration

      config :arbor_ai,
        enable_budget_tracking: true,
        daily_api_budget_usd: 10.00,
        budget_prefer_free_threshold: 0.5,  # legacy option name
        cost_overrides: %{}

  ## Usage

      # Record usage after LLM call
      BudgetTracker.record_usage(:anthropic, %{
        model: "claude-opus-4",
        input_tokens: 1000,
        output_tokens: 500
      })

      # Check budget status
      BudgetTracker.budget_remaining()  # => 7.50
      BudgetTracker.should_prefer_free?()  # => false
      BudgetTracker.over_budget?()  # => false

      # Get detailed stats
      BudgetTracker.get_status()
      BudgetTracker.today_stats()
      BudgetTracker.backend_spend(:anthropic)
  """

  use GenServer
  require Logger

  alias Arbor.Contracts.Persistence.Record
  alias Arbor.Persistence.BufferedStore
  alias Arbor.Persistence.Core
  alias Arbor.Signals

  # ETS table name
  @table __MODULE__
  @store_name :arbor_ai_tracking
  @max_event_ids 4_096
  @max_event_id_bytes 64
  @max_event_cost_usd 1_000_000.0

  # Default cost per million tokens (can be overridden via config)
  @default_costs %{
    # Local backends and other routes whose marginal API spend is recorded as zero.
    {:ollama, :any} => %{input: 0.0, output: 0.0},
    {:lmstudio, :any} => %{input: 0.0, output: 0.0},
    {:opencode, :any} => %{input: 0.0, output: 0.0},

    # Subscription CLI routes; zero API spend does not describe their allowance.
    {:anthropic, :cli} => %{input: 0.0, output: 0.0},
    {:openai, :cli} => %{input: 0.0, output: 0.0},
    {:gemini, :cli} => %{input: 0.0, output: 0.0},

    # API pricing (per million tokens, USD)
    {:anthropic, :opus} => %{input: 15.0, output: 75.0},
    {:anthropic, :sonnet} => %{input: 3.0, output: 15.0},
    {:anthropic, :haiku} => %{input: 0.25, output: 1.25},
    {:openai, :gpt5} => %{input: 5.0, output: 15.0},
    {:openai, :gpt4} => %{input: 10.0, output: 30.0},
    {:gemini, :pro} => %{input: 1.25, output: 5.0},
    {:gemini, :flash} => %{input: 0.075, output: 0.30}
  }

  # Backends whose configured cost model records no marginal API spend.
  @free_backends [:ollama, :lmstudio, :opencode, :qwen, :grok]

  # Budget threshold levels for warnings
  @threshold_low 0.5
  @threshold_critical 0.2
  @threshold_exhausted 0.0

  # ============================================================================
  # Types
  # ============================================================================

  @type usage :: %{
          backend: atom(),
          model: String.t(),
          input_tokens: non_neg_integer(),
          output_tokens: non_neg_integer(),
          cost_usd: float(),
          timestamp: DateTime.t()
        }

  @type status :: %{
          daily_budget: float(),
          spent_today: float(),
          remaining: float(),
          percent_remaining: float(),
          backends: %{atom() => %{requests: integer(), tokens: integer(), cost: float()}}
        }

  # ============================================================================
  # Public API
  # ============================================================================

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc """
  Record usage from an LLM call.

  ## Parameters

  - `backend` - The backend atom (e.g., :anthropic, :openai)
  - `metadata` - Map with :model, :input_tokens, :output_tokens

  ## Examples

      BudgetTracker.record_usage(:anthropic, %{
        model: "claude-opus-4",
        input_tokens: 1000,
        output_tokens: 500
      })
  """
  @spec record_usage(atom(), map()) :: :ok
  def record_usage(backend, metadata) when is_atom(backend) and is_map(metadata) do
    if started?() do
      GenServer.cast(__MODULE__, {:record_usage, backend, metadata})
    else
      :ok
    end
  end

  @doc """
  Get comprehensive budget status.

  Returns a map with:
  - `:daily_budget` - Configured daily budget in USD
  - `:spent_today` - Total spent today
  - `:remaining` - Budget remaining
  - `:percent_remaining` - Percentage of budget remaining (0.0 - 1.0)
  - `:backends` - Per-backend breakdown
  """
  @spec get_status() :: {:ok, status()}
  def get_status do
    if started?() do
      GenServer.call(__MODULE__, :get_status)
    else
      {:ok, default_status()}
    end
  end

  @doc """
  Get remaining budget in USD.
  """
  @spec budget_remaining() :: float()
  def budget_remaining do
    if started?() do
      GenServer.call(__MODULE__, :budget_remaining)
    else
      daily_budget()
    end
  end

  @doc """
  Returns true when budget is low enough to prefer backends with zero recorded
  marginal API spend. The function name is retained for compatibility.

  Default threshold is 50% of daily budget remaining.
  """
  @spec should_prefer_free?() :: boolean()
  def should_prefer_free? do
    if started?() do
      GenServer.call(__MODULE__, :should_prefer_free?)
    else
      false
    end
  end

  @doc """
  Returns true when spent >= daily budget.
  """
  @spec over_budget?() :: boolean()
  def over_budget? do
    if started?() do
      GenServer.call(__MODULE__, :over_budget?)
    else
      false
    end
  end

  @doc """
  Get total spend for a specific backend today.
  """
  @spec backend_spend(atom()) :: float()
  def backend_spend(backend) when is_atom(backend) do
    if started?() do
      GenServer.call(__MODULE__, {:backend_spend, backend})
    else
      0.0
    end
  end

  @doc """
  Get today's statistics.

  Returns:
  - `:requests` - Total request count
  - `:total_tokens` - Total tokens used
  - `:total_cost` - Total cost in USD
  - `:backends` - Per-backend breakdown
  """
  @spec today_stats() :: map()
  def today_stats do
    if started?() do
      GenServer.call(__MODULE__, :today_stats)
    else
      %{requests: 0, total_tokens: 0, total_cost: 0.0, backends: %{}}
    end
  end

  @doc """
  Read a bounded, snapshot-safe view without starting the tracker.

  Unlike `get_status/0`, this API is intended for control-plane evidence: it
  does not return persisted paths or other internal state, and it returns an
  error when the tracker is unavailable.
  """
  @spec snapshot_status(keyword()) :: {:ok, status()} | {:error, :unavailable | :malformed}
  def snapshot_status(opts \\ [])

  def snapshot_status(opts) when is_list(opts) do
    limit = snapshot_limit(opts)

    case Process.whereis(__MODULE__) do
      pid when is_pid(pid) ->
        if Process.alive?(pid) do
          try do
            GenServer.call(pid, {:snapshot_status, limit}, 500)
          catch
            :exit, _ -> {:error, :unavailable}
          end
        else
          {:error, :unavailable}
        end

      _ ->
        {:error, :unavailable}
    end
  end

  def snapshot_status(_opts), do: {:error, :malformed}

  @doc """
  Manually reset budget tracking (clears all spend data).
  """
  @spec reset() :: :ok
  def reset do
    if started?() do
      GenServer.cast(__MODULE__, :reset)
    else
      :ok
    end
  end

  @doc """
  Check if a backend is configured for zero recorded marginal API spend. The
  function name is retained for compatibility and does not assert that access
  is economically free.
  """
  @spec free_backend?(atom()) :: boolean()
  def free_backend?(backend) when is_atom(backend) do
    backend in @free_backends
  end

  @doc """
  Check if the BudgetTracker is running.
  """
  @spec started?() :: boolean()
  def started? do
    case Process.whereis(__MODULE__) do
      nil -> false
      pid -> Process.alive?(pid)
    end
  end

  # ============================================================================
  # GenServer Callbacks
  # ============================================================================

  @impl true
  def init(_opts) do
    # Create ETS table for fast lookups
    :ets.new(@table, [:named_table, :set, :public, read_concurrency: true])

    # Initialize today's date
    today = Date.utc_today()
    :ets.insert(@table, {:current_date, today})
    :ets.insert(@table, {:total_spent, 0.0})
    :ets.insert(@table, {:total_requests, 0})
    :ets.insert(@table, {:total_tokens, 0})

    # Schedule midnight reset
    schedule_daily_reset()

    state = restore(%{last_warning_threshold: nil, restored?: false})

    unless state.restored?,
      do: Logger.warning("[BudgetTracker] Today's stored spend cannot be read, starting at zero")

    Logger.info("BudgetTracker started",
      daily_budget: daily_budget(),
      prefer_free_threshold: prefer_free_threshold()
    )

    {:ok, state}
  end

  @impl true
  def handle_cast({:record_usage, backend, metadata}, state) do
    # Check if we've crossed into a new day
    check_date_rollover()
    state = restore(state)

    # Calculate cost
    model = Map.get(metadata, :model, "unknown")
    input_tokens = Map.get(metadata, :input_tokens, 0)
    output_tokens = Map.get(metadata, :output_tokens, 0)

    with {:ok, cost} <- usage_cost(backend, model, input_tokens, output_tokens, metadata),
         true <- remember_event_id(Map.get(metadata, :event_id)) do
      tokens = input_tokens + output_tokens
      new_spent = add_totals(cost, 1, tokens)
      add_backend_stats(backend, cost, 1, tokens)

      if state.restored?, do: persist_to_store()

      # Check budget thresholds and emit warnings
      new_state = check_budget_warnings(new_spent, state)

      Logger.debug("Recorded usage",
        backend: backend,
        model: model,
        input_tokens: input_tokens,
        output_tokens: output_tokens,
        cost: cost,
        total_spent: new_spent
      )

      {:noreply, new_state}
    else
      _ -> {:noreply, state}
    end
  end

  @impl true
  def handle_cast(:reset, state) do
    do_reset()
    Logger.info("BudgetTracker reset")
    {:noreply, %{state | last_warning_threshold: nil}}
  end

  @impl true
  def handle_call(:get_status, _from, state) do
    check_date_rollover()

    [{:total_spent, spent}] = :ets.lookup(@table, :total_spent)
    budget = daily_budget()
    remaining = max(0.0, budget - spent)
    percent = if budget > 0, do: remaining / budget, else: 1.0

    backends = collect_backend_stats()

    status = %{
      daily_budget: budget,
      spent_today: Float.round(spent, 4),
      remaining: Float.round(remaining, 4),
      percent_remaining: Float.round(percent, 4),
      backends: backends
    }

    {:reply, {:ok, status}, state}
  end

  @impl true
  def handle_call(:budget_remaining, _from, state) do
    check_date_rollover()
    [{:total_spent, spent}] = :ets.lookup(@table, :total_spent)
    remaining = max(0.0, daily_budget() - spent)
    {:reply, Float.round(remaining, 4), state}
  end

  @impl true
  def handle_call(:should_prefer_free?, _from, state) do
    check_date_rollover()
    [{:total_spent, spent}] = :ets.lookup(@table, :total_spent)
    budget = daily_budget()
    remaining = max(0.0, budget - spent)
    percent_remaining = if budget > 0, do: remaining / budget, else: 1.0
    {:reply, percent_remaining <= prefer_free_threshold(), state}
  end

  @impl true
  def handle_call(:over_budget?, _from, state) do
    check_date_rollover()
    [{:total_spent, spent}] = :ets.lookup(@table, :total_spent)
    {:reply, spent >= daily_budget(), state}
  end

  @impl true
  def handle_call({:backend_spend, backend}, _from, state) do
    check_date_rollover()

    spend =
      case :ets.lookup(@table, {:backend, backend}) do
        [{_, stats}] -> stats.cost
        [] -> 0.0
      end

    {:reply, Float.round(spend, 4), state}
  end

  @impl true
  def handle_call(:today_stats, _from, state) do
    check_date_rollover()

    [{:total_spent, total_cost}] = :ets.lookup(@table, :total_spent)
    [{:total_requests, total_requests}] = :ets.lookup(@table, :total_requests)
    [{:total_tokens, total_tokens}] = :ets.lookup(@table, :total_tokens)

    stats = %{
      requests: total_requests,
      total_tokens: total_tokens,
      total_cost: Float.round(total_cost, 4),
      backends: collect_backend_stats()
    }

    {:reply, stats, state}
  end

  @impl true
  def handle_call({:snapshot_status, limit}, _from, state) do
    try do
      check_date_rollover()
      [{:total_spent, spent}] = :ets.lookup(@table, :total_spent)
      budget = daily_budget()

      case collect_backend_stats(limit) do
        {:ok, backends} ->
          {:reply,
           {:ok,
            %{
              daily_budget: budget,
              spent_today: Float.round(spent, 4),
              remaining: Float.round(max(0.0, budget - spent), 4),
              percent_remaining: if(budget > 0, do: max(0.0, budget - spent) / budget, else: 1.0),
              backends: backends
            }}, state}

        {:error, :malformed} ->
          {:reply, {:error, :malformed}, state}
      end
    rescue
      _ -> {:reply, {:error, :malformed}, state}
    catch
      _, _ -> {:reply, {:error, :malformed}, state}
    end
  end

  @impl true
  def handle_info(:daily_reset, state) do
    Logger.info("Daily budget reset triggered")
    do_reset()
    schedule_daily_reset()
    {:noreply, %{state | last_warning_threshold: nil}}
  end

  # ============================================================================
  # Private Functions
  # ============================================================================

  defp add_totals(cost, requests, tokens) do
    total = &:ets.lookup_element(@table, &1, 2)
    spent = total.(:total_spent) + cost

    :ets.insert(@table, [
      {:total_spent, spent},
      {:total_requests, total.(:total_requests) + requests},
      {:total_tokens, total.(:total_tokens) + tokens}
    ])

    spent
  end

  defp add_backend_stats(backend, cost, requests, tokens) do
    key = {:backend, backend}

    stats =
      case :ets.lookup(@table, key) do
        [{^key, stats}] -> stats
        [] -> %{requests: 0, tokens: 0, cost: 0.0}
      end

    :ets.insert(
      @table,
      {key,
       %{
         requests: stats.requests + requests,
         tokens: stats.tokens + tokens,
         cost: stats.cost + cost
       }}
    )
  end

  defp usage_cost(backend, model, input_tokens, output_tokens, metadata) do
    with true <- is_integer(input_tokens) and input_tokens >= 0,
         true <- is_integer(output_tokens) and output_tokens >= 0 do
      case Map.fetch(metadata, :cost_usd) do
        :error ->
          {:ok, calculate_cost(backend, model, input_tokens, output_tokens)}

        {:ok, cost} when is_integer(cost) and cost >= 0 and cost <= @max_event_cost_usd ->
          {:ok, cost * 1.0}

        {:ok, cost}
        when is_float(cost) and cost >= 0.0 and cost < @max_event_cost_usd and cost == cost ->
          {:ok, cost}

        _ ->
          {:error, :malformed_cost}
      end
    else
      _ -> {:error, :malformed_usage}
    end
  end

  defp remember_event_id(nil), do: true

  defp remember_event_id(event_id)
       when is_binary(event_id) and byte_size(event_id) > 0 and
              byte_size(event_id) <= @max_event_id_bytes do
    key = {:usage_event, event_id}

    if :ets.insert_new(@table, {key, true}) do
      prune_event_ids()
      true
    else
      false
    end
  end

  defp remember_event_id(_event_id), do: false

  defp prune_event_ids do
    entries = :ets.match_object(@table, {{:usage_event, :_}, :_})

    if length(entries) > @max_event_ids do
      entries
      |> Enum.take(length(entries) - @max_event_ids)
      |> Enum.each(fn {{:usage_event, event_id}, _} ->
        :ets.delete(@table, {:usage_event, event_id})
      end)
    end
  end

  defp collect_backend_stats do
    :ets.select(@table, [
      {{{:backend, :"$1"}, :"$2"}, [], [{{:"$1", :"$2"}}]}
    ])
    |> Enum.into(%{}, fn {backend, stats} ->
      {backend,
       %{
         requests: stats.requests,
         tokens: stats.tokens,
         cost: Float.round(stats.cost, 4)
       }}
    end)
  end

  defp collect_backend_stats(limit) when is_integer(limit) and limit > 0 do
    match_spec = [{{{:backend, :"$1"}, :"$2"}, [], [{{:"$1", :"$2"}}]}]

    rows =
      case :ets.select(@table, match_spec, limit + 1) do
        {rows, _continuation} -> rows
        :"$end_of_table" -> []
      end

    if length(rows) > limit do
      {:error, :malformed}
    else
      backends =
        rows
        |> Enum.into(%{}, fn {backend, stats} ->
          {backend,
           %{
             requests: stats.requests,
             tokens: stats.tokens,
             cost: Float.round(stats.cost, 4)
           }}
        end)

      {:ok, backends}
    end
  end

  defp calculate_cost(backend, model, input_tokens, output_tokens) do
    costs = get_cost_rates(backend, model)

    input_cost = input_tokens / 1_000_000 * costs.input
    output_cost = output_tokens / 1_000_000 * costs.output

    input_cost + output_cost
  end

  defp get_cost_rates(backend, model) do
    # Check config overrides first
    overrides = Application.get_env(:arbor_ai, :cost_overrides, %{})

    # Normalize model to tier atom
    tier = model_to_tier(backend, model)

    # Try specific match, then :any, then default
    cond do
      rates = Map.get(overrides, {backend, tier}) -> rates
      rates = Map.get(overrides, {backend, :any}) -> rates
      rates = Map.get(@default_costs, {backend, tier}) -> rates
      rates = Map.get(@default_costs, {backend, :any}) -> rates
      true -> %{input: 0.0, output: 0.0}
    end
  end

  defp model_to_tier(_backend, tier) when is_atom(tier), do: tier

  defp model_to_tier(backend, model) when is_binary(model) do
    model_lower = String.downcase(model)

    if String.contains?(model_lower, "-cli") do
      :cli
    else
      tier_for_backend(backend, model_lower)
    end
  end

  defp tier_for_backend(:anthropic, model) do
    cond do
      String.contains?(model, "opus") -> :opus
      String.contains?(model, "sonnet") -> :sonnet
      String.contains?(model, "haiku") -> :haiku
      true -> :any
    end
  end

  defp tier_for_backend(:openai, model) do
    cond do
      String.contains?(model, "gpt-5") -> :gpt5
      String.contains?(model, "gpt-4") -> :gpt4
      true -> :any
    end
  end

  defp tier_for_backend(:gemini, model) do
    cond do
      String.contains?(model, "pro") -> :pro
      String.contains?(model, "flash") -> :flash
      true -> :any
    end
  end

  defp tier_for_backend(_backend, _model), do: :any

  defp check_date_rollover do
    today = Date.utc_today()

    case :ets.lookup(@table, :current_date) do
      [{:current_date, ^today}] ->
        :ok

      [{:current_date, _old_date}] ->
        Logger.info("Date rollover detected, resetting budget")
        do_reset()
        :ets.insert(@table, {:current_date, today})
    end
  end

  defp do_reset do
    # Clear all backend-specific stats
    :ets.select_delete(@table, [
      {{{:backend, :_}, :_}, [], [true]}
    ])

    :ets.select_delete(@table, [
      {{{:usage_event, :_}, :_}, [], [true]}
    ])

    # Reset totals
    :ets.insert(@table, {:total_spent, 0.0})
    :ets.insert(@table, {:total_requests, 0})
    :ets.insert(@table, {:total_tokens, 0})
    :ets.insert(@table, {:current_date, Date.utc_today()})

    persist_to_store()
  end

  defp schedule_daily_reset do
    # Calculate time until next midnight UTC
    now = DateTime.utc_now()
    tomorrow = Date.add(Date.utc_today(), 1)

    midnight =
      DateTime.new!(tomorrow, ~T[00:00:00], "Etc/UTC")
      |> DateTime.to_unix(:millisecond)

    now_ms = DateTime.to_unix(now, :millisecond)
    delay = midnight - now_ms

    Process.send_after(self(), :daily_reset, delay)
    Logger.debug("Scheduled daily reset in #{div(delay, 3600_000)} hours")
  end

  defp check_budget_warnings(spent, state) do
    budget = daily_budget()
    remaining = max(0.0, budget - spent)
    percent = if budget > 0, do: remaining / budget, else: 1.0

    threshold =
      cond do
        percent <= @threshold_exhausted -> :exhausted
        percent <= @threshold_critical -> :critical
        percent <= @threshold_low -> :low
        true -> nil
      end

    # Only emit if crossing into a new threshold level
    if threshold != nil and threshold != state.last_warning_threshold do
      emit_budget_warning(budget, spent, remaining, threshold)
      %{state | last_warning_threshold: threshold}
    else
      state
    end
  end

  defp emit_budget_warning(budget, spent, remaining, threshold) do
    Logger.warning("Budget warning",
      threshold: threshold,
      daily_budget: budget,
      spent_today: spent,
      remaining: remaining
    )

    if signal_verbosity() != :quiet or threshold in [:critical, :exhausted] do
      Signals.emit(:ai, :budget_warning, %{
        daily_budget: budget,
        spent_today: Float.round(spent, 4),
        remaining: Float.round(remaining, 4),
        threshold: threshold
      })
    end
  end

  # ── BufferedStore persistence ──

  # Adds today's stored sums to what was counted since the start. Until that has worked,
  # usage is not stored: the calls since the start would replace the sums of the day.
  defp restore(%{restored?: true} = state), do: state

  defp restore(state) do
    today = Date.to_iso8601(Date.utc_today())

    with {:ok, %{"date" => ^today} = summary} <- read_stored("budget:summary"),
         {:ok, backends} <- read_stored_backends() do
      add_totals(number(summary["spent"]), number(summary["requests"]), number(summary["tokens"]))

      for {backend, stats} <- backends do
        add_backend_stats(
          backend,
          number(stats["cost"]),
          number(stats["requests"]),
          number(stats["tokens"])
        )
      end

      Logger.info("Loaded budget state from BufferedStore")
      %{state | restored?: true}
    else
      {:ok, _nothing_from_today} -> %{state | restored?: true}
      {:error, _reason} -> state
    end
  end

  defp read_stored_backends do
    with {:ok, keys} <- Core.list(@store_name, BufferedStore) do
      Enum.reduce_while(keys, {:ok, []}, &read_stored_backend/2)
    end
  catch
    _, _ -> {:error, :store_unavailable}
  end

  defp read_stored_backend("budget:backend:" <> name = key, {:ok, backends}) do
    case read_stored(key) do
      {:ok, stats} -> {:cont, {:ok, [{String.to_existing_atom(name), stats} | backends]}}
      {:error, _reason} = error -> {:halt, error}
    end
  rescue
    # No backend of this name exists any more.
    ArgumentError -> {:cont, {:ok, backends}}
  end

  defp read_stored_backend(_other_key, acc), do: {:cont, acc}

  defp read_stored(key) do
    case Core.get(@store_name, BufferedStore, key) do
      {:ok, %{data: %{} = data}} -> {:ok, data}
      {:error, reason} when reason != :not_found -> {:error, reason}
      _nothing_usable -> {:ok, %{}}
    end
  catch
    _, _ -> {:error, :store_unavailable}
  end

  defp number(value) when is_number(value), do: value
  defp number(_value), do: 0

  defp persist_to_store do
    [{:total_spent, spent}] = :ets.lookup(@table, :total_spent)
    [{:total_requests, requests}] = :ets.lookup(@table, :total_requests)
    [{:total_tokens, tokens}] = :ets.lookup(@table, :total_tokens)

    summary = %{
      "date" => Date.to_iso8601(Date.utc_today()),
      "spent" => spent,
      "requests" => requests,
      "tokens" => tokens
    }

    record = Record.new("budget:summary", summary)
    Core.put(@store_name, BufferedStore, "budget:summary", record)

    # Persist per-backend stats
    collect_backend_stats()
    |> Enum.each(fn {backend, stats} ->
      key = "budget:backend:#{backend}"
      data = %{"requests" => stats.requests, "tokens" => stats.tokens, "cost" => stats.cost}
      Core.put(@store_name, BufferedStore, key, Record.new(key, data))
    end)
  catch
    _, _ -> :ok
  end

  defp default_status do
    %{
      daily_budget: daily_budget(),
      spent_today: 0.0,
      remaining: daily_budget(),
      percent_remaining: 1.0,
      backends: %{}
    }
  end

  # Configuration helpers

  defp daily_budget do
    Application.get_env(:arbor_ai, :daily_api_budget_usd, 10.0)
  end

  defp prefer_free_threshold do
    Application.get_env(:arbor_ai, :budget_prefer_free_threshold, 0.5)
  end

  defp signal_verbosity do
    Application.get_env(:arbor_ai, :signal_verbosity, :normal)
  end

  defp snapshot_limit(opts) do
    opts
    |> Keyword.get(:limit, 128)
    |> case do
      limit when is_integer(limit) and limit > 0 -> min(limit, 128)
      _ -> 128
    end
  end
end
