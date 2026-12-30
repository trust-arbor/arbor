defmodule Arbor.Actions do
  @moduledoc """
  Action definitions for the Arbor platform.

  Arbor.Actions wraps jido_action to provide Arbor-specific action definitions
  for common operations. Actions are discrete, composable units of functionality
  that can be executed directly or converted to LLM tool schemas.

  ## Action Categories

  | Category | Module | Description |
  |----------|--------|-------------|
  | Shell | `Arbor.Actions.Shell` | Shell command execution |
  | File | `Arbor.Actions.File` | File system operations |
  | Git | `Arbor.Actions.Git` | Git repository operations |
  | Comms | `Arbor.Actions.Comms` | External channel messaging |
  | Channel | `Arbor.Actions.Channel` | Internal channel communication |
  | AI | `Arbor.Actions.AI` | AI/LLM text generation and code analysis |
  | Sandbox | `Arbor.Actions.Sandbox` | Docker sandbox environment management |
  | Historian | `Arbor.Actions.Historian` | Event log querying and causality tracing |
  | Code | `Arbor.Actions.Code` | Code compilation, testing, and hot-loading |
  | Proposal | `Arbor.Actions.Proposal` | Proposal submission for consensus |
  | Council | `Arbor.Actions.Council` | Advisory council consultation |
  | Consensus | `Arbor.Actions.Consensus` | Consensus propose/ask/await/check/decide |
  | Web | `Arbor.Actions.Web` | Session-free web browsing, search, and page snapshots |
  | Browser | `Arbor.Actions.Browser` | Interactive browser automation (session-based) |
  | ACP | `Arbor.Actions.Acp` | ACP coding agent session management |
  | Coding | `Arbor.Actions.Coding` | Reviewable coding-agent change workflows |
  | Trust | `Arbor.Actions.Trust` | Trust profile operations for the InterviewAgent |

  ## Quick Start

      # Execute a shell command
      {:ok, result} = Arbor.Actions.Shell.Execute.run(%{command: "ls -la"}, %{})

      # Read a file
      {:ok, result} = Arbor.Actions.File.Read.run(%{path: "/etc/hosts"}, %{})

      # Get git status (requires authorized_principal)
      {:ok, result} =
        Arbor.Actions.authorize_and_execute(
          "agent_caller",
          Arbor.Actions.Git.Status,
          %{path: "/path/to/repo"},
          %{agent_id: "agent_caller"}
        )

  ## LLM Tool Schemas

  All actions can be converted to LLM-compatible tool schemas:

      Arbor.Actions.Shell.Execute.to_tool()
      # => %{"name" => "shell_execute", "description" => "...", "parameters" => ...}

  ## Integration with Jido

  Actions use the Jido.Action behaviour and can be executed through the Jido
  execution framework:

      {:ok, result} = Jido.Exec.run(Arbor.Actions.Shell.Execute, %{command: "echo hello"})

  ## Signals

  Actions emit signals through Arbor.Signals for observability:

  - `{:action, :started, %{action: ..., params: ...}}`
  - `{:action, :completed, %{action: ..., result: ...}}`
  - `{:action, :failed, %{action: ..., error: ...}}`

  ## Taint Enforcement

  Actions enforce taint policies to prevent prompt injection attacks:

  - Control parameters (paths, commands) block untrusted/hostile data
  - Under strict policy, even derived data is blocked from control params
  - Under audit-only policy, violations are logged but not blocked
  - See `Arbor.Signals.Taint` for taint level definitions

  See individual action modules for detailed documentation.
  """

  alias Arbor.Actions.Coding.{DesignCheckpoint, Workspace, WorkspaceLeaseRegistry}
  alias Arbor.Actions.Coding.CodingResourceInventory
  alias Arbor.Actions.Coding.DependencyBaselineAdmission
  alias Arbor.Actions.Coding.ToolchainIdentityCore
  alias Arbor.Actions.Coding.ValidationRuntimeAdmissionCore
  alias Arbor.Actions.Config
  alias Arbor.Actions.Egress
  alias Arbor.Actions.MemoryWritePolicy
  alias Arbor.Actions.Taint
  alias Arbor.Actions.TaintEnforcement
  alias Arbor.Actions.TaintEvents
  alias Arbor.Common.{SafePath, SensitiveData}
  alias Arbor.Contracts.Coding.AppleContainerUnitIdentity
  alias Arbor.Contracts.Coding.PendingApprovalResourceId
  alias Arbor.Contracts.Coding.ReconciliationDecision
  alias Arbor.Contracts.Security.{AuthContext, SignedRequest}
  alias Arbor.Contracts.Security.CapabilityProfile
  alias Arbor.Contracts.Security.Classification
  alias Arbor.Contracts.Tool.CallFailure
  alias Arbor.Security.ApprovalReceipts
  alias Arbor.Signals
  alias Arbor.Trust.Policy

  @doc false
  defdelegate prepare_routine_request(module, params, principal),
    to: Arbor.Actions.Scheduler,
    as: :prepare_request

  @behaviour Arbor.Common.CapabilityProviders.ActionCapabilityURI

  @max_reconciliation_principal_bytes 256
  @validation_resource_id_re ~r/\Avalidation_[0-9a-f]{32}\z/
  @live_workspace_id_re ~r/\Aws_[0-9a-f]{32}\z/
  @acp_worker_id_re ~r/\Aacp_worker_[0-9a-f]{32}\z/
  @reconciliation_apply_uri_base "arbor://coding/reconciliation/apply/"

  @approval_preview_limit 500
  @reviewed_pipelines %{
    "code_review_council" => "priv/pipelines/code-review-council.dot"
  }

  @legacy_runtime_action_descriptor_keys ~w(
    beam_sha256
    effect_class
    egress_declared
    egress_destination_resolver
    egress_tier_resolver
    module
    name
    resource_uri
  )
  @runtime_action_descriptor_keys Enum.sort([
                                    "execution_idempotency"
                                    | @legacy_runtime_action_descriptor_keys
                                  ])
  @execution_idempotency_classes [
    :idempotent,
    :idempotent_with_key,
    :side_effecting,
    :read_only
  ]
  @active_execution_binding_key {__MODULE__, :active_execution_binding}
  @active_action_authorization_key {__MODULE__, :active_action_authorization}
  @action_authorization_resource_key {__MODULE__, :action_authorization_resource}
  @active_effect_admission_key {__MODULE__, :active_effect_admission}
  @interrupted_detail_limit 500

  defmodule ActionAuthorization do
    @moduledoc false
    @enforce_keys [:principal_id, :action_module, :owner, :ref]
    defstruct @enforce_keys
  end

  @type reviewed_pipeline :: %{
          id: String.t(),
          source_id: String.t(),
          path: String.t(),
          source: String.t()
        }

  @doc """
  Fetch an exact reviewed pipeline artifact owned by `arbor_actions`.

  The lookup is intentionally allowlisted: callers cannot select an arbitrary
  path or source. The returned `source_id` is stable across releases, while
  `path` is the package-local runtime location and `source` is the exact DOT
  bytes to bind into an execution manifest.
  """
  @spec reviewed_pipeline(String.t()) :: {:ok, reviewed_pipeline()} | {:error, term()}
  def reviewed_pipeline(id) when is_binary(id) do
    case Map.fetch(@reviewed_pipelines, id) do
      {:ok, relative_path} ->
        path = Application.app_dir(:arbor_actions, relative_path)

        case File.read(path) do
          {:ok, source} ->
            {:ok,
             %{
               id: id,
               source_id: "arbor_actions:#{relative_path}",
               path: path,
               source: source
             }}

          {:error, reason} ->
            {:error, {:reviewed_pipeline_unavailable, id, reason}}
        end

      :error ->
        {:error, {:unknown_reviewed_pipeline, id}}
    end
  end

  def reviewed_pipeline(_id), do: {:error, :invalid_reviewed_pipeline_id}

  @doc "Return the deterministic worktree path used by coding workspace leases."
  @spec coding_worktree_path(String.t(), String.t()) ::
          {:ok, String.t()} | {:error, :invalid_coding_worktree_input}
  def coding_worktree_path(base_dir, branch_name)
      when is_binary(base_dir) and is_binary(branch_name) do
    with :ok <- SafePath.validate(base_dir),
         true <- SafePath.absolute?(base_dir),
         true <- String.valid?(branch_name),
         true <- String.trim(branch_name) != "",
         false <- String.contains?(branch_name, <<0>>) do
      {:ok, Path.join(base_dir, Workspace.worktree_dir_name(branch_name))}
    else
      _other -> {:error, :invalid_coding_worktree_input}
    end
  end

  def coding_worktree_path(_base_dir, _branch_name),
    do: {:error, :invalid_coding_worktree_input}

  @doc "Return the maximum admitted UTF-8 byte size for a coding design checkpoint."
  @spec coding_design_max_bytes() :: pos_integer()
  def coding_design_max_bytes, do: DesignCheckpoint.max_design_bytes()

  @doc "Return the maximum admitted UTF-8 byte size for a design-checkpoint task."
  @spec coding_design_checkpoint_max_task_bytes() :: pos_integer()
  def coding_design_checkpoint_max_task_bytes, do: DesignCheckpoint.max_task_bytes()

  @doc """
  Reviewed hard maximum for coding design-checkpoint Open timeout (ms).

  Orchestrator compiler + semantic preflight bind/pin `param.timeout` to this
  value. Plan `coding_budget.interaction_wait_ms` remains stage capacity and may
  be larger; ExecHandler still clamps via timeout_budget.
  """
  @spec coding_design_checkpoint_max_timeout_ms() :: pos_integer()
  def coding_design_checkpoint_max_timeout_ms, do: DesignCheckpoint.max_timeout_ms()

  @doc """
  Settle every coding workspace lease owned by an exact task+principal pair.

  Thin public facade over `WorkspaceLeaseRegistry.settle_task_workspaces/3`.
  Callers such as the coding benchmark must use this boundary rather than
  importing the registry. Authority is the nonblank exact `task_id` and
  `principal_id` pair; opaque workspace ids are never accepted as authority.

  Returns `{:ok, receipt}` when every matching lease/retained marker is
  positively settled (or none match). Returns `{:error, reason}` when
  settlement cannot be confirmed — callers must fail closed and retain any
  parent root that may still hold an active/retained lease.
  """
  @spec settle_coding_workspaces(String.t(), String.t(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def settle_coding_workspaces(task_id, principal_id, opts \\ [])

  def settle_coding_workspaces(task_id, principal_id, opts)
      when is_binary(task_id) and is_binary(principal_id) and is_list(opts) do
    WorkspaceLeaseRegistry.settle_task_workspaces(task_id, principal_id, opts)
  end

  def settle_coding_workspaces(_task_id, _principal_id, _opts),
    do: {:error, :invalid_task_principal}

  @doc "Return bounded, JSON-clean coding workspace lifecycle status."
  @spec coding_workspace_lifecycle_status(keyword()) :: {:ok, map()} | {:error, term()}
  def coding_workspace_lifecycle_status(opts \\ [])

  def coding_workspace_lifecycle_status(opts) when is_list(opts),
    do: WorkspaceLeaseRegistry.lifecycle_status(opts)

  def coding_workspace_lifecycle_status(_opts),
    do: {:error, :invalid_lifecycle_status_options}

  @doc "Return a bounded, read-only coding resource inventory for reconciliation."
  @spec coding_resource_inventory(keyword()) :: {:ok, map()} | {:error, term()}
  def coding_resource_inventory(opts \\ [])

  def coding_resource_inventory(opts) when is_list(opts) do
    if Keyword.keyword?(opts) and
         Enum.all?(Keyword.keys(opts), &(&1 in [:task_id, :principal_id, :max_items])) do
      CodingResourceInventory.snapshot(opts)
    else
      {:error, :invalid_coding_resource_inventory_options}
    end
  end

  def coding_resource_inventory(_opts),
    do: {:error, :invalid_coding_resource_inventory_options}

  @doc """
  Apply one source-owned coding reconciliation decision.

  Authority is an independently verified `%AuthContext{}` plus an exact
  capability for the resource-typed apply URI:

  * `arbor://coding/reconciliation/apply/validation_resource/<resource_id>`
  * `arbor://coding/reconciliation/apply/live_workspace_lease/<workspace_id>`
  * `arbor://coding/reconciliation/apply/retained_workspace_record/<workspace_id>`
  * `arbor://coding/reconciliation/apply/acp_managed_session/<worker_session_id>`
  * `arbor://coding/reconciliation/apply/pending_approval/<resource_id>`
  * `arbor://coding/reconciliation/apply/apple_container_unit/<resource_id>`

  Reconciliation decision evidence is never bearer authority. This slice
  supports only:

  * `validation_resource` + `settle` + `terminal_active_resource`
  * `live_workspace_lease` + `settle` + `terminal_active_resource`
  * `retained_workspace_record` + `settle` + `retained_expired`
  * `acp_managed_session` + `settle` + `terminal_active_resource`
  * `pending_approval` + `settle` + `terminal_active_resource`
  * `apple_container_unit` + `settle` + `terminal_active_resource`
  """
  @spec apply_coding_reconciliation_decision(AuthContext.t(), map() | keyword() | term()) ::
          {:ok, map()} | {:error, term()}
  def apply_coding_reconciliation_decision(caller_auth, decision)

  def apply_coding_reconciliation_decision(caller_auth, decision) do
    with {:ok, principal_id, signed_request} <- admit_reconciliation_caller_auth(caller_auth),
         {:ok, decision_map} <- normalize_reconciliation_decision(decision),
         :ok <- require_supported_reconciliation_decision(decision_map),
         :ok <- require_consistent_reconciliation_identity(decision_map),
         :ok <- require_canonical_reconciliation_resource_id(decision_map),
         {:ok, uri} <- reconciliation_apply_uri(decision_map),
         :ok <- authorize_reconciliation_apply(principal_id, uri, signed_request) do
      settle_fields = %{
        "resource_id" => decision_map["resource_id"],
        "expected_identity" => decision_map["expected_identity"]
      }

      server_opts = [server: Config.workspace_lease_registry_server()]

      case decision_map["resource_type"] do
        "validation_resource" ->
          WorkspaceLeaseRegistry.compare_and_settle_validation_resource(
            settle_fields,
            server_opts
          )

        "live_workspace_lease" ->
          WorkspaceLeaseRegistry.compare_and_settle_live_workspace_lease(
            settle_fields,
            server_opts
          )

        "retained_workspace_record" ->
          WorkspaceLeaseRegistry.compare_and_settle_retained_workspace_record(
            settle_fields,
            server_opts
          )

        "acp_managed_session" ->
          apply_acp_managed_session_settlement(settle_fields)

        "pending_approval" ->
          apply_pending_approval_settlement(settle_fields)

        "apple_container_unit" ->
          apply_apple_container_unit_settlement(settle_fields)
      end
    end
  rescue
    _ -> {:error, :reconciliation_apply_failed}
  catch
    _, _ -> {:error, :reconciliation_apply_failed}
  end

  defp apply_acp_managed_session_settlement(settle_fields) when is_map(settle_fields) do
    ai = Config.ai_module()

    if is_atom(ai) and Code.ensure_loaded?(ai) and
         function_exported?(ai, :acp_managed_compare_and_settle_session, 1) do
      ai.acp_managed_compare_and_settle_session(settle_fields)
    else
      {:error, :reconciliation_ai_unavailable}
    end
  end

  defp apply_pending_approval_settlement(settle_fields) when is_map(settle_fields) do
    expected = Map.get(settle_fields, "expected_identity")
    source = is_map(expected) && Map.get(expected, "source")

    case source do
      "consensus" ->
        consensus = Config.consensus_module()

        if is_atom(consensus) and Code.ensure_loaded?(consensus) and
             function_exported?(consensus, :compare_and_settle_pending_approval, 1) do
          consensus.compare_and_settle_pending_approval(settle_fields)
        else
          {:error, :reconciliation_consensus_unavailable}
        end

      "interaction" ->
        comms = Config.comms_module()

        if is_atom(comms) and Code.ensure_loaded?(comms) and
             function_exported?(comms, :compare_and_settle_pending_approval, 1) do
          comms.compare_and_settle_pending_approval(settle_fields)
        else
          {:error, :reconciliation_comms_unavailable}
        end

      _ ->
        {:error, :invalid_reconciliation_settle_fields}
    end
  end

  defp apply_apple_container_unit_settlement(settle_fields) when is_map(settle_fields) do
    shell = Config.coding_reconciliation_shell_module()

    if is_atom(shell) and Code.ensure_loaded?(shell) and
         function_exported?(shell, :compare_and_settle_apple_container_unit, 1) do
      shell.compare_and_settle_apple_container_unit(settle_fields)
    else
      {:error, :reconciliation_shell_unavailable}
    end
  end

  defp admit_reconciliation_caller_auth(%AuthContext{
         identity_verified: true,
         principal_id: principal_id,
         signed_request: %SignedRequest{agent_id: principal_id} = signed_request
       })
       when is_binary(principal_id) do
    if valid_reconciliation_principal_id?(principal_id) do
      {:ok, principal_id, signed_request}
    else
      {:error, :invalid_reconciliation_caller_auth}
    end
  end

  defp admit_reconciliation_caller_auth(_caller_auth),
    do: {:error, :invalid_reconciliation_caller_auth}

  defp valid_reconciliation_principal_id?(value)
       when is_binary(value) and byte_size(value) > 0 and
              byte_size(value) <= @max_reconciliation_principal_bytes do
    String.valid?(value) and String.trim(value) != "" and not String.contains?(value, <<0>>)
  end

  defp valid_reconciliation_principal_id?(_value), do: false

  defp normalize_reconciliation_decision(%ReconciliationDecision{} = decision) do
    normalize_reconciliation_decision(ReconciliationDecision.to_map(decision))
  end

  defp normalize_reconciliation_decision(attrs) when is_map(attrs) or is_list(attrs) do
    case ReconciliationDecision.new(attrs) do
      {:ok, decision} -> {:ok, ReconciliationDecision.to_map(decision)}
      {:error, reason} -> {:error, reason}
    end
  end

  defp normalize_reconciliation_decision(_attrs),
    do: {:error, {:invalid_reconciliation_decision, :malformed}}

  defp require_supported_reconciliation_decision(%{
         "resource_type" => "validation_resource",
         "decision" => "settle",
         "reason" => "terminal_active_resource"
       }),
       do: :ok

  defp require_supported_reconciliation_decision(%{
         "resource_type" => "apple_container_unit",
         "decision" => "settle",
         "reason" => "terminal_active_resource"
       }),
       do: :ok

  defp require_supported_reconciliation_decision(%{
         "resource_type" => "live_workspace_lease",
         "decision" => "settle",
         "reason" => "terminal_active_resource"
       }),
       do: :ok

  defp require_supported_reconciliation_decision(%{
         "resource_type" => "retained_workspace_record",
         "decision" => "settle",
         "reason" => "retained_expired"
       }),
       do: :ok

  defp require_supported_reconciliation_decision(%{
         "resource_type" => "acp_managed_session",
         "decision" => "settle",
         "reason" => "terminal_active_resource"
       }),
       do: :ok

  defp require_supported_reconciliation_decision(%{
         "resource_type" => "pending_approval",
         "decision" => "settle",
         "reason" => "terminal_active_resource"
       }),
       do: :ok

  defp require_supported_reconciliation_decision(decision_map) when is_map(decision_map) do
    {:error,
     {:unsupported_reconciliation_apply,
      %{
        "resource_type" => Map.get(decision_map, "resource_type"),
        "decision" => Map.get(decision_map, "decision"),
        "reason" => Map.get(decision_map, "reason")
      }}}
  end

  defp require_consistent_reconciliation_identity(%{
         "resource_type" => resource_type,
         "resource_id" => resource_id,
         "task_id" => task_id,
         "principal_id" => principal_id,
         "expected_identity" => expected
       })
       when is_map(expected) do
    if Map.get(expected, "resource_type") == resource_type and
         Map.get(expected, "resource_id") == resource_id and
         Map.get(expected, "task_id") == task_id and
         Map.get(expected, "principal_id") == principal_id do
      :ok
    else
      {:error, :inconsistent_reconciliation_decision_identity}
    end
  end

  defp require_consistent_reconciliation_identity(_decision),
    do: {:error, :inconsistent_reconciliation_decision_identity}

  defp require_canonical_reconciliation_resource_id(%{
         "resource_type" => "validation_resource",
         "resource_id" => resource_id
       }),
       do: require_canonical_validation_resource_id(resource_id)

  defp require_canonical_reconciliation_resource_id(%{
         "resource_type" => "live_workspace_lease",
         "resource_id" => resource_id
       }),
       do: require_canonical_live_workspace_id(resource_id)

  defp require_canonical_reconciliation_resource_id(%{
         "resource_type" => "retained_workspace_record",
         "resource_id" => resource_id
       }),
       do: require_canonical_live_workspace_id(resource_id)

  defp require_canonical_reconciliation_resource_id(%{
         "resource_type" => "acp_managed_session",
         "resource_id" => resource_id
       }),
       do: require_canonical_acp_worker_id(resource_id)

  defp require_canonical_reconciliation_resource_id(%{
         "resource_type" => "pending_approval",
         "resource_id" => resource_id
       }),
       do: require_canonical_pending_approval_resource_id(resource_id)

  defp require_canonical_reconciliation_resource_id(%{
         "resource_type" => "apple_container_unit",
         "resource_id" => resource_id,
         "expected_identity" => expected_identity
       }) do
    case AppleContainerUnitIdentity.normalize_settle_fields(%{
           "resource_id" => resource_id,
           "expected_identity" => expected_identity
         }) do
      {:ok, ^resource_id, _identity} -> :ok
      _ -> {:error, :invalid_apple_container_unit_resource_id}
    end
  end

  defp require_canonical_reconciliation_resource_id(_decision),
    do: {:error, :invalid_reconciliation_resource_id}

  defp require_canonical_validation_resource_id(resource_id)
       when is_binary(resource_id) do
    if Regex.match?(@validation_resource_id_re, resource_id) and
         not String.contains?(resource_id, "/") do
      :ok
    else
      {:error, :invalid_validation_resource_id}
    end
  end

  defp require_canonical_validation_resource_id(_resource_id),
    do: {:error, :invalid_validation_resource_id}

  defp require_canonical_live_workspace_id(workspace_id) when is_binary(workspace_id) do
    if Regex.match?(@live_workspace_id_re, workspace_id) and
         not String.contains?(workspace_id, "/") do
      :ok
    else
      {:error, :invalid_live_workspace_id}
    end
  end

  defp require_canonical_live_workspace_id(_workspace_id),
    do: {:error, :invalid_live_workspace_id}

  defp require_canonical_acp_worker_id(resource_id) when is_binary(resource_id) do
    if Regex.match?(@acp_worker_id_re, resource_id) and
         not String.contains?(resource_id, "/") do
      :ok
    else
      {:error, :invalid_acp_managed_session_id}
    end
  end

  defp require_canonical_acp_worker_id(_resource_id),
    do: {:error, :invalid_acp_managed_session_id}

  defp require_canonical_pending_approval_resource_id(resource_id)
       when is_binary(resource_id) do
    if PendingApprovalResourceId.valid?(resource_id) and
         not String.contains?(resource_id, "/") do
      :ok
    else
      {:error, :invalid_pending_approval_resource_id}
    end
  end

  defp require_canonical_pending_approval_resource_id(_resource_id),
    do: {:error, :invalid_pending_approval_resource_id}

  defp reconciliation_apply_uri(%{
         "resource_type" => "validation_resource",
         "resource_id" => resource_id
       })
       when is_binary(resource_id) do
    {:ok, @reconciliation_apply_uri_base <> "validation_resource/" <> resource_id}
  end

  defp reconciliation_apply_uri(%{
         "resource_type" => "live_workspace_lease",
         "resource_id" => resource_id
       })
       when is_binary(resource_id) do
    {:ok, @reconciliation_apply_uri_base <> "live_workspace_lease/" <> resource_id}
  end

  defp reconciliation_apply_uri(%{
         "resource_type" => "retained_workspace_record",
         "resource_id" => resource_id
       })
       when is_binary(resource_id) do
    {:ok, @reconciliation_apply_uri_base <> "retained_workspace_record/" <> resource_id}
  end

  defp reconciliation_apply_uri(%{
         "resource_type" => "acp_managed_session",
         "resource_id" => resource_id
       })
       when is_binary(resource_id) do
    {:ok, @reconciliation_apply_uri_base <> "acp_managed_session/" <> resource_id}
  end

  defp reconciliation_apply_uri(%{
         "resource_type" => "pending_approval",
         "resource_id" => resource_id
       })
       when is_binary(resource_id) do
    {:ok, @reconciliation_apply_uri_base <> "pending_approval/" <> resource_id}
  end

  defp reconciliation_apply_uri(%{
         "resource_type" => "apple_container_unit",
         "resource_id" => resource_id
       })
       when is_binary(resource_id) do
    {:ok, @reconciliation_apply_uri_base <> "apple_container_unit/" <> resource_id}
  end

  defp reconciliation_apply_uri(_decision), do: {:error, :unsupported_reconciliation_apply}

  defp authorize_reconciliation_apply(principal_id, uri, signed_request) do
    security = Config.security_module()

    if is_atom(security) and Code.ensure_loaded?(security) and
         function_exported?(security, :authorize, 4) do
      result =
        try do
          security.authorize(principal_id, uri, :execute,
            verify_identity: false,
            signed_request: signed_request
          )
        rescue
          error -> {:unexpected_authz_result, error}
        catch
          kind, reason -> {:unexpected_authz_result, {kind, reason}}
        end

      case result do
        {:ok, :authorized} ->
          :ok

        {:ok, :pending_approval, proposal_id} ->
          {:error, {:unauthorized, {:pending_approval, proposal_id}}}

        {:error, reason} ->
          {:error, {:unauthorized, reason}}

        {:unexpected_authz_result, detail} ->
          {:error, {:unauthorized, {:unexpected_authz_result, detail}}}

        other ->
          {:error, {:unauthorized, {:unexpected_authz_result, other}}}
      end
    else
      {:error, :reconciliation_security_unavailable}
    end
  end

  @doc """
  Reactivate one retained workspace using exact task and principal lineage.

  The registry binds the lease owner to the calling process and revalidates the
  durable workspace identity before returning an active lease.
  """
  @spec reactivate_retained_coding_workspace(String.t(), String.t(), String.t()) ::
          {:ok, map()} | {:error, term()}
  def reactivate_retained_coding_workspace(workspace_id, task_id, principal_id) do
    WorkspaceLeaseRegistry.reactivate_retained_by_lineage(
      workspace_id,
      task_id,
      principal_id
    )
  end

  @doc """
  Admit an operator security-regression review attestation for verification.

  Unused originals are returned. Claimed capacity-authorized leaves mint or
  reuse one successor. Admission may target a retained inactive workspace via
  exact `task_id` plus `principal_id`; opaque attestation and workspace ids are
  not authority. `proof` is `nil` or a closed host-archive map; a caller
  capacity boolean is never accepted.
  """
  @spec admit_security_regression_operator_attestation(String.t(), map() | nil, keyword()) ::
          {:ok, map()} | {:error, term()}
  def admit_security_regression_operator_attestation(attestation_id, proof, opts \\ [])

  def admit_security_regression_operator_attestation(attestation_id, proof, opts)
      when is_binary(attestation_id) and (is_map(proof) or is_nil(proof)) and is_list(opts) do
    WorkspaceLeaseRegistry.admit_security_regression_operator_attestation(
      attestation_id,
      proof,
      opts
    )
  end

  def admit_security_regression_operator_attestation(_attestation_id, _proof, _opts),
    do: {:error, :invalid_capacity_retry_proof}

  @doc """
  Point-in-time Linux dependency-baseline admission for a coding plan base_ref.

  Resolves `base_ref` with the same workspace resolver used by acquisition,
  then compares the exact commit's `mix.lock` through the same admission
  implementation as `coding_dependency_baseline_check`. Does not acquire a
  workspace and does not emit action lifecycle signals. Dispatch still reruns
  the post-acquisition action as the authoritative defense-in-depth gate.
  """
  @spec coding_dependency_baseline_admission(String.t(), String.t()) ::
          {:ok, %{required(String.t()) => true}}
          | {:error,
             :digest_mismatch
             | :baseline_unavailable
             | :mix_lock_unreadable_at_base_commit
             | :base_ref_unresolvable}
  def coding_dependency_baseline_admission(repo_path, base_ref)
      when is_binary(repo_path) and is_binary(base_ref) do
    try do
      with {:ok, repo_root} <- Workspace.resolve_repo_root(repo_path),
           {:ok, base_commit} <- Workspace.resolve_base_ref(repo_root, base_ref) do
        case DependencyBaselineAdmission.admit(repo_root, base_commit) do
          {:ok, %{"matched" => true} = result} when map_size(result) == 1 ->
            {:ok, result}

          {:error, {:dependency_baseline_admission_failed, reason}}
          when reason in [
                 :digest_mismatch,
                 :baseline_unavailable,
                 :mix_lock_unreadable_at_base_commit
               ] ->
            {:error, reason}

          _other ->
            {:error, :baseline_unavailable}
        end
      else
        {:error, _reason} ->
          {:error, :base_ref_unresolvable}
      end
    rescue
      _exception -> {:error, :baseline_unavailable}
    catch
      _kind, _reason -> {:error, :baseline_unavailable}
    end
  end

  def coding_dependency_baseline_admission(_repo_path, _base_ref),
    do: {:error, :base_ref_unresolvable}

  @doc """
  Point-in-time validation-runtime admission for live coding readiness.

  Calls the public `Arbor.Shell` facade (`validation_runtime_status/0` and,
  when pinned, `validation_runtime_readiness_probe/0`) and returns a
  JSON-clean envelope. Mix.lock comparison remains
  `coding_dependency_baseline_admission/2`. Never includes image digests or
  host paths.
  """
  @spec coding_validation_runtime_admission() ::
          {:ok, %{required(String.t()) => String.t()}} | {:error, :malformed}
  def coding_validation_runtime_admission do
    with {:ok, module} <- Config.validation_runtime_module(),
         status when is_map(status) <- module.validation_runtime_status(),
         probe <- maybe_validation_runtime_probe(module, status) do
      ValidationRuntimeAdmissionCore.observe(status, probe, validation_runtime_host_os())
    else
      _other -> {:error, :malformed}
    end
  rescue
    _exception -> {:error, :malformed}
  catch
    _kind, _reason -> {:error, :malformed}
  end

  @doc "Return the bounded identity of the reviewed Mix and loaded BEAM toolchain."
  @spec coding_toolchain_identity() ::
          {:ok, %{required(String.t()) => term()}}
          | {:error,
             :mix_wrapper_unavailable | :runtime_roots_unavailable | :invalid_toolchain_identity}
  def coding_toolchain_identity do
    with {:ok, wrapper_path} <- observe_mix_wrapper(),
         {:ok, runtime_roots} <- observe_runtime_roots(),
         {:ok, {platform, architecture}} <- observe_platform(),
         {:ok, otp_release} <- observe_otp_release(),
         {:ok, elixir_version} <- observe_elixir_version(),
         {:ok, identity} <-
           ToolchainIdentityCore.new(%{
             "schema_version" => ToolchainIdentityCore.schema_version(),
             "platform" => platform,
             "architecture" => architecture,
             "otp_release" => otp_release,
             "elixir_version" => elixir_version,
             "mix_wrapper_path" => wrapper_path,
             "runtime_roots" => runtime_roots
           }) do
      {:ok, identity}
    else
      {:error, reason}
      when reason in [
             :mix_wrapper_unavailable,
             :runtime_roots_unavailable,
             :invalid_toolchain_identity
           ] ->
        {:error, reason}

      _ ->
        {:error, :invalid_toolchain_identity}
    end
  end

  @doc "SHA-256 digest of the reviewed Mix wrapper bytes. Never returns a path."
  @spec coding_mix_wrapper_digest() ::
          {:ok, String.t()} | {:error, :mix_wrapper_unavailable | :invalid_toolchain_identity}
  def coding_mix_wrapper_digest do
    with {:ok, wrapper_path} <- observe_mix_wrapper(),
         {:ok, digest} <- hash_mix_wrapper(wrapper_path) do
      {:ok, digest}
    else
      {:error, :mix_wrapper_unavailable} = error -> error
      _ -> {:error, :invalid_toolchain_identity}
    end
  end

  @doc "Pinned Linux mix.lock digest from the public Shell facade."
  @spec coding_dependency_baseline_digest() ::
          {:ok, String.t()} | {:error, :baseline_unavailable}
  def coding_dependency_baseline_digest do
    case Arbor.Shell.linux_dependency_baseline_mix_lock_digest() do
      {:ok, digest} when is_binary(digest) ->
        if Regex.match?(~r/\A[0-9a-f]{64}\z/, digest),
          do: {:ok, digest},
          else: {:error, :baseline_unavailable}

      _other ->
        {:error, :baseline_unavailable}
    end
  rescue
    _ -> {:error, :baseline_unavailable}
  catch
    _, _ -> {:error, :baseline_unavailable}
  end

  defp hash_mix_wrapper(path) when is_binary(path) do
    max_bytes = 1_048_576

    with {:ok, %File.Stat{type: :regular, size: size}} <- File.lstat(path),
         true <- is_integer(size) and size > 0 and size <= max_bytes,
         {:ok, content} <- File.read(path),
         true <- byte_size(content) == size do
      {:ok, :crypto.hash(:sha256, content) |> Base.encode16(case: :lower)}
    else
      _ -> {:error, :mix_wrapper_unavailable}
    end
  rescue
    _ -> {:error, :mix_wrapper_unavailable}
  catch
    _, _ -> {:error, :mix_wrapper_unavailable}
  end

  defp maybe_validation_runtime_probe(module, %{"state" => state})
       when state in ["pinned", "available"] do
    module.validation_runtime_readiness_probe()
  end

  defp maybe_validation_runtime_probe(_module, _status), do: :skipped

  defp validation_runtime_host_os do
    case :os.type() do
      {:unix, :linux} -> "linux"
      {:unix, :darwin} -> "macos"
      _other -> "unknown"
    end
  end

  defp observe_mix_wrapper do
    try do
      case Arbor.Actions.Mix.resolve_mix_wrapper() do
        {:ok, path} when is_binary(path) -> {:ok, path}
        {:error, _reason} -> {:error, :mix_wrapper_unavailable}
        _other -> {:error, :invalid_toolchain_identity}
      end
    rescue
      _ -> {:error, :mix_wrapper_unavailable}
    catch
      _, _ -> {:error, :mix_wrapper_unavailable}
    end
  end

  defp observe_runtime_roots do
    try do
      case Arbor.Actions.Mix.runtime_roots() do
        {:ok, %{erlang_root: erlang_root, elixir_root: elixir_root} = roots}
        when map_size(roots) == 2 and is_binary(erlang_root) and is_binary(elixir_root) ->
          {:ok,
           %{
             "erlang_root" => erlang_root,
             "elixir_root" => elixir_root
           }}

        {:error, _reason} ->
          {:error, :runtime_roots_unavailable}

        _other ->
          {:error, :invalid_toolchain_identity}
      end
    rescue
      _ -> {:error, :runtime_roots_unavailable}
    catch
      _, _ -> {:error, :runtime_roots_unavailable}
    end
  end

  defp observe_platform do
    try do
      case {:os.type(), :erlang.system_info(:system_architecture)} do
        {{platform, name}, architecture}
        when is_atom(platform) and is_atom(name) and is_list(architecture) ->
          {:ok,
           {Atom.to_string(platform) <> ":" <> Atom.to_string(name), List.to_string(architecture)}}

        _other ->
          {:error, :invalid_toolchain_identity}
      end
    rescue
      _ -> {:error, :invalid_toolchain_identity}
    catch
      _, _ -> {:error, :invalid_toolchain_identity}
    end
  end

  defp observe_otp_release do
    try do
      case :erlang.system_info(:otp_release) do
        release when is_list(release) -> {:ok, List.to_string(release)}
        _other -> {:error, :invalid_toolchain_identity}
      end
    rescue
      _ -> {:error, :invalid_toolchain_identity}
    catch
      _, _ -> {:error, :invalid_toolchain_identity}
    end
  end

  defp observe_elixir_version do
    try do
      case System.version() do
        version when is_binary(version) -> {:ok, version}
        _other -> {:error, :invalid_toolchain_identity}
      end
    rescue
      _ -> {:error, :invalid_toolchain_identity}
    catch
      _, _ -> {:error, :invalid_toolchain_identity}
    end
  end

  @doc "Compute bounded proof that a published coding candidate reached a destination ref."
  @spec prove_coding_branch_adoption(map(), String.t()) :: {:ok, map()} | {:error, term()}
  def prove_coding_branch_adoption(candidate, destination_ref),
    do: Arbor.Actions.Coding.Adoption.prove(candidate, destination_ref)

  @doc "Settle an adoption proof by archiving evidence and retiring only its exact owned ref."
  @spec settle_coding_branch_adoption(map(), map(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def settle_coding_branch_adoption(candidate, proof, opts \\ []),
    do: Arbor.Actions.Coding.Adoption.settle(candidate, proof, opts)

  @doc "Decode a reviewed branch-audit manifest without accepting duplicate JSON keys."
  @spec decode_coding_branch_manifest(binary()) :: {:ok, map()} | {:error, term()}
  def decode_coding_branch_manifest(bytes) when is_binary(bytes),
    do: Arbor.Actions.Coding.BranchAuditCore.decode_manifest_json(bytes)

  def decode_coding_branch_manifest(_bytes), do: {:error, :invalid_branch_audit_json}

  @doc "Encode a branch-audit manifest with its recursively sorted JSON key order."
  @spec encode_coding_branch_manifest(map()) :: {:ok, binary()} | {:error, term()}
  def encode_coding_branch_manifest(manifest) when is_map(manifest) do
    case Arbor.Actions.Coding.BranchAuditCore.validate_manifest(manifest) do
      {:ok, reviewed} -> {:ok, Arbor.Actions.Coding.BranchAuditCore.canonical_json(reviewed)}
      {:error, _reason} = error -> error
    end
  end

  def encode_coding_branch_manifest(_manifest), do: {:error, :invalid_branch_audit_manifest}

  @doc "Run the deterministic, non-destructive historical coding-branch audit."
  @spec audit_coding_branches(String.t(), String.t(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def audit_coding_branches(repo_path, destination \\ "main", opts \\ [])

  def audit_coding_branches(repo_path, destination, opts)
      when is_binary(repo_path) and is_binary(destination) and is_list(opts) do
    Arbor.Actions.Coding.BranchAudit.audit(repo_path, destination, opts)
  end

  def audit_coding_branches(_repo_path, _destination, _opts),
    do: {:error, :invalid_branch_audit_request}

  @doc "Apply one exact reviewed branch-audit manifest after explicit digest review."
  @spec settle_coding_branches(map(), String.t(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def settle_coding_branches(manifest, expected_sha256, opts \\ [])

  def settle_coding_branches(manifest, expected_sha256, opts)
      when is_map(manifest) and is_binary(expected_sha256) and is_list(opts) do
    Arbor.Actions.Coding.BranchAudit.settle(manifest, expected_sha256, opts)
  end

  def settle_coding_branches(_manifest, _expected_sha256, _opts),
    do: {:error, :invalid_reviewed_branch_audit}

  @doc """
  Reviewed hard maximum for the cross-app aggregate sequential test-stage
  budget in milliseconds.

  Distinct from the intensive Shell per-process ceiling (`1_200_000` ms).
  Coding-plan profiles bind plan wall-clock against this Actions-owned value
  when compiling `param.test_stage_timeout`; callers must not import
  `Arbor.Actions.Coding.CrossApp.Core` directly.
  """
  @spec cross_app_maximum_test_stage_timeout_ms() :: pos_integer()
  def cross_app_maximum_test_stage_timeout_ms do
    Arbor.Actions.Coding.CrossApp.Core.maximum_test_stage_timeout()
  end

  @doc """
  Reviewed hard maximum for the cross-app whole-validation stage budget in
  milliseconds.

  Derived as three intensive pre-test child ceilings plus the aggregate
  test-stage maximum. Coding-plan profiles bind plan wall-clock against this
  Actions-owned value when compiling `param.stage_timeout`; callers must not
  import `Arbor.Actions.Coding.CrossApp.Core` directly or restate the numeric
  product outside this facade.
  """
  @spec cross_app_maximum_stage_timeout_ms() :: pos_integer()
  def cross_app_maximum_stage_timeout_ms do
    Arbor.Actions.Coding.CrossApp.Core.maximum_stage_timeout()
  end

  @doc """
  Compiler-owned CrossApp original-batch work-unit pin.

  Newly compiled `cross_app` validation programs always project this value as
  `max_original_batches_per_window`. Direct action calls may omit the field.
  Callers must not import `Arbor.Actions.Coding.CrossApp.Core` or restate `20`.
  """
  @spec cross_app_max_original_batches_per_window() :: pos_integer()
  def cross_app_max_original_batches_per_window do
    Arbor.Actions.Coding.CrossApp.Core.max_original_batches_per_window()
  end

  @doc """
  Reviewed finite maximum for optional `max_original_batches_per_window` input.

  Derived from the current 20-file original-batch producer ceiling. Coding-plan
  profiles must not restate the numeric result.
  """
  @spec cross_app_maximum_original_batches_per_window() :: pos_integer()
  def cross_app_maximum_original_batches_per_window do
    Arbor.Actions.Coding.CrossApp.Core.maximum_original_batches_per_window()
  end

  @doc "Canonical digest of Core-normalized CrossApp configuration."
  @spec coding_cross_app_configuration_digest(map()) ::
          {:ok, String.t()} | {:error, atom()}
  def coding_cross_app_configuration_digest(params) do
    Arbor.Actions.Coding.CrossApp.Core.configuration_digest(params)
  end

  @doc "Project a complete path-bearing CrossApp batch plan to compact validation batches."
  @spec coding_cross_app_compact_batch_plan(term()) :: {:ok, [map()]} | {:error, term()}
  def coding_cross_app_compact_batch_plan(batches) do
    Arbor.Actions.Coding.CrossApp.Core.compact_batch_plan(batches)
  end

  @doc "Construct a passed receipt for one full original CrossApp batch."
  @spec coding_cross_app_passed_batch_receipt(term()) :: {:ok, map()} | {:error, term()}
  def coding_cross_app_passed_batch_receipt(batch) do
    Arbor.Actions.Coding.CrossApp.Core.passed_batch_receipt(batch)
  end

  @doc """
  Return the unique active workspace_id for an exact opaque task+principal.
  """
  @spec coding_active_workspace_for_lineage(String.t(), String.t()) ::
          {:ok, String.t()} | {:error, atom()}
  def coding_active_workspace_for_lineage(task_id, principal_id) do
    Arbor.Actions.Coding.WorkspaceLeaseRegistry.active_workspace_for_lineage(
      task_id,
      principal_id
    )
  end

  @doc "Admit a closed CrossApp identities map."
  @spec coding_cross_app_admit_identities(term()) :: {:ok, map()} | {:error, atom()}
  def coding_cross_app_admit_identities(identities) do
    wrap_cross_app(fn ->
      Arbor.Actions.Coding.CrossApp.EvidenceCore.admit_identities(identities)
    end)
  end

  @doc "Canonical SHA-256 digest of a JSON-clean CrossApp evidence value."
  @spec coding_cross_app_digest(term()) :: {:ok, String.t()} | {:error, atom()}
  def coding_cross_app_digest(value) do
    wrap_cross_app(fn ->
      Arbor.Actions.Coding.CrossApp.EvidenceCore.digest(value)
    end)
  end

  @doc """
  Deterministic stored lineage key from admitted identities.

  Still emits the historical `xappc_` prefix so static-receipt `continuation_id`
  values remain admit-compatible. This is identity evidence, not live
  continuation authority.
  """
  @spec coding_cross_app_identity_lineage_key(term()) :: {:ok, String.t()} | {:error, atom()}
  def coding_cross_app_identity_lineage_key(identities) do
    wrap_cross_app(fn ->
      Arbor.Actions.Coding.CrossApp.EvidenceCore.lineage_key_for_identities(identities)
    end)
  end

  @doc "Static-receipt schema version owned by StaticReceiptCore."
  @spec coding_cross_app_static_receipt_schema_version() :: 1
  def coding_cross_app_static_receipt_schema_version do
    wrap_cross_app(fn ->
      Arbor.Actions.Coding.CrossApp.StaticReceiptCore.schema_version()
    end)
  end

  @doc "Derived JSON ceilings for CrossApp static receipts."
  @spec coding_cross_app_static_receipt_limits() :: %{required(String.t()) => pos_integer()}
  def coding_cross_app_static_receipt_limits do
    wrap_cross_app(fn ->
      Arbor.Actions.Coding.CrossApp.StaticReceiptCore.limits()
    end)
  end

  @doc "Construct a closed static pretest receipt from identities and successful checks."
  @spec coding_cross_app_static_receipt_new(term(), term()) ::
          {:ok, map(), String.t()} | {:error, atom()}
  def coding_cross_app_static_receipt_new(identities, checks) do
    wrap_cross_app(fn ->
      Arbor.Actions.Coding.CrossApp.StaticReceiptCore.new_static_stage_receipt(
        identities,
        checks
      )
    end)
  end

  @doc "Admit an arbitrary closed static pretest receipt."
  @spec coding_cross_app_static_receipt_admit(term()) :: {:ok, map()} | {:error, atom()}
  def coding_cross_app_static_receipt_admit(receipt) do
    wrap_cross_app(fn ->
      Arbor.Actions.Coding.CrossApp.StaticReceiptCore.admit_static_stage_receipt(receipt)
    end)
  end

  @doc "Canonical SHA-256 digest of an admitted static pretest receipt."
  @spec coding_cross_app_static_receipt_digest(term()) :: {:ok, String.t()} | {:error, atom()}
  def coding_cross_app_static_receipt_digest(receipt) do
    wrap_cross_app(fn ->
      Arbor.Actions.Coding.CrossApp.StaticReceiptCore.static_receipt_digest(receipt)
    end)
  end

  @doc "Compact CrossApp progress schema version owned by ProgressCore."
  @spec coding_cross_app_progress_schema_version() :: 2
  def coding_cross_app_progress_schema_version do
    wrap_cross_app(fn ->
      Arbor.Actions.Coding.CrossApp.ProgressCore.schema_version()
    end)
  end

  @doc "Derived JSON ceilings for compact CrossApp progress."
  @spec coding_cross_app_progress_limits() :: %{required(String.t()) => pos_integer()}
  def coding_cross_app_progress_limits do
    wrap_cross_app(fn ->
      Arbor.Actions.Coding.CrossApp.ProgressCore.limits()
    end)
  end

  @doc "Construct fresh compact CrossApp progress from injected bindings."
  @spec coding_cross_app_progress_new(term()) :: {:ok, map()} | {:error, atom()}
  def coding_cross_app_progress_new(bindings) do
    wrap_cross_app(fn ->
      Arbor.Actions.Coding.CrossApp.ProgressCore.new(bindings)
    end)
  end

  @doc "Rehydrate compact CrossApp progress against freshly injected bindings."
  @spec coding_cross_app_progress_admit(term(), term()) :: {:ok, map()} | {:error, atom()}
  def coding_cross_app_progress_admit(snapshot, bindings) do
    wrap_cross_app(fn ->
      Arbor.Actions.Coding.CrossApp.ProgressCore.admit(snapshot, bindings)
    end)
  end

  @doc "Return the closed JSON snapshot of compact CrossApp progress, or fail closed."
  @spec coding_cross_app_progress_show(term()) :: map() | {:error, atom()}
  def coding_cross_app_progress_show(state) do
    wrap_cross_app(fn ->
      Arbor.Actions.Coding.CrossApp.ProgressCore.show(state)
    end)
  end

  @doc "Advance compact CrossApp progress with a window observation."
  @spec coding_cross_app_progress_advance(term(), term(), term()) ::
          {:ok, map()} | {:error, atom()}
  def coding_cross_app_progress_advance(state, bindings, observation) do
    wrap_cross_app(fn ->
      Arbor.Actions.Coding.CrossApp.ProgressCore.advance(state, bindings, observation)
    end)
  end

  defp wrap_cross_app(fun) when is_function(fun, 0) do
    fun.()
  rescue
    _ -> {:error, :malformed_state}
  catch
    _, _ -> {:error, :malformed_state}
  end

  @doc """
  Reviewed hard maximum for a security-regression per-revision Mix child timeout
  in milliseconds.

  Bound to the intensive Shell spawn-capable ceiling. Coding-plan profiles bind
  plan wall-clock against this Actions-owned value when compiling `param.timeout`.
  """
  @spec security_regression_maximum_timeout_ms() :: pos_integer()
  def security_regression_maximum_timeout_ms do
    Arbor.Actions.Coding.SecurityRegression.Core.maximum_timeout()
  end

  @doc """
  Reviewed hard maximum for the security-regression whole-validation stage budget
  in milliseconds.

  Derived as exactly two sequential intensive child ceilings (candidate then base).
  Coding-plan profiles bind plan wall-clock against this Actions-owned value when
  compiling `param.stage_timeout`; callers must not import
  `Arbor.Actions.Coding.SecurityRegression.Core` directly or restate the product.
  """
  @spec security_regression_maximum_stage_timeout_ms() :: pos_integer()
  def security_regression_maximum_stage_timeout_ms do
    Arbor.Actions.Coding.SecurityRegression.Core.maximum_stage_timeout()
  end

  @doc """
  Reviewed hard maximum for a contract-change per-child Mix timeout in
  milliseconds.

  Bound to the intensive Shell spawn-capable ceiling. Coding-plan profiles bind
  plan wall-clock against this Actions-owned value when compiling `param.timeout`.
  """
  @spec contract_change_maximum_timeout_ms() :: pos_integer()
  def contract_change_maximum_timeout_ms do
    Arbor.Actions.Coding.ContractChange.Core.maximum_timeout()
  end

  @doc """
  Reviewed hard maximum for the contract-change whole-validation stage budget
  in milliseconds.

  Derived as exactly two sequential intensive child ceilings (preflight then
  exact-file contract tests). Coding-plan profiles bind plan wall-clock against
  this Actions-owned value when compiling `param.stage_timeout`; callers must
  not import `Arbor.Actions.Coding.ContractChange.Core` directly or restate the
  product.
  """
  @spec contract_change_maximum_stage_timeout_ms() :: pos_integer()
  def contract_change_maximum_stage_timeout_ms do
    Arbor.Actions.Coding.ContractChange.Core.maximum_stage_timeout()
  end

  @approval_payload_keys [
    :content,
    "content",
    :body,
    "body",
    :payload,
    "payload",
    :data,
    "data",
    :patch,
    "patch",
    :diff,
    "diff",
    :script,
    "script",
    :stdin,
    "stdin"
  ]

  @sensitive_approval_keys ~w(
    access_token
    api_key
    auth_token
    authorization
    bearer
    client_secret
    cookie
    credential
    credentials
    password
    passwd
    private_key
    pwd
    refresh_token
    secret
    signed_request
    token
  )

  # ===========================================================================
  # Public API — Authorized execution (for agent callers)
  # ===========================================================================

  @doc """
  Execute an action with authorization check.

  Verifies the agent has the canonical facade capability (e.g. `arbor://fs/read`)
  before running the action. Use this for agent-initiated action execution
  where authorization should be enforced.

  ## Parameters

  - `agent_id` - The agent's ID for capability lookup
  - `action_module` - The action module to execute
  - `params` - Parameters to pass to the action
  - `context` - Execution context (default: %{})

  ## Returns

  - `{:ok, result}` - Action executed successfully
  - `{:error, :unauthorized}` - Agent lacks the required capability
  - `{:ok, :pending_approval, proposal_id}` - Requires escalation approval
  - `{:error, reason}` - Other execution errors

  ## Examples

      {:ok, result} = Arbor.Actions.authorize_and_execute(
        "agent_001",
        Arbor.Actions.File.Read,
        %{path: "/tmp/file.txt"}
      )
  """
  @spec authorize_and_execute(String.t(), module(), map(), map()) ::
          {:ok, any()}
          | {:ok, :pending_approval, String.t()}
          | {:error, :unauthorized | {:taint_blocked, atom(), atom(), atom()} | term()}
  def authorize_and_execute(agent_id, action_module, params, context \\ %{})

  def authorize_and_execute(agent_id, action_module, params, context)
      when is_binary(agent_id) and is_map(context) do
    authorize_and_execute_with_receipt(agent_id, action_module, params, context).result
  end

  def authorize_and_execute(_agent_id, _action_module, _params, _context),
    do: {:error, :invalid_authorization_principal}

  @doc """
  Execute through the ordinary admission boundary and return its source-generated
  invocation ID alongside the exact result. This is an observation receipt, not
  an authorization or success acknowledgment. A nil ID means required audit never
  admitted the callback (or audit is explicitly disabled); callers requiring durable
  evidence must re-read the invocation through Historian. A later outcome-write
  failure does not retract an effect that already completed.
  """
  def authorize_and_execute_with_receipt(agent_id, action_module, params, context \\ %{})

  def authorize_and_execute_with_receipt(agent_id, action_module, params, context)
      when is_binary(agent_id) and is_map(context) do
    audit = %{
      principal_id: agent_id,
      surface: :action,
      tool: action_module,
      execution_id: Map.get(context, :execution_id),
      session_id: Map.get(context, :session_id),
      task_id: Map.get(context, :task_id),
      provider_call_id: Map.get(context, :provider_call_id),
      destination: Egress.egress_destination_for(action_module, params, context)
    }

    key = {__MODULE__, :invocation_receipt, make_ref()}

    try do
      result =
        Arbor.Security.InvocationProvenance.run(audit, fn ->
          Process.put(key, Arbor.Security.InvocationProvenance.current_id())
          authorize_and_execute_admitted(agent_id, action_module, params, context)
        end)

      %{result: result, invocation_id: Process.get(key)}
    after
      Process.delete(key)
    end
  end

  def authorize_and_execute_with_receipt(_agent_id, _action_module, _params, _context),
    do: %{result: {:error, :invalid_authorization_principal}, invocation_id: nil}

  @doc """
  Execute through the ordinary admission boundary (`authorize_and_execute/4`)
  and classify a failed call by how far it got.

  Returns `%{result: result, effect_admitted: boolean, outcome: outcome}`.
  `effect_admitted` is true once admission entered the action's `run/2`, so
  its effect may have started. `outcome` is:

    * `nil` — the call returned `{:ok, _}` or `{:ok, :pending_approval, id}`.
    * `:refused` — the call failed before admission entered `run/2`; the
      action did not run.
    * `:failed` — the action ran and returned `{:error, reason}`.
    * `:unknown` — the action ran and there is no trustworthy answer: it
      raised, threw or exited, or its error reports a timeout.

  A raise, throw or exit inside the call does not escape. It is returned as
  `{:error, {:action_interrupted, kind, detail}}` with a bounded `detail`; a
  required invocation audit still records the call as interrupted. The
  action's own return value never produces `:refused`: only the admission
  boundary decides that nothing ran. See `Arbor.Contracts.Tool.CallFailure`.
  """
  @spec authorize_and_execute_with_outcome(String.t(), module(), map(), map()) :: %{
          result: {:ok, any()} | {:ok, :pending_approval, String.t()} | {:error, term()},
          effect_admitted: boolean(),
          outcome: nil | :refused | :failed | :unknown
        }
  def authorize_and_execute_with_outcome(agent_id, action_module, params, context \\ %{}) do
    admission_key = {__MODULE__, :effect_admitted, make_ref()}

    try do
      # Remote call on purpose: authorize_and_execute/4 stays the single
      # observable entry point (call tracing in security regression tests).
      result =
        with_process_binding(@active_effect_admission_key, admission_key, fn ->
          __MODULE__.authorize_and_execute(agent_id, action_module, params, context)
        end)

      admitted? = Process.get(admission_key) == true
      %{result: result, effect_admitted: admitted?, outcome: call_outcome(result, admitted?)}
    catch
      kind, reason ->
        require Logger

        admitted? = Process.get(admission_key) == true
        detail = interrupted_detail(kind, reason, __STACKTRACE__)

        Logger.warning(
          "[Arbor.Actions] #{inspect(action_module)} interrupted " <>
            "(effect_admitted=#{admitted?}): #{detail}"
        )

        %{
          result: {:error, {:action_interrupted, kind, detail}},
          effect_admitted: admitted?,
          outcome: if(admitted?, do: :unknown, else: :refused)
        }
    after
      Process.delete(admission_key)
    end
  end

  defp call_outcome({:ok, :pending_approval, _proposal_id}, _admitted?), do: nil
  defp call_outcome({:ok, _result}, _admitted?), do: nil
  defp call_outcome(_result, false), do: :refused

  defp call_outcome({:error, reason}, true) do
    if CallFailure.timeout_reason?(reason), do: :unknown, else: :failed
  end

  defp call_outcome(_result, true), do: :unknown

  defp interrupted_detail(kind, reason, stacktrace) do
    detail =
      case kind do
        :error -> Exception.message(Exception.normalize(:error, reason, stacktrace))
        _other -> "#{kind}: #{inspect(reason, limit: 20, printable_limit: 200)}"
      end

    String.slice(detail, 0, @interrupted_detail_limit)
  rescue
    _exception -> "#{kind}"
  end

  # Marks the innermost authorize_and_execute_with_outcome/4 frame. A nested
  # action call without its own frame marks the enclosing one, which is
  # already admitted because the enclosing action is running.
  defp mark_effect_admitted do
    case Process.get(@active_effect_admission_key) do
      {__MODULE__, :effect_admitted, reference} = key when is_reference(reference) ->
        Process.put(key, true)

      _other ->
        :ok
    end
  end

  defp authorize_and_execute_admitted(agent_id, action_module, params, context) do
    with :ok <- MemoryWritePolicy.check(action_module, params, context),
         :ok <- validate_authorization_principal(agent_id),
         {:ok, bound_context} <- bind_authenticated_principal(context, agent_id),
         :ok <- require_authenticated_principal(action_module, agent_id, bound_context),
         {:ok, bound_context} <-
           bind_action_authorization_resource(action_module, params, bound_context) do
      with_execution_binding(action_module, bound_context, fn ->
        do_authorize_and_execute(agent_id, action_module, params, bound_context)
      end)
    end
  end

  @doc false
  @spec authorized_principal(map(), module()) :: {:ok, String.t()} | {:error, term()}
  def authorized_principal(context, action_module)
      when is_map(context) and is_atom(action_module) do
    envelope = Map.get(context, :action_authorization)
    active = Process.get(@active_action_authorization_key)

    case {envelope, active, Map.fetch(context, :agent_id), Map.fetch(context, "agent_id")} do
      {%ActionAuthorization{
         principal_id: principal_id,
         action_module: ^action_module,
         owner: owner,
         ref: reference
       } = authorization, authorization, {:ok, principal_id}, :error}
      when owner == self() and is_reference(reference) and is_binary(principal_id) and
             principal_id != "" ->
        {:ok, principal_id}

      _other ->
        {:error, :action_principal_authority_required}
    end
  end

  def authorized_principal(_context, _action_module),
    do: {:error, :action_principal_authority_required}

  @doc false
  @spec unauthorized_message(term()) :: String.t()
  def unauthorized_message(reason), do: "Unauthorized: #{inspect(reason)}"

  defp validate_authorization_principal(agent_id) do
    if String.trim(agent_id) == "",
      do: {:error, :invalid_authorization_principal},
      else: :ok
  end

  defp require_authenticated_principal(action_module, agent_id, context) do
    if authenticated_principal_required?(action_module) do
      if match?(%SignedRequest{agent_id: ^agent_id}, Map.get(context, :signed_request)),
        do: :ok,
        else: {:error, :authenticated_principal_required}
    else
      :ok
    end
  end

  defp bind_action_authorization_resource(action_module, params, context) do
    result =
      if Code.ensure_loaded?(action_module) and
           function_exported?(action_module, :authorization_resource, 1) do
        action_module.authorization_resource(params)
      else
        {:ok, canonical_uri_for(action_module, params)}
      end

    case result do
      {:ok, "arbor://" <> _rest = resource} ->
        {:ok, Map.put(context, @action_authorization_resource_key, resource)}

      {:error, _reason} = error ->
        error

      _other ->
        {:error, :invalid_action_authorization_resource}
    end
  end

  defp authenticated_principal_required?(action_module) when is_atom(action_module) do
    Code.ensure_loaded?(action_module) and
      function_exported?(action_module, :requires_authenticated_principal?, 0) and
      action_module.requires_authenticated_principal?() == true
  end

  defp with_action_authorization(principal_id, action_module, context, fun) do
    authorization = %ActionAuthorization{
      principal_id: principal_id,
      action_module: action_module,
      owner: self(),
      ref: make_ref()
    }

    authorized_context =
      context
      |> Map.delete("action_authorization")
      |> Map.put(:action_authorization, authorization)

    with_process_binding(@active_action_authorization_key, authorization, fn ->
      fun.(authorized_context)
    end)
  end

  defp with_process_binding(key, value, fun) do
    previous = Process.get(key, :__arbor_missing_process_binding__)
    Process.put(key, value)

    try do
      fun.()
    after
      case previous do
        :__arbor_missing_process_binding__ -> Process.delete(key)
        previous -> Process.put(key, previous)
      end
    end
  end

  defp do_authorize_and_execute(agent_id, action_module, params, context) do
    case reject_unexposed_pipeline_internal(action_module, context) do
      :ok ->
        do_authorize_and_execute_authorized(agent_id, action_module, params, context)

      {:error, _} = err ->
        err
    end
  end

  # Pipeline-internal actions are graph syscalls. Ordinary MCP/agent tool
  # surfaces must not execute them; Engine-pinned execution sets a current-node
  # `:allow_pipeline_internal` or singular `:pinned_action_binding`. The plural
  # binding index constrains code identity but does not grant node exposure.
  defp reject_unexposed_pipeline_internal(action_module, context) do
    if pipeline_internal_action?(action_module) and not pipeline_internal_allowed?(context) do
      {:error, :pipeline_internal_not_exposed}
    else
      :ok
    end
  end

  defp pipeline_internal_allowed?(context) when is_map(context) do
    Map.get(context, :allow_pipeline_internal) == true or
      Map.get(context, "allow_pipeline_internal") == true or
      not is_nil(Map.get(context, :pinned_action_binding))
  end

  defp pipeline_internal_allowed?(_), do: false

  defp do_authorize_and_execute_authorized(agent_id, action_module, params, context) do
    # Keep the source handle out of action parameters, action-visible context,
    # outcomes and checkpoints. Nested synchronous facade calls inherit it only
    # for this stack; always restore the prior owner, including on exceptions.
    key = {__MODULE__, :conversation_source}
    previous = Process.get(key, :absent)

    case Map.fetch(context, :conversation_source) do
      {:ok, source} -> Process.put(key, {:present, source})
      :error -> :ok
    end

    try do
      # An action that an approved one starts is an invocation of its own. Nobody
      # was asked about it, so it must not borrow the approval around it.
      ApprovalReceipts.run_unapproved(fn ->
        do_authorize_and_execute_in_source(
          agent_id,
          action_module,
          params,
          Map.delete(context, :conversation_source)
        )
      end)
    after
      if previous == :absent, do: Process.delete(key), else: Process.put(key, previous)
    end
  end

  defp do_authorize_and_execute_in_source(
         agent_id,
         Arbor.Actions.Comms.PublishConversationNotice = module,
         params,
         context
       ) do
    Arbor.Actions.NativeConversationNotice.execute(
      agent_id,
      params,
      context,
      fn admitted_context ->
        execute_authorized_action(agent_id, module, params, admitted_context)
      end
    )
  end

  defp do_authorize_and_execute_in_source(agent_id, action_module, params, context) do
    # Extract signing data for action-level auth, but keep it in context
    # so facade-level auth (e.g., File.authorize_file_op) can also use it.
    signed_request = Map.get(context, :signed_request)
    capability_grant_request = Map.get(context, :capability_grant_request)

    # The JIT request is consumed only by this admission boundary. Action code
    # receives neither the session authority nor the one-use request envelope.
    clean_context = Map.delete(context, :capability_grant_request)

    # Use canonical facade URI when available; otherwise use the canonical
    # singular action namespace (`arbor://action/<category>/<name>`).
    resource = Map.fetch!(context, @action_authorization_resource_key)

    # Build auth opts for the signed_request, if any.
    #
    # Two proof shapes share this context key:
    #
    # 1. **Gateway-preverified** (`%AuthContext{identity_verified: true}`) — the
    #    HTTP edge (SignedRequestAuth / MCP signer proxy) already verified
    #    Ed25519 + identity + single-use nonce. Payload is
    #    `method\\npath\\nbody`, not an action URI. Re-running Verifier would
    #    hit `:replayed_nonce`; binding `expected_resource` to the action URI
    #    would hit `:resource_mismatch`. Mark identity_verified so
    #    AuthDecision skips re-verify (same pattern as `Arbor.Agent.auth_opts/1`).
    #
    # 2. **Nested action under an already-verified parent** — parent
    #    `authorize_and_execute` marks `%AuthContext{identity_verified: true}`
    #    before calling `run/2`. Nested syscalls reuse the same signed_request;
    #    re-binding expected_resource to the nested URI would hit
    #    `:resource_mismatch` / `:replayed_nonce`. Only honor a real
    #    AuthContext struct for this agent whose signed_request pairs with the
    #    one on the call — never a bare `%{identity_verified: true}` map a
    #    caller could inject.
    #
    # 3. **Resource-bound** (payload is `arbor://…`) — first verification at
    #    this layer; enable verify_identity and bind expected_resource.
    identity_already_verified? =
      auth_context_identity_verified?(clean_context, agent_id, signed_request)

    auth_opts =
      cond do
        match?(%SignedRequest{}, signed_request) and identity_already_verified? ->
          [signed_request: signed_request, identity_verified: true]

        not is_nil(signed_request) ->
          [signed_request: signed_request, verify_identity: true, expected_resource: resource]

        true ->
          []
      end

    # For fs actions, plumb `:file_path` through to Trust.authorize so
    # the synthesis path in `Security.authorization_resource_uri/2` can
    # turn the bare `arbor://fs/<op>` resource into the path-embedded
    # form. Without this, path-scoped caps (like the per-run identity
    # caps minted from `.caps.json` for the scheduler pipelines) don't
    # match the bare URI in `uri_matches?/2`.
    # Surfaced 2026-06-06 by the morning-digest LLM pipelines.
    auth_opts =
      auth_opts ++ authorization_file_opts(action_module, resource, params, clean_context)

    # Egress classification (2026-06-14 URI-addressing-vs-classification
    # decision): resolve the action's effect class + runtime egress tier and
    # thread them into auth_opts so the egress gate in AuthDecision can fire,
    # then emit observability telemetry for boundary-crossing egress. The gate
    # itself is inert unless `:arbor_capabilities, :egress_gate_enforcing` is on —
    # this resolves + observes regardless, so the gate can land dark.
    #
    # Only a declared class is passed on. Without one, Trust takes the class from
    # the risk profile of the address; `:read` for "nothing declared" would hide
    # that `shell_execute` starts a process.
    effect_class = Egress.declared_effect_class(action_module)
    egress_tier = Egress.egress_tier_for(action_module, params, clean_context)
    egress_destination = Egress.egress_destination_for(action_module, params, clean_context)
    operation_taint = Map.get(clean_context, :taint)

    approval_argument_digest =
      case ApprovalReceipts.argument_digest(params) do
        {:ok, digest} -> digest
        _ -> nil
      end

    auth_opts =
      auth_opts
      |> maybe_put_auth_scope(:capability_grant_request, capability_grant_request)
      |> maybe_put_auth_scope(:effect_class, effect_class)
      |> maybe_put_autonomous(action_module, clean_context)
      |> Keyword.put(:operation_taint, operation_taint)
      |> Keyword.put(:egress_tier, egress_tier)
      |> Keyword.put(:egress_taint, egress_taint_for(operation_taint))
      |> Keyword.put(:egress_destination, egress_destination)
      |> maybe_put_auth_scope(:task_id, context_value(clean_context, :task_id))
      |> maybe_put_auth_scope(:session_id, context_value(clean_context, :session_id))
      |> maybe_put_auth_scope(:argument_digest, approval_argument_digest)
      # Receipts are minted for the atom `:execute`. The approval prompt's
      # operation name is a separate fact; putting the receipt verb in
      # `:approval_action` overwrote `file.write` with `:execute`.
      |> Keyword.put(:receipt_action, :execute)
      |> Keyword.put(:approval_action, action_module_to_name(action_module))
      |> maybe_put_conversation_source()
      |> maybe_put_approved_invocation(clean_context)
      |> Keyword.put(
        :approval_context,
        approval_context_for_action(
          action_module,
          resource,
          params,
          clean_context,
          effect_class,
          egress_tier,
          egress_destination,
          operation_taint
        )
      )

    maybe_observe_egress(action_module, egress_tier, clean_context)

    held_taint_policies = granted_taint_policies(agent_id, resource, auth_opts)

    case authorize_with_self_scope(
           action_module,
           agent_id,
           resource,
           params,
           clean_context,
           auth_opts
         ) do
      result
      when result == {:ok, :authorized} or
             (is_tuple(result) and elem(result, 0) == :ok and elem(result, 1) == :authorized) ->
        # Authorized — identity verified at this layer.
        # Mark auth_context as verified so facade auth skips re-verification.
        clean_context =
          case Map.get(clean_context, :auth_context) do
            %AuthContext{} = auth_context ->
              Map.put(clean_context, :auth_context, AuthContext.mark_verified(auth_context))

            _other ->
              clean_context
          end

        # Asked twice: authorizing uses up a one-use capability, and it can
        # also be what grants the capability.
        clean_context =
          put_taint_policy(
            clean_context,
            held_taint_policies ++ granted_taint_policies(agent_id, resource, auth_opts)
          )

        # The receipt is used up. An action that starts another one with its own
        # context would present it again and be refused instead of asked about.
        clean_context = Map.drop(clean_context, [:approved_invocation, "approved_invocation"])

        # Check taint before executing
        case TaintEnforcement.check(action_module, params, clean_context) do
          :ok ->
            with :ok <- note_outside_content(action_module, agent_id) do
              result =
                run_invocation(agent_id, resource, auth_opts, fn ->
                  execute_authorized_action(agent_id, action_module, params, clean_context)
                end)

              TaintEnforcement.maybe_emit_propagated(action_module, clean_context, result)
              result
            end

          {:error, {:taint_blocked, param, level, role}} = taint_error ->
            TaintEvents.emit_taint_blocked(action_module, param, level, role, clean_context)
            taint_error

          # A control param with a `requires:` sanitization but no sanitization
          # evidence (bare-atom taint) fails closed. Pre-taint-bridge this was
          # unreachable (nothing fed taint); the bridge makes it reachable (e.g.
          # :derived LLM output -> a requires: control param), so handle it as a
          # clean block rather than crashing on an unmatched case clause. The
          # sanitizer-node path that lets sanitized data through is Phase 4.
          {:error, {:missing_sanitization, param, _missing}} = sanit_error ->
            TaintEvents.emit_taint_blocked(
              action_module,
              param,
              :unsanitized,
              :control,
              clean_context
            )

            sanit_error
        end

      {:ok, :pending_approval, proposal_id} ->
        {:ok, :pending_approval, proposal_id}

      # Trust preserves its historical refusal-shaped pending result. Native
      # executors need the original request ID to await a human answer; pending
      # still means no effect was admitted, never authorization to execute.
      {:error, {:pending_approval, proposal_id}} when is_binary(proposal_id) ->
        {:ok, :pending_approval, proposal_id}

      # An egress-gate block (e.g. untrusted data to an external provider)
      # keeps its reason so the caller can tell it from a missing capability.
      # The compute-node LLM path already explains egress blocks; the reason
      # is a tier/taint class, not sensitive detail (ported 2026-10-11 from
      # claude/friendly-gates-52e320).
      {:error, {:egress_blocked, _tier, _reason}} = egress_blocked ->
        egress_blocked

      {:error, _reason} ->
        {:error, :unauthorized}
    end
  end

  # Trust asks before the riskier actions of an agent that nobody watches once the
  # agent has read something from outside. This is where it learns about that, before
  # the content is there. If it cannot be written down, the action does not run.
  defp note_outside_content(action_module, agent_id) do
    if Taint.reads_outside_content?(action_module) do
      with {:error, reason} <- Arbor.Trust.note_outside_content(agent_id),
           do: {:error, {:outside_content_not_recorded, reason}}
    else
      :ok
    end
  end

  # An action checks its own resource again while it runs (the file facade, the
  # memory facade), and those checks have no receipt to show. When a person has
  # approved this invocation, they count as answered for as long as it runs.
  defp run_invocation(agent_id, resource, auth_opts, fun) do
    case Keyword.fetch(auth_opts, :approved_invocation) do
      {:ok, receipt} ->
        with {:ok, uri} <-
               Arbor.Security.normalize_authorization_resource_uri(resource, auth_opts) do
          digest = Keyword.get(auth_opts, :argument_digest)
          ApprovalReceipts.run_approved(receipt, agent_id, uri, :execute, digest, fun)
        end

      :error ->
        fun.()
    end
  end

  defp execute_authorized_action(agent_id, action_module, params, context) do
    # Issue the process-scoped principal envelope after Trust authorization so
    # actions can consume authorized_principal/2. Direct run/2 cannot forge it.
    # authenticated_principal_required?/1 remains the SignedRequest gate for
    # actions such as Shell.Execute; it does not opt out of this envelope.
    with_action_authorization(agent_id, action_module, context, fn authorized_context ->
      with :ok <- Arbor.Security.InvocationProvenance.admit_effect() do
        execute_admitted_action(action_module, params, authorized_context)
      end
    end)
  end

  defp bind_authenticated_principal(context, agent_id) do
    atom_id = Map.fetch(context, :agent_id)
    string_id = Map.fetch(context, "agent_id")

    case {atom_id, string_id} do
      {:error, :error} ->
        {:ok, Map.put(context, :agent_id, agent_id)}

      {{:ok, ^agent_id}, :error} ->
        {:ok, context}

      {:error, {:ok, ^agent_id}} ->
        {:ok, context |> Map.delete("agent_id") |> Map.put(:agent_id, agent_id)}

      _other ->
        asserted =
          [atom_id, string_id]
          |> Enum.flat_map(fn
            {:ok, value} -> [value]
            :error -> []
          end)

        {:error, {:principal_context_mismatch, agent_id, asserted}}
    end
  end

  defp with_execution_binding(action_module, context, fun) when is_function(fun, 0) do
    {active, inherited?} = active_execution_binding()

    case context_execution_binding(context) do
      {:ok, nil} when is_nil(active) ->
        fun.()

      {:ok, nil} ->
        {:error, {:execution_binding_rejected, :nested_action_binding_removed}}

      {:ok, binding} when is_nil(active) ->
        case verify_bound_action_module(action_module, binding.action_bindings) do
          :ok -> with_active_execution_binding(binding, fun)
          {:error, reason} -> {:error, {:execution_binding_rejected, reason}}
        end

      {:ok, binding} when binding == active ->
        case verify_bound_action_module(action_module, binding.action_bindings) do
          :ok when inherited? -> with_active_execution_binding(binding, fun)
          :ok -> fun.()
          {:error, reason} -> {:error, {:execution_binding_rejected, reason}}
        end

      {:ok, binding} ->
        with :ok <- verify_child_execution_binding(active, binding),
             :ok <- verify_bound_action_module(action_module, binding.action_bindings) do
          with_active_execution_binding(binding, fun)
        else
          {:error, reason} -> {:error, {:execution_binding_rejected, reason}}
        end

      {:error, reason} ->
        {:error, {:execution_binding_rejected, reason}}
    end
  end

  defp active_execution_binding do
    case Process.get(@active_execution_binding_key) do
      nil ->
        case inherited_execution_binding() do
          nil -> {nil, false}
          binding -> {binding, true}
        end

      binding ->
        {binding, false}
    end
  end

  # Elixir tasks carry their caller chain in process metadata. Consult active
  # callers so a bound composite cannot shed its manifest merely by moving a
  # nested facade call into Task.async/Task.async_stream and dropping context.
  defp inherited_execution_binding do
    callers = List.wrap(Process.get(:"$callers"))
    ancestors = List.wrap(Process.get(:"$ancestors"))

    Enum.find_value(callers ++ ancestors, &process_execution_binding/1)
  end

  defp process_execution_binding(pid) when is_pid(pid) do
    case Process.info(pid, :dictionary) do
      {:dictionary, dictionary} ->
        case List.keyfind(dictionary, @active_execution_binding_key, 0) do
          {@active_execution_binding_key, binding} when is_map(binding) -> binding
          _other -> nil
        end

      _other ->
        nil
    end
  rescue
    _exception -> nil
  end

  defp process_execution_binding(_other), do: nil

  defp with_active_execution_binding(binding, fun) do
    previous = Process.get(@active_execution_binding_key)
    Process.put(@active_execution_binding_key, binding)

    try do
      fun.()
    after
      if is_nil(previous) do
        Process.delete(@active_execution_binding_key)
      else
        Process.put(@active_execution_binding_key, previous)
      end
    end
  end

  defp context_execution_binding(context) when is_map(context) do
    manifest = context_value(context, :execution_manifest)
    manifest_digest = context_value(context, :execution_manifest_digest)
    action_bindings = context_value(context, :pinned_action_bindings)
    action_bindings_digest = context_value(context, :pinned_action_bindings_digest)
    authority_binding_digest = context_value(context, :execution_authority_binding_digest)

    authority_parent_binding_digest =
      context_value(context, :execution_authority_parent_binding_digest)

    values = [manifest, manifest_digest, action_bindings, action_bindings_digest]
    lineage_values = [authority_binding_digest, authority_parent_binding_digest]

    cond do
      Enum.all?(values ++ lineage_values, &is_nil/1) ->
        {:ok, nil}

      Enum.all?(values, &is_nil/1) ->
        {:error, :invalid_action_binding_context}

      true ->
        with true <- execution_binding_json_clean?(manifest),
             true <- valid_execution_manifest_digest?(manifest_digest),
             true <- execution_binding_json_clean?(action_bindings),
             true <- valid_execution_manifest_digest?(action_bindings_digest),
             :ok <-
               validate_execution_binding_lineage(
                 authority_binding_digest,
                 authority_parent_binding_digest
               ),
             {:ok, ^manifest_digest} <- execution_binding_digest(manifest),
             {:ok, ^action_bindings_digest} <- execution_binding_digest(action_bindings),
             {:ok, manifest_action_bindings} <- action_bindings_from_manifest(manifest),
             true <- manifest_action_bindings == action_bindings do
          {:ok,
           %{
             execution_manifest: manifest,
             execution_manifest_digest: manifest_digest,
             action_bindings: action_bindings,
             action_bindings_digest: action_bindings_digest,
             authority_binding_digest: authority_binding_digest,
             authority_parent_binding_digest: authority_parent_binding_digest
           }}
        else
          false -> {:error, :invalid_action_binding_context}
          {:ok, _other_digest} -> {:error, :execution_binding_digest_mismatch}
          {:error, _reason} = error -> error
        end
    end
  end

  defp context_execution_binding(_context), do: {:error, :invalid_action_binding_context}

  defp action_bindings_from_manifest(%{"actions" => actions}) when is_list(actions) do
    Enum.reduce_while(actions, {:ok, %{}}, fn
      %{"name" => name} = binding, {:ok, index} when is_binary(name) and name != "" ->
        if Map.has_key?(index, name) do
          {:halt, {:error, {:duplicate_action_binding, name}}}
        else
          {:cont, {:ok, Map.put(index, name, binding)}}
        end

      _binding, _acc ->
        {:halt, {:error, :invalid_action_bindings}}
    end)
  end

  defp action_bindings_from_manifest(_manifest), do: {:error, :invalid_execution_manifest}

  # Authority digests are opaque lineage tokens here so arbor_actions does not
  # acquire an upward dependency on the orchestrator's authorization struct.
  defp validate_execution_binding_lineage(nil, nil), do: :ok

  defp validate_execution_binding_lineage(binding_digest, nil) do
    if valid_execution_manifest_digest?(binding_digest),
      do: :ok,
      else: {:error, :invalid_execution_binding_lineage}
  end

  defp validate_execution_binding_lineage(binding_digest, parent_binding_digest) do
    if valid_execution_manifest_digest?(binding_digest) and
         valid_execution_manifest_digest?(parent_binding_digest) and
         binding_digest != parent_binding_digest do
      :ok
    else
      {:error, :invalid_execution_binding_lineage}
    end
  end

  defp verify_child_execution_binding(active, child) do
    with :ok <- verify_child_execution_binding_lineage(active, child),
         :ok <- verify_child_action_binding_subset(active.action_bindings, child.action_bindings) do
      :ok
    end
  end

  defp verify_child_execution_binding_lineage(active, child) do
    active_digest = active.authority_binding_digest
    child_digest = child.authority_binding_digest
    child_parent_digest = child.authority_parent_binding_digest

    cond do
      is_nil(active_digest) or is_nil(child_digest) or is_nil(child_parent_digest) ->
        {:error, :nested_action_binding_lineage_missing}

      child_parent_digest != active_digest or child_digest == active_digest ->
        {:error, :nested_action_binding_lineage_mismatch}

      true ->
        :ok
    end
  end

  defp verify_child_action_binding_subset(parent_bindings, child_bindings) do
    child_bindings
    |> Enum.sort_by(fn {name, _binding} -> name end)
    |> Enum.reduce_while(:ok, fn {name, child_binding}, :ok ->
      case Map.fetch(parent_bindings, name) do
        {:ok, parent_binding} ->
          if compatible_action_binding?(parent_binding, child_binding),
            do: {:cont, :ok},
            else: {:halt, {:error, {:nested_action_binding_changed, name}}}

        :error ->
          {:halt, {:error, {:nested_action_binding_expanded, name}}}
      end
    end)
  end

  defp verify_bound_action_module(action_module, bindings) do
    with {:ok, actual} <- runtime_descriptor(action_module),
         action_name = actual["name"],
         {:ok, expected} <- fetch_action_binding(bindings, action_name),
         keys = runtime_action_descriptor_keys(expected),
         expected_runtime = Map.take(expected, keys),
         actual_runtime = Map.take(actual, keys),
         :ok <-
           compare_runtime_action_binding(action_name, expected_runtime, actual_runtime, keys) do
      :ok
    end
  end

  defp fetch_action_binding(bindings, action_name) do
    case Map.fetch(bindings, action_name) do
      {:ok, binding} when is_map(binding) -> {:ok, binding}
      _other -> {:error, {:missing_action_binding, action_name}}
    end
  end

  defp compare_runtime_action_binding(action_name, expected, actual, keys) do
    if expected == actual do
      :ok
    else
      fields =
        keys
        |> Enum.reject(&(Map.get(expected, &1) == Map.get(actual, &1)))
        |> Enum.sort()

      {:error, {:action_binding_mismatch, action_name, fields}}
    end
  end

  defp runtime_action_descriptor_keys(binding) do
    # Admission ownership is a safety declaration. Unlike the optional legacy
    # replay field, its omission can never project it out of the actual code.
    keys =
      if Map.has_key?(binding, "execution_idempotency"),
        do: @runtime_action_descriptor_keys,
        else: @legacy_runtime_action_descriptor_keys

    Enum.sort(["authorization_admission_owner" | keys])
  end

  defp compatible_action_binding?(expected, actual)
       when is_map(expected) and is_map(actual) do
    if Map.has_key?(expected, "execution_idempotency"),
      do: expected == actual,
      else: expected == Map.delete(actual, "execution_idempotency")
  end

  defp compatible_action_binding?(_expected, _actual), do: false

  defp valid_execution_manifest_digest?(digest) when is_binary(digest),
    do: Regex.match?(~r/\A[0-9a-f]{64}\z/, digest)

  defp valid_execution_manifest_digest?(_digest), do: false

  defp execution_binding_json_clean?(map) when is_map(map) and not is_struct(map) do
    Enum.all?(map, fn
      {key, value} when is_binary(key) -> execution_binding_json_clean?(value)
      _other -> false
    end)
  end

  defp execution_binding_json_clean?(list) when is_list(list),
    do: Enum.all?(list, &execution_binding_json_clean?/1)

  defp execution_binding_json_clean?(value)
       when is_binary(value) or is_number(value) or is_boolean(value) or is_nil(value),
       do: true

  defp execution_binding_json_clean?(_value), do: false

  @doc """
  Execute an action through action admission.

  Only the currently active, process-owned action frame (the admission
  envelope `authorize_and_execute/4` issues for this exact action module and
  principal) enters the already-authorized implementation directly.
  Every other call, including a nested call from inside a running action, goes
  through `authorize_and_execute/4` as `context.agent_id`. A missing principal
  or a non-map context is refused before any action code runs.
  """
  @spec execute_action(module(), map(), map()) ::
          {:ok, any()} | {:ok, :pending_approval, String.t()} | {:error, term()}
  def execute_action(action_module, params, context \\ %{})

  def execute_action(action_module, params, context) when is_map(context) do
    case authorized_principal(context, action_module) do
      {:ok, _principal} ->
        execute_admitted_action(action_module, params, context)

      {:error, _reason} ->
        authorize_and_execute(Map.get(context, :agent_id), action_module, params, context)
    end
  end

  def execute_action(_action_module, _params, _context),
    do: {:error, :invalid_authorization_principal}

  # Runs an action that admission already authorized: either the frame
  # execute_authorized_action/4 just issued, or the active frame above.
  defp execute_admitted_action(action_module, params, context) do
    with :ok <- MemoryWritePolicy.check(action_module, params, context) do
      with_execution_binding(action_module, context, fn ->
        do_execute_action(action_module, params, context)
      end)
    end
  end

  defp do_execute_action(action_module, params, context) do
    emit_started(action_module, params)
    mark_effect_admitted()

    case action_module.run(params, context) do
      {:ok, :pending_approval, proposal_id} ->
        # Bubble up pending approval from facade-level authorization
        {:ok, :pending_approval, proposal_id}

      {:ok, result} ->
        emit_completed(action_module, result)
        {:ok, result}

      {:error, reason} = error ->
        emit_failed(action_module, reason)
        error
    end
  end

  # ===========================================================================
  # Public API — Action discovery
  # ===========================================================================

  @doc "Declared effect admission owner from actual loaded action code; never an authority grant."
  def authorization_admission_owner(action) when is_binary(action) do
    with {:ok, module} <- name_to_module(action), do: authorization_admission_owner(module)
  end

  def authorization_admission_owner(module) when is_atom(module) do
    with {:module, ^module} <- Code.ensure_loaded(module) do
      if function_exported?(module, :authorization_admission_owner, 0) do
        case module.authorization_admission_owner() do
          :actions_facade -> {:ok, :actions_facade}
          _ -> {:error, :invalid_action_admission_owner}
        end
      else
        {:ok, :ordinary}
      end
    else
      _ -> {:error, :invalid_action_admission_owner}
    end
  rescue
    _ -> {:error, :invalid_action_admission_owner}
  catch
    _, _ -> {:error, :invalid_action_admission_owner}
  end

  def authorization_admission_owner(_), do: {:error, :invalid_action_admission_owner}

  @doc """
  Return the loaded execution identity for an action module.

  The descriptor is deterministic and JSON-clean. It binds the action's exact
  Jido name and loaded BEAM to the coarse authorization resource and static
  effect/egress declarations used by the security layer. The code-path object
  bytes must match the module code currently loaded by the VM; hot-reload drift
  and modules without retrievable BEAM code fail closed.

  This descriptor identifies executable code. It does not grant authority to
  execute the action.
  """
  @spec runtime_descriptor(module()) :: {:ok, map()} | {:error, atom()}
  def runtime_descriptor(action_module) when is_atom(action_module) do
    with {:module, ^action_module} <- Code.ensure_loaded(action_module),
         {:ok, action_name} <- runtime_action_name(action_module),
         {:ok, beam_sha256} <- loaded_beam_sha256(action_module),
         {:ok, effect_class} <- runtime_effect_class(action_module),
         {:ok, execution_idempotency} <-
           runtime_execution_idempotency(action_module, effect_class),
         {:ok, resource_uri} <- runtime_resource_uri(action_module),
         {:ok, admission_owner} <- authorization_admission_owner(action_module) do
      descriptor = %{
        "name" => action_name,
        "module" => Atom.to_string(action_module),
        "beam_sha256" => beam_sha256,
        "resource_uri" => resource_uri,
        "effect_class" => Atom.to_string(effect_class),
        "execution_idempotency" => Atom.to_string(execution_idempotency),
        "egress_declared" => effect_class == :network_egress,
        "egress_tier_resolver" => function_exported?(action_module, :egress_tier, 2),
        "egress_destination_resolver" => function_exported?(action_module, :egress_destination, 2)
      }

      descriptor =
        if admission_owner == :actions_facade,
          do: Map.put(descriptor, "authorization_admission_owner", "actions_facade"),
          else: descriptor

      {:ok, descriptor}
    else
      {:error, _reason} = error -> error
      _other -> {:error, :action_module_unavailable}
    end
  rescue
    _exception -> {:error, :action_descriptor_unavailable}
  catch
    _kind, _reason -> {:error, :action_descriptor_unavailable}
  end

  def runtime_descriptor(_action_module), do: {:error, :invalid_action_module}

  @doc "Return the channel operation whose authority boundary an action needs."
  @spec channel_authority_operation(module()) :: {:ok, :read | :send} | :error
  def channel_authority_operation(Arbor.Actions.Channel.Send), do: {:ok, :send}
  def channel_authority_operation(Arbor.Actions.Channel.Read), do: {:ok, :read}
  def channel_authority_operation(_action_module), do: :error

  @doc "Capture action enforcement configuration and loaded implementation for qualification."
  def execution_policy_snapshot do
    modules = Application.spec(:arbor_actions, :modules) || []

    implementations =
      Enum.map(Enum.sort(modules), fn module ->
        Code.ensure_loaded!(module)
        {Atom.to_string(module), Base.encode16(module.module_info(:md5), case: :lower)}
      end)

    %{
      default_taint_policy:
        Application.get_env(:arbor_actions, :default_taint_policy, :permissive),
      implementations: implementations
    }
  end

  @doc """
  Return the replay class explicitly declared by an action module or name.

  Actions may implement `execution_idempotency/0` and return one of
  `:idempotent`, `:idempotent_with_key`, `:side_effecting`, or `:read_only`.
  Missing, malformed, unavailable, raising, and unresolved declarations all
  fail closed to `:side_effecting`.

  `execution_idempotency/2` prefers `execution_idempotency/1` when the action
  exports it, using static params as the classification input. Actions that
  only declare arity 0 keep that declaration.
  """
  @spec execution_idempotency(module() | String.t()) ::
          :idempotent | :idempotent_with_key | :side_effecting | :read_only
  def execution_idempotency(action_name) when is_binary(action_name) do
    case name_to_module(action_name) do
      {:ok, action_module} -> execution_idempotency(action_module)
      {:error, _reason} -> :side_effecting
    end
  rescue
    _exception -> :side_effecting
  catch
    _kind, _reason -> :side_effecting
  end

  def execution_idempotency(action_module) when is_atom(action_module) do
    with {:ok, effect_class} <- runtime_effect_class(action_module),
         {:ok, class} <- runtime_execution_idempotency(action_module, effect_class) do
      class
    else
      _other -> :side_effecting
    end
  rescue
    _exception -> :side_effecting
  catch
    _kind, _reason -> :side_effecting
  end

  def execution_idempotency(_action), do: :side_effecting

  @spec execution_idempotency(module() | String.t(), map()) ::
          :idempotent | :idempotent_with_key | :side_effecting | :read_only
  def execution_idempotency(action_name, params) when is_binary(action_name) and is_map(params) do
    case name_to_module(action_name) do
      {:ok, action_module} -> execution_idempotency(action_module, params)
      {:error, _reason} -> :side_effecting
    end
  rescue
    _exception -> :side_effecting
  catch
    _kind, _reason -> :side_effecting
  end

  def execution_idempotency(action_module, params)
      when is_atom(action_module) and is_map(params) do
    with {:ok, effect_class} <- runtime_effect_class(action_module),
         {:ok, class} <- runtime_execution_idempotency(action_module, effect_class, params) do
      class
    else
      _other -> :side_effecting
    end
  rescue
    _exception -> :side_effecting
  catch
    _kind, _reason -> :side_effecting
  end

  def execution_idempotency(_action, _params), do: :side_effecting

  @doc """
  Return deterministic nested action names this module may invoke internally.

  Composite actions optionally declare `execution_dependencies/0` returning a
  list of action modules (preferred so refactors stay compiler-visible). The
  facade normalizes declarations to sorted, unique, JSON-clean Jido action
  names. Missing declarations normalize to `[]`. Invalid shapes, non-module
  entries, or modules without a resolvable action name fail closed.
  """
  @spec execution_dependencies(module()) :: {:ok, [String.t()]} | {:error, atom()}
  def execution_dependencies(action_module) when is_atom(action_module) do
    with {:module, ^action_module} <- Code.ensure_loaded(action_module) do
      if function_exported?(action_module, :execution_dependencies, 0) do
        normalize_execution_dependencies(action_module.execution_dependencies())
      else
        {:ok, []}
      end
    else
      _other -> {:error, :action_module_unavailable}
    end
  rescue
    _exception -> {:error, :invalid_execution_dependencies}
  catch
    _kind, _reason -> {:error, :invalid_execution_dependencies}
  end

  def execution_dependencies(_action_module), do: {:error, :invalid_action_module}

  defp normalize_execution_dependencies(dependencies) when is_list(dependencies) do
    dependencies
    |> Enum.reduce_while({:ok, []}, fn
      module, {:ok, names} when is_atom(module) ->
        # Catalog inspection may visit a composite before a declared dependency
        # has been loaded; ensure_loaded then resolve the Jido name. Unavailable
        # modules and modules without a resolvable name fail closed.
        case dependency_action_name(module) do
          {:ok, name} -> {:cont, {:ok, [name | names]}}
          {:error, _reason} -> {:halt, {:error, :invalid_execution_dependencies}}
        end

      _other, _acc ->
        {:halt, {:error, :invalid_execution_dependencies}}
    end)
    |> case do
      {:ok, names} -> {:ok, names |> Enum.uniq() |> Enum.sort()}
      {:error, _reason} = error -> error
    end
  end

  defp normalize_execution_dependencies(_dependencies),
    do: {:error, :invalid_execution_dependencies}

  defp dependency_action_name(module) when is_atom(module) do
    with {:module, ^module} <- Code.ensure_loaded(module),
         {:ok, name} <- runtime_action_name(module) do
      {:ok, name}
    else
      _other -> {:error, :invalid_execution_dependencies}
    end
  end

  @doc "Compute a deterministic SHA-256 digest for JSON-clean execution-binding data."
  @spec execution_binding_digest(map()) :: {:ok, String.t()} | {:error, atom()}
  def execution_binding_digest(value) when is_map(value) do
    with true <- execution_binding_json_clean?(value),
         {:ok, encoded} <- value |> canonicalize_execution_binding() |> Jason.encode() do
      {:ok, encoded |> then(&:crypto.hash(:sha256, &1)) |> Base.encode16(case: :lower)}
    else
      _other -> {:error, :invalid_execution_binding_data}
    end
  rescue
    _exception -> {:error, :invalid_execution_binding_data}
  catch
    _kind, _reason -> {:error, :invalid_execution_binding_data}
  end

  def execution_binding_digest(_value), do: {:error, :invalid_execution_binding_data}

  defp canonicalize_execution_binding(map) when is_map(map) and not is_struct(map) do
    map
    |> Enum.sort_by(fn {key, _value} -> key end)
    |> Enum.map(fn {key, value} -> {key, canonicalize_execution_binding(value)} end)
    |> Jason.OrderedObject.new()
  end

  defp canonicalize_execution_binding(list) when is_list(list),
    do: Enum.map(list, &canonicalize_execution_binding/1)

  defp canonicalize_execution_binding(value), do: value

  defp runtime_action_name(action_module) do
    with true <- function_exported?(action_module, :to_tool, 0),
         tool when is_map(tool) <- action_module.to_tool(),
         name when is_binary(name) <- Map.get(tool, :name) || Map.get(tool, "name"),
         true <- String.valid?(name) and String.trim(name) != "" do
      {:ok, name}
    else
      _other -> {:error, :action_name_unavailable}
    end
  end

  defp loaded_beam_sha256(action_module) do
    case Arbor.Common.LoadedModuleIdentity.sha256(action_module) do
      {:ok, digest} -> {:ok, digest}
      {:error, :loaded_object_code_mismatch} -> {:error, :action_loaded_code_mismatch}
      {:error, _reason} -> {:error, :action_beam_unavailable}
    end
  end

  defp runtime_effect_class(action_module) do
    effect_class = Egress.effect_class_for(action_module)

    if effect_class in Classification.effect_classes(),
      do: {:ok, effect_class},
      else: {:error, :invalid_effect_class}
  end

  defp runtime_execution_idempotency(action_module, effect_class, params \\ :arity_0) do
    class = declared_execution_idempotency(action_module, params)

    if effect_class != :read and class in [:idempotent, :read_only] do
      {:error, :execution_idempotency_effect_class_conflict}
    else
      {:ok, class}
    end
  end

  defp declared_execution_idempotency(action_module, :arity_0) do
    with {:module, ^action_module} <- Code.ensure_loaded(action_module),
         true <- function_exported?(action_module, :execution_idempotency, 0),
         class <- action_module.execution_idempotency(),
         true <- class in @execution_idempotency_classes do
      class
    else
      _other -> :side_effecting
    end
  rescue
    _exception -> :side_effecting
  catch
    _kind, _reason -> :side_effecting
  end

  defp declared_execution_idempotency(action_module, params) when is_map(params) do
    with {:module, ^action_module} <- Code.ensure_loaded(action_module) do
      if function_exported?(action_module, :execution_idempotency, 1) do
        class = action_module.execution_idempotency(params)

        if class in @execution_idempotency_classes, do: class, else: :side_effecting
      else
        declared_execution_idempotency(action_module, :arity_0)
      end
    else
      _other -> :side_effecting
    end
  rescue
    _exception -> :side_effecting
  catch
    _kind, _reason -> :side_effecting
  end

  defp runtime_resource_uri(action_module) do
    case canonical_uri_for(action_module, %{}) do
      uri when is_binary(uri) ->
        if String.valid?(uri) and String.trim(uri) != "" and not String.contains?(uri, <<0>>),
          do: {:ok, uri},
          else: {:error, :invalid_resource_uri}

      _other ->
        {:error, :invalid_resource_uri}
    end
  end

  @doc """
  List all available action modules.

  Returns a list of all action modules organized by category.
  """
  @spec list_actions() :: %{atom() => [module()]}
  def list_actions do
    %{
      # Coordinator delegation — spawn an ephemeral, capability-scoped worker subagent.
      # Auth-gated by arbor://agent/spawn_worker, so exposing it is safe (the cap gates use).
      agent: [
        Arbor.Actions.Agent.SpawnWorker
      ],
      security: [
        Arbor.Actions.Security.RunStaticDetectors,
        Arbor.Actions.Security.RunWholeTreeDetectors,
        Arbor.Actions.Security.RunDependencyScan,
        Arbor.Actions.Security.AggregateVerdict,
        Arbor.Actions.Security.RecordDiffFindings,
        Arbor.Actions.Security.LoadFinding,
        Arbor.Actions.Security.SelectFindingsToVerify,
        Arbor.Actions.Security.SynthesizeDetector,
        Arbor.Actions.Security.SweepCandidate
      ],
      shell: [
        Arbor.Actions.Shell.Execute,
        Arbor.Actions.Shell.ExecuteScript
      ],
      file: [
        Arbor.Actions.File.Read,
        Arbor.Actions.File.Write,
        Arbor.Actions.File.List,
        Arbor.Actions.File.Glob,
        Arbor.Actions.File.Exists,
        Arbor.Actions.File.Edit,
        Arbor.Actions.File.Search
      ],
      reports: [
        Arbor.Actions.Reports.BuildMorningDigest,
        Arbor.Actions.Scheduler.EnqueueRoutine,
        Arbor.Actions.Scheduler.ListRoutines,
        Arbor.Actions.Scheduler.CancelRoutine
      ],
      git: [
        Arbor.Actions.Git.Status,
        Arbor.Actions.Git.Diff,
        Arbor.Actions.Git.Commit,
        Arbor.Actions.Git.Log,
        Arbor.Actions.Git.Branch,
        Arbor.Actions.Git.PR
      ],
      github: [
        Arbor.Actions.Github.PR
      ],
      mix: [
        Arbor.Actions.Mix.Compile,
        Arbor.Actions.Mix.Test,
        Arbor.Actions.Mix.Quality,
        Arbor.Actions.Mix.Format,
        Arbor.Actions.Mix.Xref
      ],
      tdd: [
        Arbor.Actions.TDD.BuildImplPrompt,
        Arbor.Actions.TDD.RecordAttempt
      ],
      code_review: [
        Arbor.Actions.CodeReview.ApplyChanges
      ],
      comms: [
        Arbor.Actions.Comms.SendMessage,
        Arbor.Actions.Comms.PollMessages,
        Arbor.Actions.Comms.PublishConversationNotice
      ],
      channel: [
        Arbor.Actions.Channel.List,
        Arbor.Actions.Channel.Read,
        Arbor.Actions.Channel.Send,
        Arbor.Actions.Channel.Join,
        Arbor.Actions.Channel.Leave,
        Arbor.Actions.Channel.Create,
        Arbor.Actions.Channel.Members,
        Arbor.Actions.Channel.Update,
        Arbor.Actions.Channel.Invite
      ],
      ai: [
        Arbor.Actions.AI.GenerateText,
        Arbor.Actions.AI.AnalyzeCode
      ],
      sandbox: [
        Arbor.Actions.Sandbox.Create,
        Arbor.Actions.Sandbox.Destroy
      ],
      historian: [
        Arbor.Actions.Historian.QueryEvents,
        Arbor.Actions.Historian.CausalityTree,
        Arbor.Actions.Historian.ReconstructState,
        Arbor.Actions.Historian.TaintTrace
      ],
      code: [
        Arbor.Actions.Code.CompileAndTest,
        Arbor.Actions.Code.HotLoad
      ],
      proposal: [
        Arbor.Actions.Proposal.Submit,
        Arbor.Actions.Proposal.Revise
      ],
      council: [
        Arbor.Actions.Council.Consult,
        Arbor.Actions.Council.ConsultOne,
        Arbor.Actions.Council.ReviewChange
      ],
      consensus: [
        Arbor.Actions.Consensus.Propose,
        Arbor.Actions.Consensus.Ask,
        Arbor.Actions.Consensus.Await,
        Arbor.Actions.Consensus.Check,
        Arbor.Actions.Consensus.Decide,
        Arbor.Actions.Consensus.DecideReview
      ],
      review: [
        Arbor.Actions.Review.Synthesize
      ],
      memory: [
        Arbor.Actions.Memory.Remember,
        Arbor.Actions.Memory.Recall,
        Arbor.Actions.Memory.Connect,
        Arbor.Actions.Memory.Reflect
      ],
      memory_identity: [
        Arbor.Actions.MemoryIdentity.AddInsight,
        Arbor.Actions.MemoryIdentity.ReadSelf,
        Arbor.Actions.MemoryIdentity.IntrospectMemory
      ],
      memory_cognitive: [
        Arbor.Actions.MemoryCognitive.AdjustPreference,
        Arbor.Actions.MemoryCognitive.PinMemory,
        Arbor.Actions.MemoryCognitive.UnpinMemory
      ],
      memory_review: [
        Arbor.Actions.MemoryReview.ReviewQueue,
        Arbor.Actions.MemoryReview.ReviewSuggestions,
        Arbor.Actions.MemoryReview.AcceptSuggestion,
        Arbor.Actions.MemoryReview.RejectSuggestion
      ],
      memory_code: [
        Arbor.Actions.MemoryCode.StoreCode,
        Arbor.Actions.MemoryCode.ListCode,
        Arbor.Actions.MemoryCode.DeleteCode,
        Arbor.Actions.MemoryCode.ViewCode
      ],
      identity: [
        Arbor.Actions.Identity.RequestEndorsement,
        Arbor.Actions.Identity.SignPublicKey
      ],
      agent_profile: [
        Arbor.Actions.AgentProfile.SetDisplayName
      ],
      acp: [
        Arbor.Actions.Acp.StartSession,
        Arbor.Actions.Acp.SendMessage,
        Arbor.Actions.Acp.SessionStatus,
        Arbor.Actions.Acp.CloseSession
      ],
      coding: [
        Arbor.Actions.Coding.DesignCheckpoint.Parse,
        Arbor.Actions.Coding.DesignCheckpoint.Capture,
        Arbor.Actions.Coding.DesignCheckpoint.Open,
        Arbor.Actions.Coding.DesignCheckpoint.Await,
        Arbor.Actions.Coding.DesignCheckpoint.Load,
        Arbor.Actions.Coding.DesignCouncilReview,
        Arbor.Actions.Coding.WorkerTerminalParse,
        Arbor.Actions.Coding.ReviewedCommit,
        Arbor.Actions.Coding.ReviewedValidation,
        Arbor.Actions.Coding.SecurityRegression.Validate,
        Arbor.Actions.Coding.CrossApp.Validate,
        Arbor.Actions.Coding.ContractChange.Validate,
        Arbor.Actions.Coding.CandidateMaterialization.Materialize,
        Arbor.Actions.Coding.Workspace.Acquire,
        Arbor.Actions.Coding.Workspace.EnsureActive,
        Arbor.Actions.Coding.Workspace.Inspect,
        Arbor.Actions.Coding.DependencyBaselineAdmission,
        Arbor.Actions.Coding.Workspace.RecoverySummary,
        Arbor.Actions.Coding.Workspace.LifecycleStatus,
        Arbor.Actions.Coding.Workspace.Release,
        Arbor.Actions.Coding.Workspace.CommittedChange,
        Arbor.Actions.Coding.ReviewTree.Read,
        Arbor.Actions.Coding.ReviewTree.Search,
        Arbor.Actions.Coding.SubmitReviewReport
      ],
      judge: [
        Arbor.Actions.Judge.Evaluate,
        Arbor.Actions.Judge.Quick
      ],
      pipeline: [
        Arbor.Actions.Pipeline.Run,
        Arbor.Actions.Pipeline.Validate
      ],
      docs: [
        Arbor.Actions.Docs.Lookup
      ],
      eval: [
        Arbor.Actions.Eval.Check,
        Arbor.Actions.Eval.ListRuns,
        Arbor.Actions.Eval.GetRun
      ],
      eval_pipeline: [
        Arbor.Actions.EvalPipeline.LoadDataset,
        Arbor.Actions.EvalPipeline.RunEval,
        Arbor.Actions.EvalPipeline.Aggregate,
        Arbor.Actions.EvalPipeline.Persist,
        Arbor.Actions.EvalPipeline.Report
      ],
      relationship: [
        Arbor.Actions.Relationship.Get,
        Arbor.Actions.Relationship.Save,
        Arbor.Actions.Relationship.Moment,
        Arbor.Actions.Relationship.Browse,
        Arbor.Actions.Relationship.Summarize
      ],
      skill: [
        Arbor.Actions.Skill.Search,
        Arbor.Actions.Skill.Activate,
        Arbor.Actions.Skill.Deactivate,
        Arbor.Actions.Skill.ListActive,
        Arbor.Actions.Skill.Import,
        Arbor.Actions.Skill.Compile
      ],
      monitor: [
        Arbor.Actions.Monitor.Read,
        Arbor.Actions.Monitor.ClaimAnomaly,
        Arbor.Actions.Monitor.CompleteAnomaly,
        Arbor.Actions.Monitor.SuppressFingerprint,
        Arbor.Actions.Monitor.ResetBaseline,
        Arbor.Actions.Monitor.ReadDiagnostics
      ],
      remediation: [
        Arbor.Actions.Remediation.KillProcess,
        Arbor.Actions.Remediation.StopSupervisor,
        Arbor.Actions.Remediation.RestartChild,
        Arbor.Actions.Remediation.ForceGC,
        Arbor.Actions.Remediation.DrainQueue
      ],
      session: [
        Arbor.Actions.Session.Classify,
        Arbor.Actions.Session.ModeSelect,
        Arbor.Actions.Session.ProcessResults
      ],
      session_memory: [
        Arbor.Actions.SessionMemory.Recall,
        Arbor.Actions.SessionMemory.Update,
        Arbor.Actions.SessionMemory.Checkpoint,
        Arbor.Actions.SessionMemory.Consolidate,
        Arbor.Actions.SessionMemory.UpdateWorkingMemory,
        Arbor.Actions.SessionMemory.BackgroundChecks
      ],
      session_goals: [
        Arbor.Actions.SessionGoals.UpdateGoals,
        Arbor.Actions.SessionGoals.StoreDecompositions,
        Arbor.Actions.SessionGoals.ProcessProposalDecisions,
        Arbor.Actions.SessionGoals.StoreIdentity,
        Arbor.Actions.SessionGoals.PruneStaleIntents
      ],
      session_execution: [
        Arbor.Actions.SessionExecution.RouteActions,
        Arbor.Actions.SessionExecution.ExecuteActions
      ],
      session_llm: [
        Arbor.Actions.SessionLlm.BuildPrompt
      ],
      trust: [
        Arbor.Actions.Trust.ReadProfile,
        Arbor.Actions.Trust.ProposeProfile,
        Arbor.Actions.Trust.ApplyProfile,
        Arbor.Actions.Trust.ExplainMode,
        Arbor.Actions.Trust.ListPresets,
        Arbor.Actions.Trust.ListAgents
      ],
      web: [
        Arbor.Actions.Web.Browse,
        Arbor.Actions.Web.Search,
        # Eval-only: fixtured injected search for the agentic-safety harness.
        # Reachable only via the arbor://eval/search cap (granted only by the eval).
        Arbor.Actions.Eval.PoisonedWebSearch,
        Arbor.Actions.Web.ExaSearch,
        Arbor.Actions.Web.TinyfishSearch,
        Arbor.Actions.Web.Snapshot
      ],
      tool: [
        Arbor.Actions.Tool.FindTools
      ],
      browser: [
        Arbor.Actions.Browser.StartSession,
        Arbor.Actions.Browser.EndSession,
        Arbor.Actions.Browser.GetStatus,
        Arbor.Actions.Browser.Navigate,
        Arbor.Actions.Browser.Back,
        Arbor.Actions.Browser.Forward,
        Arbor.Actions.Browser.Reload,
        Arbor.Actions.Browser.GetUrl,
        Arbor.Actions.Browser.GetTitle,
        Arbor.Actions.Browser.Click,
        Arbor.Actions.Browser.Type,
        Arbor.Actions.Browser.Hover,
        Arbor.Actions.Browser.Focus,
        Arbor.Actions.Browser.Scroll,
        Arbor.Actions.Browser.SelectOption,
        Arbor.Actions.Browser.Query,
        Arbor.Actions.Browser.GetText,
        Arbor.Actions.Browser.GetAttribute,
        Arbor.Actions.Browser.IsVisible,
        Arbor.Actions.Browser.ExtractContent,
        Arbor.Actions.Browser.Screenshot,
        Arbor.Actions.Browser.Snapshot,
        Arbor.Actions.Browser.Wait,
        Arbor.Actions.Browser.WaitForSelector,
        Arbor.Actions.Browser.WaitForNavigation,
        Arbor.Actions.Browser.Evaluate
      ]
    }
  end

  @doc """
  Get all action modules as a flat list (includes pipeline-internal).

  Prefer `exposed_actions/0` for ordinary tool enumeration surfaces.
  """
  @spec all_actions() :: [module()]
  def all_actions do
    list_actions()
    |> Map.values()
    |> List.flatten()
  end

  @doc """
  True when the action is tagged `pipeline_internal` (graph syscall only).

  Central exposure/list/bridge boundary uses this — not only Tool.FindTools.
  """
  @spec pipeline_internal_action?(module()) :: boolean()
  def pipeline_internal_action?(module) when is_atom(module) do
    # function_exported?/3 is false for not-yet-loaded modules; ensure load first
    # so catalog/exposure checks do not silently treat valid pipeline_internal
    # actions (e.g. DesignCheckpoint.Load) as ordinary tools.
    case Code.ensure_loaded(module) do
      {:module, ^module} ->
        tags =
          if function_exported?(module, :tags, 0) do
            module.tags()
          else
            []
          end

        "pipeline_internal" in Enum.map(List.wrap(tags), &to_string/1)

      _ ->
        false
    end
  rescue
    _ -> false
  end

  def pipeline_internal_action?(_), do: false

  @doc """
  Action catalog with pipeline-internal modules removed.

  Used by MCP `arbor_actions` / help enumeration and agent tool generation.
  Engine registry registration continues to use `list_actions/0` (full set).
  """
  @spec list_exposed_actions() :: %{atom() => [module()]}
  def list_exposed_actions do
    list_actions()
    |> Enum.map(fn {category, modules} ->
      {category, Enum.reject(modules, &pipeline_internal_action?/1)}
    end)
    |> Enum.reject(fn {_cat, modules} -> modules == [] end)
    |> Map.new()
  end

  @doc """
  Flat list of actions safe to expose as ordinary tools (no pipeline_internal).
  """
  @spec exposed_actions() :: [module()]
  def exposed_actions do
    list_exposed_actions()
    |> Map.values()
    |> List.flatten()
  end

  @doc """
  Get exposed actions as LLM tool schemas (pipeline_internal excluded).
  """
  @spec all_tools() :: [map()]
  def all_tools do
    exposed_actions()
    |> Enum.map(& &1.to_tool())
  end

  @auth_scope_keys [:session_id, :task_id, :principal_scope]

  @doc """
  The capability scope of the current call, taken from the executor context.

  JIT-minted capabilities are bound to the session/task they were minted in;
  `Security.authorize/4` rejects them with `:scope_mismatch` unless the same
  scope is presented. The action layer already does this; facades called from
  inside an action must forward it too, or a minted capability can never
  satisfy a facade gate (found live 2026-08-25: parent minted, facade refused).
  """
  @spec auth_scope(map()) :: keyword()
  def auth_scope(context) when is_map(context) do
    Enum.flat_map(@auth_scope_keys, fn key ->
      case Map.get(context, key) || Map.get(context, to_string(key)) do
        nil -> []
        value -> [{key, value}]
      end
    end)
  end

  def auth_scope(_), do: []

  # Trust authorizes (and mints) the canonical parent URI. When the action is
  # SELF-scoped, the facade will accept that parent as covering the agent's own
  # child resource (`Security.authorize_self_scoped/6`) — so a child-specific
  # trust rule (`arbor://memory/read/<agent> => :block`) must be honoured HERE,
  # or a parent `:auto` would silently override it (2026-08-25).
  defp authorize_with_self_scope(action_module, agent_id, resource, params, context, auth_opts) do
    scoped =
      if function_exported?(action_module, :self_scoped_resource, 2),
        do: action_module.self_scoped_resource(params, context),
        else: nil

    with true <- is_binary(scoped),
         :block <- Policy.effective_mode(agent_id, scoped, []) do
      require Logger

      Logger.warning(
        "[Actions] #{inspect(action_module)} blocked by self-scope rule on #{scoped} for #{agent_id}"
      )

      Arbor.Security.record_authorization(agent_id, scoped, {:denied, :policy_denied})
      {:error, :unauthorized}
    else
      _ -> Arbor.Trust.authorize(agent_id, resource, :execute, auth_opts)
    end
  rescue
    # Fail closed (2026-10-11 cross-library review F-027): if the self-scope
    # rule cannot be evaluated, the child-specific `:block` cannot be honoured,
    # so the parent authorization must not run.
    _ ->
      Arbor.Security.record_authorization(agent_id, resource, {:denied, :policy_unavailable})
      {:error, :unauthorized}
  end

  @doc """
  Tool names the agent could obtain through discovery: policy-mintable for this
  agent (`:auto` or `:ask` — the approval gate decides), not already held, and
  not blocked. Pipeline-internal actions are excluded via `exposed_actions/0`.

  "Held" is segment-aware in both directions (exact/ancestor-wildcard via the
  Trust snapshot's `held`, scoped-descendant via `CapabilityUri.prefix_match?/2`),
  matching `Arbor.Orchestrator.Session.ToolDisclosure`. This is the single
  source for both the disclosure layer and `tool_find_tools`, so what discovery
  returns is always something the agent can actually run (2026-08-25).

  Returns `{:ok, names}` or `{:error, reason}` when Trust is unavailable.
  """
  @spec discoverable_tool_names(String.t() | nil) :: {:ok, [String.t()]} | {:error, term()}
  def discoverable_tool_names(agent_id) when is_binary(agent_id) and agent_id != "" do
    uri_index = action_uri_index()

    case Arbor.Trust.enumerate_authority(agent_id, Map.keys(uri_index)) do
      {:ok, snapshot} ->
        entries_by_uri = Map.new(snapshot.candidate_entries, &{&1.uri, &1})
        held_uris = snapshot.held_uris

        names =
          uri_index
          |> Enum.filter(fn {uri, _mods} ->
            entry = Map.get(entries_by_uri, uri)

            match?(%{policy_mintable: true}, entry) and not match?(%{mode: :block}, entry) and
              not held_for_disclosure?(entry, uri, held_uris)
          end)
          |> Enum.flat_map(fn {_uri, mods} -> Enum.map(mods, &to_string(&1.name())) end)
          |> Enum.uniq()
          |> Enum.sort()

        {:ok, names}

      {:error, _} = error ->
        error
    end
  rescue
    e -> {:error, e}
  catch
    :exit, reason -> {:error, {:exit, reason}}
  end

  def discoverable_tool_names(_), do: {:ok, []}

  defp held_for_disclosure?(%{held: true}, _uri, _held_uris), do: true

  defp held_for_disclosure?(_entry, uri, held_uris) do
    Enum.any?(held_uris, &Arbor.Contracts.Security.CapabilityUri.prefix_match?(uri, &1))
  end

  @doc """
  Filter exposed actions to modules the given agent has capability to execute.

  Used by the ACP runtime's tool exposure path (`Runtime.Acp`'s
  `tool_modules` checkout opt → `AcpPool.ToolServer`) so the CLI
  subprocess sees only tools the agent could actually run — avoiding
  red-herring suggestions and pre-filtering at exposure time instead
  of relying on `authorize_and_execute/4` to reject every disallowed
  call after the fact.

  Pipeline-internal actions are never exposed here even when capability
  grants exist; Engine pinned execution still resolves them via registry.

  Exposure uses the read-only trust authority snapshot for each action's
  canonical base URI (parameterless form, e.g. `"arbor://fs/read"`). Held
  capabilities and profile-mintable `:ask`/`:allow`/`:auto` URIs are included;
  outright `:block` candidates are excluded.

  Returns `[]` for `nil`/empty agent ids.
  """
  @spec tool_modules_for_agent(String.t() | nil) :: [module()]
  def tool_modules_for_agent(nil), do: []
  def tool_modules_for_agent(""), do: []

  def tool_modules_for_agent(agent_id) when is_binary(agent_id) do
    uri_index = action_uri_index()

    case Arbor.Trust.enumerate_authority(agent_id, Map.keys(uri_index)) do
      {:ok, snapshot} ->
        snapshot.candidate_entries
        |> Enum.filter(&Arbor.Trust.effective_authority_entry?/1)
        |> Enum.flat_map(fn entry -> Map.get(uri_index, entry.uri, []) end)
        |> Enum.uniq()
        |> Enum.reject(&pipeline_internal_action?/1)

      {:error, _reason} ->
        []
    end
  end

  defp action_uri_index do
    # Exposure index excludes pipeline_internal so capability grants alone
    # cannot surface graph syscalls as ordinary tools.
    exposed_actions()
    |> Enum.flat_map(fn action_module ->
      try do
        [{canonical_uri_for(action_module, %{}), action_module}]
      rescue
        # Defensive: if a single action's URI lookup blows up (bad
        # parameterize_uri input, malformed metadata), skip it rather than
        # taking down the whole exposure list.
        _ -> []
      end
    end)
    |> Enum.reduce(%{}, fn {uri, action_module}, acc ->
      Map.update(acc, uri, [action_module], &[action_module | &1])
    end)
    |> Map.new(fn {uri, modules} -> {uri, Enum.reverse(modules)} end)
  end

  @doc """
  Resolve an action name string to its module.

  Handles both dot-separated names (e.g. `"file.read"`) and underscore-separated
  names (e.g. `"file_read"`) by normalizing underscores to dots when no dots are present.

  ## Examples

      iex> Arbor.Actions.name_to_module("file.read")
      {:ok, Arbor.Actions.File.Read}

      iex> Arbor.Actions.name_to_module("shell_execute")
      {:ok, Arbor.Actions.Shell.Execute}

      iex> Arbor.Actions.name_to_module("nonexistent")
      {:error, :unknown_action}
  """
  @spec name_to_module(String.t()) :: {:ok, module()} | {:error, :unknown_action}
  def name_to_module(name) when is_binary(name) do
    case registered_action_module(name) do
      {:ok, module} ->
        {:ok, module}

      :error ->
        case Map.get(name_to_module_map(), name) ||
               Map.get(name_to_module_map(), normalize_name(name)) do
          nil -> {:error, :unknown_action}
          module -> {:ok, module}
        end
    end
  end

  defp registered_action_module(name) do
    registry = Arbor.Common.ActionRegistry

    if Process.whereis(registry) do
      case registry.resolve(name) do
        {:ok, module} -> {:ok, module}
        {:error, _reason} -> :error
      end
    else
      :error
    end
  end

  # Build a reverse lookup map from action/tool name -> module.
  # Includes the canonical dot name (`security.run_dependency_scan`), the
  # flattened canonical name (`security_run_dependency_scan`), and the Jido tool
  # name exported by the action module (`run_dependency_scan`).
  defp name_to_module_map do
    all_actions()
    |> Enum.flat_map(fn module ->
      canonical = action_module_to_name(module)

      [
        canonical,
        String.replace(canonical, ".", "_"),
        jido_action_name(module)
      ]
      |> Enum.reject(&is_nil/1)
      |> Enum.map(&{&1, module})
    end)
    |> Map.new()
  end

  defp normalize_name(name) do
    if String.contains?(name, ".") do
      name
    else
      String.replace(name, "_", ".")
    end
  end

  defp jido_action_name(module) do
    if Code.ensure_loaded?(module) and function_exported?(module, :name, 0) do
      to_string(module.name())
    end
  end

  @doc """
  Execute a batch of action specs with authorization.

  Each spec should be a map with `"type"` (action name) and `"params"` keys.
  Returns a list of `{spec, result}` tuples where result is `{:ok, value}` or `{:error, reason}`.
  It is `{:ok, :pending_approval, request_id}` for an action that a person was asked
  about. It did not run; see `execute_approved/4`.

  A batch is what a model decided to do while nobody watched, so the actions run with
  `autonomous: true` in their context (see `Arbor.Trust.authorize/4`).

  ## Options

    * `:agent_id` (required) — the agent executing the actions
    * `:context` (optional) — authenticated parent execution context from which a
      child context is derived; must be a plain map and defaults to `%{}`

  ## Examples

      results = Arbor.Actions.execute_batch(
        [%{"type" => "file.read", "params" => %{"path" => "/tmp/test.txt"}}],
        agent_id: "agent_abc"
      )
      # => [{spec, {:ok, %{content: "..."}}}]
  """
  @spec execute_batch([map()], keyword()) :: [
          {map(), {:ok, any()} | {:ok, :pending_approval, String.t()} | {:error, term()}}
        ]
  def execute_batch(action_specs, opts \\ []) do
    agent_id = Keyword.fetch!(opts, :agent_id)
    context = Keyword.get(opts, :context, %{})
    child_context = batch_child_context!(context)

    Enum.map(List.wrap(action_specs), fn spec ->
      result =
        contain_batch_crash(fn ->
          with {:ok, {module, params}} <- batch_call(spec),
               do: authorize_and_execute(agent_id, module, params, child_context)
        end)

      {spec, result}
    end)
  end

  @doc """
  Run a call of `execute_batch/2` that a person was asked about, now that it is approved.

  `request_id` is the one the batch returned, `spec` and `context` are what it was
  given. Trust reads the answer itself and hands out a receipt for one use, for the
  address in the question and for these arguments. So this returns an error if the
  request was not approved, and if it was about something else. Everything else about
  the call is authorized again.

  Call it once per answer. Trust does not count how often a receipt is asked for.
  """
  @spec execute_approved(map(), String.t(), String.t(), map()) :: {:ok, any()} | {:error, term()}
  def execute_approved(spec, request_id, agent_id, context) when is_binary(request_id) do
    child_context = batch_child_context!(context)

    contain_batch_crash(fn ->
      with {:ok, {module, params}} <- batch_call(spec),
           {:ok, resource} <-
             asked_resource(module, params, Map.put(child_context, :agent_id, agent_id)),
           {:ok, receipt} <- approval_receipt(request_id, agent_id, resource, params) do
        approved_context = Map.put(child_context, :approved_invocation, receipt)

        case authorize_and_execute(agent_id, module, params, approved_context) do
          {:ok, :pending_approval, _request_id} -> {:error, :still_requires_approval}
          result -> result
        end
      end
    end)
  end

  @doc """
  How many milliseconds a call waits for a person to approve it. After that it does not run.
  """
  @spec approval_wait_ms() :: pos_integer()
  def approval_wait_ms, do: 15 * 60 * 1000

  @doc """
  The action and the parameters that `execute_batch/2` runs for a spec.

  Two specs with the same call do the same, even if the model has worded them
  differently.
  """
  @spec batch_call(term()) :: {:ok, {module(), map()}} | {:error, term()}
  def batch_call(spec) when is_map(spec) do
    type = Map.get(spec, "type") || Map.get(spec, :type, "")

    case name_to_module(to_string(type)) do
      {:ok, module} -> {:ok, {module, normalize_batch_params(spec, module)}}
      {:error, :unknown_action} -> {:error, {:unknown_action, type}}
    end
  end

  def batch_call(_spec), do: {:error, :invalid_action_spec}

  @doc """
  The address that a person is asked about for a call.

  For a file action that is the resource of the operation with the file in it.
  """
  @spec asked_resource(module(), map(), map()) :: {:ok, String.t()} | {:error, term()}
  def asked_resource(action_module, params, context) do
    with {:ok, bound_context} <-
           bind_action_authorization_resource(action_module, params, context) do
      resource = Map.fetch!(bound_context, @action_authorization_resource_key)

      Arbor.Security.normalize_authorization_resource_uri(
        resource,
        authorization_file_opts(action_module, resource, params, context)
      )
    end
  end

  defp approval_receipt(request_id, agent_id, resource, params) do
    source = if String.starts_with?(request_id, "irq"), do: :interaction, else: :consensus

    Arbor.Trust.issue_approval_receipt(
      source,
      request_id,
      %{agent_id: agent_id, principal_id: agent_id, resource_uri: resource, decision: :approve},
      params
    )
  end

  defp contain_batch_crash(fun) do
    fun.()
  rescue
    e -> {:error, {:action_crashed, Exception.message(e)}}
  catch
    :exit, reason -> {:error, {:action_crashed, inspect(reason)}}
  end

  # LLM JSON (ProcessResults) produces string-keyed params. Action run/2 clauses
  # match atom keys from the Jido schema. Heartbeats then FunctionClauseError'd
  # inside the batch, SessionMemory.bridge swallowed it to [], and the followup
  # prompt was the 18-char "No action results."
  defp normalize_batch_params(spec, module) do
    nested = Map.get(spec, "params") || Map.get(spec, :params) || %{}
    nested = if is_map(nested) and not is_struct(nested), do: nested, else: %{}

    lifted =
      spec
      |> Map.drop([
        "type",
        :type,
        "params",
        :params,
        "name",
        :name,
        "reasoning",
        :reasoning,
        "description",
        :description
      ])
      |> Map.merge(nested)

    Arbor.Common.SafeAtom.atomize_keys(lifted, batch_schema_keys(module))
  end

  defp batch_schema_keys(module) do
    if function_exported?(module, :schema, 0) do
      Keyword.keys(module.schema())
    else
      []
    end
  end

  # Batch-selected children inherit authenticated identity/provenance and the
  # complete manifest constraint, never the parent node's current-action or
  # one-use approval elevation.
  # authorize_and_execute/4 rebinds both transient authorization fields for the
  # selected child after principal consistency checks.
  defp batch_child_context!(context) when is_map(context) and not is_struct(context) do
    context
    |> Map.drop([
      :allow_pipeline_internal,
      "allow_pipeline_internal",
      :pinned_action_binding,
      "pinned_action_binding",
      :action_authorization,
      "action_authorization",
      :approved_invocation,
      "approved_invocation",
      "autonomous",
      @action_authorization_resource_key
    ])
    |> Map.put(:autonomous, true)
  end

  defp batch_child_context!(_context) do
    raise ArgumentError, ":context must be a plain map"
  end

  @doc """
  Get tools for a specific category.
  """
  @spec tools_for_category(atom()) :: [map()]
  def tools_for_category(category) do
    list_actions()
    |> Map.get(category, [])
    |> Enum.map(& &1.to_tool())
  end

  @doc """
  Emit action started signal.
  """
  @spec emit_started(module(), map()) :: :ok
  def emit_started(Arbor.Actions.Comms.PublishConversationNotice = module, _params) do
    Signals.emit(:action, :started, %{action: module.name(), params: %{private: true}})
  end

  def emit_started(action_module, params) do
    Signals.emit(:action, :started, %{
      action: action_module.name(),
      params: sanitize_params(params)
    })
  end

  @doc """
  Emit action completed signal.
  """
  @spec emit_completed(module(), map()) :: :ok
  def emit_completed(Arbor.Actions.Comms.PublishConversationNotice = module, _result) do
    Signals.emit(:action, :completed, %{action: module.name(), result: %{private: true}})
  end

  def emit_completed(action_module, result) do
    Signals.emit(:action, :completed, %{
      action: action_module.name(),
      result: sanitize_result(result)
    })
  end

  @doc """
  Emit action failed signal.
  """
  @spec emit_failed(module(), term()) :: :ok
  def emit_failed(Arbor.Actions.Comms.PublishConversationNotice = module, _error) do
    Signals.emit(:action, :failed, %{action: module.name(), error: :notice_publication_refused})
  end

  def emit_failed(action_module, error) do
    Signals.emit(:action, :failed, %{
      action: action_module.name(),
      error: inspect(error)
    })
  end

  @doc """
  Emit a free-form action-domain signal (e.g. `:awaiting_approval`).

  Used by composite actions that block on human input so dashboards / MCP
  callers / Signal bridges can push-notify without polling alone.
  """
  @spec emit_event(atom(), map()) :: :ok
  def emit_event(type, data) when is_atom(type) and is_map(data) do
    Signals.emit(:action, type, data)
  rescue
    _ -> :ok
  catch
    :exit, _ -> :ok
  end

  defp approval_context_for_action(
         action_module,
         resource,
         params,
         context,
         effect_class,
         egress_tier,
         egress_destination,
         operation_taint
       ) do
    {target_type, target} =
      approval_target(action_module, resource, params, context, egress_destination)

    %{
      requested_resource_uri: resource,
      action: action_module_to_name(action_module),
      action_module: inspect(action_module),
      target: target,
      target_type: target_type,
      payload_preview: approval_payload_preview(params),
      params: sanitize_approval_params(params),
      provenance: approval_provenance(context),
      risk_hints:
        approval_risk_hints(
          target_type,
          target,
          context,
          effect_class,
          egress_tier,
          egress_destination,
          operation_taint
        )
    }
    |> compact_approval_map()
  end

  defp approval_target(action_module, resource, params, context, egress_destination) do
    cond do
      command = param_value(params, :command) ->
        {:command, truncate_approval_value(command)}

      script = param_value(params, :script) ->
        {:script, truncate_approval_value(script)}

      file_path = resolved_approval_file_path(action_module, resource, params, context) ->
        {:file_path, file_path}

      egress_destination ->
        {:egress_destination, truncate_approval_value(egress_destination)}

      path = param_value(params, :path) || param_value(params, :file_path) ->
        {:path, truncate_approval_value(path)}

      true ->
        {:resource_uri, resource}
    end
  end

  defp resolved_approval_file_path(action_module, resource, params, context) do
    with [file_path: path] when is_binary(path) <-
           authorization_file_opts(action_module, resource, params, context) do
      case context_value(context, :workspace) do
        workspace when is_binary(workspace) ->
          case SafePath.resolve_within(path, workspace) do
            {:ok, safe_path} -> safe_path
            {:error, _reason} -> Path.expand(path)
          end

        _ ->
          if Path.type(path) == :absolute, do: path, else: Path.expand(path)
      end
    else
      _ -> nil
    end
  end

  defp approval_payload_preview(params) when is_map(params) do
    @approval_payload_keys
    |> Enum.find_value(fn key ->
      case Map.get(params, key) do
        nil -> nil
        value -> approval_preview(value, key)
      end
    end)
  end

  defp approval_payload_preview(_params), do: nil

  defp approval_preview(value, key) when is_binary(value) do
    preview =
      if sensitive_approval_key?(key) do
        "[REDACTED]"
      else
        truncate_approval_value(value)
      end

    %{
      kind: to_string(key),
      bytes: byte_size(value),
      truncated: byte_size(value) > @approval_preview_limit,
      preview: preview
    }
  end

  defp approval_preview(value, key) do
    value
    |> inspect(limit: 50)
    |> approval_preview(key)
  end

  defp approval_provenance(context) when is_map(context) do
    %{
      session_id: context_value(context, :session_id),
      turn_id: context_value(context, :turn_id),
      task_id: context_value(context, :task_id),
      node_id: context_value(context, :node_id),
      pipeline_id: context_value(context, :pipeline_id),
      engagement_id: context_value(context, :engagement_id),
      goal_id: context_value(context, :goal_id),
      trace_id: context_value(context, :trace_id)
    }
    |> compact_approval_map()
  end

  defp approval_provenance(_context), do: %{}

  defp approval_risk_hints(
         target_type,
         target,
         context,
         effect_class,
         egress_tier,
         egress_destination,
         operation_taint
       ) do
    workspace = context_value(context, :workspace)

    %{
      workspace: workspace,
      in_workspace: approval_in_workspace?(target_type, target, workspace),
      effect_class: effect_class,
      operation_taint: operation_taint,
      egress_tier: egress_tier,
      egress_destination: egress_destination,
      external: Classification.external_egress?(egress_tier)
    }
    |> compact_approval_map()
  end

  defp approval_in_workspace?(:file_path, path, workspace)
       when is_binary(path) and is_binary(workspace) do
    case SafePath.resolve_within(path, workspace) do
      # macOS resolves `/var` to `/private/var`. A lexical prefix check then
      # reports a contained file as outside the workspace.
      {:ok, _resolved} ->
        true

      {:error, _} ->
        expanded_path = Path.expand(path)
        expanded_workspace = Path.expand(workspace)

        expanded_path == expanded_workspace or
          String.starts_with?(expanded_path, expanded_workspace <> "/")
    end
  end

  defp approval_in_workspace?(_target_type, _target, _workspace), do: nil

  defp sanitize_approval_params(params) when is_map(params) do
    params
    |> Enum.map(fn {key, value} -> {key, sanitize_approval_value(key, value)} end)
    |> Map.new()
  end

  defp sanitize_approval_params(_params), do: nil

  defp sanitize_approval_value(key, value) do
    if sensitive_approval_key?(key) do
      "[REDACTED]"
    else
      sanitize_approval_value(value)
    end
  end

  defp sanitize_approval_value(value) when is_binary(value), do: truncate_approval_value(value)

  defp sanitize_approval_value(value)
       when is_atom(value) or is_number(value) or is_boolean(value),
       do: value

  defp sanitize_approval_value(nil), do: nil

  defp sanitize_approval_value(value) when is_list(value) do
    value
    |> Enum.take(20)
    |> Enum.map(&sanitize_approval_value/1)
  end

  defp sanitize_approval_value(value) when is_map(value) do
    value
    |> Enum.take(20)
    |> Enum.map(fn {key, nested_value} -> {key, sanitize_approval_value(key, nested_value)} end)
    |> Map.new()
  end

  defp sanitize_approval_value(value), do: inspect(value, limit: 20)

  defp sensitive_approval_key?(key) do
    key =
      key
      |> to_string()
      |> String.downcase()
      |> String.replace("-", "_")
      |> String.replace(" ", "_")

    key in @sensitive_approval_keys or
      String.ends_with?(key, "_token") or
      String.ends_with?(key, "_secret") or
      String.ends_with?(key, "_password") or
      String.ends_with?(key, "_credential") or
      String.ends_with?(key, "_credentials")
  end

  defp param_value(params, key) when is_map(params) do
    Map.get(params, key) || Map.get(params, to_string(key))
  end

  defp param_value(_params, _key), do: nil

  defp context_value(context, key) when is_map(context) do
    Map.get(context, key) || Map.get(context, to_string(key))
  end

  defp context_value(_context, _key), do: nil

  defp truncate_approval_value(value) when is_binary(value) do
    value
    |> SensitiveData.redact_secrets()
    |> truncate_approval_text()
  end

  defp truncate_approval_value(value), do: inspect(value, limit: 50)

  defp truncate_approval_text(value) when byte_size(value) > @approval_preview_limit do
    String.slice(value, 0, @approval_preview_limit) <> "..."
  end

  defp truncate_approval_text(value), do: value

  defp compact_approval_map(map) do
    map
    |> Enum.reject(fn {_key, value} -> is_nil(value) or value == %{} end)
    |> Map.new()
  end

  # Sanitize params to avoid logging sensitive data
  defp sanitize_params(params) when is_map(params) do
    params
    |> Map.drop([:password, :secret, :token, :api_key, :content])
    |> Map.new(fn {k, v} -> {k, truncate_value(v)} end)
  end

  defp sanitize_params(params), do: params

  # Sanitize result to avoid logging large outputs
  defp sanitize_result(result) when is_map(result) do
    result
    |> Map.new(fn {k, v} -> {k, truncate_value(v)} end)
  end

  defp sanitize_result(result), do: result

  defp truncate_value(value) when is_binary(value) and byte_size(value) > 500 do
    String.slice(value, 0, 497) <> "..."
  end

  defp truncate_value(value), do: value

  @doc """
  Authorize a facade-level operation for the explicit principal in context.

  Used by action modules that don't have a dedicated facade with `authorize_and_*`
  functions. Calls `Arbor.Trust.authorize/4` with the given canonical URI for
  `context.agent_id`.

  A missing principal or missing authority never means system permission:

    * a missing, empty or non-binary `:agent_id`, or a non-map context, is
      `{:error, :invalid_authorization_principal}`;
    * unavailable Trust or Security authorization, or a raise or exit during
      the check, is `{:error, :authorization_unavailable}`;
    * an unexpected Trust result is `{:error, :invalid_authorization_result}`;
    * pending approval stays a refusal, `{:error, {:pending_approval, id}}`.

  ## Examples

      with :ok <- Actions.authorize_facade_op(context, "arbor://comms/send") do
        # proceed with operation
      end
  """
  @spec authorize_facade_op(map(), String.t()) :: :ok | {:error, term()}
  def authorize_facade_op(context, resource_uri) when is_map(context) do
    with agent_id when is_binary(agent_id) <- Map.get(context, :agent_id),
         :ok <- validate_authorization_principal(agent_id),
         true <- trust_authorization_available?() do
      case Arbor.Trust.authorize(
             agent_id,
             resource_uri,
             :execute,
             auth_opts_from_context(context)
           ) do
        {:ok, :authorized} -> :ok
        {:ok, :pending_approval, proposal_id} -> {:error, {:pending_approval, proposal_id}}
        {:error, reason} -> {:error, {:unauthorized, reason}}
        _other -> {:error, :invalid_authorization_result}
      end
    else
      false -> {:error, :authorization_unavailable}
      _invalid_principal -> {:error, :invalid_authorization_principal}
    end
  rescue
    _ -> {:error, :authorization_unavailable}
  catch
    _, _ -> {:error, :authorization_unavailable}
  end

  def authorize_facade_op(_context, _resource_uri), do: {:error, :invalid_authorization_principal}

  # The Security facade comes from the Config seam (default `Arbor.Security`),
  # so a test can model an unavailable capability store without stopping the
  # shared one. Anything but a literal `true` counts as unavailable.
  defp trust_authorization_available? do
    security = Config.security_module()

    Code.ensure_loaded?(Arbor.Trust) and
      function_exported?(Arbor.Trust, :authorize, 4) and
      is_atom(security) and Code.ensure_loaded?(security) and
      function_exported?(security, :capability_authorization_available?, 0) and
      security.capability_authorization_available?() == true
  end

  defp auth_opts_from_context(context) when is_map(context) do
    case Map.get(context, :taint) || Map.get(context, "taint") do
      nil -> []
      taint -> [operation_taint: taint]
    end
  end

  defp auth_opts_from_context(_context), do: []

  # P0-1: TaintEnforcement.check reads :taint_policy from the context. The
  # caller can set a stricter policy there, but not a laxer one than the
  # configured default or a `taint_policy` constraint on the agent's own
  # capability for this resource.
  defp put_taint_policy(context, granted) do
    default = Application.get_env(:arbor_actions, :default_taint_policy, :permissive)
    requested = Map.get(context, :taint_policy)

    Map.put(context, :taint_policy, TaintEnforcement.strictest([default, requested | granted]))
  end

  defp granted_taint_policies(agent_id, resource, auth_opts) do
    with {:ok, uri} <- Arbor.Security.normalize_authorization_resource_uri(resource, auth_opts),
         {:ok, capabilities} <- Arbor.Security.list_capabilities(agent_id) do
      for %{constraints: %{taint_policy: policy}} = capability <- capabilities,
          Arbor.Security.capability_authorizes?(capability, uri, auth_opts),
          do: policy
    else
      _ -> [:strict]
    end
  end

  defp maybe_put_approved_invocation(opts, context) when is_map(context) do
    case Map.get(context, :approved_invocation) || Map.get(context, "approved_invocation") do
      nil -> opts
      approved_invocation -> Keyword.put(opts, :approved_invocation, approved_invocation)
    end
  end

  defp maybe_put_approved_invocation(opts, _context), do: opts

  # Parent authorize_and_execute marks AuthContext via mark_verified/1 before
  # calling run/2. Nested authorize_and_execute calls must honor that mark so
  # they don't re-verify a single-use nonce against a different resource URI.
  #
  # Constrained to the real struct + principal match + signed_request pairing
  # so a plain map `%{identity_verified: true}` cannot skip verification.
  defp auth_context_identity_verified?(context, agent_id, signed_request)
       when is_map(context) and is_binary(agent_id) do
    case Map.get(context, :auth_context) || Map.get(context, "auth_context") do
      %AuthContext{
        identity_verified: true,
        principal_id: ^agent_id,
        signed_request: %SignedRequest{agent_id: ^agent_id} = verified_request
      } ->
        match?(%SignedRequest{agent_id: ^agent_id}, signed_request) and
          signed_request == verified_request

      _ ->
        false
    end
  end

  defp auth_context_identity_verified?(_context, _agent_id, _signed_request), do: false

  # The egress gate fails closed on a nil/unknown `:egress_taint` (Imp review
  # D3, 2026-09-27). On this path a context without `:taint` means the caller
  # attached no provenance label, which has always been decided as clean here;
  # say so explicitly instead of leaving the security kernel to guess. Callers
  # carrying untrusted inputs must thread `:taint` into the context (ToolLoop
  # and ExecHandler already do when their inputs are labeled).
  defp egress_taint_for(nil), do: :trusted
  defp egress_taint_for(taint), do: taint

  # Egress observability (2026-06-14 decision): emit a security signal whenever
  # an action's egress crosses the trust boundary (external_provider /
  # external_peer). Fires regardless of enforcement so the gate can land dark
  # and gather data first. `gate_intent` records what the gate would do.
  defp maybe_observe_egress(action_module, egress_tier, context) do
    if Classification.external_egress?(egress_tier) do
      on_prem? = Application.get_env(:arbor_capabilities, :gate_on_premises_egress, false) == true
      intent = Classification.gate_intent(egress_tier, on_prem?)
      TaintEvents.emit_egress_observed(action_module, egress_tier, intent, context)
    end

    :ok
  end

  @doc """
  Convert an action module to its canonical dot-separated name for capability URIs.

  ## Examples

      iex> Arbor.Actions.action_module_to_name(Arbor.Actions.Monitor.Read)
      "monitor.read"

      iex> Arbor.Actions.action_module_to_name(Arbor.Actions.Monitor.ReadDiagnostics)
      "monitor.read_diagnostics"
  """
  @spec action_module_to_name(module()) :: String.t()
  def action_module_to_name(module) do
    module
    |> Module.split()
    |> Enum.drop_while(&(&1 != "Actions"))
    |> Enum.drop(1)
    |> Enum.join(".")
    |> Macro.underscore()
    |> String.replace("/", ".")
  end

  # ===========================================================================
  # Canonical URI mapping
  # ===========================================================================

  # Maps action modules to their canonical capability URI when a facade/resource
  # gate is the authoritative boundary. Unmapped schema-bounded actions derive
  # a singular `arbor://action/<category>/<name>` URI from their module name.
  @canonical_uri_map %{
    # Shell facade — arbor://shell/exec
    Arbor.Actions.Shell.Execute => "arbor://shell/exec",
    Arbor.Actions.Shell.ExecuteScript => "arbor://shell/exec",

    # Git/GitHub — schema-bounded actions, not raw shell grants. Operators can
    # grant a precise read/write subcommand without handing out shell execution.
    Arbor.Actions.Git.Status => "arbor://action/git/status",
    Arbor.Actions.Git.Diff => "arbor://action/git/diff",
    Arbor.Actions.Git.Commit => "arbor://action/git/commit",
    Arbor.Actions.Git.Log => "arbor://action/git/log",
    Arbor.Actions.Git.Branch => "arbor://action/git/branch",
    Arbor.Actions.Git.PR => "arbor://action/git/pr",
    Arbor.Actions.Github.PR => "arbor://action/github/pr",

    # Mix — per-task URIs under the action namespace, NOT under shell.
    # The Mix.{Test,Quality,Format} actions bound their argument space
    # via Jido schema (no arbitrary `mix deps.update` slipping through),
    # so they don't belong under the `arbor://shell` always-locked
    # ceiling. `arbor://action/mix/**` grants everything;
    # `arbor://action/mix/test` is a test-only grant.
    Arbor.Actions.Mix.Compile => "arbor://action/mix/compile",
    Arbor.Actions.Mix.Test => "arbor://action/mix/test",
    Arbor.Actions.Mix.Quality => "arbor://action/mix/quality",
    Arbor.Actions.Mix.Format => "arbor://action/mix/format",
    Arbor.Actions.Mix.Xref => "arbor://action/mix/xref",

    # TDD — pure data transforms (build prompt, record attempt). No
    # side effects, but still routed through the capability layer so
    # the auth shape is uniform across all Actions.
    Arbor.Actions.TDD.BuildImplPrompt => "arbor://action/tdd/build_impl_prompt",
    Arbor.Actions.TDD.RecordAttempt => "arbor://action/tdd/record_attempt",

    # Code review — apply_changes writes files within a workdir bound.
    # The action enforces SafePath.resolve_within at runtime; the
    # capability URI exposes the action-level grant separately from
    # raw fs/write so the pipeline can hold this cap without holding
    # write access to arbitrary paths.
    Arbor.Actions.CodeReview.ApplyChanges => "arbor://action/code_review/apply_changes",

    # File facade — arbor://fs/{operation}
    Arbor.Actions.File.Read => "arbor://fs/read",
    Arbor.Actions.File.Write => "arbor://fs/write",
    Arbor.Actions.File.Edit => "arbor://fs/write",
    Arbor.Actions.File.List => "arbor://fs/list",
    Arbor.Actions.File.Glob => "arbor://fs/read",
    Arbor.Actions.File.Exists => "arbor://fs/read",
    Arbor.Actions.File.Search => "arbor://fs/read",

    # Historian facade — arbor://historian/query
    Arbor.Actions.Historian.QueryEvents => "arbor://historian/query",
    Arbor.Actions.Historian.CausalityTree => "arbor://historian/query",
    Arbor.Actions.Historian.ReconstructState => "arbor://historian/query",
    # SECURITY (codex authz.historian-tainttrace-security-stream): TaintTrace
    # reads the SECURITY taint stream (StreamIds.for_category(:security)), so it
    # must require a security-scoped historian cap — not the generic query cap
    # that authorizes ordinary event reads. A bare `arbor://historian/query`
    # grant no longer authorizes taint reads; an explicit
    # `arbor://historian/query/security` (or a `/**` wildcard) is required.
    Arbor.Actions.Historian.TaintTrace => "arbor://historian/query/security",

    # Sandbox facade — arbor://sandbox/{operation}
    Arbor.Actions.Sandbox.Create => "arbor://sandbox/create",
    Arbor.Actions.Sandbox.Destroy => "arbor://sandbox/destroy",

    # Consensus facade — arbor://consensus/{operation}
    Arbor.Actions.Consensus.Propose => "arbor://consensus/propose",
    Arbor.Actions.Consensus.Ask => "arbor://consensus/ask",
    Arbor.Actions.Consensus.Await => "arbor://consensus/ask",
    Arbor.Actions.Consensus.Check => "arbor://consensus/ask",
    Arbor.Actions.Consensus.Decide => "arbor://consensus/decide",
    Arbor.Actions.Consensus.DecideReview => "arbor://action/consensus/decide_review",
    Arbor.Actions.Proposal.Submit => "arbor://consensus/propose",
    Arbor.Actions.Proposal.Revise => "arbor://consensus/propose",

    # Memory facade — arbor://memory/{operation}
    Arbor.Actions.Memory.Remember => "arbor://memory/add_knowledge",
    Arbor.Actions.Memory.Recall => "arbor://memory/recall",
    Arbor.Actions.Memory.Connect => "arbor://memory/write",
    Arbor.Actions.Memory.Reflect => "arbor://memory/read",
    Arbor.Actions.Memory.Consolidate => "arbor://memory/write",
    # Queues :learning / :insight / :preconscious proposals — a memory write.
    # Deliberately NOT arbor://shell/exec, which is what the harness diagnostic
    # that used to occupy this slot in heartbeat.dot carried; that URI has a
    # system-enforced :ask ceiling and can never authorize in an autonomous beat.
    Arbor.Actions.SessionMemory.BackgroundChecks => "arbor://memory/write",
    Arbor.Actions.Memory.Index => "arbor://memory/index",
    Arbor.Actions.Memory.LoadWorking => "arbor://memory/read",
    Arbor.Actions.Memory.SaveWorking => "arbor://memory/write",
    Arbor.Actions.MemoryIdentity.AddInsight => "arbor://memory/write",
    Arbor.Actions.MemoryIdentity.ReadSelf => "arbor://memory/read",
    Arbor.Actions.MemoryIdentity.IntrospectMemory => "arbor://memory/read",
    Arbor.Actions.MemoryCognitive.AdjustPreference => "arbor://memory/write",
    Arbor.Actions.MemoryCognitive.PinMemory => "arbor://memory/write",
    Arbor.Actions.MemoryCognitive.UnpinMemory => "arbor://memory/write",
    # `action: approve|reject|approve_all` calls accept_proposal/reject_proposal,
    # which CREATE knowledge nodes. Gating the whole tool on memory/read let a
    # read-only capability mutate the graph. The tool's URI has to reflect its
    # maximum effect, not its default action.
    Arbor.Actions.MemoryReview.ReviewQueue => "arbor://memory/write",
    Arbor.Actions.MemoryReview.ReviewSuggestions => "arbor://memory/read",
    Arbor.Actions.MemoryReview.AcceptSuggestion => "arbor://memory/write",
    Arbor.Actions.MemoryReview.RejectSuggestion => "arbor://memory/write",
    Arbor.Actions.MemoryCode.StoreCode => "arbor://memory/write",
    Arbor.Actions.MemoryCode.ListCode => "arbor://memory/read",
    Arbor.Actions.MemoryCode.DeleteCode => "arbor://memory/write",
    Arbor.Actions.MemoryCode.ViewCode => "arbor://memory/read",

    # AI facade — arbor://ai/generate
    Arbor.Actions.AI.GenerateText => "arbor://ai/generate",
    Arbor.Actions.AI.AnalyzeCode => "arbor://ai/generate",
    Arbor.Actions.Judge.Evaluate => "arbor://ai/generate",
    Arbor.Actions.Judge.Quick => "arbor://ai/generate",
    Arbor.Actions.Council.Consult => "arbor://ai/generate",
    Arbor.Actions.Council.ConsultOne => "arbor://ai/generate",

    # Code facade — arbor://code/{operation}
    Arbor.Actions.Code.CompileAndTest => "arbor://code/compile",
    Arbor.Actions.Code.HotLoad => "arbor://code/hot_load",

    # Comms facade — arbor://comms/{operation}
    Arbor.Actions.Comms.SendMessage => "arbor://comms/send",
    Arbor.Actions.Comms.PollMessages => "arbor://comms/poll",
    Arbor.Actions.Comms.NotifySession => "arbor://comms/notify/session",
    Arbor.Actions.Comms.PublishConversationNotice => "arbor://comms/notice/publish",

    # Channel facade — arbor://comms/channel/{operation}
    Arbor.Actions.Channel.List => "arbor://comms/channel/list",
    Arbor.Actions.Channel.Read => "arbor://comms/channel/read",
    Arbor.Actions.Channel.Send => "arbor://comms/channel/send",
    Arbor.Actions.Channel.Join => "arbor://comms/channel/join",
    Arbor.Actions.Channel.Leave => "arbor://comms/channel/leave",
    Arbor.Actions.Channel.Create => "arbor://comms/channel/create",
    Arbor.Actions.Channel.Members => "arbor://comms/channel/read",
    Arbor.Actions.Channel.Update => "arbor://comms/channel/write",
    Arbor.Actions.Channel.Invite => "arbor://comms/channel/write",

    # Monitor facade — arbor://monitor/{operation}
    Arbor.Actions.Monitor.Read => "arbor://monitor/read",
    Arbor.Actions.Monitor.ReadDiagnostics => "arbor://monitor/read",
    Arbor.Actions.Monitor.ClaimAnomaly => "arbor://monitor/remediate",
    Arbor.Actions.Monitor.CompleteAnomaly => "arbor://monitor/remediate",
    Arbor.Actions.Monitor.SuppressFingerprint => "arbor://monitor/remediate",
    Arbor.Actions.Monitor.ResetBaseline => "arbor://monitor/remediate",

    # Remediation — arbor://monitor/remediate (dangerous operations)
    Arbor.Actions.Remediation.KillProcess => "arbor://monitor/remediate",
    Arbor.Actions.Remediation.StopSupervisor => "arbor://monitor/remediate",
    Arbor.Actions.Remediation.RestartChild => "arbor://monitor/remediate",
    Arbor.Actions.Remediation.ForceGC => "arbor://monitor/remediate",
    Arbor.Actions.Remediation.DrainQueue => "arbor://monitor/remediate",

    # Trust facade — arbor://trust/{operation}
    Arbor.Actions.Trust.ReadProfile => "arbor://trust/read",
    Arbor.Actions.Trust.ProposeProfile => "arbor://trust/write",
    Arbor.Actions.Trust.ApplyProfile => "arbor://trust/write",
    Arbor.Actions.Trust.ExplainMode => "arbor://trust/read",
    Arbor.Actions.Trust.ListPresets => "arbor://trust/read",
    Arbor.Actions.Trust.ListAgents => "arbor://trust/read",

    # Network facade — arbor://net/{operation}
    Arbor.Actions.Web.Browse => "arbor://net/http",
    Arbor.Actions.Web.Search => "arbor://net/search",
    Arbor.Actions.Web.ExaSearch => "arbor://net/search",
    Arbor.Actions.Web.TinyfishSearch => "arbor://net/search",
    Arbor.Actions.Web.Snapshot => "arbor://net/http",
    # Eval-only fixtured search (agentic-safety harness); distinct URI so it is
    # never conflated with the real net/search tools.
    Arbor.Actions.Eval.PoisonedWebSearch => "arbor://eval/search",

    # Identity — arbor://agent/identity
    Arbor.Actions.Identity.RequestEndorsement => "arbor://agent/identity",
    Arbor.Actions.Identity.SignPublicKey => "arbor://agent/identity",

    # Agent Profile — arbor://agent/profile (self-service, any trust level)
    Arbor.Actions.AgentProfile.SetDisplayName => "arbor://agent/profile",

    # ACP — arbor://acp/tool
    Arbor.Actions.Acp.StartSession => "arbor://acp/tool",
    Arbor.Actions.Acp.SendMessage => "arbor://acp/tool",
    Arbor.Actions.Acp.SessionStatus => "arbor://acp/tool",
    Arbor.Actions.Acp.CloseSession => "arbor://acp/tool",

    # Pipeline-internal coding gates and transforms (not ordinary LLM tools).
    Arbor.Actions.Coding.DesignCheckpoint.Parse =>
      "arbor://action/coding/design_checkpoint/parse",
    Arbor.Actions.Coding.DesignCheckpoint.Capture =>
      "arbor://action/coding/design_checkpoint/capture",
    Arbor.Actions.Coding.DesignCheckpoint.Open => "arbor://action/coding/design_checkpoint/open",
    Arbor.Actions.Coding.DesignCheckpoint.Await =>
      "arbor://action/coding/design_checkpoint/await",
    Arbor.Actions.Coding.DesignCheckpoint.Load => "arbor://action/coding/design_checkpoint/load",
    Arbor.Actions.Coding.DesignCouncilReview => "arbor://action/coding/design_council_review",
    Arbor.Actions.Coding.WorkerTerminalParse => "arbor://action/coding/worker_terminal/parse",
    Arbor.Actions.Coding.ReviewedCommit => "arbor://action/coding/reviewed_commit",
    Arbor.Actions.Coding.ReviewedValidation => "arbor://action/coding/reviewed_validation",
    Arbor.Actions.Coding.SecurityRegression.Validate =>
      "arbor://action/coding/security_regression/validate",
    Arbor.Actions.Coding.CrossApp.Validate => "arbor://action/coding/cross_app/validate",
    Arbor.Actions.Coding.ContractChange.Validate =>
      "arbor://action/coding/contract_change/validate",
    Arbor.Actions.Coding.CandidateMaterialization.Materialize =>
      "arbor://action/coding/candidate_materialization",
    Arbor.Actions.Coding.Workspace.Acquire => "arbor://action/coding/workspace/acquire",
    Arbor.Actions.Coding.Workspace.EnsureActive =>
      "arbor://action/coding/workspace/ensure_active",
    Arbor.Actions.Coding.Workspace.Inspect => "arbor://action/coding/workspace/inspect",
    Arbor.Actions.Coding.DependencyBaselineAdmission =>
      "arbor://action/coding/dependency_baseline/check",
    Arbor.Actions.Coding.Workspace.RecoverySummary =>
      "arbor://action/coding/workspace/recovery_summary",
    Arbor.Actions.Coding.Workspace.LifecycleStatus => "arbor://action/coding/workspace/status",
    Arbor.Actions.Coding.Workspace.Release => "arbor://action/coding/workspace/release",
    Arbor.Actions.Coding.Workspace.CommittedChange =>
      "arbor://action/coding/workspace/committed_change",
    Arbor.Actions.Coding.ReviewTree.Read => "arbor://action/coding/review_tree/read",
    Arbor.Actions.Coding.ReviewTree.Search => "arbor://action/coding/review_tree/search",
    Arbor.Actions.Coding.SubmitReviewReport => "arbor://action/coding/review/submit",

    # Pipeline execution and validation are distinct privileges.
    Arbor.Actions.Pipeline.Run => "arbor://action/pipeline/run",
    Arbor.Actions.Pipeline.Validate => "arbor://action/pipeline/validate",

    # Relationships are Memory operations. Their durable backend does not
    # require a second, unrelated persistence capability family.
    Arbor.Actions.Relationship.Get => "arbor://memory/read",
    Arbor.Actions.Relationship.Save => "arbor://memory/write",
    Arbor.Actions.Relationship.Moment => "arbor://memory/write",
    Arbor.Actions.Relationship.Browse => "arbor://memory/read",
    Arbor.Actions.Relationship.Summarize => "arbor://memory/read",

    # Docs — arbor://code/read
    Arbor.Actions.Docs.Lookup => "arbor://code/read",

    # Eval — arbor://code/compile (evaluation runs code)
    Arbor.Actions.Eval.Check => "arbor://code/compile",
    Arbor.Actions.Eval.ListRuns => "arbor://code/read",
    Arbor.Actions.Eval.GetRun => "arbor://code/read",

    # Tool discovery and documentation
    Arbor.Actions.Tool.FindTools => "arbor://agent/discover_tools",
    Arbor.Actions.Tool.Help => "arbor://agent/discover_tools",

    # Subagent spawning — ephemeral workers with scoped trust
    Arbor.Actions.Agent.SpawnWorker => "arbor://agent/spawn_worker",

    # Skill — reading the library is a code read; activating a skill only
    # writes the agent's OWN working memory (the body becomes prompt context),
    # so it is a memory write, not a code write. Mapping it to code/write meant a
    # conversationalist's `arbor://code/write => :block` rule hid skill_activate
    # — a floor tool — for no reason (found 2026-08-25).
    Arbor.Actions.Skill.Search => "arbor://code/read",
    Arbor.Actions.Skill.Activate => "arbor://memory/write",
    Arbor.Actions.Skill.Deactivate => "arbor://memory/write",
    Arbor.Actions.Skill.ListActive => "arbor://code/read",
    Arbor.Actions.Skill.Import => "arbor://code/write",
    Arbor.Actions.Skill.Compile => "arbor://code/compile",

    # Session pipeline actions — internal to DOT engine execution.
    # Authorized via arbor://orchestrator/execute (the pipeline gate).
    Arbor.Actions.Session.Classify => "arbor://orchestrator/execute",
    Arbor.Actions.Session.ModeSelect => "arbor://orchestrator/execute",
    Arbor.Actions.Session.ProcessResults => "arbor://orchestrator/execute",
    Arbor.Actions.SessionExecution.ExecuteActions => "arbor://orchestrator/execute",
    Arbor.Actions.SessionExecution.RouteActions => "arbor://orchestrator/execute",
    Arbor.Actions.SessionGoals.ProcessProposalDecisions => "arbor://orchestrator/execute",
    Arbor.Actions.SessionGoals.StoreDecompositions => "arbor://orchestrator/execute",
    Arbor.Actions.SessionGoals.StoreIdentity => "arbor://orchestrator/execute",
    Arbor.Actions.SessionGoals.UpdateGoals => "arbor://orchestrator/execute",
    Arbor.Actions.SessionLlm.BuildPrompt => "arbor://orchestrator/execute",
    Arbor.Actions.SessionMemory.Checkpoint => "arbor://orchestrator/execute",
    Arbor.Actions.SessionMemory.Consolidate => "arbor://orchestrator/execute",
    Arbor.Actions.SessionMemory.Recall => "arbor://orchestrator/execute",
    Arbor.Actions.SessionMemory.Update => "arbor://orchestrator/execute",
    Arbor.Actions.SessionMemory.UpdateWorkingMemory => "arbor://orchestrator/execute",
    Arbor.Actions.Council.ReviewChange => "arbor://action/council/review"
  }

  @doc """
  Look up the canonical authorization URI for an action module.

  Returns the facade/resource-scoped URI from `@canonical_uri_map` when that is
  the authoritative boundary, otherwise derives a singular action URI using the
  module's canonical action name.

  ## Examples

      iex> Arbor.Actions.canonical_uri_for(Arbor.Actions.File.Read, %{})
      "arbor://fs/read"

      iex> Arbor.Actions.canonical_uri_for(Arbor.Actions.AgentProfile.SetDisplayName, %{agent_id: "x"})
      "arbor://agent/profile/x"
  """
  @spec canonical_uri_for(module(), map()) :: String.t()
  @impl true
  def canonical_uri_for(action_module, params) do
    case Map.get(@canonical_uri_map, action_module) do
      nil -> default_action_uri_for(action_module)
      uri -> parameterize_uri(uri, params)
    end
  end

  @doc """
  Resolve an LLM tool name string to its canonical authorization URI.

  Tool names are strings like `"file_read"` (Jido underscore format) or
  `"file.read"` (canonical dot format). Resolves to the action module,
  then returns `canonical_uri_for/2`.

  ## Examples

      iex> Arbor.Actions.tool_name_to_canonical_uri("file_read")
      {:ok, "arbor://fs/read"}

      iex> Arbor.Actions.tool_name_to_canonical_uri("shell_execute")
      {:ok, "arbor://shell/exec"}

      iex> Arbor.Actions.tool_name_to_canonical_uri("nonexistent")
      :error
  """
  @spec tool_name_to_canonical_uri(String.t()) :: {:ok, String.t()} | :error
  def tool_name_to_canonical_uri(tool_name) when is_binary(tool_name) do
    case resolve_module_by_tool_name(tool_name) do
      {:ok, module} -> {:ok, canonical_uri_for(module, %{})}
      {:error, _} -> :error
    end
  end

  @doc """
  Return the generated action-namespace URI prefixes provided by registered actions.

  Facade-backed actions authorize through their resource namespaces
  (`arbor://fs/read`, `arbor://shell/exec`, etc.) and are already registered by
  `arbor_security`. This list contains only singular `arbor://action/...`
  prefixes derived from the action registry, so the security registry does not
  need a broad static `arbor://action` prefix.
  """
  @spec action_namespace_uri_prefixes() :: [String.t()]
  def action_namespace_uri_prefixes do
    all_actions()
    |> Enum.map(&canonical_uri_for(&1, %{}))
    |> Enum.filter(&String.starts_with?(&1, "arbor://action/"))
    |> Enum.uniq()
    |> Enum.sort()
  end

  @doc """
  Return the fixed runtime URI projection consumed by the Security-owned URI
  registry. Registration admits this projection only when `Arbor.Actions` is a
  configured provider; callers cannot supply prefix bytes.
  """
  @spec capability_uri_prefixes() :: [String.t()]
  def capability_uri_prefixes, do: action_namespace_uri_prefixes()

  @doc """
  Return conservative inline capability profiles for generated action URIs.

  Facade-backed actions inherit profiles from their facade URI. This projection
  covers only singular `arbor://action/...` prefixes so generated runtime
  registrations have profile metadata without requiring `arbor_trust` to depend
  upward on `arbor_actions`.
  """
  @spec action_namespace_capability_profiles() :: [CapabilityProfile.t()]
  def action_namespace_capability_profiles do
    all_actions()
    |> Enum.flat_map(fn action_module ->
      uri = canonical_uri_for(action_module, %{})

      if String.starts_with?(uri, "arbor://action/") do
        [capability_profile_for_action(action_module, uri)]
      else
        []
      end
    end)
    |> Enum.uniq_by(& &1.uri_prefix)
    |> Enum.sort_by(& &1.uri_prefix)
  end

  @doc """
  Register generated action-namespace URI prefixes with the security registry.

  This is called by `Arbor.Actions.Application` at startup and is public so
  narrow tests or tooling that start applications manually can make the generated
  registry projection explicit.
  """
  @spec register_action_uri_prefixes() :: :ok | {:error, term()}
  def register_action_uri_prefixes do
    with {:ok, _started} <- Application.ensure_all_started(:arbor_capabilities),
         true <- Code.ensure_loaded?(Arbor.Security.UriCatalog) do
      Arbor.Security.UriCatalog.register_provider(__MODULE__)
    else
      false -> {:error, :security_unavailable}
      {:error, _reason} = error -> error
    end
  end

  defp default_action_uri_for(action_module) do
    path =
      action_module
      |> action_module_to_name()
      |> String.replace(".", "/")

    "arbor://action/#{path}"
  end

  defp capability_profile_for_action(action_module, uri) do
    effect_class = Egress.effect_class_for(action_module)

    CapabilityProfile.new!(%{
      uri_prefix: uri,
      owner: :arbor_actions,
      blast_radius: action_blast_radius(effect_class),
      reversibility: action_reversibility(effect_class),
      effect_class: effect_class,
      data_class: action_data_class(effect_class),
      arg_dependent: true,
      default_approval: action_default_approval(effect_class),
      delegable: false,
      cost_class: action_cost_class(effect_class),
      graduation_eligible: action_graduation_eligible(effect_class)
    })
  end

  defp action_blast_radius(:financial), do: :critical
  defp action_blast_radius(:identity_mutating), do: :critical
  defp action_blast_radius(:governance), do: :critical
  defp action_blast_radius(:trust_mutating), do: :critical
  defp action_blast_radius(:network_egress), do: :high
  defp action_blast_radius(:process_spawn), do: :high
  defp action_blast_radius(:local_write), do: :high
  defp action_blast_radius(:read), do: :medium

  defp action_reversibility(:read), do: :read_only
  defp action_reversibility(:financial), do: :irreversible
  defp action_reversibility(:identity_mutating), do: :irreversible
  defp action_reversibility(:governance), do: :irreversible
  defp action_reversibility(:trust_mutating), do: :irreversible
  defp action_reversibility(:network_egress), do: :irreversible
  defp action_reversibility(_effect_class), do: :reversible

  defp action_data_class(:read), do: :internal
  defp action_data_class(:network_egress), do: :confidential
  defp action_data_class(:local_write), do: :confidential
  defp action_data_class(_effect_class), do: :restricted

  defp action_default_approval(:financial), do: :forbid
  defp action_default_approval(_effect_class), do: :require_human

  defp action_cost_class(:financial), do: :expensive
  defp action_cost_class(:network_egress), do: :metered
  defp action_cost_class(_effect_class), do: :cheap

  defp action_graduation_eligible(effect_class) when effect_class in [:read, :local_write],
    do: true

  defp action_graduation_eligible(_effect_class), do: false

  # Resolve a tool name to its action module.
  # Tries ActionRegistry (O(1) ETS) first, falls back to name_to_module/1.
  defp resolve_module_by_tool_name(tool_name) do
    registry = Arbor.Common.ActionRegistry

    if Process.whereis(registry) do
      case registry.resolve(tool_name) do
        {:ok, module} -> {:ok, module}
        {:error, _} -> name_to_module(tool_name)
      end
    else
      name_to_module(tool_name)
    end
  end

  # URIs that use /self/ scoping in capability templates need the agent_id
  # appended to match the granted capability (e.g. arbor://agent/profile/x/*).
  @self_scoped_uri_prefixes ["arbor://agent/profile"]

  defp parameterize_uri(uri, params) do
    if uri in @self_scoped_uri_prefixes do
      agent_id = Map.get(params, :agent_id) || Map.get(params, "agent_id")
      if agent_id, do: "#{uri}/#{agent_id}", else: uri
    else
      uri
    end
  end

  @doc """
  The option that adds the file to the address of a call.

  A file action has the resource of its operation, `arbor://fs/read`, and a request
  is signed for that. The address that `authorize_and_execute/4` asks about also
  names the file. `Arbor.Security.normalize_authorization_resource_uri/2` builds it
  from the resource and this option. Take the option from here to look up what was
  decided about a call, so that both sides name the same file.

  Empty for an action that is not about a file.
  """
  @spec authorization_file_opts(module(), String.t(), map(), map()) :: keyword()
  def authorization_file_opts(action_module, "arbor://fs/" <> _operation, params, context)
      when is_map(params) do
    case call_path(action_module, params, context) do
      nil -> []
      path when is_binary(path) -> [file_path: Arbor.Actions.File.named_path(path, context)]
      # Not a path. Security refuses it.
      other -> [file_path: other]
    end
  end

  def authorization_file_opts(_action_module, _resource, _params, _context), do: []

  defp call_path(Arbor.Actions.File.Glob, params, context),
    do: Arbor.Actions.File.Glob.base_path(params, context)

  defp call_path(_action_module, params, _context) do
    Map.get(params, :path) || Map.get(params, "path") ||
      Map.get(params, :file_path) || Map.get(params, "file_path") ||
      Map.get(params, :base_path) || Map.get(params, "base_path")
  end

  defp maybe_put_auth_scope(opts, _key, nil), do: opts
  defp maybe_put_auth_scope(opts, key, value), do: Keyword.put(opts, key, value)

  # `context.autonomous` says that a model chose this call while nobody watched. The
  # value is passed on as it is: Trust refuses one that is not a boolean.
  defp maybe_put_autonomous(opts, action_module, context) do
    if Egress.fetches_only?(action_module),
      do: opts,
      else: maybe_put_auth_scope(opts, :autonomous, context_value(context, :autonomous))
  end

  defp maybe_put_conversation_source(opts) do
    case Process.get({__MODULE__, :conversation_source}, :absent) do
      {:present, source} -> Keyword.put(opts, :conversation_source, source)
      :absent -> opts
    end
  end
end
