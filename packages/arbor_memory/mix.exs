defmodule ArborMemory.MixProject do
  use Mix.Project

  def project do
    [
      app: :arbor_memory,
      version: "0.1.0",
      elixir: "~> 1.18",
      start_permanent: Mix.env() == :prod,
      compilers: [:boundary] ++ Mix.compilers(),
      elixirc_paths: elixirc_paths(Mix.env()),
      boundary: [default: [type: :strict, check: [aliases: true]]],
      test_ignore_filters: [~r"^test/support/"],
      deps: deps(),
      description: "Per-agent working memory, knowledge, goals and bounded retrieval",
      docs: [main: "Arbor.Memory", extras: ["README.md"]]
    ]
  end

  def application,
    do: [extra_applications: [:logger, :crypto], mod: {Arbor.Memory.Application, []}]

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]

  defp deps do
    [
      {:arbor_kernel, "~> 2.0.0-dev", path: "../arbor_kernel"},
      {:arbor_support, "~> 0.1.0-dev", path: "../arbor_support"},
      {:arbor_persistence, "~> 0.1.0-dev", path: "../arbor_persistence"},
      {:arbor_signals, "~> 0.2.0-dev", path: "../arbor_signals", only: :test, runtime: false},
      {:arbor_historian, "~> 0.1.0", path: "../arbor_historian"},
      {:arbor_llm, "~> 0.1.0", path: "../arbor_llm"},
      {:jason, "~> 1.4"},
      {:typed_struct, "~> 0.3", runtime: false},
      {:boundary, "~> 0.10", runtime: false},
      {:stream_data, "~> 1.0", only: :test},
      {:ex_doc, "~> 0.34", only: :dev, runtime: false}
    ]
  end
end
