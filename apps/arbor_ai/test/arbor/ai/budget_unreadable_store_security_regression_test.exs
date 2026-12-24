defmodule Arbor.AI.BudgetUnreadableStoreSecurityRegressionTest do
  @moduledoc """
  What was spent today has to survive a start at which the store cannot be read.
  Otherwise the next paid call replaces it, and the daily budget can be spent again.
  """
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Arbor.AI.BudgetTracker
  alias Arbor.Contracts.Persistence.Record
  alias Arbor.Persistence.BufferedStore

  @moduletag :fast

  defmodule Backend do
    @moduledoc false
    # Accepts writes at any time. Reads fail until `readable!/0`.
    @behaviour Arbor.Contracts.Persistence.Store

    def readable!, do: :ets.insert(__MODULE__, {:readable, true})

    @impl true
    def put(key, value, _opts) do
      :ets.insert(__MODULE__, {{:row, key}, value})
      :ok
    end

    @impl true
    def delete(key, _opts) do
      :ets.delete(__MODULE__, {:row, key})
      :ok
    end

    @impl true
    def get(key, _opts) do
      read(fn ->
        case :ets.lookup(__MODULE__, {:row, key}) do
          [{_key, value}] -> {:ok, value}
          [] -> {:error, :not_found}
        end
      end)
    end

    @impl true
    def list(_opts) do
      read(fn -> {:ok, List.flatten(:ets.match(__MODULE__, {{:row, :"$1"}, :_}))} end)
    end

    defp read(fun) do
      if :ets.member(__MODULE__, :readable), do: fun.(), else: {:error, :unreachable}
    end
  end

  setup do
    budget = Application.fetch_env(:arbor_ai, :daily_api_budget_usd)
    Application.put_env(:arbor_ai, :daily_api_budget_usd, 10.0)

    # The test helper starts a tracker without a store. This test needs its own.
    _ = Supervisor.terminate_child(Arbor.AI.Supervisor, BudgetTracker)

    on_exit(fn ->
      case budget do
        {:ok, value} -> Application.put_env(:arbor_ai, :daily_api_budget_usd, value)
        :error -> Application.delete_env(:arbor_ai, :daily_api_budget_usd)
      end

      _ = Supervisor.restart_child(Arbor.AI.Supervisor, BudgetTracker)
    end)

    :ets.new(Backend, [:named_table, :public])
    today = Date.to_iso8601(Date.utc_today())
    sums = %{"requests" => 3, "tokens" => 300}
    store("budget:summary", Map.merge(sums, %{"date" => today, "spent" => 9.0}))
    store("budget:backend:anthropic", Map.put(sums, "cost", 9.0))
    store("budget:backend:a_backend_that_no_longer_exists", Map.put(sums, "cost", 1.0))

    opts = [name: :arbor_ai_tracking, backend: Backend, write_mode: :async, collection: "test"]
    start_supervised!({BufferedStore, opts})
    :ok
  end

  test "security regression: a start without the store does not give the day a new budget" do
    log = capture_log(fn -> start_supervised!(BudgetTracker) end)
    spend(0.5)
    refute BudgetTracker.over_budget?()
    assert stored_spend() == 9.0

    Backend.readable!()
    spend(0.5)

    assert BudgetTracker.over_budget?()
    assert BudgetTracker.backend_spend(:anthropic) == 10.0
    assert %{requests: 5, total_tokens: 304, total_cost: 10.0} = BudgetTracker.today_stats()
    assert stored_spend() == 10.0

    # And it is read only once.
    spend(0.5)
    assert BudgetTracker.backend_spend(:anthropic) == 10.5
    assert log =~ "Today's stored spend cannot be read"
  end

  test "a start with the store counts on from today's sums" do
    Backend.readable!()
    start_supervised!(BudgetTracker)
    assert BudgetTracker.backend_spend(:anthropic) == 9.0

    spend(1.0)
    assert BudgetTracker.over_budget?()
    assert stored_spend() == 10.0
  end

  test "sums of an earlier day are not counted" do
    store("budget:summary", %{"date" => "2026-01-01", "spent" => 9.0})
    Backend.readable!()
    start_supervised!(BudgetTracker)

    spend(1.0)
    assert BudgetTracker.budget_remaining() == 9.0
    assert stored_spend() == 1.0
  end

  defp spend(cost) do
    usage = %{model: "model", input_tokens: 1, output_tokens: 1, cost_usd: cost}
    BudgetTracker.record_usage(:anthropic, usage)
    # The tracker and then the store have handled it when they answer.
    _ = BudgetTracker.budget_remaining()
    {:ok, _status} = BufferedStore.hydration_status(name: :arbor_ai_tracking)
  end

  defp store(key, data), do: Backend.put(key, Record.new(key, data), [])

  defp stored_spend do
    [{_key, record}] = :ets.lookup(Backend, {:row, "budget:summary"})
    record.data["spent"]
  end
end
