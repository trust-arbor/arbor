defmodule Arbor.Gateway.MCP.ResourceBridge do
  @moduledoc """
  Bridges MCP server resources into Arbor's capability-based system.

  Converts MCP resource definitions to Arbor-compatible format and decides whether an
  agent may read a resource.

  ## Capability URIs

  Each MCP resource is mapped to a capability URI:

      arbor://mcp/<server-name>/resource/<resource-name>

  For example, connecting a filesystem MCP server named "fs" that exposes
  a `config.json` resource produces:

      arbor://mcp/fs/resource/config.json

  The server chooses the name, so it has to be exactly one URI segment (see
  `Arbor.Gateway.MCP.CapabilityName`) and has to identify one advertised URI
  (`advertised_name/2`). A resource whose name does neither cannot be read.

  ## Taint

  All MCP resource contents are tagged as `:untrusted` with `:external` source,
  since they come from outside the Arbor security boundary.
  """

  alias Arbor.Gateway.MCP.{Authorization, CapabilityName, ExternalText}

  @doc """
  Convert an MCP resource definition to an Arbor-compatible resource map.

  `:capability_uri` is `nil` for a name that no capability can cover. The
  description becomes one bounded line; the name and URI stay as they came.
  """
  @spec to_arbor_resource(String.t(), map()) :: map()
  def to_arbor_resource(server_name, %{"uri" => uri, "name" => name} = resource) do
    %{
      uri: uri,
      name: name,
      description: ExternalText.line(Map.get(resource, "description")),
      mime_type: Map.get(resource, "mimeType", ""),
      source: :mcp,
      server_name: server_name,
      capability_uri: capability_uri(server_name, name)
    }
  end

  @doc """
  Convert all resources from an MCP server to Arbor-compatible format.
  """
  @spec to_arbor_resources(String.t(), [map()]) :: [map()]
  def to_arbor_resources(server_name, resources) when is_list(resources) do
    Enum.map(resources, &to_arbor_resource(server_name, &1))
  end

  @doc """
  Build the capability URI for an MCP resource.

  Returns `nil` when a name is not exactly one URI segment.

      iex> ResourceBridge.capability_uri("fs", "config.json")
      "arbor://mcp/fs/resource/config.json"

      iex> ResourceBridge.capability_uri("fs", "dir/config.json")
      nil
  """
  @spec capability_uri(String.t(), String.t()) :: String.t() | nil
  def capability_uri(server_name, resource_name) do
    if CapabilityName.segment?(server_name) and CapabilityName.segment?(resource_name),
      do: "arbor://mcp/#{server_name}/resource/#{resource_name}"
  end

  @doc """
  The name under which the server advertises `uri`, for `authorize/5`.

  A capability covers a resource name but a read is made by URI, so the listing
  has to pair the two one to one: `uri` matches an advertised URI exactly, under
  one name, and no other advertised URI has that name. Anything else is refused.
  """
  @spec advertised_name([map()], String.t()) ::
          {:ok, String.t()} | {:error, :unauthorized, String.t()}
  def advertised_name(resources, uri) when is_list(resources) and is_binary(uri) do
    names = for %{"uri" => ^uri, "name" => name} <- resources, uniq: true, do: name
    uris = for %{"uri" => u, "name" => name} <- resources, name in names, uniq: true, do: u

    case {names, uris} do
      {[name], [^uri]} ->
        {:ok, name}

      {[], _} ->
        {:error, :unauthorized, "the MCP server does not advertise this resource URI"}

      _ambiguous ->
        {:error, :unauthorized, "the MCP server's name for this resource URI is ambiguous"}
    end
  end

  @doc """
  Whether an agent may read an MCP resource.

  `arguments` is what the read sends to the server, `%{"uri" => resource_uri}`. The
  agent needs the capability for the resource, and its trust profile decides whether
  the read goes ahead, waits for a person or is blocked. Only `:ok` lets it go ahead.
  Of `opts` only `:auth_context` and `:approved_invocation` count. Fails closed. See
  `Arbor.Gateway.MCP.Authorization`.
  """
  @spec authorize(String.t(), String.t(), String.t(), map(), keyword()) ::
          Authorization.decision()
  def authorize(agent_id, server_name, resource_name, arguments \\ %{}, opts \\ []) do
    read = %{
      uri: capability_uri(server_name, resource_name),
      action: :read,
      name: "mcp.#{server_name}.resource.#{resource_name}",
      target: "the resource #{inspect(resource_name)} of the MCP server #{inspect(server_name)}",
      arguments: arguments
    }

    Authorization.authorize(agent_id, read, opts)
  end

  @doc """
  Wrap MCP resource content with taint metadata.

  Resource contents are tagged as `:untrusted` since they originate from
  external processes outside the Arbor trust boundary.
  """
  @spec taint_contents(term(), String.t(), String.t()) :: map()
  def taint_contents(contents, server_name, resource_uri) do
    %{
      value: contents,
      taint: %{
        level: :untrusted,
        sensitivity: :internal,
        confidence: :plausible,
        source: "mcp:#{server_name}/resource/#{resource_uri}",
        sanitizations: 0
      }
    }
  end
end
