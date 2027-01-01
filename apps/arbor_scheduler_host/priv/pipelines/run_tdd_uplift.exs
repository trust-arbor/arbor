# Retained compatibility entrypoint for callers of the former live helper.
# It creates no files, reloads no code, grants no capabilities and makes no RPC.
# Review the pipeline and supply a fresh operator attestation before using
# Arbor.Scheduler.enqueue_pipeline/2 through the public scheduling surface.

defmodule RunTddUplift do
  @moduledoc false

  def run, do: {:error, :legacy_tdd_uplift_runner_retired}
end

RunTddUplift.run()
