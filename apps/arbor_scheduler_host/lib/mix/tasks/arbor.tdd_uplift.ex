defmodule Mix.Tasks.Arbor.TddUplift do
  use Boundary, classify_to: Arbor.Scheduler.Host.DevTools

  @shortdoc "Explain migration from the retired live TDD-uplift runner"
  @moduledoc """
  The legacy live TDD runner is retired. It required private Scheduler signing
  access and changed capabilities, Trust rules and loaded code as side effects.

  Review the pipeline and issue a fresh operator attestation, then use the
  public `Arbor.Scheduler.enqueue_pipeline/2` API. This command does not discover
  a server, perform RPC, grant authority or reload modules.
  """
  use Mix.Task

  @impl Mix.Task
  def run(_args) do
    Mix.raise(
      "The legacy TDD-uplift runner is retired. Review and attest the pipeline, " <>
        "then use Arbor.Scheduler.enqueue_pipeline/2. No live changes were made."
    )
  end
end
