defmodule Arbor.Common.HomeCredentialPaths do
  @moduledoc """
  Credential files and directories that common tools keep in a home directory.

  The list is kept in one place for guards to share. `Arbor.Security` builds its
  blocking file reflexes from it.

  This is data only. A path is spelled with a leading `~/`; whoever uses the list
  expands that and decides how to compare paths.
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
    %{id: "gnupg", path: "~/.gnupg", kind: :directory}
  ]

  @doc "All protected paths, each with a stable unique `id`."
  @spec entries() :: [entry()]
  def entries, do: @entries
end
