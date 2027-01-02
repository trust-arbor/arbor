defmodule Arbor.Registry.MixProject do
  use Mix.Project

  def project do
    [
      app: :arbor_registry,
      version: "0.1.0-dev",
      elixir: "~> 1.18",
      compilers: [:boundary] ++ Mix.compilers(),
      boundary: [default: [type: :strict, check: [aliases: true]]],
      package: [
        licenses: ["MIT"],
        files: ~w(lib mix.exs README.md usage-rules.md LICENSE)
      ],
      deps: [
        {:arbor_custody, "~> 0.1.0-dev", path: "../arbor_custody"},
        {:boundary, "~> 0.10", runtime: false}
      ],
      description: "Caller-owned OTP registries with optional custody-checked core registration"
    ]
  end

  def application, do: [extra_applications: [:crypto, :logger]]
end
