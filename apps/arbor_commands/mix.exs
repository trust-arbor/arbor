Code.require_file(Path.expand("../../build_support/mix_project_paths.exs", __DIR__))

defmodule ArborCommands.MixProject do
  use Mix.Project

  def project do
    paths =
      Arbor.MixProjectPaths.project_paths(build_path: "../../_build", deps_path: "../../deps")

    [
      app: :arbor_commands,
      version: "0.1.0",
      build_path: paths[:build_path],
      config_path: "../../config/config.exs",
      deps_path: paths[:deps_path],
      lockfile: "../../mix.lock",
      elixir: "~> 1.18",
      elixirc_paths: elixirc_paths(Mix.env()),
      start_permanent: Mix.env() == :prod,
      deps: deps()
    ]
  end

  def application do
    [
      extra_applications: [:crypto, :logger],
      mod: {Arbor.Commands.Application, []}
    ]
  end

  # L8 — depends on arbor_orchestrator (Session) and arbor_agent (Manager)
  # for direct cross-library calls. arbor_common stays the home of the
  # command framework (Router, Intake, behaviour); arbor_commands hosts the
  # side-effecting Command implementations that need to reach beyond Context.
  defp deps do
    [
      {:arbor_kernel, "~> 2.0.0-dev", path: "../../packages/arbor_kernel", env: Mix.env()},
      {:arbor_comms, in_umbrella: true},
      {:arbor_support, "~> 0.1.0-dev", path: "../../packages/arbor_support", env: Mix.env()},
      {:arbor_signals, path: "../../packages/arbor_signals", runtime: false, env: Mix.env()},
      {:arbor_kernel_runtime, in_umbrella: true},
      {:arbor_security, in_umbrella: true},
      {:arbor_capabilities, "~> 0.1.0-dev",
       path: "../../packages/arbor_capabilities", runtime: false, env: Mix.env()},
      # L2 LLM diagnostics used directly by Mix.Tasks.Arbor.Doctor.
      {:arbor_llm, "~> 0.1.0", path: "../../packages/arbor_llm", env: Mix.env()},
      {:arbor_agent, in_umbrella: true},
      {:arbor_orchestrator, in_umbrella: true},
      {:arbor_shell, in_umbrella: true},
      # L6 actions facade — coding-benchmark settles task-owned workspace
      # leases through the public Arbor.Actions boundary before parent roots
      # may be removed (hierarchy-safe L8 → L6).
      {:arbor_actions, in_umbrella: true},
      # L4 AI facade — coding-benchmark settles exact task+principal ACP pool
      # sessions through Arbor.AI before workspace trees are removed so idle
      # pooled workers cannot retain a deleted worktree cwd (L11 → L3).
      {:arbor_ai, in_umbrella: true},
      # L3 trust facade — coding-grant closes execution-principal trust rules
      # through Arbor.Trust.Policy.explain/2 and Arbor.Trust.set_rule/3 (L11 → L3).
      {:arbor_trust, "~> 0.1.0",
       path: "../../packages/arbor_trust", runtime: false, env: Mix.env()},
      {:arbor_trust_host, in_umbrella: true},
      # L2 Historian facade: arbor.security.events reads the stored security events
      # through the running node, which starts Historian itself.
      {:arbor_historian, "~> 0.1.0",
       path: "../../packages/arbor_historian", runtime: false, env: Mix.env()},
      # L1 signals facade — coding-benchmark approval accounting queries
      # interaction audit events by task correlation_id.
      {:jason, "~> 1.4"},
      {:dialyxir, "~> 1.4", only: [:dev, :test], runtime: false}
    ]
  end

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_env), do: ["lib"]
end
