defmodule Arbor.Gateway.MCP.CapabilityName do
  @moduledoc """
  Decides whether a name chosen outside Arbor may appear in an `arbor://mcp/...`
  capability URI.

  External MCP servers choose their tool and resource names. A name may stand in
  a capability URI only as exactly one segment. Any other name would decide which
  grants the URI matches: `public/x` falls under a grant for `public/**`, `*` is a
  pattern, and an empty name leaves the URI of the parent. There is no capability
  URI for such a name, so nothing can grant access to it.
  """

  alias Arbor.Contracts.Security.CapabilityUri

  @doc """
  True when the capability URI parser reads `name` back as one plain segment.

      iex> Arbor.Gateway.MCP.CapabilityName.segment?("config.json")
      true

      iex> Arbor.Gateway.MCP.CapabilityName.segment?("../config.json")
      false
  """
  @spec segment?(term()) :: boolean()
  def segment?(name) when is_binary(name) and name not in [".", ".."] do
    case CapabilityUri.parse("arbor://mcp/server/" <> name) do
      {:ok, %CapabilityUri{segments: ["mcp", "server", ^name], wildcard: :none}} -> true
      _ -> false
    end
  end

  def segment?(_name), do: false
end
