defmodule Arbor.Memory.AIProviderBoundaryTest do
  use ExUnit.Case, async: false

  alias Arbor.Memory.AIProvider
  alias Arbor.Memory.EmbeddingEvidence

  @moduletag :fast

  @library_source_root Path.expand("../../../../../packages/arbor_memory/lib", __DIR__)

  @consumers [
    Arbor.Memory.Summarizer,
    Arbor.Memory.Summarizer.Core,
    Arbor.Memory.FactExtractor,
    Arbor.Memory.ActionPatterns,
    Arbor.Memory.ReflectionProcessor,
    Arbor.Memory.ContextWindow.Compression,
    Arbor.Memory.Retrieval,
    Arbor.Memory.MemoryStore,
    Arbor.Memory.KnowledgeGraph.GraphSearch,
    Arbor.Memory.KnowledgeGraph,
    Arbor.Memory.Index,
    Arbor.Memory.HybridSearch
  ]

  defmodule CompleteProvider do
    def generate_text(_prompt, _opts), do: {:ok, "text"}
    def embed(_text, _opts), do: {:ok, %{embedding: [1.0]}}
    def egress_tier_for(_provider, _endpoint), do: :on_host
  end

  defmodule PartialProvider do
    def embed(_text, _opts), do: {:ok, %{embedding: [1.0]}}
  end

  defmodule CapturingProvider do
    def generate_text(prompt, opts) do
      send(
        Application.fetch_env!(:arbor_memory, :ai_port_test_observer),
        {:generated, prompt, opts}
      )

      Application.fetch_env!(:arbor_memory, :ai_port_test_generation_reply)
    end

    def embed(text, opts) do
      send(Application.fetch_env!(:arbor_memory, :ai_port_test_observer), {:embedded, text, opts})
      {:error, :test_embedding_unavailable}
    end

    def egress_tier_for(_provider, _endpoint), do: :on_host
  end

  defmodule CapturingVectorSeam do
    def search(agent_id, vector, opts) do
      Process.put({__MODULE__, :last_search}, {agent_id, vector, opts})
      {:ok, []}
    end

    def fetch(_agent_id, _namespace, _key, _opts), do: {:error, :not_found}

    def encode_operation(closed) do
      Process.put({__MODULE__, :last_closed}, closed)
      {:ok, {:operation, closed}, %{}}
    end

    def execute(agent_id, {:operation, closed}, _opts) do
      namespace = Map.get(closed, :source_namespace) || Map.fetch!(closed, :namespace)
      key = Map.get(closed, :source_key) || Map.fetch!(closed, :key)

      {:ok,
       %{
         record: %{
           agent_id: agent_id,
           source_namespace: namespace,
           source_key: key,
           id: Arbor.Memory.MemoryStoreIdentity.row_id(agent_id, namespace, key)
         }
       }}
    end

    def reconcile(_agent_id, _operation, _opts), do: {:error, :unavailable}
  end

  setup do
    keys = [
      :ai_provider_module,
      :ai_port_test_observer,
      :ai_port_test_generation_reply,
      :reflection_llm_module,
      :compression_llm_timeout_ms,
      :embedding_service_enabled,
      :strict_vector_seam
    ]

    previous = Map.new(keys, &{&1, Application.fetch_env(:arbor_memory, &1)})
    Application.delete_env(:arbor_memory, :reflection_llm_module)
    Process.delete({CapturingVectorSeam, :last_search})
    Process.delete({CapturingVectorSeam, :last_closed})

    on_exit(fn ->
      for {key, value} <- previous do
        case value do
          {:ok, original} -> Application.put_env(:arbor_memory, key, original)
          :error -> Application.delete_env(:arbor_memory, key)
        end
      end
    end)

    :ok
  end

  defp configure_provider(:absent), do: Application.delete_env(:arbor_memory, :ai_provider_module)

  defp configure_provider(:invalid),
    do: Application.put_env(:arbor_memory, :ai_provider_module, "invalid-provider")

  defp assert_exact_opts(opts, expected) do
    assert Keyword.keyword?(opts)
    assert length(opts) == map_size(expected)
    assert Map.new(opts) == expected
  end

  test "the configured module is validated per operation and has no implicit fallback" do
    Application.put_env(:arbor_memory, :ai_provider_module, CompleteProvider)

    for operation <- [:generate_text, :embed, :egress_tier_for] do
      assert {:ok, CompleteProvider} = AIProvider.resolve(operation)
    end

    Application.put_env(:arbor_memory, :ai_provider_module, PartialProvider)
    assert {:ok, PartialProvider} = AIProvider.resolve(:embed)
    assert {:error, :ai_provider_unavailable} = AIProvider.resolve(:generate_text)
    assert {:error, :ai_provider_unavailable} = AIProvider.resolve(:egress_tier_for)

    Application.delete_env(:arbor_memory, :ai_provider_module)
    assert {:error, :ai_provider_unavailable} = AIProvider.resolve(:embed)

    Application.put_env(:arbor_memory, :ai_provider_module, "Arbor.AI")
    assert {:error, :ai_provider_unavailable} = AIProvider.resolve(:embed)

    Application.put_env(:arbor_memory, :ai_provider_module, Arbor.Memory.MissingAIProvider)
    assert {:error, :ai_provider_unavailable} = AIProvider.resolve(:embed)
    assert {:error, :ai_provider_unavailable} = AIProvider.resolve(:unknown)
  end

  test "Memory callers import the configured port owner rather than Arbor.AI" do
    for consumer <- @consumers do
      Code.ensure_loaded!(consumer)
      beam = :code.which(consumer)
      assert {:ok, {_module, chunks}} = :beam_lib.chunks(beam, [:imports])

      imports = Keyword.fetch!(chunks, :imports)

      refute Enum.any?(imports, fn {module, _function, _arity} -> module == Arbor.AI end),
             "#{inspect(consumer)} still imports Arbor.AI"
    end
  end

  test "Memory production source has no literal AI host reference" do
    for path <- Path.wildcard(Path.join(@library_source_root, "**/*.ex")) do
      source = File.read!(path)
      refute String.contains?(source, "Arbor.AI"), "AI host named in #{path}"
      refute Regex.match?(~r/:arbor_ai\b/, source), "AI host app named in #{path}"
    end
  end

  test "generation callers forward their existing options to the configured module" do
    Application.put_env(:arbor_memory, :ai_provider_module, CapturingProvider)
    Application.put_env(:arbor_memory, :ai_port_test_observer, self())

    Application.put_env(
      :arbor_memory,
      :ai_port_test_generation_reply,
      {:ok, %{text: "  compact summary  "}}
    )

    taint = %{sensitivity: :restricted}

    assert {:ok, %{summary: "compact summary", model_used: "test-model"}} =
             Arbor.Memory.Summarizer.summarize("A long enough sentence to summarize.",
               taint: taint,
               sensitivity: :restricted,
               content_owner: "agent_1",
               agent_id: "agent_1",
               model_preference: "test-model"
             )

    assert_receive {:generated, _prompt, summary_opts}

    assert is_binary(summary_opts[:system_prompt])

    # The agent whose text it is does not make the call.
    assert_exact_opts(summary_opts, %{
      taint: taint,
      sensitivity: :restricted,
      content_owner: "agent_1",
      model: "test-model",
      max_tokens: 1000,
      system_prompt: summary_opts[:system_prompt]
    })

    Application.put_env(:arbor_memory, :ai_port_test_generation_reply, {:ok, %{text: "[]"}})

    assert [] =
             Arbor.Memory.FactExtractor.extract("Alice works at Acme",
               method: :llm,
               model: "fact-model",
               provider: :test,
               receive_timeout: 123,
               timeout: 456,
               taint: taint,
               sensitivity: :restricted,
               agent_id: "agent_1"
             )

    assert_receive {:generated, _prompt, fact_opts}

    assert is_binary(fact_opts[:system_prompt])

    assert_exact_opts(fact_opts, %{
      model: "fact-model",
      provider: :test,
      receive_timeout: 123,
      timeout: 456,
      taint: taint,
      sensitivity: :restricted,
      agent_id: "agent_1",
      max_tokens: 1000,
      system_prompt: fact_opts[:system_prompt]
    })
  end

  test "missing host AI module preserves the caller-specific fallbacks" do
    Application.delete_env(:arbor_memory, :ai_provider_module)

    assert {:ok, %{model_used: "fallback"}} =
             Arbor.Memory.Summarizer.summarize("A short local summary", [])

    refute Arbor.Memory.FactExtractor.llm_available?()

    assert {:error, :ai_provider_unavailable} =
             Arbor.Memory.FactExtractor.extract("Alice works at Acme", method: :llm)

    assert is_list(Arbor.Memory.FactExtractor.extract("My name is Alice", method: :auto))

    pattern = %{type: :long_sequence, tools: ["Read", "Edit", "Write", "Test", "Commit"]}

    assert [learning] =
             Arbor.Memory.ActionPatterns.synthesize_learnings([pattern], use_llm: true)

    assert String.starts_with?(learning, "Complex workflow detected:")

    assert {:error, :ai_provider_unavailable} =
             Arbor.Memory.ReflectionProcessor.call_llm("What changed?", [])
  end

  test "compression forwards its deadline, model, provider, and sensitivity" do
    Application.put_env(:arbor_memory, :ai_provider_module, CapturingProvider)
    Application.put_env(:arbor_memory, :ai_port_test_observer, self())
    Application.put_env(:arbor_memory, :ai_port_test_generation_reply, {:ok, %{text: "summary"}})
    Application.put_env(:arbor_memory, :compression_llm_timeout_ms, 2_000)

    window =
      Arbor.Memory.ContextWindow.new("agent_1",
        multi_layer: true,
        summarization_enabled: true,
        fact_extraction_enabled: false,
        summarization_model: "test-model",
        summarization_provider: :test,
        sensitivity: :restricted
      )

    {summary, _tokens, []} =
      Arbor.Memory.ContextWindow.Compression.run_compression_pipeline(window, [
        %{role: :user, content: "A decision to retain the API"}
      ])

    assert summary == "summary"
    assert_receive {:generated, _prompt, opts}

    assert is_binary(opts[:system_prompt])

    assert_exact_opts(opts, %{
      agent_id: "agent_1",
      sensitivity: :restricted,
      receive_timeout: 2_000,
      model: "test-model",
      provider: :test,
      system_prompt: opts[:system_prompt],
      max_tokens: 1000
    })
  end

  test "graph embedding retains its restricted floor through the port" do
    Application.put_env(:arbor_memory, :ai_provider_module, CapturingProvider)
    Application.put_env(:arbor_memory, :ai_port_test_observer, self())
    Application.put_env(:arbor_memory, :embedding_service_enabled, true)

    graph = Arbor.Memory.KnowledgeGraph.new("agent_1", auto_embed: true)

    assert {:ok, _graph, _node_id} =
             Arbor.Memory.KnowledgeGraph.add_node(graph, %{
               type: :fact,
               content: "The API was retained"
             })

    assert_receive {:embedded, _text, [sensitivity: :restricted]}
  end

  test "reflection forwards admission labels and model selection to the host provider" do
    Application.put_env(:arbor_memory, :ai_provider_module, CapturingProvider)
    Application.put_env(:arbor_memory, :ai_port_test_observer, self())
    Application.put_env(:arbor_memory, :ai_port_test_generation_reply, {:ok, %{text: "insight"}})

    taint = %{sensitivity: :restricted}

    assert {:ok, "insight"} =
             Arbor.Memory.ReflectionProcessor.call_llm("What changed?",
               taint: taint,
               sensitivity: :restricted,
               agent_id: "agent_1",
               provider: :test,
               model: "reflection-model"
             )

    assert_receive {:generated, "What changed?", opts}

    assert is_binary(opts[:system_prompt])

    assert_exact_opts(opts, %{
      taint: taint,
      sensitivity: :restricted,
      agent_id: "agent_1",
      provider: :test,
      model: "reflection-model",
      system_prompt: opts[:system_prompt]
    })
  end

  test "absent or invalid host preserves Retrieval and MemoryStore local-hash evidence" do
    Application.put_env(:arbor_memory, :strict_vector_seam, CapturingVectorSeam)

    for provider_state <- [:absent, :invalid] do
      configure_provider(provider_state)

      assert {:ok, []} =
               Arbor.Memory.Retrieval.recall("agent_1", "retrieval query", backend: :persistent)

      assert {"agent_1", retrieval_vector, retrieval_opts} =
               Process.get({CapturingVectorSeam, :last_search})

      assert retrieval_vector == EmbeddingEvidence.local_hash_fallback("retrieval query").vector
      assert retrieval_opts[:model_id] == EmbeddingEvidence.local_hash_model_id()

      assert {:ok, []} =
               Arbor.Memory.MemoryStore.semantic_search("store query", "notes",
                 agent_id: "agent_1"
               )

      assert {"agent_1", store_vector, store_opts} =
               Process.get({CapturingVectorSeam, :last_search})

      assert store_vector == EmbeddingEvidence.local_hash_fallback("store query").vector
      assert store_opts[:model_id] == EmbeddingEvidence.local_hash_model_id()

      assert {:ok, :acknowledged} =
               Arbor.Memory.MemoryStore.embed_confirmed(
                 "agent_1",
                 "notes",
                 "key_1",
                 "confirmed content",
                 "thought",
                 nil
               )

      assert Process.get({CapturingVectorSeam, :last_closed}).model_evidence ==
               {:model_id, EmbeddingEvidence.local_hash_model_id()}
    end
  end

  test "absent or invalid host preserves local compression and graph behavior" do
    Application.put_env(:arbor_memory, :embedding_service_enabled, true)

    for provider_state <- [:absent, :invalid] do
      configure_provider(provider_state)

      context = %{content: "A useful note", sensitivity: :restricted}

      assert Arbor.Memory.ContextWindow.Compression.maybe_add_embedding(
               context,
               "A useful note"
             ) == context

      assert Arbor.Memory.ContextWindow.Compression.semantically_duplicate?(
               [context],
               "A useful note",
               context
             )

      graph = Arbor.Memory.KnowledgeGraph.new("agent_1", auto_embed: true)

      assert {:ok, graph, node_id} =
               Arbor.Memory.KnowledgeGraph.add_node(graph, %{
                 type: :fact,
                 content: "A useful note"
               })

      assert is_nil(graph.nodes[node_id].embedding)

      assert {:ok, [%{id: ^node_id, similarity: score}]} =
               Arbor.Memory.KnowledgeGraph.GraphSearch.semantic_search(
                 graph,
                 "A useful note",
                 agent_id: "agent_1",
                 sensitivity: :restricted
               )

      assert score > 0.0
    end
  end

  test "remaining generation caller forwards its exact options through the host" do
    Application.put_env(:arbor_memory, :ai_provider_module, CapturingProvider)
    Application.put_env(:arbor_memory, :ai_port_test_observer, self())
    Application.put_env(:arbor_memory, :ai_port_test_generation_reply, :unavailable)

    taint = :trusted

    pattern = %{
      type: :long_sequence,
      tools: ["Read", "Edit", "Write", "Test", "Commit"],
      occurrences: 2,
      confidence: 0.9
    }

    assert [_learning] =
             Arbor.Memory.ActionPatterns.synthesize_learnings([pattern],
               use_llm: true,
               model: "learning-model",
               provider: :test,
               taint: taint,
               sensitivity: :restricted,
               agent_id: "agent_1"
             )

    assert_receive {:generated, _prompt, opts}

    assert_exact_opts(opts, %{
      model: "learning-model",
      provider: :test,
      taint: taint,
      sensitivity: :restricted,
      agent_id: "agent_1",
      max_tokens: 1000
    })
  end

  test "embedding callers forward their full option sets through the host" do
    Application.put_env(:arbor_memory, :ai_provider_module, CapturingProvider)
    Application.put_env(:arbor_memory, :ai_port_test_observer, self())
    Application.put_env(:arbor_memory, :embedding_service_enabled, true)
    Application.put_env(:arbor_memory, :strict_vector_seam, CapturingVectorSeam)

    taint = Arbor.Contracts.Security.TaintEnvelope.missing_fallback()
    context = %{content: "Context note", taint: taint, sensitivity: :restricted}

    assert Arbor.Memory.ContextWindow.Compression.maybe_add_embedding(context, "Context note") ==
             context

    assert_receive {:embedded, "Context note", compression_opts}
    assert_exact_opts(compression_opts, %{sensitivity: :restricted})

    graph = Arbor.Memory.KnowledgeGraph.new("agent_1", auto_embed: false)

    assert {:ok, graph, _node_id} =
             Arbor.Memory.KnowledgeGraph.add_node(graph, %{
               type: :fact,
               content: "Context note"
             })

    assert {:ok, _results} =
             Arbor.Memory.KnowledgeGraph.GraphSearch.semantic_search(graph, "Context note",
               taint: taint,
               sensitivity: :restricted,
               agent_id: "agent_1"
             )

    assert_receive {:embedded, "Context note", graph_search_opts}

    assert_exact_opts(graph_search_opts, %{
      taint: taint,
      sensitivity: :restricted,
      agent_id: "agent_1"
    })

    assert {:ok, []} =
             Arbor.Memory.Retrieval.recall("agent_1", "retrieval query",
               backend: :persistent,
               taint: taint,
               sensitivity: :restricted
             )

    assert_receive {:embedded, "retrieval query", retrieval_opts}

    assert_exact_opts(retrieval_opts, %{
      taint: taint,
      sensitivity: :restricted,
      agent_id: "agent_1"
    })

    assert {:ok, []} =
             Arbor.Memory.MemoryStore.semantic_search("store query", "notes",
               agent_id: "agent_1",
               taint: taint,
               sensitivity: :restricted
             )

    assert_receive {:embedded, "store query", store_search_opts}

    assert_exact_opts(store_search_opts, %{
      taint: taint,
      sensitivity: :restricted,
      agent_id: "agent_1"
    })

    assert {:ok, :acknowledged} =
             Arbor.Memory.MemoryStore.embed_confirmed(
               "agent_1",
               "notes",
               "key_1",
               "confirmed content",
               "thought",
               taint
             )

    assert_receive {:embedded, "confirmed content", confirmed_write_opts}
    assert_exact_opts(confirmed_write_opts, %{taint: taint, agent_id: "agent_1"})
  end
end
