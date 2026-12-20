defmodule Arbor.Memory.AIProviderBoundaryTest do
  use ExUnit.Case, async: false

  alias Arbor.Memory.AIProvider

  @moduletag :fast

  @library_source_root Path.expand("../../../lib", __DIR__)

  @consumers [
    Arbor.Memory.Summarizer,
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

  setup do
    keys = [
      :ai_provider_module,
      :ai_port_test_observer,
      :ai_port_test_generation_reply,
      :reflection_llm_module,
      :compression_llm_timeout_ms,
      :embedding_service_enabled
    ]

    previous = Map.new(keys, &{&1, Application.fetch_env(:arbor_memory, &1)})
    Application.delete_env(:arbor_memory, :reflection_llm_module)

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

  test "Memory production source does not name the AI host in static or dynamic routes" do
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
               agent_id: "agent_1",
               model_preference: "test-model"
             )

    assert_receive {:generated, _prompt, summary_opts}

    assert Keyword.take(summary_opts, [:taint, :sensitivity, :agent_id]) ==
             [taint: taint, sensitivity: :restricted, agent_id: "agent_1"]

    assert summary_opts[:model] == "test-model"
    assert summary_opts[:max_tokens] == 1000
    assert is_binary(summary_opts[:system_prompt])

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

    assert Keyword.take(fact_opts, [:model, :provider, :receive_timeout, :timeout]) ==
             [model: "fact-model", provider: :test, receive_timeout: 123, timeout: 456]

    assert Keyword.take(fact_opts, [:taint, :sensitivity, :agent_id]) ==
             [taint: taint, sensitivity: :restricted, agent_id: "agent_1"]

    assert fact_opts[:max_tokens] == 1000
    assert is_binary(fact_opts[:system_prompt])
  end

  test "missing host AI module preserves the caller-specific fallbacks" do
    Application.delete_env(:arbor_memory, :ai_provider_module)

    assert {:ok, %{model_used: "fallback"}} =
             Arbor.Memory.Summarizer.summarize("A short local summary")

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

    assert Map.take(Map.new(opts), [:agent_id, :sensitivity, :receive_timeout, :model, :provider]) ==
             %{
               agent_id: "agent_1",
               sensitivity: :restricted,
               receive_timeout: 2_000,
               model: "test-model",
               provider: :test
             }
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

    assert Keyword.take(opts, [:taint, :sensitivity, :agent_id, :provider, :model]) ==
             [
               taint: taint,
               sensitivity: :restricted,
               agent_id: "agent_1",
               provider: :test,
               model: "reflection-model"
             ]
  end
end
