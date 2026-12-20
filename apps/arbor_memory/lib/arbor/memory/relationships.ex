defmodule Arbor.Memory.Relationships do
  @moduledoc """
  Public relationship operations owned by Memory.

  Construction and formatting retain the `Arbor.Memory.Relationship` value
  identity used by stored terms. Reads keep the store's access tracking, and
  writes keep its mutation admission and event behavior.
  """

  alias Arbor.Memory.{Relationship, RelationshipStore}

  @doc "Construct a stored relationship value with the supplied options."
  @spec new(String.t(), keyword()) :: Relationship.t()
  defdelegate new(name, opts), to: Relationship

  @doc "Format a full relationship summary."
  @spec summarize(Relationship.t()) :: String.t()
  defdelegate summarize(relationship), to: Relationship

  @doc "Format a brief relationship summary."
  @spec summarize(Relationship.t(), :brief) :: String.t()
  defdelegate summarize(relationship, format), to: Relationship

  @doc "Read a relationship by name and track its access."
  @spec get_relationship_by_name(String.t(), String.t()) ::
          {:ok, Relationship.t()} | {:error, term()}
  defdelegate get_relationship_by_name(agent_id, name),
    to: RelationshipStore,
    as: :get_by_name_with_tracking

  @doc "Save a relationship through the admitted store path."
  @spec save_relationship(String.t(), Relationship.t()) ::
          {:ok, Relationship.t()} | {:error, term()}
  defdelegate save_relationship(agent_id, relationship), to: RelationshipStore, as: :save

  @doc "Add a moment through the admitted store path."
  @spec add_moment(String.t(), String.t(), String.t(), keyword()) ::
          {:ok, Relationship.t()} | {:error, term()}
  defdelegate add_moment(agent_id, relationship_id, summary, opts), to: RelationshipStore

  @doc "List the agent's relationships with the supplied store options."
  @spec list_relationships(String.t(), keyword()) ::
          {:ok, [Relationship.t()]} | {:error, term()}
  defdelegate list_relationships(agent_id, opts), to: RelationshipStore, as: :list
end
