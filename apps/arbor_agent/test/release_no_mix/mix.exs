defmodule ArborAgentReleaseGate.MixProject do
  use Mix.Project
  @root Path.expand("../../../..", __DIR__)
  @umbrella_libraries ~w(arbor_actions arbor_agent arbor_ai arbor_comms arbor_consensus arbor_kernel_runtime arbor_memory_host arbor_orchestrator arbor_persistence_host arbor_sandbox arbor_scheduler_host arbor_security arbor_shell)a
  @package_libraries ~w(arbor_kernel arbor_historian arbor_llm arbor_memory arbor_persistence arbor_persistence_sql arbor_persistence_eventstore arbor_scheduler arbor_trust)a
  @libraries @umbrella_libraries ++ @package_libraries

  def project do
    [
      app: :arbor_agent_release_gate,
      version: "0.1.0",
      lockfile: Path.join(@root, "mix.lock"),
      deps_path: Path.join(@root, "deps"),
      releases: [arbor_agent_release_gate: [applications: Enum.map(@libraries, &{&1, :load})]],
      deps:
        [
          {:jido, "~> 2.0", override: true},
          {:jido_action, "~> 2.0", override: true},
          {:jido_signal, "~> 2.0", override: true},
          {:jido_ai, "~> 2.0.0-rc.0", override: true},
          {:req_llm, "~> 1.6", override: true},
          {:ex_mcp, "1.8.1", override: true},
          {:jido_sandbox,
           git: "https://github.com/agentjido/jido_sandbox.git",
           ref: "7fc90881d3c8ca49e769413cc8217344f2b4c29a",
           override: true}
        ] ++
          Enum.map(@libraries, fn app ->
            scope = if app in @package_libraries, do: "packages", else: "apps"

            {app,
             path: Path.join([@root, scope, to_string(app)]),
             override: true,
             runtime: false,
             env: :prod}
          end)
    ]
  end

  def application, do: [extra_applications: [:logger, :crypto]]
end
