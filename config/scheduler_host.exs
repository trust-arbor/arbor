import Config

# Exact source-reviewed product policy; Scheduler captures it when compiled.
config :arbor_scheduler, :host_spec, %{
  identity: %{
    name: "scheduler",
    legacy_signing_locator: "system_scheduler",
    authority_purpose: :scheduler,
    required_capabilities: [
      "arbor://orchestrator/execute/**",
      "arbor://security/identity/register",
      "arbor://security/grant/**",
      "arbor://security/revoke/**",
      "arbor://security/identity/deregister/**"
    ],
    trust_rule_prefix: "arbor://orchestrator/execute"
  },
  resources: %{
    scheme: "arbor",
    invocation: "arbor://orchestrator/execute",
    file_operations: %{read: "arbor://fs/read", write: "arbor://fs/write"}
  },
  run_identity: %{name_prefix: "scheduler-run", runtime_id_default: "ephemeral"},
  owned_run_id_prefix: "scheduler-owned",
  routines: %{
    "morning_digest" => %{
      graph_hash: "f4f85d816d26befcd5ab2140ed6bfcf443e19cb650d0fa91c9075918c8b6b605",
      action_resource: "arbor://action/reports/build_morning_digest",
      initial_args: %{
        "reports_directory" => "reports",
        "topics" => ["upstream-deps", "upstream-deps-summary"]
      },
      resource_directories: [
        {:read, ["reports", "upstream-deps"]},
        {:read, ["reports", "upstream-deps-summary"]},
        {:write, ["reports", "morning-digest"]}
      ],
      effect_paths: [
        {:read, ["reports", "upstream-deps"], {:utc_date, ".md"}},
        {:read, ["reports", "upstream-deps-summary"], {:utc_date, ".md"}},
        {:write, ["reports", "morning-digest"], {:utc_date, ".md"}},
        {:write, ["reports", "morning-digest"], {:hex_token, ".arbor-digest-", 32, ".tmp"}}
      ]
    }
  }
}

config :arbor_scheduler,
  orchestrator_module: Arbor.Orchestrator,
  routine_logs_root: Path.join(System.tmp_dir!(), "arbor_orchestrator"),
  routine_pipeline_paths: %{
    "morning_digest" =>
      Path.expand("../apps/arbor_scheduler_host/priv/pipelines/morning_digest.v2.dot", __DIR__)
  }

# Host must resolve this explicitly; it never uses ensure_all_started/1.
config :arbor_scheduler_host,
  core_restart_type: if(config_env() == :prod, do: :permanent, else: :temporary)
