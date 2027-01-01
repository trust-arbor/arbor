defmodule Arbor.Scheduler.Attestations do
  @moduledoc """
  Signed pipeline manifests and canonical paths for Scheduler operators.

  Resolve a pipeline and workdir, build an unsigned version 2 payload, then
  pass `signing_payload/1` to an authorized signer. `manifest_map/2` formats the
  resulting signature for JSON storage. This module neither opens key files
  nor grants signing or execution authority.

  `load/1` verifies a stored manifest, including its enrolled issuer and
  capability envelope. The returned `Arbor.Scheduler.CapsFile.Attestation`
  retains its existing module name; callers should treat it as verified data,
  not as permission to execute. Execution revalidates it independently.

  `scan/1` audits sibling `.dot` and `.caps.json` files in a directory. Each
  result contains the pipeline basename and either a verified attestation,
  `:missing`, or an error. Missing manifests are reported separately from
  invalid ones.
  """

  alias Arbor.Scheduler.{CapsAudit, CapsFile, PipelinePaths}
  alias Arbor.Scheduler.CapsFile.Attestation

  @type audit_results :: [
          {String.t(), {:ok, Attestation.t()} | :missing | {:error, term()}}
        ]

  @doc "Load and verify a version 2 manifest; legacy version 1 is rejected."
  @spec load(Path.t()) :: {:ok, Attestation.t()} | {:error, term()}
  defdelegate load(path), to: CapsFile

  @doc """
  Validate and build an unsigned manifest payload for an issuer and its
  capability descriptors. Attributes bind `pipeline_root`, `pipeline_path`,
  `graph_hash`, `workdir` and JSON-clean `initial_args`. Each descriptor contains
  a `resource_uri` and optional `constraints`.
  """
  @spec build(String.t(), [map()], map() | keyword()) :: {:ok, map()} | {:error, term()}
  defdelegate build(issuer_id, capabilities, attrs), to: CapsFile

  @doc "Return the existing domain-separated bytes covered by the signature."
  @spec signing_payload(map() | Attestation.t()) :: binary()
  defdelegate signing_payload(payload), to: CapsFile

  @doc "Format an unsigned payload and binary signature as the manifest JSON object."
  @spec manifest_map(map(), binary()) :: map()
  defdelegate manifest_map(payload, signature), to: CapsFile

  @doc "Resolve a pipeline within configured roots and locate its canonical sibling manifest."
  @spec resolve_pipeline(Path.t()) :: {:ok, map()} | {:error, term()}
  defdelegate resolve_pipeline(path), to: PipelinePaths

  @doc "Resolve an existing workdir to the canonical absolute path bound by the manifest."
  @spec resolve_workdir(Path.t()) :: {:ok, Path.t()} | {:error, term()}
  defdelegate resolve_workdir(path), to: PipelinePaths

  @doc "Verify that a signing target is the canonical manifest sibling of a resolved pipeline."
  @spec verify_caps_target(Path.t(), map()) :: :ok | {:error, term()}
  defdelegate verify_caps_target(path, execution_paths), to: PipelinePaths

  @doc "Read and SHA-256 hash the exact pipeline bytes."
  @spec hash_file(Path.t()) :: {:ok, String.t()} | {:error, term()}
  defdelegate hash_file(path), to: PipelinePaths

  @doc "Audit the manifests of all immediate `.dot` children of a directory."
  @spec scan(Path.t()) :: {:ok, audit_results()} | {:error, term()}
  defdelegate scan(dir), to: CapsAudit

  @doc "Whether an audit contains an invalid manifest; a missing manifest is not an error."
  @spec errors?(audit_results()) :: boolean()
  defdelegate errors?(results), to: CapsAudit

  @doc "Count verified, missing and invalid manifests from an audit."
  @spec counts(audit_results()) :: %{
          ok: non_neg_integer(),
          missing: non_neg_integer(),
          error: non_neg_integer()
        }
  defdelegate counts(results), to: CapsAudit
end
