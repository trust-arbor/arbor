Code.require_file(Path.expand("../../build_support/mix_project_paths.exs", __DIR__))

defmodule Arbor.Actions.MixProject do
  use Mix.Project

  def project do
    paths =
      Arbor.MixProjectPaths.project_paths(build_path: "../../_build", deps_path: "../../deps")

    [
      app: :arbor_actions,
      version: "0.1.0",
      build_path: paths[:build_path],
      config_path: "../../config/config.exs",
      deps_path: paths[:deps_path],
      lockfile: "../../mix.lock",
      elixir: "~> 1.18",
      start_permanent: Mix.env() == :prod,
      deps: deps(),
      elixirc_paths: elixirc_paths(Mix.env()),
      test_ignore_filters: [~r/test\/support/]
    ]
  end

  def application do
    [
      extra_applications: [:logger],
      mod: {Arbor.Actions.Application, []}
    ]
  end

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]

  defp deps do
    [
      {:arbor_action_runtime, "~> 0.1.0",
       path: "../../packages/arbor_action_runtime", runtime: false, env: Mix.env()},
      {:arbor_kernel, "~> 2.0.0-dev", path: "../../packages/arbor_kernel", env: Mix.env()},
      {:arbor_capabilities, "~> 0.1.0-dev",
       path: "../../packages/arbor_capabilities", runtime: false, env: Mix.env()},
      {:arbor_support, "~> 0.1.0-dev", path: "../../packages/arbor_support", env: Mix.env()},
      {:arbor_persistence, path: "../../packages/arbor_persistence", env: Mix.env()},
      {:arbor_signals, path: "../../packages/arbor_signals", runtime: false, env: Mix.env()},
      {:arbor_kernel_runtime, in_umbrella: true},
      {:arbor_security, in_umbrella: true},
      {:arbor_trust, "~> 0.1.0",
       path: "../../packages/arbor_trust", runtime: false, env: Mix.env()},
      {:arbor_trust_host, in_umbrella: true},
      {:arbor_shell, in_umbrella: true},
      {:arbor_persistence_host, in_umbrella: true},
      # L3 — public LLM evaluation catalog (`Arbor.LLM.Eval.subject/1`).
      # Legal: Actions (L9) depends on lower levels.
      {:arbor_llm, "~> 0.1.0", path: "../../packages/arbor_llm", env: Mix.env()},
      {:arbor_ai, in_umbrella: true},
      {:arbor_sandbox, in_umbrella: true},
      {:arbor_historian, "~> 0.1.0",
       path: "../../packages/arbor_historian", runtime: false, env: Mix.env()},
      {:arbor_historian_host, in_umbrella: true},
      {:arbor_consensus, in_umbrella: true},
      # L4 — public HITL facade (`Arbor.Comms.await_interaction_response/3`).
      # Legal: actions (L6) may depend on lower levels only.
      {:arbor_comms, in_umbrella: true},
      {:arbor_memory, "~> 0.1.0",
       path: "../../packages/arbor_memory", runtime: false, env: Mix.env()},
      {:arbor_memory_host, in_umbrella: true},
      # Owner-bound routine scheduling and its private effect gate (Core L4; Host L7).
      {:arbor_scheduler, "~> 0.1.0",
       path: "../../packages/arbor_scheduler", runtime: false, env: Mix.env()},
      {:arbor_scheduler_host, in_umbrella: true},
      # jido_action version pinned in root mix.exs
      {:jido_action, "~> 2.0", override: true},
      {:jido_browser, "~> 1.0"},
      {:zoi, "~> 0.17"},
      {:dialyxir, "~> 1.4", only: [:dev, :test], runtime: false}
    ]
  end
end
