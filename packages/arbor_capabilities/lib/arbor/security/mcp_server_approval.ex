defmodule Arbor.Security.McpServerApproval do
  @moduledoc """
  Exact capability resource for an approved MCP server connection.

  A host grants a capability for `resource_uri/2` and requires that same
  resource before connecting on a principal's behalf. Changes to the server
  name or normalized launch and endpoint fields produce a different URI.
  Bookkeeping fields do not affect it. These pure operations neither grant
  nor authorize a connection.
  """

  alias Arbor.Security.McpServerApprovalCore

  @doc "Derives the approval URI bound to a server name and normalized connection projection."
  @spec resource_uri(String.t(), map()) ::
          {:ok, String.t()} | {:error, :invalid_mcp_server}
  defdelegate resource_uri(name, config), to: McpServerApprovalCore

  @doc "Returns the registered prefix shared by all MCP server approval URIs."
  @spec prefix() :: String.t()
  defdelegate prefix(), to: McpServerApprovalCore
end
