defmodule Arbor.AI do
  @behaviour Arbor.LLM.Contracts.SensitivityPolicy

  @impl Arbor.LLM.Contracts.SensitivityPolicy
  def authorize_llm_sensitivity(
        %{provider: provider, model: model, sensitivity: sensitivity} = route
      )
      when is_binary(provider) and is_binary(model) and
             sensitivity in [:public, :internal, :confidential, :restricted] do
    provider =
      case provider do
        "claude" ->
          :anthropic

        "codex" ->
          :openai

        "openai_oauth" ->
          :openai

        "xai_oauth" ->
          :xai

        "google" ->
          :gemini

        "lm_studio_owned" ->
          :lmstudio

        "lm_studio" ->
          :lmstudio

        other ->
          Arbor.Common.SafeAtom.to_existing(other)
          |> case do
            {:ok, atom} -> atom
            _ -> :unknown
          end
      end

    local? = provider in [:lmstudio, :ollama] and Map.get(route, :runtime, :arbor) != :acp
    endpoint = Map.get(route, :base_url)
    clearance = can_handle_sensitivity?(provider, model, sensitivity)

    local_endpoint? =
      is_binary(endpoint) and Arbor.Common.EgressClassifier.locality(endpoint) == :on_host

    cloud_model? = String.ends_with?(String.downcase(model), [":cloud", "-cloud"])

    if clearance and
         (sensitivity == :public or not local? or (local_endpoint? and not cloud_model?)) and
         (sensitivity != :restricted or (local? and local_endpoint? and not cloud_model?)),
       do: :ok,
       else: {:error, :destination_disallowed}
  rescue
    _ -> {:error, :invalid_destination}
  end

  def authorize_llm_sensitivity(_), do: {:error, :invalid_destination}

  @impl Arbor.LLM.Contracts.SensitivityPolicy
  def llm_sensitivity_identity do
    modules = [
      __MODULE__,
      Arbor.AI.BackendTrust,
      Arbor.Common.EgressClassifier,
      Arbor.Common.SafeAtom
    ]

    configuration = %{
      capabilities: Arbor.AI.BackendTrust.capabilities(),
      trust_levels: Arbor.AI.BackendTrust.trust_levels()
    }

    with true <- policy_identity_data?(configuration),
         bytes = :erlang.term_to_binary(configuration, [:deterministic]),
         true <- byte_size(bytes) <= 65_536 do
      {:ok,
       %{
         "configuration_digest" => Base.encode16(:crypto.hash(:sha256, bytes), case: :lower),
         "implementation" =>
           Enum.map(modules, fn module ->
             Code.ensure_loaded!(module)

             %{
               "module" => Atom.to_string(module),
               "md5" => Base.encode16(module.module_info(:md5), case: :lower)
             }
           end)
       }}
    else
      _ -> {:error, :policy_unavailable}
    end
  rescue
    _ -> {:error, :policy_unavailable}
  end

  defp policy_identity_data?(map) when is_map(map) and not is_struct(map),
    do:
      Enum.all?(map, fn {key, value} ->
        (is_atom(key) or is_binary(key)) and policy_identity_data?(value)
      end)

  defp policy_identity_data?(list) when is_list(list),
    do: Enum.all?(list, &policy_identity_data?/1)

  defp policy_identity_data?(value), do: is_atom(value) or is_binary(value) or is_number(value)

  @moduledoc """
  Unified LLM interface for Arbor.

  Provides a simple facade for text generation. All LLM calls are routed
  through the orchestrator's UnifiedLLM layer — CLI and API providers are
  unified. `claude_cli` is just another provider, same as `anthropic` or `openai`.

  ## Quick Start

      # Generate text with default settings
      {:ok, result} = Arbor.AI.generate_text("What is 2+2?")
      result.text
      #=> "2+2 equals 4."

      # Use a specific provider (CLI or API — doesn't matter)
      {:ok, result} = Arbor.AI.generate_text("Hello", provider: :claude_cli)
      {:ok, result} = Arbor.AI.generate_text("Hello", provider: :anthropic)
      {:ok, result} = Arbor.AI.generate_text("Hello", provider: :ollama)

      # With custom options
      {:ok, result} = Arbor.AI.generate_text(
        "Analyze this code for security issues.",
        system_prompt: "You are a security reviewer.",
        max_tokens: 2048,
        temperature: 0.3
      )

  ## Configuration

  Configure defaults in your config:

      config :arbor_ai,
        default_provider: :anthropic,
        default_model: "claude-sonnet-4-5-20250514",
        timeout: 60_000

  API keys are loaded from environment variables:

      ANTHROPIC_API_KEY=sk-ant-...
      OPENAI_API_KEY=sk-...
  """

  @behaviour Arbor.Contracts.API.AI
  @behaviour Arbor.Contracts.API.Embedding

  alias Arbor.AI.{
    AcpPromptFailure,
    AcpSession,
    Backends.OllamaEmbedding,
    Backends.OpenAIEmbedding,
    Backends.TestEmbedding,
    BudgetTracker,
    Config,
    LLMError,
    LLMTrace,
    MemoryPort,
    ProviderControlPlane,
    ProviderModelCatalogRefresh,
    ProviderModelCatalogStore,
    ProviderRouteEvidence,
    ProviderRouteReadiness,
    ProviderUsageLedger,
    QuotaTracker,
    RouteFailureStore,
    SessionReader,
    SystemPromptBuilder,
    ToolSignals,
    UnifiedBridge,
    UsageStats
  }

  alias Arbor.AI.Runtime.Dispatch
  alias Arbor.AI.Runtime.RouteInputAssembler

  @max_retry_after_ms 86_400_000

  # Optional Memory reads and writes use the configured host port. AI has no
  # dependency on the higher-level Memory owner.

  require Logger

  @eval_subjects %{
    "embedding_retrieval" => Arbor.AI.Eval.Subjects.EmbeddingRetrieval,
    "llm_router" => Arbor.AI.Eval.Subjects.LLMRouter,
    "hybrid_retrieval" => Arbor.AI.Eval.Subjects.HybridRetrieval
  }

  @eval_graders %{
    "embedding_similarity" => Arbor.AI.Eval.Graders.EmbeddingSimilarity,
    "intent_conformance" => Arbor.AI.Eval.Graders.IntentConformance
  }

  @doc """
  Resolves an AI-owned evaluation subject from its closed symbolic catalog.

  Unknown values return `nil`; this function never interns atoms or resolves
  module names dynamically.
  """
  @spec eval_subject(term()) :: module() | nil
  def eval_subject(name) when is_binary(name), do: Map.get(@eval_subjects, name)
  def eval_subject(_name), do: nil

  @doc "Returns all registered AI-owned eval subject symbolic names."
  @spec eval_subject_names() :: [String.t()]
  def eval_subject_names, do: Map.keys(@eval_subjects)

  @doc """
  Resolves an AI-owned evaluation grader from its closed symbolic catalog.

  Unknown values return `nil`; this function never interns atoms or resolves
  module names dynamically.
  """
  @spec eval_grader(term()) :: module() | nil
  def eval_grader(name) when is_binary(name), do: Map.get(@eval_graders, name)
  def eval_grader(_name), do: nil

  @doc "Returns all registered AI-owned eval grader symbolic names."
  @spec eval_grader_names() :: [String.t()]
  def eval_grader_names, do: Map.keys(@eval_graders)
  # ── Authorized API (for agent callers) ──

  @doc """
  Generate text with authorization check.

  Verifies the agent has the `arbor://ai/request/{provider}` capability before
  making the LLM request. Use this for agent-initiated AI requests where
  authorization should be enforced.

  This protects against unauthorized data exfiltration (prompts sent to external APIs)
  and cost overruns (paid API calls).

  ## Parameters

  - `agent_id` - The agent's ID for capability lookup
  - `prompt` - The prompt to send to the LLM
  - `opts` - Options passed to `generate_text/2`, plus:
    - `:trace_id` - Optional trace ID for correlation
    - `:provider` - Provider to use (determines capability URI), default: "auto"

  ## Returns

  - `{:ok, result}` on success (same as `generate_text/2`)
  - `{:error, {:unauthorized, reason}}` if agent lacks the required capability
  - `{:ok, :pending_approval, proposal_id}` if escalation needed
  - `{:error, reason}` on other errors
  """
  @spec authorize_generate(String.t(), String.t(), keyword()) ::
          {:ok, map()}
          | {:ok, :pending_approval, String.t()}
          | {:error, {:unauthorized, term()} | term()}
  def authorize_generate(agent_id, prompt, opts \\ []) do
    with_llm_deadline(opts, Config.timeout(), fn opts, _timeout ->
      do_authorize_generate(agent_id, prompt, opts)
    end)
  end

  defp do_authorize_generate(agent_id, prompt, opts) do
    provider = extract_provider(opts)
    resource = "arbor://ai/request/#{provider}"
    {trace_id, opts} = Keyword.pop(opts, :trace_id)

    case Arbor.Security.authorize(agent_id, resource, :request,
           trace_id: trace_id,
           verify_identity: false
         ) do
      {:ok, :authorized} ->
        generate_text(prompt, opts)

      {:ok, :pending_approval, proposal_id} ->
        {:ok, :pending_approval, proposal_id}

      {:error, reason} ->
        {:error, {:unauthorized, reason}}
    end
  end

  # Extract provider from opts for capability URI
  defp extract_provider(opts) do
    case Keyword.get(opts, :provider) do
      nil -> "auto"
      provider when is_atom(provider) -> Atom.to_string(provider)
      provider when is_binary(provider) -> provider
    end
  end

  # ── Unchecked API (for system callers) ──

  @impl true
  @spec generate_text(String.t(), keyword()) ::
          {:ok, Arbor.Contracts.API.AI.result()} | {:error, term()}
  def generate_text(prompt, opts \\ []) do
    with_llm_deadline(opts, Config.timeout(), fn opts, _timeout ->
      opts = snapshot_config(opts)
      provider = Keyword.fetch!(opts, :provider)
      model = Keyword.fetch!(opts, :model)
      agent_id = Keyword.get(opts, :agent_id)

      trace = LLMTrace.start(:generate_text, provider, model, agent_id, prompt)
      result = UnifiedBridge.generate_text(prompt, opts)
      LLMTrace.finish(trace, result)
      result
    end)
    |> record_if_too_sensitive(opts)
  end

  defp record_if_too_sensitive({:error, {:sensitivity_blocked, _} = reason} = refused, opts) do
    agent_id = Keyword.get(opts, :content_owner) || Keyword.get(opts, :agent_id)
    record_sensitivity_refusal(agent_id, reason)
    refused
  end

  defp record_if_too_sensitive(result, _opts), do: result

  @doc """
  Stream text generation with optional real-time event callbacks.

  By default, collects the stream and returns the same response format as
  `generate_text/2`. Pass `collect: false` to get a lazy stream enumerable.

  ## Additional Options (beyond `generate_text/2`)

  - `:on_event` — callback `(StreamEvent.t() -> any())` invoked per event.
    Use this for real-time UI updates, TTFT measurement, or logging.
  - `:collect` — if `true` (default), consumes stream and returns response.
    If `false`, returns `{:ok, stream_enumerable}` for lazy consumption.

  ## Examples

      # Collected (same return shape as generate_text)
      {:ok, response} = Arbor.AI.stream_text("hello", provider: :openrouter, model: "...")

      # With event callback for real-time observation
      {:ok, response} = Arbor.AI.stream_text("hello",
        provider: :openrouter, model: "...",
        on_event: fn event -> IO.write(event.data["text"] || "") end
      )

      # Lazy stream for manual consumption
      {:ok, stream} = Arbor.AI.stream_text("hello",
        provider: :openrouter, model: "...",
        collect: false
      )
  """
  @spec stream_text(String.t(), keyword()) :: {:ok, map() | Enumerable.t()} | {:error, term()}
  def stream_text(prompt, opts \\ []) do
    with_llm_deadline(opts, Config.timeout(), fn opts, _timeout ->
      opts = snapshot_config(opts)
      UnifiedBridge.generate_text_stream(prompt, opts)
    end)
    |> record_if_too_sensitive(opts)
  end

  @doc """
  Generate text using the API backend with tool/action support.

  Uses jido_ai's CallWithTools for an agentic loop where the LLM receives
  Arbor.Actions as tools, can call them, and loops until a final answer.

  Wraps with arbor infrastructure: signals, budget tracking, usage stats.

  ## Options

  - `:provider` - LLM provider atom (e.g. `:openrouter`, `:zai_coding_plan`)
  - `:model` - Model string (e.g. `"openai/gpt-oss-120b:free"`)
  - `:system_prompt` - Optional system prompt
  - `:max_tokens` - Max tokens (default: 4096)
  - `:temperature` - Sampling temperature (default: 0.7)
  - `:auto_execute` - Auto-execute tool calls (default: true)
  - `:max_turns` - Max tool-use turns (default: 10)
  - `:tools` - List of Jido.Action modules (default: Arbor.Actions.all_actions())
  - `:agent_id` - Agent ID for memory/action context (required for memory tools)
  - `:context` - Additional context map merged into tool execution context
  """
  @spec generate_text_with_tools(String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def generate_text_with_tools(prompt, opts \\ []) do
    with_llm_deadline(opts, 600_000, fn opts, _timeout ->
      do_generate_text_with_tools(prompt, opts)
    end)
    |> record_if_too_sensitive(opts)
  end

  defp do_generate_text_with_tools(prompt, opts) do
    # SECURITY: Snapshot config at entry point to prevent TOCTOU race.
    opts = snapshot_config(opts)

    provider = Keyword.fetch!(opts, :provider)
    model = Keyword.fetch!(opts, :model)

    # ACP providers handle tool calling on the CLI agent side
    if provider == :acp do
      start_time = System.monotonic_time(:millisecond)
      ToolSignals.emit_started(provider, model, String.length(prompt))
      fallback_via_unified_bridge(prompt, opts, start_time, provider, model)
    else
      generate_with_tool_loop(prompt, provider, model, opts)
    end
  end

  # Route all tool-calling through UnifiedLLM's ToolLoop.
  # Single path: Client → ToolLoop → provider adapters. No fallbacks.
  defp generate_with_tool_loop(prompt, provider, model, opts) do
    source =
      case {Keyword.get(opts, :system_prompt), Keyword.get(opts, :agent_id)} do
        {nil, agent_id} when not is_nil(agent_id) -> build_prompt_context(agent_id, opts)
        {system, _} -> %{prompt: system, sensitivity: :public}
      end

    with {:ok, carried_opts} <-
           Arbor.LLM.carry_sensitivity(%{sensitivity: source.sensitivity}, opts) do
      generate_with_tool_loop_request(prompt, provider, model, carried_opts, source.prompt)
    end
  end

  defp generate_with_tool_loop_request(prompt, provider, model, opts, system_prompt) do
    agent_id = Keyword.get(opts, :agent_id)

    trace = LLMTrace.start(:generate_with_tools, provider, model, agent_id, prompt)
    ToolSignals.emit_started(provider, model, String.length(prompt))
    start_time = System.monotonic_time(:millisecond)

    # Get the UnifiedLLM client and build request. arbor_llm is a direct dep,
    # so these are compile-time references — no runtime bridge needed.
    client = Arbor.LLM.Client.default_client()

    # Build messages
    messages =
      case system_prompt do
        nil ->
          [Arbor.LLM.Message.new(:user, prompt)]

        sys ->
          [Arbor.LLM.Message.new(:system, sys), Arbor.LLM.Message.new(:user, prompt)]
      end

    request =
      struct!(Arbor.LLM.Request, %{
        provider: to_string(provider),
        model: model,
        messages: messages,
        max_tokens: Keyword.get(opts, :max_tokens, 16_384),
        temperature: Keyword.get(opts, :temperature, 0.7),
        top_p: Keyword.get(opts, :top_p),
        provider_options: Keyword.get(opts, :provider_options) || %{},
        sensitivity: Keyword.get(opts, :sensitivity),
        taint: Keyword.get(opts, :taint),
        # Slow local reasoning models (e.g. qwen3.5-122b-a10b-mtp) spend 3-5 min in a hidden reasoning
        # channel before emitting content. Without a generous HTTP receive_timeout, ReqLLM's short
        # default cuts them off mid-generation → EMPTY content on the heaviest-reasoning runs (the
        # qwen-122b ~25% empty-content issue, 2026-07-05). The LlmHandler/DOT path already sets this
        # (e5096925); generate_text_with_tools — the path the eval agent + tool-callers use — did not.
        # Honor the caller's :receive_timeout / :timeout, else default to 10 min.
        receive_timeout: Keyword.fetch!(opts, :timeout_ms)
      })

    # ToolLoop options
    tool_loop_opts = [
      max_turns: Keyword.get(opts, :max_turns, 10),
      agent_id: agent_id || "system",
      signer: Keyword.get(opts, :signer),
      on_tool_call: Keyword.get(opts, :on_tool_call),
      timeout_ms: Keyword.fetch!(opts, :timeout_ms)
    ]

    tool_loop_opts = Keyword.merge(tool_loop_opts, Arbor.LLM.sensitivity_options(opts))

    # Run ToolLoop — single path through UnifiedLLM
    case Arbor.LLM.ToolLoop.run(client, request, tool_loop_opts) do
      {:ok, response} ->
        duration_ms = System.monotonic_time(:millisecond) - start_time

        result = %{
          text: response.content,
          thinking: nil,
          usage: response.usage,
          model: model,
          provider: to_string(provider),
          tool_calls: response.tool_history,
          tool_rounds: response.tool_rounds,
          type: :tool_loop
        }

        ToolSignals.emit_completed(provider, model, duration_ms, result)
        ToolSignals.record_budget_usage(provider, opts, result)
        ToolSignals.record_usage_success(provider, opts, result, duration_ms)
        LLMTrace.finish(trace, {:ok, result})
        {:ok, result}

      {:error, reason} ->
        duration_ms = System.monotonic_time(:millisecond) - start_time
        ToolSignals.emit_failed(provider, model, reason)
        ToolSignals.record_usage_failure(provider, opts, reason, duration_ms)
        LLMTrace.finish(trace, {:error, reason})
        {:error, reason}
    end
  end

  # ACP fallback: route through UnifiedBridge directly (no Jido.AI).
  # ACP CLI agents handle tool calling internally.
  defp fallback_via_unified_bridge(prompt, opts, start_time, provider, model) do
    case UnifiedBridge.generate_text(prompt, opts) do
      {:ok, response} ->
        duration_ms = System.monotonic_time(:millisecond) - start_time
        ToolSignals.emit_completed(provider, model, duration_ms, response)
        ToolSignals.record_budget_usage(provider, opts, response)
        ToolSignals.record_usage_success(provider, opts, response, duration_ms)
        {:ok, response}

      :unavailable ->
        {:error, :acp_unavailable}

      {:error, reason} ->
        duration_ms = System.monotonic_time(:millisecond) - start_time
        ToolSignals.emit_failed(provider, model, reason)
        ToolSignals.record_usage_failure(provider, opts, reason, duration_ms)
        Logger.warning("ACP generation failed: #{Arbor.LLM.inspect_external_reason(reason)}")
        {:error, reason}
    end
  end

  # ── Rich System Prompt ──

  defdelegate build_stable_system_prompt(agent_id, opts \\ []), to: SystemPromptBuilder
  defdelegate build_prompt_context(agent_id, opts \\ []), to: SystemPromptBuilder
  defdelegate build_volatile_context(agent_id, opts \\ []), to: SystemPromptBuilder
  defdelegate build_rich_system_prompt(agent_id, opts \\ []), to: SystemPromptBuilder

  # ── Embedding API ──

  @doc """
  Generate an embedding for a single text.

  Routes to the appropriate embedding provider based on configuration.
  Selects the first available provider from the `:embedding_routing` config,
  or accepts an explicit `:provider` option.

  ## Options

  - `:provider` - Explicit provider atom (`:ollama`, `:openai`, `:lmstudio`, `:test`)
  - `:model` - Model override
  - `:dimensions` - Requested dimensions (if provider supports it)
  - `:timeout` - Request timeout in ms

  ## Examples

      {:ok, result} = Arbor.AI.embed("Hello world")
      result.embedding  #=> [0.123, 0.456, ...]
      result.dimensions  #=> 768

      {:ok, result} = Arbor.AI.embed("Hello", provider: :test)
  """
  @impl Arbor.Contracts.API.Embedding
  @spec embed(String.t(), keyword()) ::
          {:ok, Arbor.Contracts.API.Embedding.result()} | {:error, term()}
  def embed(text, opts \\ []) do
    with_llm_deadline(opts, Config.timeout(), fn opts, _timeout ->
      opts = snapshot_embedding_config(opts)

      # Try UnifiedBridge first (orchestrator layer), fall back to legacy backends
      result =
        if Keyword.get(opts, :provider) == :test,
          do: TestEmbedding.embed(text, opts),
          else: UnifiedBridge.embed(text, opts)

      case result do
        {:ok, _} = result ->
          result

        :unavailable ->
          embed_via_legacy(text, opts)

        {:error, {:embed_not_supported, _}} ->
          embed_via_legacy(text, opts)

        {:error, {:unknown_provider, _}} ->
          embed_via_legacy(text, opts)

        {:error, {:bridge_exception, _}} ->
          embed_via_legacy(text, opts)

        {:error, {:bridge_exit, _}} ->
          embed_via_legacy(text, opts)

        {:error, {:bridge_failure, _kind, _reason}} ->
          embed_via_legacy(text, opts)

        {:error, _} = error ->
          error
      end
    end)
  end

  @doc """
  Generate embeddings for multiple texts in a single request.

  Routes to the appropriate embedding provider based on configuration.

  ## Options

  Same as `embed/2`.

  ## Examples

      {:ok, result} = Arbor.AI.embed_batch(["Hello", "World"])
      result.embeddings  #=> [[0.123, ...], [0.456, ...]]
  """
  @impl Arbor.Contracts.API.Embedding
  @spec embed_batch([String.t()], keyword()) ::
          {:ok, Arbor.Contracts.API.Embedding.batch_result()} | {:error, term()}
  def embed_batch(texts, opts \\ []) do
    with_llm_deadline(opts, Config.timeout(), fn opts, _timeout ->
      opts = snapshot_embedding_config(opts)

      # Try UnifiedBridge first, fall back to legacy backends
      result =
        if Keyword.get(opts, :provider) == :test,
          do: TestEmbedding.embed_batch(texts, opts),
          else: UnifiedBridge.embed_batch(texts, opts)

      case result do
        {:ok, _} = result ->
          result

        :unavailable ->
          embed_batch_via_legacy(texts, opts)

        {:error, {:embed_not_supported, _}} ->
          embed_batch_via_legacy(texts, opts)

        {:error, {:unknown_provider, _}} ->
          embed_batch_via_legacy(texts, opts)

        {:error, {:bridge_exception, _}} ->
          embed_batch_via_legacy(texts, opts)

        {:error, {:bridge_exit, _}} ->
          embed_batch_via_legacy(texts, opts)

        {:error, {:bridge_failure, _kind, _reason}} ->
          embed_batch_via_legacy(texts, opts)

        {:error, _} = error ->
          error
      end
    end)
  end

  # ── Thinking Integration ──

  @doc """
  Record thinking blocks from a response to the memory system.

  If the response contains thinking blocks (from extended thinking), this
  records them through the configured Memory host provider for the given agent.
  With no available provider or running Thinking owner, it returns `:ok`
  without a write.

  ## Options

  - `:significant` — flag as significant for reflection (default: false)
  - `:metadata` — additional metadata map

  ## Examples

      {:ok, response} = Arbor.AI.generate_text(prompt, thinking: true)
      Arbor.AI.record_thinking("my_agent", response)
  """
  @spec record_thinking(String.t(), map(), keyword()) :: :ok | {:ok, [map()]}
  def record_thinking(agent_id, response, opts \\ [])

  def record_thinking(_agent_id, %{thinking: nil}, _opts), do: :ok
  def record_thinking(_agent_id, %{thinking: []}, _opts), do: :ok

  def record_thinking(agent_id, %{thinking: blocks}, opts) when is_list(blocks) do
    callbacks = [{:thinking_running?, 0}, {:record_thinking, 3}]

    case MemoryPort.provider_for(:thinking, callbacks) do
      {:ok, provider} ->
        if apply(provider, :thinking_running?, []) == true do
          entries =
            Enum.map(blocks, fn block ->
              text = block[:text] || block["text"] || ""
              # credo:disable-for-next-line Credo.Check.Refactor.Apply
              {:ok, entry} = apply(provider, :record_thinking, [agent_id, text, opts])
              entry
            end)

          {:ok, entries}
        else
          Logger.debug("Thinking server not available, skipping thinking record")
          :ok
        end

      :unavailable ->
        Logger.debug("Thinking server not available, skipping thinking record")
        :ok
    end
  end

  def record_thinking(_agent_id, _response, _opts), do: :ok

  @doc """
  Read thinking blocks from a Claude Code session file.

  Session files are stored in `~/.claude/projects/` as JSONL files.
  Each line is a JSON event, and thinking blocks appear in assistant messages.

  ## Options

  - `:base_dir` — custom session directory (default: `~/.claude/projects`)

  ## Examples

      {:ok, blocks} = Arbor.AI.read_session_thinking("abc-123-session-id")
      Enum.each(blocks, fn block ->
        IO.puts(block.text)
        IO.puts("Signature: \#{block.signature}")
      end)
  """
  @spec read_session_thinking(String.t(), keyword()) :: {:ok, [map()]} | {:error, term()}
  defdelegate read_session_thinking(session_id, opts \\ []),
    to: SessionReader,
    as: :read_thinking

  @doc """
  Read thinking blocks from the most recently modified session.

  ## Options

  - `:project_path` — filter to sessions for a specific project path
  - `:base_dir` — custom session directory

  ## Examples

      # Get thinking from latest session
      {:ok, blocks} = Arbor.AI.latest_session_thinking()

      # Get thinking from latest session for a specific project
      {:ok, blocks} = Arbor.AI.latest_session_thinking(project_path: "~/code/my-project")
  """
  @spec latest_session_thinking(keyword()) :: {:ok, [map()]} | {:error, term()}
  defdelegate latest_session_thinking(opts \\ []),
    to: SessionReader,
    as: :latest_thinking

  @doc """
  Import thinking blocks from a session into the memory system.

  Reads thinking blocks from a session file and records them through the
  configured Memory host provider for the given agent. With no available
  provider or running Thinking owner, it returns `:ok` without a write.

  ## Options

  - `:significant` — flag all as significant (default: false)
  - `:session_id` — specific session to import (otherwise uses latest)
  - `:base_dir` — custom session directory

  ## Examples

      # Import from latest session
      {:ok, entries} = Arbor.AI.import_session_thinking("my_agent")

      # Import from specific session
      {:ok, entries} = Arbor.AI.import_session_thinking("my_agent", session_id: "abc-123")
  """
  @spec import_session_thinking(String.t(), keyword()) :: :ok | {:ok, [map()]} | {:error, term()}
  def import_session_thinking(agent_id, opts \\ []) do
    session_id = Keyword.get(opts, :session_id)

    reading_result =
      if session_id do
        SessionReader.read_thinking(session_id, opts)
      else
        SessionReader.latest_thinking(opts)
      end

    case reading_result do
      {:ok, []} ->
        :ok

      {:ok, blocks} ->
        # Convert SessionReader format to Response.thinking format
        response = %{
          thinking: Enum.map(blocks, fn b -> %{text: b.text, signature: b.signature} end)
        }

        record_thinking(agent_id, response, opts)

      {:error, _} = error ->
        error
    end
  end

  # ── Sensitivity Routing ──

  @doc """
  Select the best `{provider, model}` pair for the given data sensitivity.

  Delegates to `SensitivityRouter.select/2`. Filters configured candidates
  by `BackendTrust.can_see?/3`, preferring lower-priority (cheaper/faster) options.

  ## Options

  - `:current_provider` — prefer this provider if it qualifies (stability)
  - `:current_model` — prefer this model if it qualifies (stability)
  - `:candidates` — override the configured candidate pool

  ## Examples

      {:ok, {:ollama, "llama3.2"}} = Arbor.AI.select_for_sensitivity(:restricted)
      {:ok, {:anthropic, "claude-sonnet-4-5-20250514"}} = Arbor.AI.select_for_sensitivity(:confidential)
  """
  @spec select_for_sensitivity(atom(), keyword()) ::
          {:ok, {atom(), String.t()}} | {:error, :no_candidates}
  defdelegate select_for_sensitivity(sensitivity, opts \\ []),
    to: Arbor.AI.SensitivityRouter,
    as: :select

  @doc """
  Make a sensitivity routing decision with mode-based behavior.

  Returns a `%RoutingDecision{}` struct describing what should happen when
  the current provider can't handle the data sensitivity level. The decision
  includes the routing mode (`:auto`/`:warn`/`:gated`/`:block`) based on
  the agent's trust tier.

  ## Options

  - `:agent_id` — agent ID for trust-tier lookup and per-agent overrides
  - `:candidates` — override the configured candidate pool
  - `:mode` — explicit mode override (bypasses trust-tier resolution)

  ## Examples

      decision = Arbor.AI.sensitivity_routing_decision(:openrouter, "model", :restricted, agent_id: "agent_001")
      decision.action   #=> :rerouted
      decision.mode     #=> :gated
      decision.alternative  #=> {:ollama, "llama3.2"}
  """
  @spec sensitivity_routing_decision(atom(), String.t(), atom() | nil, keyword()) ::
          Arbor.AI.SensitivityRouter.RoutingDecision.t()
  defdelegate sensitivity_routing_decision(provider, model, sensitivity, opts \\ []),
    to: Arbor.AI.SensitivityRouter,
    as: :decide

  @doc """
  Record that content was refused because it is too sensitive for its destination.

  For a caller that gets `{:error, {:sensitivity_blocked, _}}` from `Arbor.LLM` and knows
  the agent. `generate_text/2`, `stream_text/2`, `generate_text_with_tools/2` and
  `acp_managed_send_message/3` do it by themselves.
  """
  @spec record_sensitivity_refusal(String.t() | nil, term()) :: :ok
  defdelegate record_sensitivity_refusal(agent_id, reason),
    to: Arbor.AI.SensitivityRouter,
    as: :record_refusal

  @doc """
  Check if a `{provider, model}` pair can handle data at the given sensitivity.

  Delegates to `BackendTrust.can_see?/3` for model-granular trust checks.

  ## Examples

      Arbor.AI.can_handle_sensitivity?(:anthropic, "claude-sonnet-4-5-20250514", :confidential)
      #=> true

      Arbor.AI.can_handle_sensitivity?(:openrouter, "random/model", :restricted)
      #=> false
  """
  @spec can_handle_sensitivity?(atom(), String.t(), atom()) :: boolean()
  defdelegate can_handle_sensitivity?(provider, model, sensitivity),
    to: Arbor.AI.BackendTrust,
    as: :can_see?

  @doc """
  Resolve the egress tier for an AI provider and optional endpoint.

  This is the public facade for AI-specific destination classification. When
  an endpoint is present, its network locality takes precedence over the
  provider's default trust classification.
  """
  @spec egress_tier_for(atom() | String.t(), String.t() | nil) ::
          Arbor.Contracts.Security.Classification.egress_tier()
  def egress_tier_for(provider, base_url \\ nil)

  def egress_tier_for(provider, base_url) when is_atom(provider) do
    Arbor.AI.BackendTrust.egress_tier_for(provider, base_url)
  end

  def egress_tier_for(provider, base_url) when is_binary(provider) do
    provider =
      case Arbor.Common.SafeAtom.to_existing(provider) do
        {:ok, atom} -> atom
        _ -> nil
      end

    Arbor.AI.BackendTrust.egress_tier_for(provider, base_url)
  end

  # ── Stats & Observability ──

  @doc """
  Get all routing stats as a map keyed by {backend, model}.

  Delegates to `UsageStats.all_stats/0`.

  ## Examples

      stats = Arbor.AI.routing_stats()
      #=> %{
      #=>   {:anthropic, "claude-opus-4"} => %{requests: 47, successes: 46, ...},
      #=>   {:gemini, "gemini-pro"} => %{requests: 23, successes: 21, ...}
      #=> }
  """
  @spec routing_stats() :: map()
  def routing_stats do
    UsageStats.all_stats()
  end

  @doc """
  Get stats for a specific backend (aggregated across all models).

  Delegates to `UsageStats.get_stats/1`.

  ## Examples

      stats = Arbor.AI.backend_stats(:anthropic)
      stats.requests    #=> 47
      stats.successes   #=> 46
      stats.avg_latency_ms #=> 2340.5
  """
  @spec backend_stats(atom()) :: map()
  def backend_stats(backend) when is_atom(backend) do
    UsageStats.get_stats(backend)
  end

  @doc """
  Get all backends sorted by success rate (descending).

  Returns a list of `{backend, success_rate}` tuples.

  Delegates to `UsageStats.reliability_ranking/0`.

  ## Examples

      Arbor.AI.reliability_ranking()
      #=> [{:ollama, 0.991}, {:anthropic, 0.979}, {:gemini, 0.913}]
  """
  @spec reliability_ranking() :: [{atom(), float()}]
  def reliability_ranking do
    UsageStats.reliability_ranking()
  end

  @doc """
  Get current budget status.

  Delegates to `BudgetTracker.get_status/0`.

  ## Examples

      {:ok, status} = Arbor.AI.budget_status()
      status.daily_budget      #=> 10.0
      status.spent_today       #=> 2.35
      status.remaining         #=> 7.65
      status.percent_remaining #=> 0.765
  """
  @spec budget_status() :: {:ok, map()}
  def budget_status do
    BudgetTracker.get_status()
  end

  # ── ACP Session API ──

  @doc """
  Start a new ACP coding agent session.

  Returns `{:ok, pid}` where pid is the AcpSession GenServer.
  The session must be initialized with `acp_create_session/2` before sending messages.

  ## Options

  - `:provider` — provider atom (required): `:claude`, `:codex`, `:gemini`,
    `:antigravity`, etc.
  - `:model` — model string override
  - `:system_prompt` — system prompt for the agent
  - `:cwd` — working directory for the session
  - `:stream_callback` — `fn(update) -> any()` for streaming events
  - `:agent_id` — Arbor agent ID for security integration

  ## Examples

      {:ok, session} = Arbor.AI.acp_start_session(:claude, model: "opus")
  """
  @spec acp_start_session(atom(), keyword()) :: GenServer.on_start()
  def acp_start_session(provider, opts \\ []) do
    if Code.ensure_loaded?(AcpSession) do
      AcpSession.start_link(Keyword.put(opts, :provider, provider))
    else
      {:error, :acp_not_available}
    end
  end

  @doc """
  Create a new session on a started ACP agent.

  ## Options

  - `:cwd` — working directory override
  """
  @spec acp_create_session(GenServer.server(), keyword()) :: {:ok, map()} | {:error, term()}
  def acp_create_session(session, opts \\ []) do
    AcpSession.create_session(session, opts)
  end

  @doc false
  @spec acp_provider_session_id(term()) :: {:ok, String.t()} | {:error, term()}
  def acp_provider_session_id(info), do: AcpSession.provider_session_id(info)

  @doc """
  Send a message/prompt to an ACP session.

  Blocks until the agent returns a response.
  """
  @spec acp_send_message(GenServer.server(), String.t(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def acp_send_message(session, content, opts \\ []) do
    AcpSession.send_message(session, content, opts)
  end

  @doc false
  @spec classify_acp_prompt_failure(term()) ::
          AcpPromptFailure.failure() | :none
  def classify_acp_prompt_failure(result), do: AcpPromptFailure.classify(result)

  @doc """
  Resume an existing ACP session by session ID.

  ## Options

  - `:timeout` — resume timeout (default: 120_000)
  """
  @spec acp_resume_session(GenServer.server(), String.t(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def acp_resume_session(session, session_id, opts \\ []) do
    AcpSession.resume_session(session, session_id, opts)
  end

  @doc """
  Close an ACP session and disconnect from the agent.
  """
  @spec acp_close_session(GenServer.server()) :: :ok
  def acp_close_session(session) do
    AcpSession.close(session)
  end

  @doc """
  List all known ACP provider atoms from the catalog — native + adapted +
  any `config :arbor_ai, :acp_providers` overrides.

  This is the authoritative provider allowlist: callers that gate on provider
  identity (e.g. `Arbor.Actions.Acp`) should derive from this rather than
  duplicating a static list, so adding an agent to the catalog is the only edit.
  """
  @spec acp_providers() :: [atom()]
  def acp_providers do
    if Code.ensure_loaded?(AcpSession.Config) do
      AcpSession.Config.list_providers() |> Enum.map(&elem(&1, 0))
    else
      []
    end
  end

  @doc """
  Exact capability addresses of the file tools of a coding agent.

  `:read` are the tools that read, list and search files, `:edit` the ones that
  change them, each under every name a provider uses for it. Grants and trust
  rules for such an agent come from here. No tool that runs commands is included:
  that also needs `arbor://shell/exec/<command>`, and a person is asked.
  """
  @spec acp_tool_uris(:read | :edit) :: [String.t()]
  def acp_tool_uris(class) when class in [:read, :edit],
    do: Enum.map(AcpSession.ToolClass.file_tools(class), &"arbor://acp/tool/#{&1}")

  @doc """
  ACP providers that can be held to `acp_tool_uris(:read)`.

  The others run commands to read files, or ask under names that do not say what
  a tool does, so a read-only task cannot be given to them.
  """
  @spec acp_read_only_providers() :: [atom()]
  defdelegate acp_read_only_providers, to: AcpSession.ToolClass, as: :read_only_providers

  @doc """
  Return a non-mutating, static readiness observation for an ACP provider.

  The provider may be a known provider atom or its bounded string name. The
  result is a JSON-clean envelope containing a canonical provider observation
  and its digest. Authentication and live model availability are not probed.
  """
  @spec acp_provider_readiness(atom() | String.t(), String.t() | nil) :: map()
  def acp_provider_readiness(provider, requested_model \\ nil) do
    AcpSession.Readiness.observe(provider, requested_model)
  end

  @doc """
  Return bounded provider budget and quota evidence with its canonical digest.

  The snapshot's spend fields are marginal API spend in USD. A zero spend
  value does not mean a subscription or local route is economically free;
  `subscription_capacity_state` remains explicit and defaults to `unknown`.

  Provider-specific remaining spend is present only when
  `:provider_spend_ceilings_usd` explicitly configures that provider. The
  aggregate daily budget is never assigned to an individual provider.

  `:observed_at` (a `DateTime`) and `:expiry_seconds` are injectable for
  deterministic callers and tests. The normal expiry is short and bounded.
  """
  @spec provider_budget_snapshot(atom() | String.t(), keyword()) ::
          {:ok, %{snapshot: map(), digest: String.t()}}
          | {:error, :unavailable | :malformed}
  def provider_budget_snapshot(provider, opts \\ []) do
    ProviderControlPlane.snapshot(provider, opts)
  end

  @doc "Return bounded snapshots for every provider present in the two trackers."
  @spec provider_budget_snapshots(keyword()) ::
          {:ok, [%{snapshot: map(), digest: String.t()}]}
          | {:error, :unavailable | :malformed}
  def provider_budget_snapshots(opts \\ []) do
    ProviderControlPlane.snapshots(opts)
  end

  @doc """
  Refresh one exact OAuth route's provider-reported model catalog.

  Production-owned write path: fetches through `Arbor.LLM.Accounts.subscription_catalog/2`
  (network + credentials live there) and publishes only a contract-valid
  `ProviderModelCatalog` into the supervised exact-route cache. Rejected
  publishes leave the last valid catalog untouched.

  Accepts only exact `openai_oauth` / `xai_oauth` identities and closed
  non-callback options (at most `:timeout_ms`). Caller-supplied credential,
  request, or clock callbacks are rejected — they must not forge cache state.
  Route selection / composition must use the cache read path, not this refresh
  boundary.
  """
  @spec refresh_oauth_model_catalog(atom() | String.t(), keyword()) ::
          {:ok, Arbor.Contracts.LLM.ProviderModelCatalog.t()} | {:error, term()}
  def refresh_oauth_model_catalog(route, opts \\ []) do
    ProviderModelCatalogRefresh.refresh(route, opts)
  end

  @doc """
  Read one exact-route cached `ProviderModelCatalog` without network or
  credential work.

  Returns `{:error, :miss}` when the store is up but empty for that route, and
  `{:error, :unavailable}` when the supervised store process is down.
  """
  @spec fetch_oauth_model_catalog(atom() | String.t()) ::
          {:ok, Arbor.Contracts.LLM.ProviderModelCatalog.t()}
          | {:error, :miss | :unavailable | :rejected | :malformed}
  def fetch_oauth_model_catalog(route) do
    ProviderModelCatalogStore.fetch_sync(route)
  end

  @doc """
  Bounded snapshot of every currently cached OAuth model catalog, keyed by
  exact route string. Values are JSON-clean catalog maps.
  """
  @spec oauth_model_catalog_snapshot(keyword()) ::
          {:ok, %{optional(String.t()) => map()}} | {:error, :unavailable | :malformed}
  def oauth_model_catalog_snapshot(opts \\ []) do
    ProviderModelCatalogStore.snapshot_sync(opts)
  end

  @doc "Return the bounded readiness state for the strict provider-route profile."
  @spec provider_route_readiness_status() :: map()
  def provider_route_readiness_status do
    ProviderRouteReadiness.status()
  end

  @doc "Ensure the currently admitted production provider routes are ready."
  @spec ensure_provider_route_readiness() :: :ok | {:ok, :disabled} | {:error, atom()}
  def ensure_provider_route_readiness do
    case RouteInputAssembler.production_requirements() do
      {:ok, %{enabled: false}} -> {:ok, :disabled}
      {:ok, requirements} -> ProviderRouteReadiness.ensure_ready(requirements)
      {:error, _reason} -> {:error, :unavailable}
    end
  end

  @doc "Retry provider-route catalog/auth observation, including permanent failures."
  @spec refresh_provider_route_readiness() ::
          {:ok, :scheduled | :already_running} | {:error, atom()}
  def refresh_provider_route_readiness do
    ProviderRouteReadiness.manual_refresh()
  end

  @doc """
  Persist one validated provider usage fact to the durable daily ledger.

  Writes exactly one canonical event into the UTC daily stream
  `provider_usage:v1:YYYY-MM-DD` with type `arbor.provider_usage.v1`. Exact
  replay of the same `event_id` and payload is idempotent; reuse of that ID
  with changed content returns `:event_identity_conflict`.

  Options:
  - `:target` — closed per-call ledger target for isolated tests
  - `:append_timeout_ms` — forwarded to the persistence append path
  """
  @spec record_provider_usage(term(), keyword()) :: {:ok, map()} | {:error, term()}
  def record_provider_usage(attrs, opts \\ []) do
    ProviderUsageLedger.record_provider_usage(attrs, opts)
  end

  @doc "Record durable exact OAuth provider-route failure evidence."
  @spec record_provider_route_failure(map(), keyword()) :: {:ok, map()} | {:error, term()}
  def record_provider_route_failure(attrs, opts \\ []) do
    ProviderRouteEvidence.record_failure(attrs, opts)
  end

  @doc "Record durable exact OAuth provider-route quota evidence."
  @spec record_provider_route_quota(map(), keyword()) :: {:ok, map()} | {:error, term()}
  def record_provider_route_quota(attrs, opts \\ []) do
    ProviderRouteEvidence.record_quota(attrs, opts)
  end

  @doc "Read the bounded durable exact OAuth provider-route evidence snapshot."
  @spec provider_route_evidence_snapshot(keyword()) ::
          {:ok, map()} | {:error, :unavailable | :malformed | :invalid_options}
  def provider_route_evidence_snapshot(opts \\ []) do
    ProviderRouteEvidence.snapshot_status(opts)
  end

  @doc "Read bounded durable exact OAuth route-failure evidence."
  @spec provider_route_failure_evidence_snapshot(keyword()) ::
          {:ok, map()} | {:error, :unavailable | :malformed | :invalid_options}
  def provider_route_failure_evidence_snapshot(opts \\ []) do
    ProviderRouteEvidence.route_failure_snapshot(opts)
  end

  @doc "Read bounded durable exact OAuth quota evidence."
  @spec provider_route_quota_evidence_snapshot(keyword()) ::
          {:ok, map()} | {:error, :unavailable | :malformed | :invalid_options}
  def provider_route_quota_evidence_snapshot(opts \\ []) do
    ProviderRouteEvidence.quota_snapshot(opts)
  end

  @doc "Return durable exact OAuth provider-route evidence authority status."
  @spec provider_route_evidence_status() :: map()
  def provider_route_evidence_status do
    ProviderRouteEvidence.status()
  end

  @doc """
  Project one UTC daily provider usage aggregate with bounded provider buckets.

  Performs bounded forward paging from event number 1 and returns a JSON-clean
  aggregate. Nil cost or subscription units increment the corresponding unknown
  counters and are never treated as known free usage.

  Options:
  - `:target` — closed per-call ledger target for isolated tests
  - `:page_size`, `:max_events`, `:max_providers` — closed positive bounds
  """
  @spec provider_usage_daily(term(), keyword()) :: {:ok, map()} | {:error, term()}
  def provider_usage_daily(date, opts \\ []) do
    ProviderUsageLedger.provider_usage_daily(date, opts)
  end

  @doc """
  Assemble a strict ProviderRouter input from the reviewed application profile.

  Loads `config :arbor_ai, :provider_route_profile` only — no per-run profile
  injection. Returns `{:error, :disabled}` when the profile is absent or not
  explicitly enabled so callers preserve legacy dispatch. When enabled,
  assembly failures are terminal (`{:error, {:route_assembly_failed, reason}}`).

  `task_class` may be a bounded string or `nil` (profile default). Every other
  non-nil value is rejected — maps, integers, atoms, and lists must not silently
  become the profile default.
  """
  @spec assemble_provider_route_input(String.t() | nil) ::
          {:ok, map()}
          | {:error, :disabled}
          | {:error, {:route_assembly_failed, term()}}
  def assemble_provider_route_input(task_class \\ nil)

  def assemble_provider_route_input(nil) do
    assemble_and_gate_provider_route_input([])
  end

  def assemble_provider_route_input(task_class) when is_binary(task_class) do
    assemble_and_gate_provider_route_input(task_class: task_class)
  end

  def assemble_provider_route_input(_task_class) do
    {:error, {:route_assembly_failed, :invalid_task_class}}
  end

  @doc """
  Assemble once, decide the primary ProviderRouter route, and freeze its closed
  scalar wire identity for Session binding.

  Production calls `assemble_provider_route_input/1` exactly once, then reuses
  Dispatch's destination binder on only the primary route. Returns that original
  assembled input unchanged plus a closed `%{destination, provider, runtime, model}`
  map whose destination is byte-identical to the route later authorized by
  Dispatch. Fallbacks, catalog structs, and rationale never escape.

  Input policy matches `assemble_provider_route_input/1` (`nil` or binary task
  class). Disabled routing remains `{:error, :disabled}`. Post-assemble plan,
  bind, or projection failures collapse to `{:error, :route_freeze_failed}`.
  """
  @spec freeze_provider_route(String.t() | nil) ::
          {:ok,
           %{
             provider_route_input: map(),
             route: %{
               destination: String.t(),
               provider: String.t(),
               runtime: String.t(),
               model: String.t()
             }
           }}
          | {:error, :disabled}
          | {:error, :route_freeze_failed}
          | {:error, {:route_assembly_failed, term()}}
  def freeze_provider_route(task_class \\ nil)

  def freeze_provider_route(nil), do: do_freeze_provider_route(nil)

  def freeze_provider_route(task_class) when is_binary(task_class),
    do: do_freeze_provider_route(task_class)

  def freeze_provider_route(_task_class) do
    {:error, {:route_assembly_failed, :invalid_task_class}}
  end

  defp do_freeze_provider_route(task_class) do
    case assemble_provider_route_input(task_class) do
      {:ok, input} ->
        case Dispatch.prepare_frozen_primary_route(input) do
          {:ok, route} ->
            {:ok, %{provider_route_input: input, route: route}}

          _ ->
            {:error, :route_freeze_failed}
        end

      {:error, :disabled} = error ->
        error

      {:error, {:route_assembly_failed, _}} = error ->
        error

      _ ->
        {:error, :route_freeze_failed}
    end
  end

  defp assemble_and_gate_provider_route_input(opts) do
    with {:ok, input} <- RouteInputAssembler.assemble(opts),
         {:ok, requirements} <- RouteInputAssembler.requirements_for_catalog(input.catalog),
         :ok <- gate_provider_route_input(requirements) do
      {:ok, input}
    else
      {:error, :disabled} -> {:error, :disabled}
      # The binding must wrap the WHOLE match. `{:error, {..} = error}` binds
      # `error` to the INNER tuple, so this returned a bare
      # `{:route_assembly_failed, reason}` — violating this function's own spec
      # and leaving callers' `case` with no matching clause. Every route
      # assembly failure therefore raised inside the caller instead of being
      # handled as an error.
      {:error, {:route_assembly_failed, _reason}} = error -> error
      {:error, reason} -> {:error, {:route_assembly_failed, {:provider_route_readiness, reason}}}
    end
  end

  defp gate_provider_route_input(%{enabled: true} = requirements) do
    case ProviderRouteReadiness.ensure_ready(requirements) do
      :ok -> :ok
      {:ok, :disabled} -> {:error, :provider_route_readiness_unavailable}
      {:error, reason} -> {:error, reason}
    end
  end

  defp gate_provider_route_input(%{enabled: false}), do: :ok

  @doc """
  Synchronously feed one classified LLM failure into AI-owned control-plane state.

  Pure classification stays in `Arbor.AI.LLMError.classify/1`. This facade is the
  only production write boundary:

  * exact OAuth route + exact `{type, code}` quota pair → durable provider-route evidence, then a best-effort `QuotaTracker` mirror
  * exact OAuth route + exact `{type, code}` route-failure pair → durable provider-route evidence, then a best-effort `RouteFailureStore` mirror
  * type-only maps, aliases, missing route/code, or non-OAuth providers → `{:ok, :noop}`

  Returns `{:ok, :recorded}` after the store acknowledges a required write,
  `{:ok, :noop}` for deliberate no-ops, or `{:error, reason}` when a required
  write fails. Never raises.
  """
  @spec record_classified_llm_failure(map()) ::
          {:ok, :recorded} | {:ok, :noop} | {:error, term()}
  def record_classified_llm_failure(error_info) when is_map(error_info) do
    with {:ok, provider} <- exact_oauth_provider(Map.get(error_info, :provider)),
         effect when effect != :none <- LLMError.control_plane_effect(error_info),
         {:ok, code} <- exact_effect_code(error_info) do
      case effect do
        {:quota, :rate_limited} ->
          available_at = quota_available_at(error_info)

          case record_provider_route_quota(%{route: provider, available_at: available_at}) do
            {:ok, _receipt} ->
              _ = mirror_quota(provider, available_at)
              {:ok, :recorded}

            {:error, _reason} ->
              {:error, :quota_write_failed}
          end

        {:route_failure, class} ->
          attrs = %{
            route: provider,
            class: class,
            code: code,
            retryable: Map.get(error_info, :retryable) == true,
            retry_after_ms: bounded_retry_after(Map.get(error_info, :retry_after_ms))
          }

          case record_provider_route_failure(attrs) do
            {:ok, _receipt} ->
              _ = mirror_route_failure(attrs)
              {:ok, :recorded}

            {:error, _reason} ->
              {:error, :route_failure_write_failed}
          end
      end
    else
      _ -> {:ok, :noop}
    end
  rescue
    _ -> {:error, :record_failed}
  catch
    :exit, _ -> {:error, :record_failed}
    _, _ -> {:error, :record_failed}
  end

  def record_classified_llm_failure(_), do: {:ok, :noop}

  defp mirror_quota(provider, available_at) do
    QuotaTracker.mark_quota_exhausted_sync(provider, until: available_at, message: "rate limited")
  catch
    _, _ -> :ok
  end

  defp mirror_route_failure(attrs) do
    RouteFailureStore.put_sync(attrs)
  catch
    _, _ -> :ok
  end

  defp quota_available_at(error_info) do
    case bounded_retry_after(Map.get(error_info, :retry_after_ms)) do
      ms when is_integer(ms) and ms > 0 -> DateTime.add(DateTime.utc_now(), ms, :millisecond)
      _ -> DateTime.add(DateTime.utc_now(), 6 * 60 * 60, :second)
    end
  end

  defp exact_oauth_provider(provider) when provider in [:openai_oauth, :xai_oauth],
    do: {:ok, provider}

  defp exact_oauth_provider(provider) when provider in ["openai_oauth", "xai_oauth"] do
    {:ok, String.to_existing_atom(provider)}
  end

  defp exact_oauth_provider(_), do: :error

  defp exact_effect_code(%{code: code}) when is_binary(code) and code != "", do: {:ok, code}
  defp exact_effect_code(_), do: :error

  defp bounded_retry_after(ms) when is_integer(ms) and ms >= 0 and ms <= @max_retry_after_ms,
    do: ms

  defp bounded_retry_after(_), do: nil

  @doc "Whether `provider` is a known ACP provider in the catalog."
  @spec acp_known_provider?(atom()) :: boolean()
  def acp_known_provider?(provider) when is_atom(provider), do: provider in acp_providers()
  def acp_known_provider?(_), do: false

  @doc """
  Classify whether an ACP resume failed for a structural, recoverable reason.

  Exact matches only:

  - `{:unsupported_capability, :load_session}` — provider lacks resume
  - string-keyed wire error with `"code" => -32002` (ACP resource not found)
  - string-keyed JSON-RPC internal error (`"code" => -32603`) whose nested
    `"data" => %{"code" => "FS_NOT_FOUND"}` proves the provider session's path
    is gone (workspace rebinding / deleted worktree)

  Provider message/detail text is never inspected. Generic `-32603`, auth,
  transport, timeout, rate-limit, and atom-keyed lookalikes are
  `:not_resume_unavailable` (fail closed — do not start a fresh conversation).
  """
  @spec classify_resume_unavailability(term()) :: :resume_unavailable | :not_resume_unavailable
  def classify_resume_unavailability({:unsupported_capability, :load_session}),
    do: :resume_unavailable

  def classify_resume_unavailability(%{"code" => -32_002}), do: :resume_unavailable

  def classify_resume_unavailability(%{
        "code" => -32_603,
        "data" => %{"code" => "FS_NOT_FOUND"}
      }),
      do: :resume_unavailable

  def classify_resume_unavailability(_reason), do: :not_resume_unavailable

  # -- ACP Pool API --

  @doc """
  Checkout an ACP session from the pool for the given agent.

  Returns `{:ok, session_pid}` on success. The session must be returned
  via `acp_checkin/1` when done.

  Reuse is fail-closed over the full `Arbor.AI.AcpPool.SessionProfile`.
  **Matching identity** includes `task_id`, `cwd`, and `model` together with
  agent identity, structured workspace plan, tool workspace scope, tools, trust
  domain, and immutable startup fingerprint. Different coding tasks never
  inherit another task's provider conversation or cwd implicitly; cross-task
  continuity is only via explicit managed resume (`session_id` on
  `acp_managed_start_session/2`).

  ## Options

  - `:model` — model override (immutable `SessionProfile` matching identity)
  - `:cwd` — explicit session working directory (canonicalized; matching identity)
  - `:workspace` — binary path (legacy cwd/ToolServer alias) **or** structured
    session plan participating in profile matching:
    - `{:directory, path}` — absolute directory binding
    - `{:worktree, opts}` — worktree plan binding (normalized plan identity)
  - `:task_id` — coding task scope for pool matching identity
  - `:agent_id` — owning agent (`nil` matches only `nil`)
  - `:timeout` — checkout timeout (default: 30_000)
  """
  @spec acp_checkout(atom(), keyword()) :: {:ok, pid()} | {:error, term()}
  def acp_checkout(agent, opts \\ []) do
    alias Arbor.AI.AcpPool

    if Code.ensure_loaded?(AcpPool) and is_pid(Process.whereis(AcpPool)) do
      AcpPool.checkout(agent, opts)
    else
      {:error, :pool_not_available}
    end
  end

  @doc """
  Return a session to the ACP pool.

  Compatible non-tool sessions become idle for same-profile reuse.
  Tool-enabled sessions are closed on checkin because provider MCP registration
  is immutable; the next checkout mints a fresh process and ToolServer.
  """
  @spec acp_checkin(pid()) :: :ok | {:error, term()}
  def acp_checkin(session) do
    alias Arbor.AI.AcpPool

    if Code.ensure_loaded?(AcpPool) and is_pid(Process.whereis(AcpPool)) do
      AcpPool.checkin(session)
    else
      {:error, :pool_not_available}
    end
  end

  @doc """
  Get ACP pool status for all providers.
  """
  @spec acp_pool_status() :: map() | {:error, term()}
  def acp_pool_status do
    alias Arbor.AI.AcpPool

    if Code.ensure_loaded?(AcpPool) and is_pid(Process.whereis(AcpPool)) do
      AcpPool.status()
    else
      {:error, :pool_not_available}
    end
  end

  @doc """
  Settle every idle `AcpPool` session for an exact nonblank `task_id` +
  `agent_id` pair.

  The second identity is the SessionProfile agent/principal. Matches
  `SessionProfile.task_id` and `SessionProfile.agent_id` exactly. Checked-out
  matches refuse without removing any matching entry. Idle matches are
  detached from pool indexes and closed under a shared deadline before success
  so callers may safely remove the session cwd/worktree. Closing does not block
  unrelated pool operations; in-progress settlements continue if the caller
  exits or times out.

  When the pool process is not running there are no pool-owned sessions to
  settle — returns idempotent success with `settled_count: 0`. Busy or
  unconfirmed closes return `{:error, reason}` so callers fail closed.

  Receipts use the single canonical identity field `agent_id` (never PIDs).
  """
  @spec acp_settle_task_sessions(String.t(), String.t(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def acp_settle_task_sessions(task_id, agent_id, opts \\ [])

  def acp_settle_task_sessions(task_id, agent_id, opts)
      when is_binary(task_id) and is_binary(agent_id) and is_list(opts) do
    alias Arbor.AI.AcpPool

    task_id = String.trim(task_id)
    agent_id = String.trim(agent_id)

    if task_id == "" or agent_id == "" do
      {:error, :invalid_task_agent}
    else
      if Code.ensure_loaded?(AcpPool) and is_pid(Process.whereis(AcpPool)) do
        AcpPool.settle_task_sessions(task_id, agent_id, opts)
      else
        {:ok,
         %{
           "agent_id" => agent_id,
           "settled_count" => 0,
           "status" => "settled",
           "task_id" => task_id
         }}
      end
    end
  end

  def acp_settle_task_sessions(_task_id, _agent_id, _opts), do: {:error, :invalid_task_agent}

  # -- Managed ACP Session API (opaque durable handles) --

  @doc """
  Start a managed ACP session and return a JSON-clean opaque handle.

  The live caller process becomes the session owner (any `:owner` / `:owner_pid`
  option is stripped). PIDs stay inside the AI-owned registry; callers receive
  only `worker_session_id` metadata suitable for Engine context / checkpoints.

  ## Options

  - `:use_pool` / `:pooled` - checkout from `AcpPool` instead of starting a
    temporary managed child (default: false). Pooled coding checkouts are
    task-scoped: `:task_id` is included in pool profile matching so another
    task cannot reuse this process's provider conversation or cwd.
  - `:return_to_pool` - on owner death / close of a pooled session, check in
    rather than hard-close (default: true when pooled). Explicit close may
    override this stored default via `acp_managed_close_session/2`.
  - `:create_session` - when pooled, force `create_session` on checkout
    (default: false; pooled sessions are often pre-created)
  - `:task_id` / `:principal_id` / `:agent_id` - cross-process resume authority
    (both non-empty `task_id` and principal required for non-owner access).
    `:agent_id` is also forwarded to the session/pool so ACP file/exec callbacks
    authorize as the owning agent. `:task_id` is also forwarded to the pool for
    SessionProfile scoping and is stripped before `AcpSession` start.
  - `:session_id` - resume an existing provider session after start on a fresh
    or same-task-compatible local process (explicit cross-task continuity only;
    never inferred from an idle pool entry of another task)
  - `:model`, `:cwd`, `:timeout`, `:client_opts`, `:agent_id` - forwarded to the
    session / pool as immutable reuse boundaries where applicable
  - `:session_module`, `:pool_module`, `:supervisor`, `:server` - injectable for
    tests (defaults: `AcpSession`, `AcpPool`, managed supervisor/registry)

  ## Returns

  `{:ok, meta}` where meta includes `worker_session_id`, `session_id` (provider),
  `provider`, `model`, `status`, `pooled` - no PID/ref/function/struct.
  """
  @spec acp_managed_start_session(atom(), keyword()) :: {:ok, map()} | {:error, term()}
  def acp_managed_start_session(provider, opts \\ []) when is_atom(provider) do
    Arbor.AI.AcpManaged.start_session(provider, opts)
  end

  @doc false
  @spec bind_grok_worktree(String.t(), String.t()) :: {:ok, term()} | {:error, term()}
  def bind_grok_worktree(repository_root, worktree_root) do
    Arbor.AI.AcpSession.GrokSandbox.bind(repository_root, worktree_root)
  end

  @doc false
  @spec grok_worktree_exclusion_relative_paths() :: [String.t()]
  def grok_worktree_exclusion_relative_paths do
    Arbor.AI.AcpSession.GrokSandbox.worktree_exclusion_relative_paths()
  end

  @doc false
  @spec grok_excluded_worktree_path?(term()) :: boolean()
  def grok_excluded_worktree_path?(path) do
    Arbor.AI.AcpSession.GrokSandbox.excluded_worktree_path?(path)
  end

  @doc """
  Send a message on a managed ACP session.

  Authority is resolved quickly in the registry; the actual `AcpSession`
  call runs in the **original facade caller process** so caller-death prompt
  cancellation remains owned by the task process (not the registry).
  """
  @spec acp_managed_send_message(String.t(), String.t(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def acp_managed_send_message(worker_session_id, content, opts \\ [])
      when is_binary(worker_session_id) and is_binary(content) do
    Arbor.AI.AcpManaged.send_message(worker_session_id, content, opts)
  end

  @doc """
  Deliver a JSON-clean task control to exactly one managed ACP session.

  Resolution is by the nonblank `task_id` and `principal_id` pair only. Worker
  handles and session PIDs are deliberately not accepted as task-control
  authority. While a prompt is active the result is immediately
  `{:ok, :queued, :same_session_follow_up}`; an idle session returns
  `{:ok, :deferred, :same_session_follow_up}`.
  """
  @spec acp_managed_deliver_task_control(String.t(), String.t(), map(), keyword()) ::
          {:ok, :queued | :delivered | :deferred, :same_session_follow_up} | {:error, term()}
  def acp_managed_deliver_task_control(task_id, principal_id, control, opts \\ [])
      when is_binary(task_id) and is_binary(principal_id) and is_map(control) do
    Arbor.AI.AcpManaged.deliver_task_control(task_id, principal_id, control, opts)
  end

  @doc "Return the provider's operator-declared ACP task-control capabilities."
  @spec acp_task_control_capabilities(atom()) :: map()
  def acp_task_control_capabilities(provider) when is_atom(provider) do
    AcpSession.Config.task_control_capabilities(provider)
  end

  @doc """
  Query managed session status (JSON-clean).

  Registry authority check is quick; live status is read from the session
  process by the facade caller. Returns fields needed by action migration:
  `worker_session_id`, provider `session_id`, `provider`, `model`, `status`,
  `pooled`, `context_pressure`, `context_tokens`, and `usage`.

  If live status fails/raises/exits, returns `{:error, :session_unavailable}`
  without inventing metadata or invalidating a still-live handle.
  """
  @spec acp_managed_session_status(String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def acp_managed_session_status(worker_session_id, opts \\ [])
      when is_binary(worker_session_id) do
    Arbor.AI.AcpManaged.session_status(worker_session_id, opts)
  end

  @doc """
  Close a managed ACP session or return a pooled session to the pool.

  Idempotent: closing an unknown/already-closed handle returns success with
  `status: "already_closed"`.

  For pooled sessions, `return_to_pool: true|false` on this call overrides the
  stored close policy for the explicit close only. Owner-death cleanup still
  uses the policy stored at start.
  """
  @spec acp_managed_close_session(String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def acp_managed_close_session(worker_session_id, opts \\ [])
      when is_binary(worker_session_id) do
    Arbor.AI.AcpManaged.close_session(worker_session_id, opts)
  end

  @doc """
  Return a bounded, read-only inventory of volatile managed ACP sessions.

  Accepted options are `:caller_id`, optional `:task_id` and `:principal_id`
  filters, and optional `:max_items`.
  """
  @spec acp_managed_session_inventory(keyword() | map()) :: {:ok, map()} | {:error, term()}
  def acp_managed_session_inventory(opts) when is_list(opts) or is_map(opts) do
    Arbor.AI.AcpManaged.public_session_inventory(opts)
  end

  def acp_managed_session_inventory(_opts),
    do: {:error, :invalid_session_inventory_options}

  @doc """
  Source-owned compare-and-settle for one managed ACP session.

  Accepts only `%{"resource_id" => handle, "expected_identity" => identity}`
  where `resource_id` is a canonical `acp_worker_<32 lowercase hex>` handle and
  `expected_identity` is the exact closed inventory identity emitted by
  reconciliation. Authority is enforced by the Actions apply path; this facade
  performs source-owned mutation only.

  Receipts and errors are JSON-clean (no PID, monitor ref, cleanup token, or
  internal module).
  """
  @spec acp_managed_compare_and_settle_session(map(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def acp_managed_compare_and_settle_session(fields, opts \\ [])

  def acp_managed_compare_and_settle_session(fields, opts)
      when is_map(fields) and not is_struct(fields) and is_list(opts) do
    if settle_fields_shape?(fields) do
      Arbor.AI.AcpManaged.compare_and_settle_session(fields, opts)
    else
      {:error, :invalid_reconciliation_settle_fields}
    end
  end

  def acp_managed_compare_and_settle_session(_fields, _opts),
    do: {:error, :invalid_reconciliation_settle_fields}

  defp settle_fields_shape?(fields) when is_map(fields) do
    Map.keys(fields) |> Enum.sort() == ["expected_identity", "resource_id"]
  end

  defp settle_fields_shape?(_fields), do: false

  # ===========================================================================
  # Private Helpers
  # ===========================================================================

  # ── Tool-calling helpers ──

  defp with_llm_deadline(opts, default_timeout, fun) when is_function(fun, 2) do
    with {:ok, opts, timeout} <- Arbor.LLM.normalize_timeout_options(opts, default_timeout) do
      Arbor.LLM.run_with_deadline(
        fn -> fun.(opts, timeout) end,
        timeout,
        Arbor.LLM.RequestTimeoutError.exception(timeout_ms: timeout)
      )
    end
  end

  # SECURITY: Snapshot provider and model from Application config at the call boundary.
  # This prevents TOCTOU races where another process could change the global config
  # between our read and use. Idempotent — if already snapshotted (present in opts),
  # the existing values are kept.
  #
  # The `:content_owner` is a name for the record of a refusal. It stays here, so that nothing
  # behind this boundary can take it for the agent that makes the call.
  @spec snapshot_config(keyword()) :: keyword()
  defp snapshot_config(opts) do
    opts
    |> Keyword.delete(:content_owner)
    |> Keyword.put_new_lazy(:provider, fn -> Config.default_provider() end)
    |> Keyword.put_new_lazy(:model, fn -> Config.default_model() end)
  end

  # ===========================================================================
  # Private Helpers - Embedding
  # ===========================================================================

  # Snapshot embedding config at entry point, similar to snapshot_config for generation.
  # Ensures provider and model are resolved from config if not provided.
  @spec snapshot_embedding_config(keyword()) :: keyword()
  defp snapshot_embedding_config(opts) do
    case Keyword.get(opts, :provider) do
      nil ->
        if Application.get_env(:arbor_ai, :embedding_test_fallback, false) do
          # Test/CI stub: force the deterministic hash backend ahead of
          # any routing-config discovery. Otherwise discovery would pin
          # `:provider` to the first configured provider (e.g. `:ollama`)
          # and route real embeddings through a (slow) local server even
          # when generation legitimately uses Ollama. Generation routing
          # is unaffected — this only governs the embedding entry point.
          opts
          |> Keyword.put_new(:provider, :test)
          |> Keyword.put_new(:model, "test-hash-768d")
        else
          # Resolve from config and inject provider + model
          config = embedding_config()

          case config.providers do
            [{backend, model} | _] ->
              opts
              |> Keyword.put_new(:provider, backend)
              |> Keyword.put_new(:model, model)

            _ ->
              opts
          end
        end

      _provider ->
        # Provider already specified, ensure model has a default
        opts
        |> Keyword.put_new_lazy(:model, fn ->
          case Keyword.get(opts, :provider) do
            :ollama -> "nomic-embed-text"
            :lmstudio -> "text-embedding"
            :openai -> "text-embedding-3-small"
            :test -> "test-hash-768d"
            _ -> "nomic-embed-text"
          end
        end)
    end
  end

  # Legacy embedding path — uses the old backend modules directly
  defp embed_via_legacy(text, opts) do
    case resolve_embedding_provider(opts) do
      {:ok, {module, provider_opts}} ->
        module.embed(text, Keyword.merge(provider_opts, opts))

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp embed_batch_via_legacy(texts, opts) do
    case resolve_embedding_provider(opts) do
      {:ok, {module, provider_opts}} ->
        module.embed_batch(texts, Keyword.merge(provider_opts, opts))

      {:error, reason} ->
        {:error, reason}
    end
  end

  # Resolve which embedding provider module to use.
  #
  # Priority:
  # 1. Explicit :provider opt → use that provider directly
  # 2. Config-based discovery → read embedding_routing config, filter by availability
  # 3. TestEmbedding fallback if embedding_test_fallback: true
  @spec resolve_embedding_provider(keyword()) ::
          {:ok, {module(), keyword()}} | {:error, term()}
  defp resolve_embedding_provider(opts) do
    case Keyword.get(opts, :provider) do
      nil ->
        resolve_from_config(opts)

      provider when is_atom(provider) ->
        case provider_to_module(provider) do
          {:ok, module} -> {:ok, {module, [provider: provider]}}
          :error -> {:error, {:unknown_provider, provider}}
        end
    end
  end

  # Inline embedding provider discovery (replaces Router.route_embedding/1).
  # Reads the embedding_routing config, filters by ProviderCatalog availability,
  # and returns the first available provider module.
  defp resolve_from_config(opts) do
    config = embedding_config()
    prefer = Keyword.get(opts, :prefer, config.preferred)
    providers = sort_embedding_providers(config.providers, prefer)

    available =
      Enum.filter(providers, fn {backend, _model} ->
        embedding_backend_available?(backend)
      end)

    case pick_embedding_provider(available) do
      {:ok, _} = result ->
        result

      {:error, :no_embedding_providers} ->
        # Try cloud fallback if configured
        if config.fallback_to_cloud do
          cloud_available =
            config.providers
            |> sort_embedding_providers(:cloud)
            |> Enum.filter(fn {backend, _model} -> embedding_backend_available?(backend) end)

          case pick_embedding_provider(cloud_available) do
            {:ok, _} = result -> result
            {:error, _} -> maybe_test_fallback()
          end
        else
          maybe_test_fallback()
        end
    end
  end

  defp pick_embedding_provider([{backend, model} | _]) do
    case provider_to_module(backend) do
      {:ok, module} -> {:ok, {module, [provider: backend, model: model]}}
      :error -> {:error, {:unknown_provider, backend}}
    end
  end

  defp pick_embedding_provider([]), do: {:error, :no_embedding_providers}

  defp maybe_test_fallback do
    if Application.get_env(:arbor_ai, :embedding_test_fallback, false) do
      {:ok, {TestEmbedding, [provider: :test]}}
    else
      {:error, :no_embedding_providers}
    end
  end

  @default_embedding_config %{
    preferred: :local,
    providers: [
      {:ollama, "nomic-embed-text"},
      {:lmstudio, "text-embedding"},
      {:openai, "text-embedding-3-small"}
    ],
    fallback_to_cloud: true
  }

  defp embedding_config do
    default = @default_embedding_config
    config = Application.get_env(:arbor_ai, :embedding_routing, %{})

    %{
      preferred: Map.get(config, :preferred, default.preferred),
      providers: Map.get(config, :providers, default.providers),
      fallback_to_cloud: Map.get(config, :fallback_to_cloud, default.fallback_to_cloud)
    }
  end

  @cloud_embedding_providers [:openai, :anthropic, :gemini, :cohere]

  defp sort_embedding_providers(providers, :cloud) do
    {cloud, local} =
      Enum.split_with(providers, fn {backend, _model} ->
        backend in @cloud_embedding_providers
      end)

    cloud ++ local
  end

  defp sort_embedding_providers(providers, _prefer), do: providers

  # Check if an embedding backend is available via ProviderCatalog (runtime bridge)
  defp embedding_backend_available?(backend) do
    provider_str = embedding_backend_to_provider(backend)

    # arbor_llm is a direct dep — call the catalog directly.
    catalog = Arbor.LLM.ProviderCatalog.all([])
    Enum.any?(catalog, fn entry -> entry.provider == provider_str and entry.available? end)
  rescue
    _ -> true
  catch
    :exit, _ -> true
  end

  defp embedding_backend_to_provider(:anthropic), do: "anthropic"
  defp embedding_backend_to_provider(:openai), do: "openai"
  defp embedding_backend_to_provider(:gemini), do: "google"
  defp embedding_backend_to_provider(:lmstudio), do: "lm_studio"
  defp embedding_backend_to_provider(:ollama), do: "ollama"
  defp embedding_backend_to_provider(other), do: Atom.to_string(other)

  @embedding_providers %{
    ollama: OllamaEmbedding,
    openai: OpenAIEmbedding,
    lmstudio: OpenAIEmbedding,
    test: TestEmbedding
  }

  defp provider_to_module(provider) do
    case Map.fetch(@embedding_providers, provider) do
      {:ok, module} -> {:ok, module}
      :error -> :error
    end
  end
end
