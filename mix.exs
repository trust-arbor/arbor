Code.require_file(Path.join(__DIR__, "build_support/mix_project_paths.exs"))
Code.require_file(Path.join(__DIR__, "build_support/optional_apps.exs"))

defmodule Arbor.MixProject do
  use Mix.Project

  def project do
    paths = Arbor.MixProjectPaths.project_paths(build_path: "_build", deps_path: "deps")

    [
      apps_path: "apps",
      apps: Arbor.OptionalApps.apps(Path.join(__DIR__, "apps")),
      build_path: paths[:build_path],
      deps_path: paths[:deps_path],
      version: "2.0.0-dev",
      start_permanent: Mix.env() == :prod,
      deps: deps(),
      aliases: aliases(),
      listeners: [Phoenix.CodeReloader],
      dialyzer: [
        plt_add_apps: [:mix, :iex, :ex_unit]
      ]
    ]
  end

  def cli do
    [
      preferred_envs: [
        "test.fast": :test,
        "test.all": :test,
        "test.distributed": :test
      ]
    ]
  end

  defp deps do
    [
      {:arbor_kernel, "~> 2.0.0-dev",
       path: "packages/arbor_kernel", env: Mix.env(), override: true},
      {:arbor_custody, "~> 0.1.0-dev",
       path: "packages/arbor_custody", env: Mix.env(), override: true},
      {:arbor_registry, "~> 0.1.0-dev",
       path: "packages/arbor_registry", env: Mix.env(), override: true},
      {:arbor_support, "~> 0.1.0-dev",
       path: "packages/arbor_support", env: Mix.env(), override: true},
      {:arbor_oauth, "~> 0.1.0-dev",
       path: "packages/arbor_oauth", env: Mix.env(), override: true},
      {:arbor_capabilities, "~> 0.1.0-dev",
       path: "packages/arbor_capabilities", runtime: false, env: Mix.env(), override: true},
      {:arbor_capabilities_signals, "~> 0.1.0-dev",
       path: "packages/arbor_capabilities_signals", runtime: false, env: Mix.env(), override: true},
      {:arbor_capabilities_oidc, "~> 0.1.0-dev",
       path: "packages/arbor_capabilities_oidc", runtime: false, env: Mix.env(), override: true},
      {:arbor_signals,
       path: "packages/arbor_signals", runtime: false, env: Mix.env(), override: true},
      {:arbor_trust, "~> 0.1.0",
       path: "packages/arbor_trust", runtime: false, env: Mix.env(), override: true},
      {:arbor_historian, "~> 0.1.0",
       path: "packages/arbor_historian", runtime: false, env: Mix.env(), override: true},
      {:arbor_llm, "~> 0.1.0",
       path: "packages/arbor_llm", runtime: false, env: Mix.env(), override: true},
      {:arbor_action_runtime, "~> 0.1.0",
       path: "packages/arbor_action_runtime", runtime: false, env: Mix.env(), override: true},
      {:arbor_scheduler, "~> 0.1.0",
       path: "packages/arbor_scheduler", runtime: false, env: Mix.env(), override: true},
      {:arbor_memory, "~> 0.1.0",
       path: "packages/arbor_memory", runtime: false, env: Mix.env(), override: true},
      {:arbor_persistence, path: "packages/arbor_persistence", env: Mix.env(), override: true},
      {:arbor_persistence_sql,
       path: "packages/arbor_persistence_sql", env: Mix.env(), override: true},
      {:arbor_persistence_eventstore,
       path: "packages/arbor_persistence_eventstore", env: Mix.env(), override: true},
      # Jido ecosystem — stable 2.0 Hex releases
      {:jido, "~> 2.0", override: true},
      {:jido_action, "~> 2.0", override: true},
      {:jido_signal, "~> 2.0", override: true},
      {:jido_ai, "~> 2.0.0-rc.0", override: true},
      {:req_llm, "~> 1.6", override: true},
      # jido_sandbox has no Hex release yet. Pinned to an immutable ref (not
      # branch: main) — upstream main has since refactored to Jido.Sandbox +
      # removed the VFS/Lua API arbor_sandbox depends on; adopting it is a
      # deliberate migration, not an unreviewed branch float. (Sentinel finding.)
      {:jido_sandbox,
       git: "https://github.com/agentjido/jido_sandbox.git",
       ref: "7fc90881d3c8ca49e769413cc8217344f2b4c29a",
       override: true},
      # ex_mcp on Hex (a temporary `path:` dep is only ever for local testing of unreleased
      # changes — the path has no source on the CI runner). rc.8 defaults to :prefer_modern
      # (MCP 2026-07-28); Arbor pins protocol_mode: :legacy_only so existing MCP/ACP
      # integrations keep the pre-2026-07-28 initialize handshake.
      {:ex_mcp, "1.8.1", override: true},

      # Ecto already locks Decimal 3; Ratio 4.0.1's optional Decimal
      # range predates it. The optional Voice composition exercises this pair.
      {:decimal, "~> 3.0", override: true},

      # Dev/test tools
      # Pinned compiler-cache correction; see vendor/boundary/ARBOR_PATCH.md.
      {:boundary, path: "vendor/boundary", override: true, runtime: false},
      {:credo, "~> 1.7", only: [:dev, :test], runtime: false},
      {:mix_audit, "~> 2.1", only: [:dev, :test], runtime: false},
      {:sobelow, "~> 0.13", only: [:dev, :test], runtime: false},
      {:dialyxir, "~> 1.4", only: [:dev, :test], runtime: false},
      {:local_cluster, "~> 2.1", only: [:test]}

      # These are umbrella apps now, auto-discovered via apps_path
      # arbor_eval — merged into arbor_common as Arbor.Eval + Arbor.Common.SensitiveData
      # arbor_checkpoint — merged into arbor_persistence as Arbor.Persistence.Checkpoint
    ]
  end

  defp aliases do
    [
      setup: ["arbor.setup"],
      quality: [
        "format --check-formatted",
        "credo --strict",
        "deps.unlock --check-unused",
        "xref graph --label compile-connected --fail-above 88",
        "arbor.packaging.source_coupling --check",
        "arbor.packaging.app_env_inventory --check",
        "arbor.packaging.platform_inventory --check",
        "arbor.packaging.safe_recovery_profile --check",
        "arbor.packaging.safe_recovery_artifact --check",
        "arbor.packaging.safe_recovery_closure --check"
      ],
      security: ["hex.audit", "deps.audit", "sobelow.umbrella"],
      "test.fast": [
        "test --only fast:true --exclude database --exclude llm --exclude llm_local --exclude external"
      ],
      "test.all": [
        "test --include llm --include llm_local --include integration --include external --include database"
      ],
      "test.distributed": [
        "test --only distributed --include distributed"
      ],
      "test.unified_llm_conformance": [
        "cmd env MIX_ENV=test mix test apps/arbor_orchestrator/test/arbor/orchestrator/unified_llm apps/arbor_orchestrator/test/arbor/orchestrator/unified_llm_test.exs apps/arbor_orchestrator/test/arbor/orchestrator/conformance/provider_doc_verification_test.exs"
      ]
    ]
  end
end
