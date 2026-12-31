defmodule Arbor.Memory.ThinkingOps do
  @moduledoc """
  The narrow public route for recording and reading Memory thinking entries.

  `Arbor.Memory.Thinking` remains the owner process and the durable entry
  implementation. The liveness check only reports whether that process is
  registered; a later write can still fail.
  """

  alias Arbor.Memory.Thinking

  @type entry :: %{
          id: String.t(),
          agent_id: String.t(),
          text: String.t(),
          significant: boolean(),
          created_at: DateTime.t(),
          metadata: map()
        }

  @doc """
  Whether Memory's Thinking owner process is registered.

  A true result does not guarantee that a subsequent write is admitted or
  persisted.
  """
  @spec thinking_running?() :: boolean()
  def thinking_running?, do: Process.whereis(Thinking) != nil

  @doc """
  Record text as a thinking entry for one agent.

  Options are `:significant` (default `false`) and `:metadata` (a map). The
  owner validates the request and returns `{:error, reason}` if it cannot
  admit or persist the entry.
  """
  @spec record_thinking(String.t(), String.t()) :: {:ok, entry()} | {:error, atom()}
  @spec record_thinking(String.t(), String.t(), keyword()) ::
          {:ok, entry()} | {:error, atom()}
  defdelegate record_thinking(agent_id, text, opts \\ []), to: Thinking

  @doc """
  Read recent thinking entries for one agent.

  Options are `:limit` (default `10`), `:since` (a `DateTime`), and
  `:significant_only` (default `false`). Returns an empty list for an invalid
  request or unavailable owner, matching the existing Thinking read result.
  """
  @spec recent_thinking(String.t()) :: [entry()]
  @spec recent_thinking(String.t(), keyword()) :: [entry()]
  defdelegate recent_thinking(agent_id, opts \\ []), to: Thinking
end
