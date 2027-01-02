Code.require_file(Path.expand("../../build_support/mix_project_paths.exs", __DIR__))

defmodule Arbor.Orchestrator.MixProject do
  use Mix.Project

  @version "2.0.0-dev"

  def project do
    paths =
      Arbor.MixProjectPaths.project_paths(build_path: "../../_build", deps_path: "../../deps")

    [
      app: :arbor_orchestrator,
      version: @version,
      build_path: paths[:build_path],
      config_path: "../../config/config.exs",
      deps_path: paths[:deps_path],
      lockfile: "../../mix.lock",
      elixir: "~> 1.17",
      elixirc_paths: elixirc_paths(Mix.env()),
      start_permanent: Mix.env() == :prod,
      deps: deps(),
      docs: docs(),
      description: description()
    ]
  end

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]

  def application do
    [
      extra_applications: [:logger],
      mod: {Arbor.Orchestrator.Application, []},
      env: [
        arbor_feature: Arbor.Orchestrator.Feature,
        arbor_feature_metadata: %{
          id: :orchestrator,
          requires: [:core],
          dependency_role: :fixed_host_prerequisite,
          contribution_scope: :direct_application_entrypoint,
          snapshot_required_keys: [
            :event_log_backend,
            :event_log_name,
            :run_journal,
            :journal_store_admission,
            :engine_checkpoints,
            :checkpoint_store_admission
          ],
          public_child_ids: [
            Arbor.Common.HandlerRegistry,
            Arbor.Orchestrator.Handlers.RegistryAuthority,
            Arbor.Persistence.EventLog.ETS,
            Arbor.Persistence.BufferedStore,
            Arbor.Orchestrator.EventRegistry,
            Arbor.Orchestrator.SignalsBridge,
            Arbor.Orchestrator.RunJournal,
            Arbor.Orchestrator.JobRegistry,
            Arbor.Orchestrator.DotCache,
            Arbor.Orchestrator.PipelineSupervisor,
            Arbor.Orchestrator.SessionRegistry,
            Arbor.Orchestrator.Session.Supervisor,
            Arbor.Orchestrator.Session.TaskSupervisor,
            Arbor.Orchestrator.RecoveryCoordinator
          ],
          sources: %{
            application: Arbor.Orchestrator.Application,
            physical_catalog_owner: :arbor_actions,
            catalog_producer: Arbor.Actions,
            registering_actor: Arbor.Orchestrator.Registrar,
            action_catalog_scope: :full_registration_catalog,
            uri_role: :nonexclusive_action_catalog_namespace_reference,
            uri_registration_actor: Arbor.Actions.Application,
            uri_registration_status: :unobserved,
            startup_effects: [:registrar_registration, :optional_async_preflight]
          }
        }
      ]
    ]
  end

  defp deps do
    [
      {:arbor_kernel, "~> 2.0.0-dev", path: "../../packages/arbor_kernel", env: Mix.env()},
      {:arbor_custody, "~> 0.1.0-dev", path: "../../packages/arbor_custody", env: Mix.env()},
      {:arbor_registry, "~> 0.1.0-dev", path: "../../packages/arbor_registry", env: Mix.env()},
      {:arbor_consensus, in_umbrella: true},
      {:arbor_scheduler, "~> 0.1.0",
       path: "../../packages/arbor_scheduler", runtime: false, env: Mix.env()},
      {:arbor_scheduler_host, in_umbrella: true},
      {:arbor_capabilities, "~> 0.1.0-dev",
       path: "../../packages/arbor_capabilities", runtime: false, env: Mix.env()},
      {:arbor_support, "~> 0.1.0-dev", path: "../../packages/arbor_support", env: Mix.env()},
      {:arbor_persistence, path: "../../packages/arbor_persistence", env: Mix.env()},
      {:arbor_persistence_sql, path: "../../packages/arbor_persistence_sql", env: Mix.env()},
      {:arbor_signals, path: "../../packages/arbor_signals", runtime: false, env: Mix.env()},
      {:jason, "~> 1.4"},
      {:req, "~> 0.5"},
      {:telemetry, "~> 1.0"},
      # Level 0 shared types (contract-first). Already used pervasively
      # (Session.*, Security.{Taint,AuthContext,SignedRequest}, CapabilityDescriptor,
      # ...) — declared explicitly here instead of leaning on the transitive path
      # through arbor_signals. arbor_contracts has zero in-umbrella deps, so this
      # introduces no cycle.
      {:arbor_kernel_runtime, in_umbrella: true},
      # arbor_actions is a hard dep: the orchestrator executes Jido actions
      # (syscalls) via Arbor.Actions directly. arbor_actions does NOT depend on
      # arbor_orchestrator (verified acyclic), and only arbor_commands +
      # arbor_dashboard depend on the orchestrator, so this introduces no cycle.
      {:arbor_actions, in_umbrella: true},
      {:arbor_action_runtime, "~> 0.1.0",
       path: "../../packages/arbor_action_runtime", runtime: false, env: Mix.env()},
      # arbor_security/ai/memory/trust/shell are hard runtime deps, declared
      # explicitly here. The orchestrator authorizes capabilities and egress
      # (Arbor.Security), routes/calls LLMs and resolves ACP + backend trust
      # (Arbor.AI), reads agent goals/working-memory/percepts (Arbor.Memory),
      # reads trust policy (Arbor.Trust.Policy), and runs sandboxed shell
      # (Arbor.Shell). These were previously reached via Code.ensure_loaded?/
      # apply stale-avoidance bridges; converted to direct calls (2026-06-17).
      # None of these apps depend on arbor_orchestrator (verified acyclic —
      # only arbor_commands + arbor_dashboard depend on it; all five sit at a
      # lower hierarchy level), so this introduces no cycle.
      {:arbor_security, in_umbrella: true},
      {:arbor_ai, in_umbrella: true},
      {:arbor_memory, "~> 0.1.0",
       path: "../../packages/arbor_memory", runtime: false, env: Mix.env()},
      {:arbor_memory_host, in_umbrella: true},
      {:arbor_trust, "~> 0.1.0",
       path: "../../packages/arbor_trust", runtime: false, env: Mix.env()},
      {:arbor_trust_host, in_umbrella: true},
      {:arbor_shell, in_umbrella: true},
      {:arbor_llm, "~> 0.1.0", path: "../../packages/arbor_llm", env: Mix.env()},
      {:arbor_persistence_host, in_umbrella: true},
      {:arbor_historian, "~> 0.1.0",
       path: "../../packages/arbor_historian", runtime: false, env: Mix.env()},
      {:arbor_historian_host, in_umbrella: true},
      # Source-owned engagement binding after authenticated receipt consumption.
      # arbor_comms is L4 and does not depend on arbor_orchestrator, so this
      # remains a downward, acyclic facade dependency.
      {:arbor_comms, in_umbrella: true},
      {:boundary, "~> 0.10", only: :test, runtime: false},
      {:benchee, "~> 1.3", only: :dev, runtime: false},
      {:ex_doc, "~> 0.34", only: :dev, runtime: false},
      {:dialyxir, "~> 1.4", only: [:dev, :test], runtime: false}
    ]
  end

  defp description do
    """
    Spec-conformant orchestration runtime for autonomous workflows.
    """
  end

  defp docs do
    [
      main: "Arbor.Orchestrator",
      extras: ["README.md"]
    ]
  end
end
