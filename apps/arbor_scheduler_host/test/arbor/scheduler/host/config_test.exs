defmodule Arbor.Scheduler.Host.ConfigTest do
  use ExUnit.Case, async: true

  @moduletag :fast
  @repo_root Path.expand("../../../../../..", __DIR__)
  @config Path.join(@repo_root, "config/scheduler_host.exs")

  # Deterministic ETF SHA256 of the complete approved literal host map, not
  # another read of the configuration under test. It pins all nested values,
  # ordered grants/effect rules, the five readiness caps and sole routine.
  @approved_spec_sha256 "522a25b3c5d54e86256eff26b891fe2de3ddf4db473659ca84470143dab3e698"

  test "product bindings retain the approved policy and explicit restart types in every environment" do
    for env <- [:dev, :test, :prod] do
      config = Config.Reader.read!(@config, env: env, target: :host)
      scheduler = Keyword.fetch!(config, :arbor_scheduler)
      host = Keyword.fetch!(config, :arbor_scheduler_host)

      actual =
        scheduler
        |> Keyword.fetch!(:host_spec)
        |> :erlang.term_to_binary([:deterministic])
        |> then(&:crypto.hash(:sha256, &1))
        |> Base.encode16(case: :lower)

      assert actual == @approved_spec_sha256
      assert host[:core_restart_type] == if(env == :prod, do: :permanent, else: :temporary)
      assert scheduler[:orchestrator_module] == Arbor.Orchestrator

      assert scheduler[:routine_pipeline_paths] == %{
               "morning_digest" =>
                 Path.join(
                   @repo_root,
                   "apps/arbor_scheduler_host/priv/pipelines/morning_digest.v2.dot"
                 )
             }
    end
  end
end
