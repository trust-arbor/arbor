defmodule Arbor.LLM.OpenCodeZen.Catalog do
  @moduledoc """
  I/O access to recorded OpenCode Zen admission evidence and relay candidates.

  `load/0` rereads the configured admission file. It returns an empty
  `Arbor.LLM.OpenCodeZen.Admission` view when that file is unreadable; the
  provider's dispatch check still fails closed on the same error.

  `discover/0` asks the relay for current free-tier candidates. It does not
  source candidates from the local admission file that the evaluation writes.

  `persist/1` writes new evaluation evidence to that configured file. The next
  load or provider admission check reads it again.
  """

  alias Arbor.LLM.OpenCodeZen
  alias Arbor.LLM.OpenCodeZen.Admission

  @doc "Read the current recorded evidence, or return an empty view if unreadable."
  @spec load() :: Admission.t()
  def load, do: OpenCodeZen.catalog()

  @doc "Discover free-tier candidates from the relay's model catalog."
  @spec discover() :: {:ok, [String.t()]} | {:error, term()}
  def discover, do: OpenCodeZen.discover_free_candidates()

  @doc "Write admission evidence to the configured file."
  @spec persist(map()) :: :ok | {:error, :opencode_zen_admission_unreadable}
  def persist(payload), do: OpenCodeZen.persist_admission(payload)
end
