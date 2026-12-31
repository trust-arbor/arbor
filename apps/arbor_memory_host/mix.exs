Code.require_file(Path.expand("../../build_support/mix_project_paths.exs", __DIR__))

defmodule Arbor.Memory.Host.MixProject do
  use Mix.Project

  def project do
    paths =
      Arbor.MixProjectPaths.project_paths(build_path: "../../_build", deps_path: "../../deps")

    [
      app: :arbor_memory_host,
      version: "0.1.0",
      build_path: paths[:build_path],
      config_path: "../../config/config.exs",
      deps_path: paths[:deps_path],
      lockfile: "../../mix.lock",
      elixir: "~> 1.17",
      start_permanent: Mix.env() == :prod,
      compilers: [:boundary] ++ Mix.compilers(),
      boundary: [default: [type: :strict, check: [aliases: true]]],
      test_ignore_filters: [~r"^test/support/"],
      deps: deps(),
      docs: docs()
    ]
  end

  # Product services start before the canonical Memory dependency.
  # The library remains the sole owner of its supervisor and ETS lifecycle.
  def application, do: [extra_applications: [:logger]]

  defp deps do
    [
      {:arbor_kernel, "~> 2.0.0-dev", path: "../../packages/arbor_kernel", env: Mix.env()},
      {:arbor_capabilities, "~> 0.1.0-dev",
       path: "../../packages/arbor_capabilities", runtime: false, env: Mix.env()},
      {:arbor_support, "~> 0.1.0-dev", path: "../../packages/arbor_support", env: Mix.env()},
      {:arbor_persistence, path: "../../packages/arbor_persistence", env: Mix.env()},
      {:arbor_persistence_sql, path: "../../packages/arbor_persistence_sql", env: Mix.env()},
      {:arbor_signals, path: "../../packages/arbor_signals", runtime: false, env: Mix.env()},
      {:arbor_kernel_runtime, in_umbrella: true},
      {:arbor_security, in_umbrella: true},
      {:arbor_persistence_host, in_umbrella: true},
      {:arbor_historian, "~> 0.1.0",
       path: "../../packages/arbor_historian", runtime: false, env: Mix.env()},
      {:arbor_historian_host, in_umbrella: true},
      {:arbor_ai, in_umbrella: true},
      {:arbor_llm, "~> 0.1.0", path: "../../packages/arbor_llm", env: Mix.env()},
      {:arbor_trust, "~> 0.1.0",
       path: "../../packages/arbor_trust", runtime: false, env: Mix.env()},
      {:arbor_trust_host, in_umbrella: true},
      {:arbor_memory, "~> 0.1.0", path: "../../packages/arbor_memory", env: Mix.env()},
      {:boundary, "~> 0.10", runtime: false},
      {:jason, "~> 1.4"},
      {:ex_doc, "~> 0.34", only: :dev, runtime: false},
      {:dialyxir, "~> 1.4", only: [:dev, :test], runtime: false}
    ]
  end

  defp docs do
    [
      main: "Arbor.Memory.Host",
      extras: ["README.md"]
    ]
  end
end
