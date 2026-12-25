defmodule Arbor.Contracts.AI.MemoryProvider do
  @moduledoc """
  AI's optional host port for Memory-backed prompt sections and thinking writes.

  The host supplies an implementation through `:arbor_ai, :memory_provider_module`.
  AI keeps prompt formatting, filtering, budgets, and sensitivity handling; the
  provider returns Memory data and raw view text only. A standalone AI host may
  omit the provider and use its existing unavailable results for each operation.

  `get_self_knowledge/1` returns an opaque value. AI passes that exact value to
  `summarize_self_knowledge/1` without inspecting it. Goal and working-memory
  views have the fields AI reads below; providers may return structs or maps.
  The working-memory formatter receives the same view after AI removes
  heartbeat thoughts and curiosity entries. Graph text must have no heading,
  nonce wrapper, or trust classification; AI adds those after the read.
  """

  @type section_budget ::
          {:fixed, non_neg_integer()}
          | {:min_max, non_neg_integer(), non_neg_integer(), number()}

  @type goal_view :: %{
          required(:description) => String.t(),
          required(:progress) => number() | nil,
          required(:priority) => integer() | atom(),
          optional(:deadline) => Date.t() | DateTime.t() | nil,
          optional(:referenced_date) => Date.t() | DateTime.t() | nil
        }

  @type working_memory_view :: %{
          required(:recent_thoughts) => [map()],
          required(:curiosity) => [String.t()],
          optional(:active_skills) => [map()],
          optional(atom()) => term()
        }

  @doc "Resolve every requested section budget to an integer, retaining each key."
  @callback allocate(%{optional(atom()) => section_budget()}, integer()) ::
              %{optional(atom()) => non_neg_integer()}

  @doc "Return opaque self-knowledge, or nil when absent."
  @callback get_self_knowledge(String.t()) :: term() | nil

  @doc "Summarize the opaque value returned by get_self_knowledge/1."
  @callback summarize_self_knowledge(term()) :: String.t() | nil

  @doc "Return active goals; AI displays at most five and reads the goal-view fields."
  @callback get_active_goals(String.t()) :: [goal_view()]

  @doc "Return a view with recent_thoughts and curiosity, or nil when absent."
  @callback get_working_memory(String.t()) :: working_memory_view() | nil

  @doc "Format the working-memory view after AI's heartbeat filtering."
  @callback working_memory_prompt_text(working_memory_view()) :: String.t() | nil

  @doc "Return raw cache-only graph text; AI supplies [max_nodes: 20]."
  @callback cached_graph_prompt(String.t(), keyword()) :: String.t() | nil

  @doc "Report whether the Memory Thinking owner is currently running."
  @callback thinking_running?() :: boolean()

  @doc "Record one thinking block; a reached error remains visible to AI's caller."
  @callback record_thinking(String.t(), String.t(), keyword()) :: {:ok, map()} | {:error, atom()}
end
