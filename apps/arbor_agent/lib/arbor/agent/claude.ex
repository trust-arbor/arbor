defmodule Arbor.Agent.Claude do
  alias Arbor.Actions.Catalog, as: ActionCatalog

  @moduledoc """
  Claude Code Host — the execution environment for a Claude agent in Arbor.

  This is a Host in the Seed/Host architecture. Portable identity (memory,
  signals, executor) lives in `Arbor.Agent.AgentSeed`. Heartbeat is managed
  by the DOT Session. This module provides only Claude-specific functionality:

  - Query execution via `Arbor.AI.Runtime.Dispatch` on the `:acp` runtime
  - Thinking extraction from session files
  - Checkpoint persistence

  ## Usage

      {:ok, agent} = Arbor.Agent.Claude.start_link(id: "claude-main")
      {:ok, response} = Arbor.Agent.Claude.query(agent, "What is 2+2?")
  """

  use GenServer
  use Arbor.Agent.AgentSeed

  require Logger

  alias Arbor.Agent.CheckpointManager

  alias Arbor.AI.Runtime.Dispatch
  alias Arbor.AI.SessionReader
  alias Arbor.LLM.Message
  alias Arbor.LLM.Request
  alias Arbor.Memory.ThinkingOps

  @type option ::
          {:id, String.t()}
          | {:model, atom()}
          | {:capture_thinking, boolean()}
          | {:memory_enabled, boolean()}

  @type t :: GenServer.server()

  @default_id "claude-code"

  # ============================================================================
  # Public API
  # ============================================================================

  @doc """
  Start the Claude agent.

  ## Options

  - `:id` - Agent identifier (default: "claude-code")
  - `:model` - Default model to use (default: :sonnet)
  - `:capture_thinking` - Enable thinking capture (default: true)
  - `:memory_enabled` - Enable memory system (default: true)
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    name = Keyword.get(opts, :name)
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  @doc """
  Send a query to Claude and get a response.

  Host recall is reported separately from generated text. Automatic semantic
  conversation writes require authenticated Session ownership and are unavailable
  here; responses report this in `:conversation_memory`.

  ## Options

  - `:model` - Model to use (`:opus`, `:sonnet`, `:haiku`)
  - `:capture_thinking` - Extract thinking from session file (default: true for opus)
  - `:timeout` - Response timeout in ms
  - `:recall_memories` - Whether to recall memories (default: true)
  - `:index_response` - Deprecated compatibility flag for host finalization
    (default: true). `false` still suppresses working-memory, consolidation,
    output-timing and context-window updates; it cannot enable semantic indexing.
  """
  @spec query(t(), String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def query(agent, prompt, opts \\ []) do
    GenServer.call(agent, {:query, prompt, opts}, Keyword.get(opts, :timeout, :infinity))
  end

  @doc """
  Stream a query response with real-time callbacks.
  """
  @spec stream(t(), String.t(), (term() -> any()), keyword()) ::
          {:ok, map()} | {:error, term()}
  def stream(agent, prompt, callback, opts \\ []) when is_function(callback, 1) do
    GenServer.call(
      agent,
      {:stream, prompt, callback, opts},
      Keyword.get(opts, :timeout, :infinity)
    )
  end

  @doc "Get thinking blocks from the most recent session."
  @spec get_thinking(t()) :: {:ok, [map()]} | {:error, term()}
  def get_thinking(agent), do: GenServer.call(agent, :get_thinking)

  @doc "Get memories recalled for the last query."
  @spec get_recalled_memories(t()) :: {:ok, [map()]} | {:error, term()}
  def get_recalled_memories(agent), do: GenServer.call(agent, :get_recalled_memories)

  @doc "Get the current working memory."
  @spec get_working_memory(t()) :: {:ok, map() | nil} | {:error, term()}
  def get_working_memory(agent), do: GenServer.call(agent, :get_working_memory)

  @doc "Get the agent's ID."
  @spec agent_id(t()) :: String.t()
  def agent_id(agent), do: GenServer.call(agent, :agent_id)

  @doc "Get the agent's current session ID."
  @spec session_id(t()) :: String.t() | nil
  def session_id(agent), do: GenServer.call(agent, :session_id)

  @doc "Get memory statistics for this agent."
  @spec memory_stats(t()) :: {:ok, map()} | {:error, term()}
  def memory_stats(agent), do: GenServer.call(agent, :memory_stats)

  @doc """
  Execute an Arbor action through the capability-based authorization system.
  """
  @spec execute_action(t(), module(), map(), keyword()) ::
          {:ok, any()} | {:ok, :pending_approval, String.t()} | {:error, term()}
  def execute_action(agent, action_module, params, opts \\ []) do
    GenServer.call(agent, {:execute_action, action_module, params, opts}, 60_000)
  end

  @doc "List available actions the agent can execute."
  @spec list_actions() :: %{atom() => [module()]}
  def list_actions do
    if actions_available?() do
      ActionCatalog.list_actions()
    else
      %{}
    end
  rescue
    _ -> %{}
  end

  @doc "Get all actions as LLM tool schemas."
  @spec get_tools() :: [map()]
  def get_tools do
    if actions_available?() do
      ActionCatalog.all_tools()
    else
      []
    end
  rescue
    _ -> []
  end

  # ============================================================================
  # GenServer Callbacks
  # ============================================================================

  @impl true
  def init(opts) do
    id = Keyword.get(opts, :id, @default_id)

    # Host-specific state
    host_state = %{
      default_model: Keyword.get(opts, :model, :sonnet),
      display_name: Keyword.get(opts, :display_name, "Claude"),
      capture_thinking: Keyword.get(opts, :capture_thinking, true),
      last_session_id: nil,
      thinking_cache: [],
      # Checkpoint tracking
      last_checkpoint_query_count: 0,
      checkpoint_timer_ref: nil
    }

    # Initialize seed (memory, executor, signals, working memory, capabilities)
    seed_opts =
      opts
      |> Keyword.put_new(:id, id)

    state = init_seed(host_state, seed_opts)

    # Attempt checkpoint restore
    state =
      if checkpoint_enabled?() do
        case CheckpointManager.load_checkpoint(id) do
          {:ok, checkpoint_data} ->
            CheckpointManager.apply_checkpoint(state, checkpoint_data)

          {:error, _} ->
            state
        end
      else
        state
      end

    # Schedule auto-checkpoint
    state =
      if checkpoint_enabled?() do
        ref = CheckpointManager.schedule_checkpoint()
        %{state | checkpoint_timer_ref: ref}
      else
        state
      end

    Logger.info("Claude agent started",
      id: id,
      model: state.default_model,
      memory_enabled: state.memory_enabled,
      memory_initialized: state.memory_initialized,
      executor: state.executor_pid != nil,
      checkpoint_restored: state.query_count > 0
    )

    seed_emit_signal(:agent_started, %{
      id: id,
      memory_enabled: state.memory_enabled,
      memory_initialized: state.memory_initialized,
      executor_started: state.executor_pid != nil
    })

    {:ok, state}
  end

  @impl true
  def handle_call({:query, prompt, opts}, _from, state) do
    handle_query(prompt, opts, state)
  end

  def handle_call({:stream, prompt, callback, opts}, _from, state) do
    handle_stream(prompt, callback, opts, state)
  end

  def handle_call(:get_thinking, _from, state) do
    {:reply, {:ok, state.thinking_cache}, state}
  end

  def handle_call(:get_recalled_memories, _from, state) do
    {:reply, {:ok, state.recalled_memories}, state}
  end

  def handle_call(:get_working_memory, _from, state) do
    {:reply, {:ok, state.working_memory}, state}
  end

  def handle_call(:agent_id, _from, state) do
    {:reply, state.id, state}
  end

  def handle_call(:session_id, _from, state) do
    {:reply, state.last_session_id, state}
  end

  def handle_call(:memory_stats, _from, state) do
    stats =
      if state.memory_initialized do
        seed_memory_stats(state.id)
      else
        %{enabled: false}
      end

    {:reply, {:ok, stats}, state}
  end

  def handle_call({:execute_action, action_module, params, opts}, _from, state) do
    result = execute_seed_action(state.id, action_module, params, opts)
    {:reply, result, state}
  end

  @impl true
  def handle_info(msg, state) do
    case seed_handle_info(msg, state) do
      {:noreply, new_state} ->
        {:noreply, new_state}

      :not_handled ->
        handle_host_info(msg, state)
    end
  end

  @impl true
  def terminate(reason, state) do
    # Cancel checkpoint timer
    if state[:checkpoint_timer_ref] do
      Process.cancel_timer(state.checkpoint_timer_ref)
    end

    # Final checkpoint save
    if checkpoint_enabled?() do
      CheckpointManager.save_checkpoint(state)
    end

    # Seed cleanup (save WM, context, stop executor)
    seed_terminate(reason, state)
  end

  # ============================================================================
  # Private: Host-Specific Info Handling
  # ============================================================================

  defp handle_host_info(:checkpoint, state) do
    if checkpoint_enabled?() do
      CheckpointManager.save_checkpoint(state, async: true)
    end

    ref = CheckpointManager.schedule_checkpoint()

    {:noreply,
     %{state | checkpoint_timer_ref: ref, last_checkpoint_query_count: state.query_count}}
  end

  defp handle_host_info(_msg, state) do
    {:noreply, state}
  end

  # ============================================================================
  # Private: Query Handling (Host-specific — uses AgentSDK)
  # ============================================================================

  defp handle_query(prompt, opts, state) do
    model = Keyword.get(opts, :model, state.default_model)
    capture = Keyword.get(opts, :capture_thinking, should_capture_thinking?(model, state))
    recall = Keyword.get(opts, :recall_memories, true) and state.memory_initialized
    index = Keyword.get(opts, :index_response, true) and state.memory_initialized

    # Seed: prepare query (recall memories, add timing/self-knowledge)
    {enhanced_prompt, recalled, state} = prepare_query(prompt, state, recall_memories: recall)

    case execute_query(enhanced_prompt, model, capture, state, opts) do
      {:ok, response, new_state} ->
        # Seed: retain local timing, working memory, consolidation and context.
        new_state =
          if index do
            finalize_query(prompt, response.text, new_state)
          else
            new_state
          end

        enhanced_response = Map.put(response, :recalled_memories, recalled)
        new_state = %{new_state | recalled_memories: recalled}

        {:reply, {:ok, enhanced_response}, new_state}

      {:error, _} = error ->
        {:reply, error, state}
    end
  end

  defp handle_stream(prompt, callback, opts, state) do
    model = Keyword.get(opts, :model, state.default_model)
    capture = Keyword.get(opts, :capture_thinking, should_capture_thinking?(model, state))
    recall = Keyword.get(opts, :recall_memories, true) and state.memory_initialized
    index = Keyword.get(opts, :index_response, true) and state.memory_initialized

    {enhanced_prompt, recalled, state} = prepare_query(prompt, state, recall_memories: recall)

    if recalled != [], do: callback.({:memories, recalled})

    case execute_stream(enhanced_prompt, callback, model, capture, state, opts) do
      {:ok, response, new_state} ->
        new_state =
          if index do
            finalize_query(prompt, response.text, new_state)
          else
            new_state
          end

        enhanced_response = Map.put(response, :recalled_memories, recalled)
        new_state = %{new_state | recalled_memories: recalled}

        {:reply, {:ok, enhanced_response}, new_state}

      {:error, _} = error ->
        {:reply, error, state}
    end
  end

  # ============================================================================
  # Private: Query Execution (Host-specific — AgentSDK + Session Thinking)
  # ============================================================================

  defp should_capture_thinking?(model, state) do
    model == :opus or state.capture_thinking
  end

  defp execute_query(prompt, model, capture, state, opts) do
    request = build_request(prompt, model, state, opts)

    case Dispatch.dispatch(request, policy: %{runtime: :acp}) do
      {:ok, llm_response} ->
        # Convert the struct response back to the legacy map shape that
        # downstream callers (handle_query) read via dot access
        # and extend with `Map.put(response, :recalled_memories, ...)`.
        # A struct can't take arbitrary keys via Map.put, so we flatten
        # here at the runtime boundary.
        response = llm_response_to_legacy_map(llm_response)

        raw_count = thinking_count_label(response.thinking)

        Logger.debug(
          "[Claude] Raw response thinking: #{raw_count}, session: #{inspect(response.session_id)}, capture: #{capture}"
        )

        {thinking, session_id} = resolve_thinking(response, capture, state)

        resolved_count = thinking_count_label(thinking)

        Logger.debug(
          "[Claude] Resolved thinking: #{resolved_count}, session: #{inspect(session_id)}"
        )

        maybe_record_thinking(state.id, thinking)
        emit_query_completed(state.id, model, thinking)

        enhanced_response =
          response
          |> Map.put(:thinking, thinking)
          |> Map.put(:conversation_memory, conversation_memory_status())

        new_state = update_state_after_query(state, session_id, thinking)
        {:ok, enhanced_response, new_state}

      {:error, _} = error ->
        error
    end
  end

  defp thinking_count_label(nil), do: "nil"
  defp thinking_count_label([]), do: "[]"
  defp thinking_count_label(blocks) when is_list(blocks), do: "#{length(blocks)} blocks"
  defp thinking_count_label(other), do: inspect(other)

  # Claude.stream/4 has no production callers (verified Phase 3d). The
  # AcpSession non-streaming path doesn't surface mid-turn deltas, so
  # streaming becomes "execute then replay" — text in one chunk, thinking
  # block-by-block. If a real streaming consumer appears, this is where
  # to add Runtime.callbacks → callback adapter wiring.
  defp execute_stream(prompt, callback, model, capture, state, opts) do
    case execute_query(prompt, model, capture, state, opts) do
      {:ok, response, new_state} ->
        if response.text && response.text != "", do: callback.({:text, response.text})
        notify_thinking_callback(response.thinking, callback)
        callback.({:complete, response})
        {:ok, response, new_state}

      {:error, _} = error ->
        error
    end
  end

  # Map AgentSDK's atom model aliases to canonical model ids so the
  # Dispatch selector can resolve a real ModelEntry. Claude CLI accepts
  # both forms, so passing the full id all the way through is safe.
  defp model_id(:opus), do: "claude-opus-4-6"
  defp model_id(:sonnet), do: "claude-sonnet-4-6"
  defp model_id(:haiku), do: "claude-haiku-4-5-20251001"
  defp model_id(model) when is_atom(model), do: Atom.to_string(model)
  defp model_id(model) when is_binary(model), do: model

  defp build_request(prompt, model, state, opts) do
    # Capability-derived tool exposure: the CLI subprocess gets an MCP
    # endpoint listing only actions the agent could actually run, instead
    # of the full action surface filtered after the fact at execute time.
    # AcpPool.ToolServer serves them. The Claude CLI ignores session/new
    # mcpServers, so AcpSession delivers the descriptor at launch via a
    # private --mcp-config file (AcpSession.McpLaunchCore).
    tool_modules =
      case state.id do
        id when is_binary(id) and id != "" ->
          ActionCatalog.tool_modules_for_agent(id)

        _ ->
          []
      end

    provider_options =
      %{}
      |> maybe_put_provider_option("workspace", Keyword.get(opts, :cwd))
      |> maybe_put_provider_option("system_prompt", Keyword.get(opts, :system_prompt))
      |> maybe_put_provider_option("agent_id", state.id)
      |> maybe_put_provider_option("tool_modules", non_empty(tool_modules))

    messages =
      case Keyword.get(opts, :system_prompt) do
        nil ->
          [%Message{role: :user, content: prompt}]

        sys when is_binary(sys) ->
          [
            %Message{role: :system, content: sys},
            %Message{role: :user, content: prompt}
          ]
      end

    %Request{
      provider: "anthropic",
      runtime: :acp,
      model: model_id(model),
      messages: messages,
      tools: [],
      tool_choice: nil,
      max_tokens: Keyword.get(opts, :max_tokens),
      temperature: Keyword.get(opts, :temperature),
      provider_options: provider_options
    }
  end

  defp maybe_put_provider_option(map, _key, nil), do: map
  defp maybe_put_provider_option(map, key, value), do: Map.put(map, key, value)

  defp non_empty([]), do: nil
  defp non_empty(list) when is_list(list), do: list

  defp llm_response_to_legacy_map(%Arbor.LLM.Response{} = r) do
    %{
      text: r.text,
      thinking: r.thinking,
      tool_uses: [],
      usage: r.usage,
      session_id: r.session_id
    }
  end

  # Use thinking from the stream response when available.
  # Only fall back to SessionReader if the stream didn't capture thinking.
  defp resolve_thinking(response, true, state) do
    case response.thinking do
      blocks when is_list(blocks) and blocks != [] ->
        {blocks, response.session_id}

      _ ->
        capture_thinking_from_session(response.session_id, state)
    end
  end

  defp resolve_thinking(response, false, _state) do
    {response.thinking, response.session_id}
  end

  # Fallback: read thinking from session JSONL files.
  # Used when the stream didn't include thinking blocks (older CLI versions).
  defp capture_thinking_from_session(nil, _state) do
    case SessionReader.latest_thinking() do
      {:ok, blocks} -> {blocks, nil}
      {:error, _} -> {nil, nil}
    end
  end

  defp capture_thinking_from_session(session_id, _state) do
    case SessionReader.read_thinking(session_id) do
      {:ok, blocks} ->
        {blocks, session_id}

      {:error, _} ->
        case SessionReader.latest_thinking() do
          {:ok, blocks} -> {blocks, session_id}
          {:error, _} -> {nil, session_id}
        end
    end
  end

  defp update_state_after_query(state, session_id, thinking) do
    %{
      state
      | last_session_id: session_id,
        thinking_cache: thinking || [],
        query_count: state.query_count + 1
    }
  end

  defp emit_query_completed(agent_id, model, thinking) do
    seed_emit_signal(:query_completed, %{
      id: agent_id,
      model: model,
      thinking_count: length(thinking || [])
    })
  end

  defp notify_thinking_callback(nil, _callback), do: :ok
  defp notify_thinking_callback([], _callback), do: :ok

  defp notify_thinking_callback(thinking, callback) do
    Enum.each(thinking, fn block ->
      callback.({:thinking, block})
    end)
  end

  defp maybe_record_thinking(_agent_id, nil), do: :ok
  defp maybe_record_thinking(_agent_id, []), do: :ok

  defp maybe_record_thinking(agent_id, thinking_blocks) do
    if memory_thinking_available?() do
      Enum.each(thinking_blocks, &record_single_thinking(agent_id, &1))
    else
      Logger.debug("Memory.Thinking not available, skipping thinking record")
    end
  end

  defp memory_thinking_available? do
    ThinkingOps.thinking_running?()
  end

  defp record_single_thinking(agent_id, block) do
    text = block.text || block[:text] || ""
    opts = if block.signature, do: [metadata: %{signature: block.signature}], else: []

    result = ThinkingOps.record_thinking(agent_id, text, opts)

    case result do
      {:ok, _entry} -> :ok
      {:error, reason} -> Logger.warning("Failed to record thinking: #{inspect(reason)}")
    end
  end

  defp checkpoint_enabled? do
    Application.get_env(:arbor_agent, :checkpoint_enabled, true)
  end
end
