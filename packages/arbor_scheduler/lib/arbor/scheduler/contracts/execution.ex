defmodule Arbor.Scheduler.Contracts.Execution do
  @moduledoc """
  Execution provider for attested scheduler runs.

  A host-selected module supplies these two callbacks. Scheduler passes its
  resolved pipeline path, execution principal, credential and options unchanged;
  the provider authenticates the execution principal and credential. The result
  envelope is provider-owned data, admitted only by the closed classifier result.
  Implementing this behaviour or exporting its callbacks grants no authority.
  The provider must retain its principal, credential and expected graph-hash
  checks, and the live per-effect checks for an owned run's effect token.

  Both callbacks are required. A successful `run_file_as/4` transport result
  does not establish pipeline success: the envelope must also be admitted by
  `classify_run_result/1`. Scheduler does not depend on the provider's result
  structs, inspect their fields, or accept partial outcomes as complete success.

  This contract describes the existing configured interface. It does not select
  a default provider, validate startup configuration, start applications, or
  change either worker's dispatch, retry or error-handling rules. A provider can
  satisfy the interface without carrying a `@behaviour` attribute.
  """

  @doc """
  Execute the resolved pipeline as the explicitly supplied principal.

  The credential is opaque to this contract and must be authenticated by the
  provider. The caller's existing options include `:graph_hash`, `:workdir`,
  `:initial_values` and `:author_id`. Owned runs also supply `:run_id`,
  `:resumable`, `:routine_effect_token` and `:logs_root`; the provider must retain
  their existing meaning. No option or authority is added by this contract.

  The error domain is open across file IO, authorization and pipeline execution.
  Common errors include `:enoent`, `:eacces`, `:invalid_execution_principal`,
  `:invalid_run_credential` and `{:graph_hash_mismatch, expected, actual}`, in
  addition to provider-specific execution errors. The existing callers keep
  their current error handling; this declaration introduces no error mapping.
  """
  @callback run_file_as(
              pipeline_path :: Path.t(),
              execution_principal :: String.t(),
              credential :: term(),
              opts :: keyword()
            ) :: {:ok, envelope :: term()} | {:error, execution_error :: term()}

  @doc """
  Purely classify the provider-owned envelope, without starting services.

  Receive the envelope itself, not its outer `{:ok, envelope}` transport tuple.
  Only complete success returns `{:ok, :success}`. Partial, retry, failed and
  skipped outcomes remain explicit refusals; malformed or unrecognized results
  return `{:error, :invalid_run_result}`.
  """
  @callback classify_run_result(envelope :: term()) ::
              {:ok, :success}
              | {:error, {:pipeline_outcome, :partial_success | :retry | :fail | :skipped}}
              | {:error, :invalid_run_result}
end
