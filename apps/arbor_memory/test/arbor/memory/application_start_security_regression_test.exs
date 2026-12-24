defmodule Arbor.Memory.ApplicationStartSecurityRegressionTest do
  @moduledoc """
  Starts the application as in an installation. The other tests run without its
  children (`start_children: false`).
  """
  use ExUnit.Case, async: false

  @moduletag :integration
  # The LLM catalog alone takes several seconds to load, more on a busy machine.
  @call_timeout 180_000

  {:module, _name, binary, _result} =
    defmodule LargeStore do
      @moduledoc false
      @behaviour Arbor.Contracts.Persistence.Store

      alias Arbor.Contracts.Persistence.{Filter, Record}

      @records 10_001

      @impl true
      def durability_class(_opts), do: :node_restart

      @impl true
      def query(filter, _opts),
        do: {:ok, Filter.apply(filter, for(i <- 1..@records, do: record("other:#{i}")))}

      @impl true
      def list(_opts), do: {:ok, for(i <- 1..@records, do: "other:#{i}")}

      @impl true
      def get(_key, _opts), do: {:error, :not_found}

      @impl true
      def put(_key, _value, _opts), do: :ok

      @impl true
      def delete(_key, _opts), do: :ok

      defp record(key), do: Record.new(key, %{}, id: "memory:" <> key)
    end

  @large_store binary

  setup_all do
    %{peer: start_peer!()}
  end

  test "security regression: tables with identity limits outlive their first user", %{peer: peer} do
    for table <- [
          :arbor_self_knowledge,
          :arbor_identity_rate_limits,
          :arbor_consolidation_state
        ] do
      # Every call runs in a process of its own, like a heartbeat.
      call(peer, Arbor.Memory.IdentityConsolidator, :get_consolidation_state, ["agent_1"])
      true = call(peer, :ets, :insert, [table, {"agent_1", :kept}])
      assert [{"agent_1", :kept}] == call(peer, :ets, :lookup, [table, "agent_1"])
    end
  end

  test "security regression: the store loads completely beyond 10,000 records", %{peer: peer} do
    assert {:ok, %{status: :ready, loaded_count: 10_001}} =
             call(peer, Arbor.Persistence.BufferedStore, :hydration_status, [
               [name: :arbor_memory_durable]
             ])
  end

  defp start_peer! do
    {:ok, peer, _node} = :peer.start(%{connection: :standard_io, wait_boot: 30_000})
    on_exit(fn -> :peer.stop(peer) end)

    :ok = call(peer, :code, :add_paths, [:code.get_path(), :cache])
    {:ok, _started} = call(peer, :application, :ensure_all_started, [:elixir])

    config =
      for {app, _description, _version} <- Application.loaded_applications(),
          do: {app, Application.get_all_env(app)}

    {:module, LargeStore} =
      call(peer, :code, :load_binary, [LargeStore, ~c"large_store", @large_store])

    memory = [start_children: true, persistence_backend: LargeStore]

    for env <- [config, [arbor_memory: memory]],
        do: :ok = call(peer, Application, :put_all_env, [env, [persistent: true]])

    {:ok, _started} = call(peer, Application, :ensure_all_started, [:arbor_memory])
    peer
  end

  defp call(peer, module, function, args),
    do: :peer.call(peer, module, function, args, @call_timeout)
end
