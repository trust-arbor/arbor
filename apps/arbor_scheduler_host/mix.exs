Code.require_file(Path.expand("../../build_support/mix_project_paths.exs", __DIR__))

defmodule Arbor.Scheduler.Host.MixProject do
  use Mix.Project

  def project do
    paths =
      Arbor.MixProjectPaths.project_paths(build_path: "../../_build", deps_path: "../../deps")

    [
      app: :arbor_scheduler_host,
      version: "0.1.0",
      build_path: paths[:build_path],
      config_path: "../../config/config.exs",
      deps_path: paths[:deps_path],
      lockfile: "../../mix.lock",
      elixir: "~> 1.18",
      compilers: [:boundary] ++ Mix.compilers(),
      boundary: [default: [type: :strict, check: [aliases: true]]],
      elixirc_paths: elixirc_paths(Mix.env()),
      test_ignore_filters: [~r"^test/support/"],
      start_permanent: Mix.env() == :prod,
      deps: deps(),
      docs: [main: "Arbor.Scheduler.Host", extras: ["README.md"]]
    ]
  end

  def application do
    [extra_applications: [:logger], mod: {Arbor.Scheduler.Host.Application, []}]
  end

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]

  defp deps do
    [
      {:arbor_scheduler, "~> 0.1.0",
       path: "../../packages/arbor_scheduler", runtime: false, env: Mix.env()},
      {:arbor_kernel_runtime, in_umbrella: true},
      {:arbor_persistence_host, in_umbrella: true},
      {:arbor_security, in_umbrella: true},
      {:arbor_trust_host, in_umbrella: true},
      {:arbor_capabilities, "~> 0.1.0-dev",
       path: "../../packages/arbor_capabilities", runtime: false, env: Mix.env()},
      {:arbor_trust, "~> 0.1.0",
       path: "../../packages/arbor_trust", runtime: false, env: Mix.env()},
      {:arbor_signals,
       path: "../../packages/arbor_signals", runtime: false, only: :test, env: Mix.env()},
      {:jason, "~> 1.4"},
      {:boundary, "~> 0.10", runtime: false}
    ]
  end
end
