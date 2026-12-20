defmodule Arbor.Persistence.Contracts.VectorRequestTest do
  use ExUnit.Case, async: true

  alias Arbor.Contracts.Persistence.{VectorOperation, VectorRecord}
  alias Arbor.Persistence.Contracts.VectorRequest

  @agent "agent_alpha"
  @other_agent "agent_beta"
  @namespace "goals"
  @source_key "goal_1"

  test "mutation admits an exact operation after agent and tenant validation" do
    operation = operation!()

    assert {:ok, ^operation} = VectorRequest.mutation(@agent, operation, [])
    assert {:error, :invalid_request} = VectorRequest.mutation("", operation, [])
    assert {:error, :invalid_request} = VectorRequest.mutation(@agent, %{kind: :insert}, [])
    assert {:error, :tenant_mismatch} = VectorRequest.mutation(@other_agent, operation, [])

    # Tenant validation precedes the closed, empty option grammar.
    assert {:error, :tenant_mismatch} =
             VectorRequest.mutation(@other_agent, operation, unexpected: true)

    assert {:error, :invalid_request} =
             VectorRequest.mutation(@agent, operation, unexpected: true)

    assert {:error, :invalid_request} =
             VectorRequest.mutation(@agent, operation, [{:noop, true} | :improper])
  end

  test "fetch validates identity before options and normalizes tombstone policy" do
    identity = {@agent, @namespace, @source_key}

    assert {:ok, ^identity, [include_tombstone: false]} =
             VectorRequest.fetch(@agent, @namespace, @source_key, [])

    assert {:ok, ^identity, [include_tombstone: true]} =
             VectorRequest.fetch(@agent, @namespace, @source_key, include_tombstone: true)

    assert {:error, :invalid_request} =
             VectorRequest.fetch(@agent, "", @source_key, include_tombstone: true)

    for opts <- [
          [include_tombstone: nil],
          [include_tombstone: true, include_tombstone: false],
          [include_tombstone: false, extra: true],
          [{:include_tombstone, true} | :improper]
        ] do
      assert {:error, :invalid_request} =
               VectorRequest.fetch(@agent, @namespace, @source_key, opts)
    end
  end

  test "list keeps the closed option grammar, defaults, and bounds" do
    assert {:ok,
            [
              category: nil,
              source_namespace: nil,
              include_tombstones: false,
              limit: 100
            ]} = VectorRequest.list(@agent, [])

    assert {:ok,
            [
              category: "goal",
              source_namespace: @namespace,
              include_tombstones: true,
              limit: 1_000
            ]} =
             VectorRequest.list(@agent,
               category: "goal",
               source_namespace: @namespace,
               include_tombstones: true,
               limit: 1_000
             )

    for opts <- [
          [limit: 0],
          [limit: 1_001],
          [include_tombstones: nil],
          [category: " "],
          [limit: 10, limit: 20],
          [{:limit, 2} | :improper]
        ] do
      assert {:error, :invalid_request} = VectorRequest.list(@agent, opts)
    end

    assert {:error, :invalid_request} = VectorRequest.list("", limit: 1)
  end

  test "search normalizes the query and descriptor in the historical order" do
    query = vector()
    opts = search_opts()

    assert {:ok, ^query,
            [
              model_id: "provider/model-v1",
              dimensions: 768,
              encoding: :ieee754_float32_be_v1,
              category: "goal",
              source_namespace: nil,
              threshold: nil,
              limit: 20
            ]} = VectorRequest.search(@agent, query, opts)

    assert {:ok, ^query, normalized} =
             VectorRequest.search(@agent, query, opts ++ [threshold: 0.5, limit: 1_000])

    assert normalized[:threshold] == 0.5
    assert normalized[:limit] == 1_000

    assert {:ok, ^query, categoryless} =
             VectorRequest.search(@agent, query, Keyword.delete(opts, :category))

    assert categoryless[:category] == nil

    assert {:ok, ^query, explicit_nil_category} =
             VectorRequest.search(@agent, query, Keyword.put(opts, :category, nil))

    assert explicit_nil_category[:category] == nil

    assert {:error, :invalid_request} =
             VectorRequest.search(
               @agent,
               query,
               Keyword.delete(opts, :category),
               :require_non_nil_category
             )

    assert {:error, :invalid_request} =
             VectorRequest.search(
               @agent,
               query,
               Keyword.put(opts, :category, nil),
               :require_non_nil_category
             )

    assert {:error, :invalid_request} =
             VectorRequest.search(@agent, query, opts, :unknown_category_mode)

    assert {:error, :invalid_request} = VectorRequest.search(@agent, [0.0], opts)
    assert {:error, :invalid_request} = VectorRequest.search(@agent, query, limit: 0)

    assert {:error, :invalid_request} =
             VectorRequest.search(@agent, query, opts ++ [limit: 2, limit: 3])

    assert {:error, :invalid_request} =
             VectorRequest.search(@agent, query, [{:model_id, "provider/model-v1"} | :improper])
  end

  test "search rejects a huge noisy option prefix before walking it" do
    oversized_opts = List.duplicate({:noise, 0}, 250_000) ++ search_opts()
    {:reductions, before} = Process.info(self(), :reductions)

    assert {:error, :invalid_request} = VectorRequest.search(@agent, vector(), oversized_opts)

    {:reductions, after_rejection} = Process.info(self(), :reductions)

    assert after_rejection - before < 100_000
  end

  test "destroy validates the agent and admits only empty options" do
    assert :ok = VectorRequest.destroy(@agent, [])

    for agent <- [nil, "", "   ", String.duplicate("a", 257)] do
      assert {:error, :invalid_request} = VectorRequest.destroy(agent, [])
    end

    for opts <- [[bad: true], [{:bad, true} | :improper], %{bad: true}] do
      assert {:error, :invalid_request} = VectorRequest.destroy(@agent, opts)
    end
  end

  defp search_opts do
    [
      model_id: "provider/model-v1",
      dimensions: VectorRecord.dimensions(),
      encoding: VectorRecord.encoding(),
      category: "goal"
    ]
  end

  defp operation! do
    payload = %{"content" => "remember this"}
    vector = vector()
    {:ok, payload_digest} = VectorRecord.payload_digest(payload)
    {:ok, vector_digest} = VectorRecord.vector_digest(vector)

    {:ok, record} =
      VectorRecord.new(%{
        id: "vec_row_1",
        agent_id: @agent,
        source_namespace: @namespace,
        source_key: @source_key,
        payload: payload,
        vector: vector,
        payload_digest: payload_digest,
        vector_digest: vector_digest,
        model_id: "provider/model-v1",
        dimensions: VectorRecord.dimensions(),
        encoding: VectorRecord.encoding(),
        category: "goal",
        generation: 0,
        revision: 0,
        tombstone: false
      })

    {:ok, operation} =
      VectorOperation.new(%{
        kind: :insert,
        record: record,
        expected_generation: nil,
        expected_revision: nil
      })

    operation
  end

  defp vector, do: List.duplicate(0.25, VectorRecord.dimensions())
end
