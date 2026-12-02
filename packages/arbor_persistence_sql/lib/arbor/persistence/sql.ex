defmodule Arbor.Persistence.SQL do
  @moduledoc """
  Shared configuration for the optional SQL persistence adapters.

  Callers may pass a Repo explicitly to a backend. Otherwise the host supplies
  `:arbor_persistence_sql, :repo`; the standalone default is
  `Arbor.Persistence.SQL.Repo`. This module does not start a Repo.
  """

  use Boundary,
    top_level?: true,
    deps: [Ecto, Ecto.Adapters.Postgres, Ecto.Adapters.SQL, Ecto.Adapters.SQLite3],
    exports: [Repo]

  @doc "Returns the configured default Repo module for SQL backends."
  @spec default_repo() :: module()
  defdelegate default_repo(), to: Arbor.Persistence.SQL.Config
end
