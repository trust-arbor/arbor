defmodule Arbor.Memory.Code do
  @moduledoc """
  Store, find, list and delete an agent's learned code patterns.

  `Arbor.Memory.CodeStore` retains the registered owner and stored entry IDs.
  This facade exposes only the code operations needed by consumers.
  """

  alias Arbor.Memory.CodeStore

  @typedoc """
  A stored code pattern returned by the Code facade.

  `id` is the stored entry identity. `metadata` defaults to `%{}` only when
  omitted from the store request; an explicitly supplied value, including
  `nil`, is preserved in the returned entry.
  """
  @type entry :: %{
          id: String.t(),
          agent_id: String.t(),
          code: String.t(),
          language: String.t(),
          purpose: String.t(),
          created_at: DateTime.t(),
          metadata: term()
        }

  @doc "Store a code pattern with `:code`, `:language` and `:purpose` fields."
  @spec store_code(String.t(), map()) ::
          {:ok, entry()} | {:error, :missing_fields | :store_unavailable}
  defdelegate store_code(agent_id, params), to: CodeStore, as: :store

  @doc "Find patterns whose purpose contains `query`, case-insensitively."
  @spec find_code_by_purpose(String.t(), String.t()) :: [entry()]
  defdelegate find_code_by_purpose(agent_id, query), to: CodeStore, as: :find_by_purpose

  @doc "Get a code pattern by its stored entry ID."
  @spec get_code(String.t(), String.t()) ::
          {:ok, entry()} | {:error, :not_found}
  defdelegate get_code(agent_id, entry_id), to: CodeStore, as: :get

  @doc "Delete a code pattern by its stored entry ID."
  @spec delete_code(String.t(), String.t()) :: :ok | {:error, :store_unavailable}
  defdelegate delete_code(agent_id, entry_id), to: CodeStore, as: :delete

  @doc "List patterns, optionally filtering by `:language` and limiting with `:limit`."
  @spec list_code(String.t()) :: [entry()]
  @spec list_code(String.t(), keyword()) :: [entry()]
  defdelegate list_code(agent_id, opts \\ []), to: CodeStore, as: :list
end
