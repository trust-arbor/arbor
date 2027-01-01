defmodule Arbor.Scheduler.MixProject do
  use Mix.Project

  def project do
    [
      app: :arbor_scheduler,
      version: "0.1.0",
      elixir: "~> 1.18",
      compilers: [:boundary] ++ Mix.compilers(),
      boundary: [default: [type: :strict, check: [aliases: true]]],
      elixirc_paths: elixirc_paths(Mix.env()),
      test_ignore_filters: [~r"^test/support/"],
      start_permanent: Mix.env() == :prod,
      deps: deps(),
      description: "Owner-bound durable scheduling with explicit host composition",
      docs: [main: "Arbor.Scheduler", extras: ["README.md"]]
    ]
  end

  def application do
    [
      extra_applications: [:logger, :crypto],
      mod: {Arbor.Scheduler.Application, []}
    ]
  end

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]

  defp deps do
    [
      {:arbor_custody, "~> 0.1.0-dev", path: "../arbor_custody"},
      {:arbor_capabilities, "~> 0.1.0-dev", path: "../arbor_capabilities", env: Mix.env()},
      {:arbor_support, "~> 0.1.0-dev", path: "../arbor_support"},
      {:arbor_trust, "~> 0.1.0", path: "../arbor_trust", env: Mix.env()},
      {:ecto, "~> 3.10"},
      {:ecto_sql, "~> 3.10"},
      {:oban, "~> 2.23"},
      {:jason, "~> 1.4"},
      {:boundary, "~> 0.10", runtime: false},
      {:ex_doc, "~> 0.34", only: :dev, runtime: false}
    ]
  end
end
