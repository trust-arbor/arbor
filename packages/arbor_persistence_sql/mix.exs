defmodule Arbor.Persistence.SQL.MixProject do
  use Mix.Project

  @source_url "https://github.com/trust-arbor/arbor"

  def project do
    [
      app: :arbor_persistence_sql,
      version: "0.1.0-dev",
      elixir: "~> 1.17",
      start_permanent: Mix.env() == :prod,
      elixirc_paths: elixirc_paths(Mix.env()),
      compilers: [:boundary] ++ Mix.compilers(),
      boundary: [default: [type: :strict, check: [aliases: true]]],
      deps: deps(),
      description: "SQL backends for Arbor Persistence's Store and EventLog protocols",
      source_url: @source_url,
      package: [
        licenses: ["MIT"],
        links: %{"GitHub" => @source_url},
        files: ~w(lib priv mix.exs README.md LICENSE)
      ]
    ]
  end

  def application, do: [extra_applications: [:logger, :crypto]]

  defp deps do
    [
      {:boundary, "~> 0.10", runtime: false},
      {:arbor_kernel, "~> 2.0.0-dev", path: "../arbor_kernel"},
      {:arbor_persistence, "~> 0.1.0-dev", path: "../arbor_persistence", env: Mix.env()},
      {:db_connection, "~> 2.10 and >= 2.10.3"},
      {:ecto, "~> 3.14 and >= 3.14.3"},
      {:ecto_sql, "~> 3.10"},
      {:postgrex, "~> 0.23 and >= 0.23.1"},
      {:ecto_sqlite3, "~> 0.18"},
      {:exqlite, "~> 0.40"},
      {:jason, "~> 1.4"}
    ]
  end

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]
end
