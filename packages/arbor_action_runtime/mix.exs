defmodule ArborActionRuntime.MixProject do
  use Mix.Project

  def project do
    [
      app: :arbor_action_runtime,
      version: "0.1.0",
      elixir: "~> 1.18",
      start_permanent: Mix.env() == :prod,
      compilers: [:boundary] ++ Mix.compilers(),
      boundary: [default: [type: :strict, check: [aliases: true]]],
      elixirc_paths: elixirc_paths(Mix.env()),
      test_ignore_filters: [~r"^test/support/"],
      deps: deps(),
      description: "Capability-gated action execution with explicit host composition",
      docs: [main: "Arbor.Actions", extras: ["README.md"]]
    ]
  end

  def application, do: [extra_applications: [:logger, :crypto]]

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]

  defp deps do
    [
      {:arbor_kernel, "~> 2.0.0-dev", path: "../arbor_kernel"},
      {:arbor_support, "~> 0.1.0-dev", path: "../arbor_support"},
      {:arbor_capabilities, "~> 0.1.0-dev", path: "../arbor_capabilities", runtime: false},
      {:jason, "~> 1.4"},
      {:boundary, "~> 0.10", runtime: false},
      {:ex_doc, "~> 0.34", only: :dev, runtime: false}
    ]
  end
end
