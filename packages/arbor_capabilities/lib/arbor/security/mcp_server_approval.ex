defmodule Arbor.Security.McpServerApproval do
  @moduledoc """
  Exact capability resource for an approved MCP server connection.

  A host grants a capability for `resource_uri/2` and requires that same
  resource before connecting on a principal's behalf. Changes to the server
  name or normalized launch and endpoint fields produce a different URI.
  Bookkeeping fields do not affect it. These pure operations neither grant
  nor authorize a connection.

  The URI covers what a config says, not whether it is wise to approve. Call
  `admit/1` before the grant.
  """

  alias Arbor.Security.{McpServerAdmissionCore, McpServerApprovalCore}

  @doc "Derives the approval URI bound to a server name and normalized connection projection."
  @spec resource_uri(String.t(), map()) ::
          {:ok, String.t()} | {:error, :invalid_mcp_server}
  defdelegate resource_uri(name, config), to: McpServerApprovalCore

  @doc "Returns the registered prefix shared by all MCP server approval URIs."
  @spec prefix() :: String.t()
  defdelegate prefix(), to: McpServerApprovalCore

  @doc """
  Checks that a server config may be approved. Call it before the grant.

  A command that runs a package from npm or PyPI (`npx`, `npm exec`, `pnpm dlx`,
  `yarn dlx`, `bunx`, `uvx`, `pipx run`) must name an exact version of every
  package: `server@1.2.3`, or `server==1.2.3` for PyPI. Without one, each start
  runs whatever the registry serves then. Archived `@modelcontextprotocol`
  servers are refused at any version. The environment must pass `admit_env/1`.
  The message says what to write instead.

  This is a guard against copied examples, not against a hostile operator. It
  admits `sh -c "npx ..."`, a wrapper script and a container image without a
  version tag. `Arbor.Security.McpServerAdmissionCore` lists the limits.
  """
  @spec admit(map()) ::
          :ok
          | {:error,
             :invalid_mcp_server
             | {:unpinned_mcp_package | :archived_mcp_package | :forbidden_mcp_env, String.t()}}
  defdelegate admit(config), to: McpServerAdmissionCore

  @doc """
  Checks the names in a server's environment. Call it before each start of a server.

  Refuses variables that make the command run other code: `LD_*`, `DYLD_*`,
  `NODE_OPTIONS`, `PYTHONPATH`, `BASH_ENV`, `GIT_SSH_COMMAND`, `npm_config_package`
  and similar ones, in upper or lower case. `PATH` is admitted, because a server
  may need it to find its interpreter. `env` is a map or the list of an ACP
  `mcpServers` entry. The message names the variable and never its value.

  `admit/1` includes this check. An approval can be older than the check, so the
  code that starts the server repeats it.
  """
  @spec admit_env(map() | [map() | {String.t(), String.t()}] | nil) ::
          :ok | {:error, {:forbidden_mcp_env, String.t()}}
  defdelegate admit_env(env), to: McpServerAdmissionCore
end
