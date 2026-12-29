defmodule Arbor.AI.UnifiedBridge do
  @moduledoc """
  Translation layer between arbor_ai's keyword-opts call shape and
  `Arbor.LLM.Client`'s `Request` struct.

  arbor_ai's facade has historical option names (`:provider` as a
  backend atom, `:system_prompt`, `:thinking`) and expects responses
  shaped for the dashboard's chat UI. This module translates both
  directions while delegating the actual transport to
  `Arbor.LLM.Client`.

  ## Session 7 — runtime indirection collapsed

  Before Session 7 this module used Module.concat + apply/3 to call
  into `Arbor.LLM.*` at runtime — a holdover from when arbor_llm
  didn't exist yet and the bridge had to be defensive about whether
  the orchestrator was loaded. arbor_ai has had a compile-time
  dependency on arbor_llm since Session 1, so the indirection bought
  nothing but ceremony. The calls are now direct.
  """

  require Logger

  alias Arbor.LLM.Client
  alias Arbor.LLM.Message
  alias Arbor.LLM.ProviderRoutes
  alias Arbor.LLM.Request

  # Boundary translation between arbor_ai's backend atoms and
  # arbor_llm's provider strings. Only the entries that actually rename
  # are listed; everything else (the tautologies — `:openai`,
  # `:anthropic`, `:ollama`, etc.) falls through to `Atom.to_string/1`
  # in `resolve_provider/1`. Documented as a deliberate boundary in
  # `.arbor/roadmap/0-inbox/arbor-ai-backend-atom-rename.md` —
  # eventually the arbor_ai atoms should be renamed to match (Session 7
  # follow-up).
  @provider_overrides %{
    gemini: "google",
    lmstudio: "lm_studio"
  }

  @default_timeout_ms 30_000

  @doc """
  Check if the unified LLM client is available.

  After Session 7 this is a compile-time tautology — arbor_ai has a
  direct dep on arbor_llm — but `Code.ensure_loaded?/1` is kept here
  as a defensive sanity check for releases that ship without
  `arbor_llm` somehow (release tooling can exclude apps).
  """
  def available? do
    Code.ensure_loaded?(Client)
  end

  @doc """
  Generate text using the unified LLM client.

  ## Options (arbor_ai format)
  - :provider - atom like :anthropic, :openai, :acp, :ollama
  - :model - string like "claude-sonnet-4-5-20250514"
  - :system_prompt - optional string
  - :max_tokens - integer (default 1024)
  - :temperature - float (default 0.7)
  - :thinking - boolean for extended thinking
  - :thinking_budget - integer token budget for thinking
  - :backend - legacy option (ignored, kept for backward compat)

  Returns `{:ok, response_map}` | `{:error, reason}` | `:unavailable`.
  """
  def generate_text(prompt, opts) do
    with {:ok, opts, _timeout} <-
           Arbor.LLM.normalize_timeout_options(opts, @default_timeout_ms) do
      if available?() do
        do_generate(prompt, opts)
      else
        :unavailable
      end
    end
  end

  @doc """
  Generate an embedding for a single text via the unified LLM client.

  ## Options
  - :provider - atom like :ollama, :openai, :lmstudio
  - :model - string like "nomic-embed-text"
  - :dimensions - requested dimensions (optional)
  - :timeout - request timeout in ms

  Returns `{:ok, embed_result}` | `{:error, reason}` | `:unavailable`.
  """
  def embed(text, opts) when is_binary(text) do
    with {:ok, opts, _timeout} <-
           Arbor.LLM.normalize_timeout_options(opts, @default_timeout_ms) do
      if available?() do
        do_embed([text], opts, :single)
      else
        :unavailable
      end
    end
  end

  @doc """
  Generate embeddings for multiple texts via the unified LLM client.

  Returns `{:ok, batch_result}` | `{:error, reason}` | `:unavailable`.
  """
  def embed_batch(texts, opts) when is_list(texts) do
    with {:ok, opts, _timeout} <-
           Arbor.LLM.normalize_timeout_options(opts, @default_timeout_ms) do
      if available?() do
        do_embed(texts, opts, :batch)
      else
        :unavailable
      end
    end
  end

  defp do_embed(texts, opts, mode) do
    provider_string = resolve_provider(opts)
    model = Keyword.fetch!(opts, :model)
    client = get_client()

    case Client.embed_batch(client, provider_string, model, texts, opts) do
      {:ok, %{embeddings: embeddings} = result} when mode == :single ->
        embedding = List.first(embeddings, [])

        {:ok,
         %{
           embedding: embedding,
           model: result.model,
           provider: Keyword.get(opts, :provider, :unknown),
           usage: Map.get(result, :usage, %{prompt_tokens: 0, total_tokens: 0}),
           dimensions: Map.get(result, :dimensions, length(embedding))
         }}

      {:ok, result} when mode == :batch ->
        {:ok,
         %{
           embeddings: result.embeddings,
           model: result.model,
           provider: Keyword.get(opts, :provider, :unknown),
           usage: Map.get(result, :usage, %{prompt_tokens: 0, total_tokens: 0}),
           dimensions: Map.get(result, :dimensions, 0)
         }}

      {:error, reason} ->
        safe_emit_bridge_error(reason)
        {:error, reason}
    end
  rescue
    e ->
      error_tuple = {:bridge_exception, Arbor.LLM.external_exception_message(e)}
      Logger.warning("UnifiedBridge embed exception: #{Arbor.LLM.inspect_external_reason(e)}")
      safe_emit_bridge_error(error_tuple)
      {:error, error_tuple}
  catch
    :exit, reason ->
      bounded = Arbor.LLM.sanitize_external_reason(reason)
      error_tuple = {:bridge_exit, bounded}
      Logger.warning("UnifiedBridge embed exit: #{Arbor.LLM.inspect_external_reason(bounded)}")
      safe_emit_bridge_error(error_tuple)
      {:error, error_tuple}

    kind, reason ->
      bounded = Arbor.LLM.sanitize_external_reason(reason)
      error_tuple = {:bridge_failure, kind, bounded}
      safe_emit_bridge_error(error_tuple)
      {:error, error_tuple}
  end

  @doc """
  Stream text generation, returning an enumerable of stream events.

  Each event is a `%StreamEvent{type: type, data: data}` where type is one of:
  `:start`, `:delta`, `:tool_call`, `:tool_result`, `:step_finish`, `:finish`, `:error`.

  ## Options

  Same as `generate_text/2` plus:
  - `:on_event` — optional callback `(StreamEvent.t() -> any())` invoked for each event
  - `:collect` — if `true` (default), consumes the stream and returns `{:ok, response}`.
    If `false`, returns `{:ok, stream_enumerable}` for lazy consumption.

  When `:collect` is true (default), this behaves like `generate_text/2` but with
  optional event callbacks for real-time observation.
  """
  def generate_text_stream(prompt, opts) do
    with {:ok, opts, _timeout} <-
           Arbor.LLM.normalize_timeout_options(opts, @default_timeout_ms) do
      if available?() do
        do_generate_stream(prompt, opts)
      else
        :unavailable
      end
    end
  end

  defp do_generate_stream(prompt, opts) do
    request = build_request(prompt, opts)
    client = get_client()
    on_event = Keyword.get(opts, :on_event)
    collect? = Keyword.get(opts, :collect, true)

    case Client.stream(client, request, opts) do
      {:ok, events} ->
        events =
          if on_event do
            Stream.each(events, fn event -> on_event.(event) end)
          else
            events
          end

        if collect? do
          case Client.collect_stream(events) do
            {:ok, response} ->
              {:ok, format_response(response, opts)}

            {:error, reason} = err ->
              safe_emit_bridge_error(reason)
              err
          end
        else
          {:ok, events}
        end

      {:error, reason} ->
        Logger.warning(
          "UnifiedBridge stream failed: #{Arbor.LLM.inspect_external_reason(reason)}"
        )

        safe_emit_bridge_error(reason)
        {:error, reason}
    end
  rescue
    e ->
      error_tuple = {:bridge_exception, Arbor.LLM.external_exception_message(e)}
      Logger.warning("UnifiedBridge stream exception: #{Arbor.LLM.inspect_external_reason(e)}")
      safe_emit_bridge_error(error_tuple)
      {:error, error_tuple}
  catch
    :exit, reason ->
      bounded = Arbor.LLM.sanitize_external_reason(reason)
      error_tuple = {:bridge_exit, bounded}
      Logger.warning("UnifiedBridge stream exit: #{Arbor.LLM.inspect_external_reason(bounded)}")
      safe_emit_bridge_error(error_tuple)
      {:error, error_tuple}

    kind, reason ->
      bounded = Arbor.LLM.sanitize_external_reason(reason)
      error_tuple = {:bridge_failure, kind, bounded}
      safe_emit_bridge_error(error_tuple)
      {:error, error_tuple}
  end

  defp do_generate(prompt, opts) do
    request = build_request(prompt, opts)
    client = get_client()

    case Client.complete(client, request, opts) do
      {:ok, response} ->
        {:ok, format_response(response, opts)}

      {:error, reason} ->
        Logger.warning(
          "UnifiedBridge generation failed: #{Arbor.LLM.inspect_external_reason(reason)}"
        )

        safe_emit_bridge_error(reason)
        {:error, reason}
    end
  rescue
    e ->
      error_tuple = {:bridge_exception, Arbor.LLM.external_exception_message(e)}
      Logger.warning("UnifiedBridge exception: #{Arbor.LLM.inspect_external_reason(e)}")
      safe_emit_bridge_error(error_tuple)
      {:error, error_tuple}
  catch
    :exit, reason ->
      bounded = Arbor.LLM.sanitize_external_reason(reason)
      error_tuple = {:bridge_exit, bounded}
      Logger.warning("UnifiedBridge exit: #{Arbor.LLM.inspect_external_reason(bounded)}")
      safe_emit_bridge_error(error_tuple)
      {:error, error_tuple}

    kind, reason ->
      bounded = Arbor.LLM.sanitize_external_reason(reason)
      error_tuple = {:bridge_failure, kind, bounded}
      safe_emit_bridge_error(error_tuple)
      {:error, error_tuple}
  end

  # Build the arbor_llm Request struct from arbor_ai-style opts.
  # Extracted in Session 7 — previously the generate_text + stream
  # paths each open-coded their own struct construction via
  # Module.concat + map literal. Direct dep on arbor_llm makes the
  # struct construction trivial.
  defp build_request(prompt, opts) do
    provider_string = resolve_provider(opts)
    model = Keyword.fetch!(opts, :model)
    system_prompt = Keyword.get(opts, :system_prompt)
    max_tokens = Keyword.get(opts, :max_tokens, 1024)
    temperature = Keyword.get(opts, :temperature, 0.7)
    thinking_enabled = Keyword.get(opts, :thinking, false)

    messages =
      if system_prompt do
        [Message.new(:system, system_prompt), Message.new(:user, prompt)]
      else
        [Message.new(:user, prompt)]
      end

    %Request{
      provider: provider_string,
      model: model,
      messages: messages,
      tools: [],
      tool_choice: nil,
      max_tokens: max_tokens,
      temperature: temperature,
      reasoning_effort: if(thinking_enabled, do: "high"),
      # Forward an optional HTTP receive timeout so callers (e.g. memory
      # compression) can bound how long a slow provider may block. Without
      # this the underlying Finch recv has no deadline and a slow local
      # LLM blocks the calling process indefinitely.
      receive_timeout: Keyword.fetch!(opts, :timeout_ms),
      provider_options: Keyword.get(opts, :provider_options, %{}),
      sensitivity: Keyword.get(opts, :sensitivity),
      taint: Keyword.get(opts, :taint)
    }
  end

  @doc """
  Resolve provider atom to orchestrator provider string.

  Handles three cases:
  1. Direct provider atom (e.g., `:anthropic`, `:acp`) → mapped directly
  2. String provider → passed through unchanged
  3. Unknown atom provider → converted to string
  """
  def resolve_provider(opts) do
    provider = Keyword.fetch!(opts, :provider)

    cond do
      Map.has_key?(@provider_overrides, provider) ->
        Map.fetch!(@provider_overrides, provider)

      is_binary(provider) ->
        # Fold any spelling onto the canonical arbor_llm provider string
        # so e.g. "lmstudio" and "lm_studio" both resolve identically.
        ProviderRoutes.normalize(provider)

      is_atom(provider) ->
        # `:lm_studio` (orchestrator spelling) and any other atom fold
        # through the registry too; `:lmstudio` is already handled above.
        ProviderRoutes.normalize(provider)
    end
  end

  # Format unified Client response back to arbor_ai's expected format
  defp format_response(response, opts) do
    provider = Keyword.fetch!(opts, :provider)
    model = Keyword.fetch!(opts, :model)

    %{
      text: extract_text(response),
      thinking: extract_thinking(response),
      usage: extract_usage(response),
      model: model,
      provider: provider
    }
  end

  defp extract_text(response) do
    cond do
      is_map(response) and Map.has_key?(response, :text) -> response.text || ""
      is_map(response) and Map.has_key?(response, :content) -> response.content || ""
      is_binary(response) -> response
      true -> ""
    end
  end

  defp extract_thinking(response) do
    case response do
      %{content_parts: parts} when is_list(parts) ->
        thinking_parts =
          Enum.flat_map(parts, fn
            %{type: "thinking", text: text} = part ->
              [%{text: text, signature: Map.get(part, :signature)}]

            _ ->
              []
          end)

        if thinking_parts == [], do: extract_thinking_legacy(response), else: thinking_parts

      _ ->
        extract_thinking_legacy(response)
    end
  end

  defp extract_thinking_legacy(response) do
    case response do
      %{thinking: blocks} when is_list(blocks) and blocks != [] ->
        Enum.map(blocks, fn block ->
          %{
            text: Map.get(block, :text) || Map.get(block, "text", ""),
            signature: Map.get(block, :signature) || Map.get(block, "signature")
          }
        end)

      _ ->
        nil
    end
  end

  defp extract_usage(response) do
    usage =
      case response do
        %{usage: u} when is_map(u) -> u
        _ -> %{}
      end

    %{
      input_tokens: Map.get(usage, :input_tokens) || Map.get(usage, :prompt_tokens, 0),
      output_tokens: Map.get(usage, :output_tokens) || Map.get(usage, :completion_tokens, 0),
      cache_read_input_tokens: Map.get(usage, :cache_read_input_tokens, 0),
      total_tokens:
        Map.get(usage, :total_tokens) ||
          Map.get(usage, :input_tokens, 0) + Map.get(usage, :output_tokens, 0)
    }
  end

  # Emit a structured bridge error signal for observability and feed the
  # AI-owned control-plane facade. Non-fatal — never crashes the caller.
  # Facade is the sole mutation owner; this is the AI-API edge invoker.
  defp safe_emit_bridge_error(reason) do
    error_info = Arbor.AI.LLMError.classify(reason)

    case Arbor.AI.record_classified_llm_failure(error_info) do
      {:ok, _} ->
        :ok

      {:error, write_reason} ->
        Logger.warning("UnifiedBridge control-plane record failed: #{inspect(write_reason)}")
    end

    Arbor.Signals.durable_emit(:ai, :llm_bridge_error, error_info)
  rescue
    _ -> :ok
  catch
    :exit, _ -> :ok
  end

  # Get or create a default client using from_env.
  # persistent_term caches the client across calls; the rescue clause
  # is a defensive fallback for releases that exclude persistent_term
  # (none today, but the cost is one extra from_env call on the
  # exceptional path).
  defp get_client do
    case :persistent_term.get({__MODULE__, :client}, nil) do
      nil ->
        client = Client.from_env([])
        :persistent_term.put({__MODULE__, :client}, client)
        client

      client ->
        client
    end
  rescue
    _ -> Client.from_env([])
  end
end
