defmodule Arbor.Memory.LegacyEmbeddingPersistencePortTest do
  use ExUnit.Case, async: false

  alias Arbor.Memory.{Embedding, IndexOps, LegacyEmbeddingProvider}

  @moduletag :fast

  defmodule SpyProvider do
    @moduledoc false

    @callbacks [
      validate_legacy_embedding: 4,
      store_legacy_embedding: 4,
      search_legacy_embeddings: 3,
      delete_legacy_embedding: 2,
      count_legacy_embeddings: 1,
      legacy_embedding_stats: 1,
      store_legacy_embedding_batch: 2,
      store_legacy_embedding_batch_with_ids: 2,
      fetch_legacy_embedding: 2,
      delete_all_legacy_embeddings: 1
    ]

    for {callback, arity} <- @callbacks do
      args = Macro.generate_arguments(arity, __MODULE__)

      def unquote(callback)(unquote_splicing(args)),
        do: reply(unquote(callback), [unquote_splicing(args)])
    end

    defp reply(callback, args) do
      send(
        Application.fetch_env!(:arbor_memory, :legacy_embedding_provider_test_observer),
        {:legacy_embedding_provider_called, callback, args}
      )

      case Process.get({__MODULE__, callback}, {:error, :not_found}) do
        {:raise, message} -> raise message
        {:exit, reason} -> exit(reason)
        {:throw, reason} -> throw(reason)
        result -> result
      end
    end
  end

  defmodule IncompleteProvider do
    @moduledoc false
    def count_legacy_embeddings(_agent_id), do: 0
  end

  setup do
    keys = [:legacy_embedding_provider, :legacy_embedding_provider_test_observer]
    previous = Map.new(keys, &{&1, Application.fetch_env(:arbor_memory, &1)})

    on_exit(fn ->
      for {key, value} <- previous do
        case value do
          {:ok, original} -> Application.put_env(:arbor_memory, key, original)
          :error -> Application.delete_env(:arbor_memory, key)
        end
      end
    end)

    Application.put_env(:arbor_memory, :legacy_embedding_provider, SpyProvider)
    Application.put_env(:arbor_memory, :legacy_embedding_provider_test_observer, self())
    :ok
  end

  test "all ten operations forward their exact arguments and preserve valid results" do
    agent_id = "agent_legacy_port"
    content = "A remembered fact"
    vector = [0.25, 0.5]
    metadata = %{type: "fact", source: "test"}
    opts = [limit: 2, threshold: 0.4]
    entries = [{content, vector, metadata}]

    record = %{
      id: "emb_1",
      agent_id: agent_id,
      content: content,
      content_hash: "sha256",
      embedding: vector,
      memory_type: "fact",
      source: "test",
      metadata: metadata,
      inserted_at: nil,
      updated_at: nil
    }

    match = %{
      id: "emb_1",
      content: content,
      similarity: 0.8,
      metadata: metadata,
      memory_type: "fact",
      indexed_at: nil
    }

    stats = %{total: 1, by_type: %{"fact" => 1}, oldest: nil, newest: nil}

    respond(:validate_legacy_embedding, {:ok, vector})
    respond(:store_legacy_embedding, {:ok, "emb_1"})
    respond(:search_legacy_embeddings, {:ok, [match]})
    respond(:delete_legacy_embedding, :ok)
    respond(:count_legacy_embeddings, 1)
    respond(:legacy_embedding_stats, stats)
    respond(:store_legacy_embedding_batch, {:ok, 1})
    respond(:store_legacy_embedding_batch_with_ids, {:ok, ["emb_1"]})
    respond(:fetch_legacy_embedding, {:ok, record})
    respond(:delete_all_legacy_embeddings, {:ok, 1})

    assert {:ok, ^vector} = Embedding.validate(agent_id, content, vector, metadata)
    assert {:ok, "emb_1"} = Embedding.store(agent_id, content, vector, metadata)
    assert {:ok, [^match]} = Embedding.search(agent_id, vector, opts)
    assert :ok = Embedding.delete(agent_id, "emb_1")
    assert 1 = Embedding.count(agent_id)
    assert ^stats = Embedding.stats(agent_id)
    assert ^stats = IndexOps.embedding_stats(agent_id)
    assert ^stats = Arbor.Memory.embedding_stats(agent_id)
    assert {:ok, 1} = Embedding.store_batch(agent_id, entries)
    assert {:ok, ["emb_1"]} = Embedding.store_batch_with_ids(agent_id, entries)
    assert {:ok, ^record} = Embedding.get(agent_id, "emb_1")
    assert {:ok, 1} = Embedding.delete_all(agent_id)

    assert_called(:validate_legacy_embedding, [agent_id, content, vector, metadata])
    assert_called(:store_legacy_embedding, [agent_id, content, vector, metadata])
    assert_called(:search_legacy_embeddings, [agent_id, vector, opts])
    assert_called(:delete_legacy_embedding, [agent_id, "emb_1"])
    assert_called(:count_legacy_embeddings, [agent_id])
    for _ <- 1..3, do: assert_called(:legacy_embedding_stats, [agent_id])
    assert_called(:store_legacy_embedding_batch, [agent_id, entries])
    assert_called(:store_legacy_embedding_batch_with_ids, [agent_id, entries])
    assert_called(:fetch_legacy_embedding, [agent_id, "emb_1"])
    assert_called(:delete_all_legacy_embeddings, [agent_id])
    refute_receive {:legacy_embedding_provider_called, _, _}
  end

  test "missing, invalid, and incomplete providers fail all ten operations closed" do
    agent_id = "agent_legacy_port_missing"
    entries = [{"fact", [0.25], %{}}]

    for provider <- [nil, 123, IncompleteProvider] do
      if is_nil(provider) do
        Application.delete_env(:arbor_memory, :legacy_embedding_provider)
      else
        Application.put_env(:arbor_memory, :legacy_embedding_provider, provider)
      end

      assert {:error, :backend_failure} = LegacyEmbeddingProvider.resolve()

      # Provider availability precedes even malformed legacy validation input.
      assert {:error, :backend_failure} = Embedding.validate(nil, "", :invalid, nil)
      assert {:error, :backend_failure} = Embedding.store(agent_id, "fact", [0.25], %{})
      assert {:error, :backend_failure} = Embedding.search(agent_id, [0.25], [])
      assert {:error, :backend_failure} = Embedding.delete(agent_id, "emb_1")
      assert {:error, :backend_failure} = Embedding.count(agent_id)
      assert {:error, :backend_failure} = Embedding.stats(agent_id)
      assert {:error, :backend_failure} = IndexOps.embedding_stats(agent_id)
      assert {:error, :backend_failure} = Arbor.Memory.embedding_stats(agent_id)
      assert {:error, :backend_failure} = Embedding.store_batch(agent_id, entries)
      assert {:error, :backend_failure} = Embedding.store_batch_with_ids(agent_id, entries)
      assert {:error, :backend_failure} = Embedding.get(agent_id, "emb_1")
      assert {:error, :backend_failure} = Embedding.delete_all(agent_id)
    end

    refute_receive {:legacy_embedding_provider_called, _, _}
  end

  test "malformed success cannot become false count, empty stats, or apparent persistence" do
    agent_id = "agent_legacy_port_malformed"
    entries = [{"fact", [0.25], %{}}]

    respond(:validate_legacy_embedding, {:ok, [:not_a_float]})
    respond(:store_legacy_embedding, {:ok, ""})
    respond(:search_legacy_embeddings, {:ok, [:not_a_map]})
    respond(:delete_legacy_embedding, {:ok, true})
    respond(:count_legacy_embeddings, -1)
    respond(:legacy_embedding_stats, %{})
    respond(:store_legacy_embedding_batch, {:ok, -1})
    respond(:store_legacy_embedding_batch_with_ids, {:ok, [nil]})
    respond(:fetch_legacy_embedding, {:ok, :not_a_map})
    respond(:delete_all_legacy_embeddings, {:ok, -1})

    assert {:error, :backend_failure} = Embedding.validate(agent_id, "fact", [0.25], %{})
    assert {:error, :backend_failure} = Embedding.store(agent_id, "fact", [0.25], %{})
    assert {:error, :backend_failure} = Embedding.search(agent_id, [0.25], [])
    assert {:error, :backend_failure} = Embedding.delete(agent_id, "emb_1")
    assert {:error, :backend_failure} = Embedding.count(agent_id)
    assert {:error, :backend_failure} = Embedding.stats(agent_id)
    assert {:error, :backend_failure} = Embedding.store_batch(agent_id, entries)
    assert {:error, :backend_failure} = Embedding.store_batch_with_ids(agent_id, entries)
    assert {:error, :backend_failure} = Embedding.get(agent_id, "emb_1")
    assert {:error, :backend_failure} = Embedding.delete_all(agent_id)
  end

  test "provider errors are preserved and exceptions fail closed" do
    agent_id = "agent_legacy_port_errors"
    invalid = {:error, {:invalid_legacy_embedding, :invalid_agent_id}}
    respond(:validate_legacy_embedding, invalid)
    respond(:count_legacy_embeddings, {:error, :invalid_options})
    respond(:store_legacy_embedding, {:raise, "provider crashed"})
    respond(:search_legacy_embeddings, {:exit, :provider_down})
    respond(:delete_legacy_embedding, {:throw, :provider_threw})

    assert ^invalid = Embedding.validate(agent_id, "fact", [0.25], %{})
    assert {:error, :invalid_options} = Embedding.count(agent_id)
    assert {:error, :backend_failure} = Embedding.store(agent_id, "fact", [0.25], %{})
    assert {:error, :backend_failure} = Embedding.search(agent_id, [0.25], [])
    assert {:error, :backend_failure} = Embedding.delete(agent_id, "emb_1")
  end

  defp respond(callback, result), do: Process.put({SpyProvider, callback}, result)

  defp assert_called(callback, args) do
    assert_receive {:legacy_embedding_provider_called, ^callback, ^args}
  end
end
