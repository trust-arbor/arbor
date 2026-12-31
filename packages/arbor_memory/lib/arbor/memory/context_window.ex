defmodule Arbor.Memory.ContextWindow do
  @moduledoc """
  The existing context-window value and its observed entry, prompt and transport operations.

  Legacy and multi-layer serialized values retain their existing representation.
  """

  @type entry_type :: :message | :summary
  @type entry :: {entry_type(), String.t(), DateTime.t()}

  @type t :: %__MODULE__{
          agent_id: String.t(),
          sensitivity: :public | :internal | :confidential | :restricted,
          # Legacy mode fields
          entries: [entry()],
          max_tokens: pos_integer(),
          summary_threshold: float(),
          model_id: String.t() | nil,
          # Multi-layer mode flag
          multi_layer: boolean(),
          # Summarization layers
          distant_summary: String.t() | nil,
          recent_summary: String.t() | nil,
          # Full detail (complete recent messages as rich maps)
          full_detail: [map()],
          # Clarity boundary - where full detail begins
          clarity_boundary: DateTime.t() | nil,
          # Retrieved context (from memory search)
          retrieved_context: [map()],
          # Token tracking per section
          distant_tokens: non_neg_integer(),
          recent_tokens: non_neg_integer(),
          detail_tokens: non_neg_integer(),
          retrieved_tokens: non_neg_integer(),
          # Budget ratios
          ratios: map(),
          # Summarization config
          summarization_enabled: boolean(),
          summarization_algorithm: atom(),
          # Fact extraction config
          fact_extraction_enabled: boolean(),
          # Summarization model config
          summarization_model: String.t() | nil,
          summarization_provider: atom() | nil,
          fact_extraction_model: String.t() | nil,
          fact_extraction_provider: atom() | nil,
          min_fact_confidence: float(),
          # Compression meta
          last_compression_at: DateTime.t() | nil,
          compression_count: non_neg_integer(),
          version: pos_integer()
        }

  defstruct [
    :agent_id,
    # Monotonic owner floor survives conversion of rich messages to summaries.
    sensitivity: :public,
    # Legacy mode fields
    entries: [],
    max_tokens: 10_000,
    summary_threshold: 0.7,
    model_id: nil,
    # Multi-layer mode
    multi_layer: false,
    distant_summary: nil,
    recent_summary: nil,
    full_detail: [],
    clarity_boundary: nil,
    retrieved_context: [],
    # Token tracking
    distant_tokens: 0,
    recent_tokens: 0,
    detail_tokens: 0,
    retrieved_tokens: 0,
    # Budget ratios
    ratios: %{full_detail: 0.50, recent_summary: 0.25, distant_summary: 0.15, retrieved: 0.10},
    # Summarization config
    summarization_enabled: false,
    summarization_algorithm: :prose,
    # Fact extraction config
    fact_extraction_enabled: false,
    # Summarization model config
    summarization_model: nil,
    summarization_provider: nil,
    fact_extraction_model: nil,
    fact_extraction_provider: nil,
    min_fact_confidence: 0.7,
    # Compression meta
    last_compression_at: nil,
    compression_count: 0,
    version: 1
  ]

  @doc """
  Create a new context window for an agent.

  ## Options

  - `:max_tokens` - Maximum tokens in the window (default: 10,000)
  - `:summary_threshold` - Fraction of max_tokens at which to trigger summarization (default: 0.7)
  - `:model_id` - Model ID for token estimation (optional)
  - `:preset` - Use a named preset (see module doc for available presets)
  - `:multi_layer` - Enable multi-layer progressive summarization (default: false)
  - `:ratios` - Token budget ratios for multi-layer sections
  - `:summarization_enabled` - Enable LLM-based summarization (default: false)
  - `:summarization_algorithm` - `:prose` or `:incremental_bullets` (default: `:prose`)
  - `:fact_extraction_enabled` - Enable fact extraction during compression (default: false)
  - `:summarization_model` - Specific model for summarization LLM calls (optional)
  - `:summarization_provider` - Provider atom for summarization (e.g., `:anthropic`, `:openai`)
  - `:fact_extraction_model` - Specific model for fact extraction (optional)
  - `:fact_extraction_provider` - Provider atom for fact extraction (optional)
  - `:min_fact_confidence` - Minimum confidence threshold for extracted facts (default: 0.7)

  ## Examples

      window = ContextWindow.new("agent_001")
      window = ContextWindow.new("agent_001", max_tokens: 20_000, summary_threshold: 0.8)
      window = ContextWindow.new("agent_001", preset: :claude_full)
  """
  @spec new(String.t(), keyword()) :: t()
  defdelegate new(agent_id, opts \\ []), to: Arbor.Memory.ContextWindow.Core

  @doc """
  Add an entry to the context window.

  In legacy mode, entries are appended (newest last) for chronological ordering.
  In multi-layer mode, `:message` entries are routed to `add_message/2`.
  """
  @spec add_entry(t(), entry_type(), String.t()) :: t()
  defdelegate add_entry(window, arg2, content), to: Arbor.Memory.ContextWindow.Core

  @doc """
  Get the number of entries in the window.
  """
  @spec entry_count(t()) :: non_neg_integer()
  defdelegate entry_count(window), to: Arbor.Memory.ContextWindow.Core

  @doc """
  Check if the window should be summarized.

  In multi-layer mode, delegates to `needs_compression?/1`.
  In legacy mode, checks token usage against threshold.
  """
  @spec should_summarize?(t()) :: boolean()
  defdelegate should_summarize?(window), to: Arbor.Memory.ContextWindow.Core

  @doc """
  Render the context window as text for LLM consumption.

  In multi-layer mode, joins all context sections with headers.
  In legacy mode, renders entries chronologically.
  """
  @spec to_prompt_text(t()) :: String.t()
  defdelegate to_prompt_text(window), to: Arbor.Memory.ContextWindow.Core

  @doc """
  Serialize the context window to a JSON-safe map.
  """
  @spec serialize(t()) :: map()
  defdelegate serialize(window), to: Arbor.Memory.ContextWindow.Core

  @doc """
  Deserialize a JSON-safe map back to a ContextWindow.
  """
  @spec deserialize(map()) :: t()
  defdelegate deserialize(data), to: Arbor.Memory.ContextWindow.Core
end
