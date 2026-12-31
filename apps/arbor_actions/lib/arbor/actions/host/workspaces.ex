defmodule Arbor.Actions.Host.Workspaces do
  @moduledoc "Product Workspaces operations owned by the Actions host."

  alias Arbor.Actions.Coding.Workspace
  alias Arbor.Actions.Coding.WorkspaceLeaseRegistry
  alias Arbor.Common.SafePath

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
end
