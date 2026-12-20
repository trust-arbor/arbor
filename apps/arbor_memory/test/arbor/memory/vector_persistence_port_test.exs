defmodule Arbor.Memory.VectorPersistencePortTest do
  use ExUnit.Case, async: false

  alias Arbor.Contracts.Persistence.{VectorMatch, VectorOperation, VectorReceipt, VectorRecord}
  alias Arbor.Contracts.Security.Taint
  alias Arbor.Memory.Embedding

  @moduletag :fast

  defmodule SpyProvider do
    @moduledoc false

    def execute_vector_operation(agent_id, operation, opts),
      do: reply(:execute_vector_operation, [agent_id, operation, opts], {:error, :conflict})

    def reconcile_vector_operation(agent_id, operation, opts),
      do:
        reply(:reconcile_vector_operation, [agent_id, operation, opts], {:error, :indeterminate})

    def fetch_vector_record(agent_id, namespace, key, opts),
      do: reply(:fetch_vector_record, [agent_id, namespace, key, opts], {:error, :not_found})

    def list_vector_records(agent_id, opts),
      do: reply(:list_vector_records, [agent_id, opts], {:error, :closed})

    def search_vector_records(agent_id, vector, opts),
      do: reply(:search_vector_records, [agent_id, vector, opts], {:error, :closed})

    def destroy_vector_agent(agent_id, opts),
      do: reply(:destroy_vector_agent, [agent_id, opts], {:error, :indeterminate})

    defp reply(operation, args, result) do
      send(
        Application.fetch_env!(:arbor_memory, :vector_provider_test_observer),
        {:vector_provider_called, operation, args}
      )

      case Process.get({__MODULE__, operation}, result) do
        {:raise, message} -> raise message
        {:exit, reason} -> exit(reason)
        {:throw, reason} -> throw(reason)
        response -> response
      end
    end
  end

  defmodule PartialProvider do
    @moduledoc false

    def list_vector_records(_agent_id, _opts), do: {:error, :closed}
  end

  defmodule ForeignScopeBackend do
    @moduledoc false

    def fetch(identity, opts) do
      send(
        Application.fetch_env!(:arbor_memory, :vector_provider_test_observer),
        {:host_backend_fetch, identity, opts}
      )

      Process.get({__MODULE__, :reply})
    end
  end

  setup do
    keys = [:vector_persistence_provider, :vector_provider_test_observer]
    previous = Map.new(keys, &{&1, Application.fetch_env(:arbor_memory, &1)})

    on_exit(fn ->
      for {key, value} <- previous do
        case value do
          {:ok, original} -> Application.put_env(:arbor_memory, key, original)
          :error -> Application.delete_env(:arbor_memory, key)
        end
      end
    end)

    Application.put_env(:arbor_memory, :vector_persistence_provider, SpyProvider)
    Application.put_env(:arbor_memory, :vector_provider_test_observer, self())
    {:ok, product_provider: Map.fetch!(previous, :vector_persistence_provider)}
  end

  test "execute sends the exact verified operation and options to the host provider" do
    agent_id = "agent_vector_port_execute"
    {:ok, operation, _view} = Embedding.encode_strict_operation(input(agent_id))

    assert {:error, :conflict} = Embedding.execute_strict(agent_id, operation, [])

    assert_receive {:vector_provider_called, :execute_vector_operation,
                    [^agent_id, ^operation, []]}

    refute_receive {:vector_provider_called, _, _}
  end

  test "reconcile preserves the exact raw operation at the host provider" do
    agent_id = "agent_vector_port_reconcile"
    {:ok, operation, _view} = Embedding.encode_strict_operation(input(agent_id))

    assert {:error, :indeterminate} = Embedding.reconcile_strict(agent_id, operation, [])

    assert_receive {:vector_provider_called, :reconcile_vector_operation,
                    [^agent_id, ^operation, []]}

    refute_receive {:vector_provider_called, _, _}
  end

  test "fetch forwards the exact logical identity and options" do
    agent_id = "agent_vector_port_fetch"
    opts = [include_tombstone: true]

    assert {:error, :not_found} = Embedding.fetch_strict(agent_id, "memory", "row-1", opts)

    assert_receive {:vector_provider_called, :fetch_vector_record,
                    [^agent_id, "memory", "row-1", ^opts]}

    refute_receive {:vector_provider_called, _, _}
  end

  test "list forwards the exact filters and limit" do
    agent_id = "agent_vector_port_list"
    opts = [category: "fact", limit: 2]

    assert {:error, :closed} = Embedding.list_strict(agent_id, opts)
    assert_receive {:vector_provider_called, :list_vector_records, [^agent_id, ^opts]}
    refute_receive {:vector_provider_called, _, _}
  end

  test "search forwards the exact query and descriptor" do
    agent_id = "agent_vector_port_search"
    vector = unit_vector()

    opts = [
      model_id: "provider/model-v1",
      dimensions: VectorRecord.dimensions(),
      encoding: VectorRecord.encoding(),
      category: "fact",
      limit: 2
    ]

    assert {:error, :closed} = Embedding.search_strict(agent_id, vector, opts)
    assert_receive {:vector_provider_called, :search_vector_records, [^agent_id, ^vector, ^opts]}
    refute_receive {:vector_provider_called, _, _}
  end

  test "destroy forwards the exact agent and options, including the provider result" do
    agent_id = "agent_vector_port_destroy"

    assert {:error, :indeterminate} = Embedding.destroy_strict(agent_id, [])
    assert_receive {:vector_provider_called, :destroy_vector_agent, [^agent_id, []]}
    refute_receive {:vector_provider_called, _, _}
  end

  test "execute returns a valid receipt from the selected provider" do
    agent_id = "agent_vector_port_receipt"
    {:ok, operation, _view} = Embedding.encode_strict_operation(input(agent_id))
    result_record = %{operation.record | generation: 1, revision: 1}
    {:ok, receipt} = VectorReceipt.new(%{operation: operation, record: result_record})
    respond(:execute_vector_operation, {:ok, receipt})

    assert {:ok, ^receipt} = Embedding.execute_strict(agent_id, operation, [])

    assert_receive {:vector_provider_called, :execute_vector_operation,
                    [^agent_id, ^operation, []]}

    refute_receive {:vector_provider_called, _, _}
  end

  test "reconcile preserves an absent result from the selected provider" do
    agent_id = "agent_vector_port_absent_receipt"
    {:ok, operation, _view} = Embedding.encode_strict_operation(input(agent_id))
    respond(:reconcile_vector_operation, {:ok, :absent})

    assert {:ok, :absent} = Embedding.reconcile_strict(agent_id, operation, [])

    assert_receive {:vector_provider_called, :reconcile_vector_operation,
                    [^agent_id, ^operation, []]}

    refute_receive {:vector_provider_called, _, _}
  end

  test "fetch decodes a valid record from the selected provider" do
    agent_id = "agent_vector_port_fetch_view"
    {:ok, operation, view} = Embedding.encode_strict_operation(input(agent_id))
    respond(:fetch_vector_record, {:ok, operation.record})

    assert {:ok, ^view} = Embedding.fetch_strict(agent_id, "memory", "row-1", [])

    assert_receive {:vector_provider_called, :fetch_vector_record,
                    [^agent_id, "memory", "row-1", []]}

    refute_receive {:vector_provider_called, _, _}
  end

  test "list decodes all valid records from the selected provider" do
    agent_id = "agent_vector_port_list_view"
    {:ok, operation, view} = Embedding.encode_strict_operation(input(agent_id))
    respond(:list_vector_records, {:ok, [operation.record]})

    assert {:ok, [^view]} = Embedding.list_strict(agent_id, [])
    assert_receive {:vector_provider_called, :list_vector_records, [^agent_id, []]}
    refute_receive {:vector_provider_called, _, _}
  end

  test "search decodes all valid matches from the selected provider" do
    agent_id = "agent_vector_port_search_view"
    {:ok, operation, view} = Embedding.encode_strict_operation(input(agent_id))
    {:ok, match} = VectorMatch.new(%{record: operation.record, similarity: 0.5})
    respond(:search_vector_records, {:ok, [match]})

    vector = unit_vector()

    opts = [
      model_id: operation.record.model_id,
      dimensions: VectorRecord.dimensions(),
      encoding: VectorRecord.encoding(),
      category: "fact"
    ]

    assert {:ok, [%{match: ^view, similarity: 0.5}]} =
             Embedding.search_strict(agent_id, vector, opts)

    assert_receive {:vector_provider_called, :search_vector_records, [^agent_id, ^vector, ^opts]}
    refute_receive {:vector_provider_called, _, _}
  end

  test "destroy succeeds only after the selected provider returns ok" do
    agent_id = "agent_vector_port_destroy_ok"
    respond(:destroy_vector_agent, :ok)

    assert :ok = Embedding.destroy_strict(agent_id, [])
    assert_receive {:vector_provider_called, :destroy_vector_agent, [^agent_id, []]}
    refute_receive {:vector_provider_called, _, _}
  end

  test "invalid input is rejected before calling a configured provider" do
    agent_id = "agent_vector_port_invalid"
    {:ok, operation, _view} = Embedding.encode_strict_operation(input(agent_id))

    assert {:error, :tenant_mismatch} =
             Embedding.execute_strict("other_agent", operation, [])

    assert {:error, :tenant_mismatch} =
             Embedding.reconcile_strict("other_agent", operation, [])

    assert {:error, :invalid_request} =
             Embedding.execute_strict(agent_id, operation, caller_metadata: %{})

    assert {:error, :invalid_request} = Embedding.fetch_strict(agent_id, "", "row-1", [])
    assert {:error, :invalid_request} = Embedding.list_strict(agent_id, limit: 0)

    assert {:error, :invalid_request} =
             Embedding.search_strict(agent_id, [0.0],
               model_id: "provider/model-v1",
               dimensions: VectorRecord.dimensions(),
               encoding: VectorRecord.encoding()
             )

    assert {:error, :invalid_request} = Embedding.destroy_strict(agent_id, bogus: true)
    refute_receive {:vector_provider_called, _, _}
  end

  test "all six valid requests are unsupported when the provider is absent" do
    Application.delete_env(:arbor_memory, :vector_persistence_provider)
    agent_id = "agent_vector_port_absent"
    {:ok, operation, _view} = Embedding.encode_strict_operation(input(agent_id))

    assert {:error, :unsupported} = Embedding.execute_strict(agent_id, operation, [])
    assert {:error, :unsupported} = Embedding.reconcile_strict(agent_id, operation, [])
    assert {:error, :unsupported} = Embedding.fetch_strict(agent_id, "memory", "row-1", [])
    assert {:error, :unsupported} = Embedding.list_strict(agent_id, [])

    assert {:error, :unsupported} =
             Embedding.search_strict(agent_id, unit_vector(), search_opts())

    assert {:error, :unsupported} = Embedding.destroy_strict(agent_id, [])
    refute_receive {:vector_provider_called, _, _}
  end

  test "all six invalid requests fail before checking the absent provider" do
    Application.delete_env(:arbor_memory, :vector_persistence_provider)
    agent_id = "agent_vector_port_absent_invalid"
    {:ok, operation, _view} = Embedding.encode_strict_operation(input(agent_id))

    assert {:error, :tenant_mismatch} =
             Embedding.execute_strict("other_agent", operation, [])

    assert {:error, :tenant_mismatch} =
             Embedding.reconcile_strict("other_agent", operation, [])

    assert {:error, :invalid_request} = Embedding.fetch_strict(agent_id, "", "row-1", [])
    assert {:error, :invalid_request} = Embedding.list_strict(agent_id, limit: 0)

    assert {:error, :invalid_request} =
             Embedding.search_strict(agent_id, [0.0], search_opts())

    assert {:error, :invalid_request} = Embedding.destroy_strict(agent_id, bogus: true)
    refute_receive {:vector_provider_called, _, _}
  end

  test "explicit nil is an invalid configured provider for all six routes" do
    Application.put_env(:arbor_memory, :vector_persistence_provider, nil)
    agent_id = "agent_vector_port_nil"
    {:ok, operation, _view} = Embedding.encode_strict_operation(input(agent_id))

    assert {:error, :backend_failure} = Embedding.execute_strict(agent_id, operation, [])
    assert {:error, :backend_failure} = Embedding.reconcile_strict(agent_id, operation, [])
    assert {:error, :backend_failure} = Embedding.fetch_strict(agent_id, "memory", "row-1", [])
    assert {:error, :backend_failure} = Embedding.list_strict(agent_id, [])

    assert {:error, :backend_failure} =
             Embedding.search_strict(agent_id, unit_vector(), search_opts())

    assert {:error, :backend_failure} = Embedding.destroy_strict(agent_id, [])
    refute_receive {:vector_provider_called, _, _}
  end

  test "unloaded or incomplete configured modules fail closed for the requested callback" do
    Application.put_env(
      :arbor_memory,
      :vector_persistence_provider,
      Arbor.Memory.MissingVectorPersistenceProvider
    )

    assert {:error, :backend_failure} = Embedding.destroy_strict("agent_vector_port_missing", [])

    Application.put_env(:arbor_memory, :vector_persistence_provider, PartialProvider)
    assert {:error, :backend_failure} = Embedding.destroy_strict("agent_vector_port_partial", [])
    assert {:error, :closed} = Embedding.list_strict("agent_vector_port_partial", [])
    refute_receive {:vector_provider_called, _, _}
  end

  test "product binding retains Persistence Host scope enforcement", %{
    product_provider: product_provider
  } do
    assert product_provider == {:ok, Arbor.Persistence}
    Application.put_env(:arbor_memory, :vector_persistence_provider, Arbor.Persistence)

    previous_backend =
      Application.fetch_env(:arbor_persistence_host, :vector_store_backend)

    on_exit(fn ->
      case previous_backend do
        {:ok, backend} ->
          Application.put_env(:arbor_persistence_host, :vector_store_backend, backend)

        :error ->
          Application.delete_env(:arbor_persistence_host, :vector_store_backend)
      end
    end)

    Application.put_env(:arbor_persistence_host, :vector_store_backend, ForeignScopeBackend)

    agent_id = "agent_vector_port_product"

    {:ok, foreign_operation, _view} =
      Embedding.encode_strict_operation(input("other_agent"))

    assert {:error, :tenant_mismatch} =
             Embedding.execute_strict(agent_id, foreign_operation, [])

    refute_receive {:host_backend_fetch, _, _}

    Process.put({ForeignScopeBackend, :reply}, {:ok, foreign_operation.record})

    result = Embedding.fetch_strict(agent_id, "memory", "row-1", [])

    assert_receive {:host_backend_fetch, {^agent_id, "memory", "row-1"},
                    [include_tombstone: false]}

    assert {:error, :invalid_backend_result} = result
    refute_receive {:host_backend_fetch, _, _}
  end

  test "unverified raw operations are rejected before consulting the provider" do
    agent_id = "agent_vector_port_provenance"
    {:ok, operation, _view} = Embedding.encode_strict_operation(input(agent_id))

    {:ok, hostile_record} =
      operation.record
      |> Map.from_struct()
      |> Map.put(:model_id, "other/model-v1")
      |> VectorRecord.new()

    {:ok, hostile_operation} =
      VectorOperation.new(%{
        kind: :insert,
        record: hostile_record,
        expected_generation: nil,
        expected_revision: nil
      })

    assert {:error, :unverified_strict_provenance} =
             Embedding.execute_strict(agent_id, hostile_operation, [])

    assert {:error, :unverified_strict_provenance} =
             Embedding.reconcile_strict(agent_id, hostile_operation, [])

    refute_receive {:vector_provider_called, _, _}
  end

  test "malformed successful replies from all six callbacks fail closed" do
    agent_id = "agent_vector_port_malformed"
    {:ok, operation, _view} = Embedding.encode_strict_operation(input(agent_id))

    calls = [
      {:execute_vector_operation, fn -> Embedding.execute_strict(agent_id, operation, []) end},
      {:reconcile_vector_operation,
       fn -> Embedding.reconcile_strict(agent_id, operation, []) end},
      {:fetch_vector_record, fn -> Embedding.fetch_strict(agent_id, "memory", "row-1", []) end},
      {:list_vector_records, fn -> Embedding.list_strict(agent_id, []) end},
      {:search_vector_records,
       fn -> Embedding.search_strict(agent_id, unit_vector(), search_opts()) end},
      {:destroy_vector_agent, fn -> Embedding.destroy_strict(agent_id, []) end}
    ]

    for {callback, invoke} <- calls do
      respond(callback, {:ok, :malformed})
      assert {:error, :invalid_backend_result} = invoke.()
      assert_receive {:vector_provider_called, ^callback, _args}
      refute_receive {:vector_provider_called, _, _}
    end
  end

  test "the six routes preserve a validated host facade failure" do
    agent_id = "agent_vector_port_host_failure"
    {:ok, operation, _view} = Embedding.encode_strict_operation(input(agent_id))

    calls = [
      {:execute_vector_operation, fn -> Embedding.execute_strict(agent_id, operation, []) end},
      {:reconcile_vector_operation,
       fn -> Embedding.reconcile_strict(agent_id, operation, []) end},
      {:fetch_vector_record, fn -> Embedding.fetch_strict(agent_id, "memory", "row-1", []) end},
      {:list_vector_records, fn -> Embedding.list_strict(agent_id, []) end},
      {:search_vector_records,
       fn -> Embedding.search_strict(agent_id, unit_vector(), search_opts()) end},
      {:destroy_vector_agent, fn -> Embedding.destroy_strict(agent_id, []) end}
    ]

    for {callback, invoke} <- calls do
      respond(callback, {:error, :invalid_backend_result})
      assert {:error, :invalid_backend_result} = invoke.()
      assert_receive {:vector_provider_called, ^callback, _args}
      refute_receive {:vector_provider_called, _, _}
    end

    respond(:fetch_vector_record, {:error, :tenant_mismatch})

    assert {:error, :backend_failure} =
             Embedding.fetch_strict(agent_id, "memory", "row-1", [])

    assert_receive {:vector_provider_called, :fetch_vector_record, _args}
    refute_receive {:vector_provider_called, _, _}
  end

  test "improper collections fail without returning a partial read" do
    agent_id = "agent_vector_port_improper"
    {:ok, operation, _view} = Embedding.encode_strict_operation(input(agent_id))
    {:ok, match} = VectorMatch.new(%{record: operation.record, similarity: 0.5})

    respond(:list_vector_records, {:ok, [operation.record | :improper]})
    assert {:error, :invalid_backend_result} = Embedding.list_strict(agent_id, [])
    assert_receive {:vector_provider_called, :list_vector_records, [^agent_id, []]}
    refute_receive {:vector_provider_called, _, _}

    respond(:search_vector_records, {:ok, [match | :improper]})

    assert {:error, :invalid_backend_result} =
             Embedding.search_strict(agent_id, unit_vector(), search_opts())

    assert_receive {:vector_provider_called, :search_vector_records, _args}
    refute_receive {:vector_provider_called, _, _}
  end

  test "oversized collections or malformed members fail the whole read" do
    agent_id = "agent_vector_port_collection"
    {:ok, operation, _view} = Embedding.encode_strict_operation(input(agent_id))
    respond(:list_vector_records, {:ok, [operation.record, operation.record]})

    assert {:error, :invalid_backend_result} = Embedding.list_strict(agent_id, limit: 1)
    assert_receive {:vector_provider_called, :list_vector_records, _args}
    refute_receive {:vector_provider_called, _, _}

    respond(:list_vector_records, {:ok, [operation.record, :malformed]})
    assert {:error, :invalid_backend_result} = Embedding.list_strict(agent_id, [])
    assert_receive {:vector_provider_called, :list_vector_records, _args}
    refute_receive {:vector_provider_called, _, _}

    {:ok, match} = VectorMatch.new(%{record: operation.record, similarity: 0.5})
    respond(:search_vector_records, {:ok, [match, match]})

    assert {:error, :invalid_backend_result} =
             Embedding.search_strict(agent_id, unit_vector(), search_opts() ++ [limit: 1])

    assert_receive {:vector_provider_called, :search_vector_records, _args}
    refute_receive {:vector_provider_called, _, _}

    respond(:search_vector_records, {:ok, [match, :malformed]})

    assert {:error, :invalid_backend_result} =
             Embedding.search_strict(agent_id, unit_vector(), search_opts())

    assert_receive {:vector_provider_called, :search_vector_records, _args}
    refute_receive {:vector_provider_called, _, _}
  end

  test "unknown provider errors and raised, exited, or thrown failures are backend failures" do
    agent_id = "agent_vector_port_failure"
    {:ok, operation, _view} = Embedding.encode_strict_operation(input(agent_id))
    respond(:fetch_vector_record, {:error, {:database, "private detail"}})

    assert {:error, :backend_failure} =
             Embedding.fetch_strict(agent_id, "memory", "row-1", [])

    assert_receive {:vector_provider_called, :fetch_vector_record, _args}
    refute_receive {:vector_provider_called, _, _}

    respond(:execute_vector_operation, {:raise, "provider blew up"})
    assert {:error, :backend_failure} = Embedding.execute_strict(agent_id, operation, [])
    assert_receive {:vector_provider_called, :execute_vector_operation, _args}
    refute_receive {:vector_provider_called, _, _}

    respond(:list_vector_records, {:exit, :provider_exit})
    assert {:error, :backend_failure} = Embedding.list_strict(agent_id, [])
    assert_receive {:vector_provider_called, :list_vector_records, _args}
    refute_receive {:vector_provider_called, _, _}

    respond(:destroy_vector_agent, {:throw, :provider_throw})
    assert {:error, :backend_failure} = Embedding.destroy_strict(agent_id, [])
    assert_receive {:vector_provider_called, :destroy_vector_agent, _args}
    refute_receive {:vector_provider_called, _, _}
  end

  defp input(agent_id) do
    %{
      kind: :insert,
      id: "row-1",
      agent_id: agent_id,
      source_namespace: "memory",
      source_key: "row-1",
      payload: %{"content" => "vector port fixture"},
      vector: unit_vector(),
      category: "fact",
      generation: 0,
      revision: 0,
      tombstone: false,
      expected_generation: nil,
      expected_revision: nil,
      model_evidence: {:provider_model, "provider", "model-v1"},
      taint: %Taint{
        level: :trusted,
        sensitivity: :internal,
        sanitizations: 0,
        confidence: :verified,
        source: "vector_port_test",
        chain: []
      }
    }
  end

  defp unit_vector, do: [1.0 | List.duplicate(0.0, VectorRecord.dimensions() - 1)]

  defp search_opts do
    [
      model_id: "provider/model-v1",
      dimensions: VectorRecord.dimensions(),
      encoding: VectorRecord.encoding(),
      category: "fact"
    ]
  end

  defp respond(operation, result), do: Process.put({SpyProvider, operation}, result)
end
