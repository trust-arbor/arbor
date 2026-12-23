defmodule Arbor.Common.HomeCredentialPaths do
  @moduledoc """
  Credential files and directories that common tools, and Arbor itself, keep in a
  home directory.

  The list is kept in one place for guards to share. `Arbor.Security` builds its
  blocking file reflexes from it.

  This is data only. A path is spelled with a leading `~/`; whoever uses the list
  expands that and decides how to compare paths. `Arbor.Common.SafePath.fold_case/1`
  gives all spellings of a name one form.

  Arbor's own entries are the default places. A key that `:master_key_path` keeps
  elsewhere is not on the list.
  """

  use Boundary, top_level?: true, deps: [], exports: []

  @typedoc """
  A `:file` entry protects exactly that path. A `:directory` entry protects the
  directory and everything below it.
  """
  @type entry :: %{id: String.t(), path: String.t(), kind: :file | :directory}

  @entries [
    %{id: "aws_credentials", path: "~/.aws/credentials", kind: :file},
    %{id: "aws_config", path: "~/.aws/config", kind: :file},
    %{id: "ssh_config", path: "~/.ssh/config", kind: :file},
    %{id: "azure_credentials", path: "~/.azure", kind: :directory},
    %{id: "gcloud_config", path: "~/.config/gcloud", kind: :directory},
    %{id: "kube_config", path: "~/.kube/config", kind: :file},
    %{id: "docker_config", path: "~/.docker/config.json", kind: :file},
    %{id: "netrc", path: "~/.netrc", kind: :file},
    %{id: "npm_tokens", path: "~/.npmrc", kind: :file},
    %{id: "pypirc", path: "~/.pypirc", kind: :file},
    %{id: "gnupg", path: "~/.gnupg", kind: :directory},
    %{id: "codex_login", path: "~/.codex/auth.json", kind: :file},
    # The key that all stored private keys are encrypted with.
    %{id: "arbor_security", path: "~/.arbor/security", kind: :directory},
    %{id: "arbor_identity", path: "~/.arbor/identity", kind: :directory},
    %{id: "arbor_identity_key", path: "~/.arbor/identity.key", kind: :file},
    %{id: "arbor_operator_key", path: "~/.arbor/operator.key", kind: :file},
    %{id: "arbor_oauth", path: "~/.arbor/oauth", kind: :directory},
    # Of Arbor's Codex workers; usually a link to `~/.codex/auth.json`.
    %{id: "arbor_codex_login", path: "~/.arbor/codex/auth.json", kind: :file},
    %{id: "arbor_env", path: "~/.arbor/.env", kind: :file},
    # Whoever has the cookie in it can run code on the node.
    %{id: "arbor_distribution", path: "~/.arbor/distribution", kind: :directory},
    %{id: "arbor_backup_key", path: "~/.arbor/backup-key.txt", kind: :file},
    %{id: "arbor_backup_private_key", path: "~/.arbor/backup-key-private.txt", kind: :file}
  ]

  @doc "All protected paths, each with a stable unique `id`."
  @spec entries() :: [entry()]
  def entries, do: @entries
end
