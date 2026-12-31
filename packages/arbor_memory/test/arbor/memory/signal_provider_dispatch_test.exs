defmodule Arbor.Memory.SignalProviderDispatchTest do
  use ExUnit.Case, async: false

  alias Arbor.Memory.{SignalBus, SignalProvenance}
  alias Arbor.Contracts.Security.Taint

  defmodule Recording do
    @moduledoc false
    @behaviour Arbor.Memory.Ports.SignalBus
    @behaviour Arbor.Memory.Ports.DurableProvenance

    for {name, arity} <- [
          bus_running?: 0,
          healthy?: 0,
          emit: 3,
          emit: 4,
          subscribe: 2,
          unsubscribe: 1,
          query: 1,
          recent: 1,
          interrupt: 3,
          interrupted?: 1,
          clear_interrupt: 1,
          durable_emit: 4,
          delete_agent_content: 2,
          agent_content_absent?: 2,
          bind_durable_provenance: 2,
          resolve_durable_provenance: 2
        ] do
      args = Macro.generate_arguments(arity, __MODULE__)
      @impl true
      def unquote(name)(unquote_splicing(args)) do
        Process.put(
          :provider_calls,
          Process.get(:provider_calls, []) ++ [{unquote(name), [unquote_splicing(args)]}]
        )

        case Process.get(:provider_fault) do
          :raise -> raise "configured provider"
          :exit -> exit(:configured_provider)
          :throw -> throw(:configured_provider)
          nil -> Process.get(:provider_reply)
        end
      end
    end
  end

  defmodule Partial do
    def healthy?, do: throw(:partial_provider_selected)
    def bind_durable_provenance(_, _), do: throw(:partial_provider_selected)
  end

  setup do
    previous =
      for key <- [:signal_bus_provider, :durable_provenance_provider],
          do: {key, Application.fetch_env(:arbor_memory, key)}

    on_exit(fn ->
      for {key, prior} <- previous do
        case prior do
          {:ok, value} -> Application.put_env(:arbor_memory, key, value)
          :error -> Application.delete_env(:arbor_memory, key)
        end
      end
    end)

    for {key, _} <- previous, do: Application.put_env(:arbor_memory, key, Recording)
    Process.put(:provider_calls, [])
    :ok
  end

  test "bus dispatch retains each exact arity, argument list and producer result" do
    handler = fn _ -> :ok end

    calls = [
      {:bus_running?, [], true},
      {:healthy?, [], true},
      {:emit, [:memory, :fixture, %{id: 1}], :ok},
      {:emit, [:memory, :fixture, %{id: 1}, [source: "custom:"]], :ok},
      {:subscribe, ["pattern", handler], {:ok, "subscription"}},
      {:unsubscribe, ["subscription"], :ok},
      {:query, [[source: "custom:", limit: 7]], {:ok, [%{id: "a"}]}},
      {:recent, [[limit: 8]], {:ok, [%{id: "b"}]}},
      {:interrupt, ["target", :fixture, [allow_resume: false]], :ok},
      {:interrupted?, ["target"], %{reason: :fixture}},
      {:clear_interrupt, ["target"], :ok},
      {:durable_emit, [:memory, :fixture, %{id: 1}, [stream_id: "s"]], :ok},
      {:delete_agent_content, ["agent", [timeout: 123]], :ok},
      {:agent_content_absent?, ["agent", [timeout: 456]], {:ok, false}}
    ]

    for {name, args, reply} <- calls do
      Process.put(:provider_calls, [])
      Process.put(:provider_reply, reply)
      assert apply(SignalBus, name, args) == reply
      assert Process.get(:provider_calls) == [{name, args}]
    end
  end

  test "provenance dispatch preserves input positions and fails resolution refusals closed" do
    for {name, args} <- [
          bind_durable_provenance: [%{exact: [1, 2]}, %{label: :fixture}],
          resolve_durable_provenance: [%{stored: [3, 4]}, %{payload: [5, 6]}]
        ] do
      Process.put(:provider_calls, [])
      Process.put(:provider_reply, {:error, :exact_refusal})

      expected =
        if name == :bind_durable_provenance,
          do: {:error, :exact_refusal},
          else: {:ok, Taint.invalid_durable_provenance(), :invalid_durable_provenance}

      assert apply(SignalProvenance, name, args) == expected
      assert Process.get(:provider_calls) == [{name, args}]
    end
  end

  test "each dispatch rejects removed, partial or invalid bindings before calling them" do
    for invalid <- [:absent, nil, false, "module", Partial] do
      for key <- [:signal_bus_provider, :durable_provenance_provider] do
        if invalid == :absent,
          do: Application.delete_env(:arbor_memory, key),
          else: Application.put_env(:arbor_memory, key, invalid)
      end

      refute SignalBus.healthy?()
      refute SignalBus.bus_running?()
      assert SignalBus.emit(:memory, :fixture, %{}) == {:error, :signals_not_available}
      assert SignalBus.delete_agent_content("agent", []) == {:error, :signals_not_available}
      assert SignalBus.agent_content_absent?("agent", []) == {:error, :signals_not_available}

      assert SignalProvenance.bind_durable_provenance(%{}, %{}) ==
               {:error, :invalid_durable_provenance_provider}

      assert SignalProvenance.resolve_durable_provenance(:missing, %{}) ==
               {:ok, Taint.invalid_durable_provenance(), :invalid_durable_provenance}

      assert Process.get(:provider_calls) == []
    end

    Application.put_env(:arbor_memory, :signal_bus_provider, Recording)
    Process.put(:provider_reply, :ok)
    assert SignalBus.emit(:memory, :fixture, %{}) == :ok
    assert Process.get(:provider_calls) == [{:emit, [:memory, :fixture, %{}]}]
  end

  test "valid provenance passes unchanged and malformed replies use the existing absorbing fallback" do
    taint = %Taint{level: :untrusted, source: "fixture"}

    for status <- [:verified, :legacy_unlabeled, :invalid_durable_provenance] do
      Process.put(:provider_reply, {:ok, taint, status})
      assert SignalProvenance.resolve_durable_provenance(:missing, %{}) == {:ok, taint, status}
    end

    for malformed <- [
          :invalid,
          nil,
          {:error, :unavailable},
          {:ok, %{}, :verified},
          {:ok, taint, :unknown_status}
        ] do
      Process.put(:provider_reply, malformed)

      assert SignalProvenance.resolve_durable_provenance(:missing, %{}) ==
               {:ok, Taint.invalid_durable_provenance(), :invalid_durable_provenance}
    end
  end

  test "configured callback exceptions keep their existing outer handling opportunity" do
    for {module, name, args} <- [
          {SignalBus, :emit, [:memory, :fixture, %{}]},
          {SignalProvenance, :bind_durable_provenance, [%{}, %{}]},
          {SignalProvenance, :resolve_durable_provenance, [:missing, %{}]}
        ] do
      Process.put(:provider_fault, :raise)
      assert_raise RuntimeError, "configured provider", fn -> apply(module, name, args) end
      Process.put(:provider_fault, :exit)
      assert catch_exit(apply(module, name, args)) == :configured_provider
      Process.put(:provider_fault, :throw)
      assert catch_throw(apply(module, name, args)) == :configured_provider
    end
  end
end
