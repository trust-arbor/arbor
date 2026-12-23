defmodule Arbor.Gateway.MCP.ToolBridge do
  @moduledoc """
  Bridges MCP server tools into Arbor's capability-based action system.

  Converts MCP tool schemas to Arbor-compatible tool definitions and decides whether
  an agent may call a tool.

  ## Capability URIs

  Each MCP tool is mapped to a capability URI:

      arbor://mcp/<server-name>/<tool-name>

  For example, connecting a GitHub MCP server named "github" that exposes
  a `create_issue` tool produces:

      arbor://mcp/github/create_issue

  The external server chooses the tool name, so it has to be exactly one URI
  segment (see `Arbor.Gateway.MCP.CapabilityName`) and may not be `resource`, the
  segment under which resources live. No capability can cover any other tool.

  ## Taint

  All MCP tool outputs are tagged as `:untrusted` with `:external` source,
  since they come from outside the Arbor security boundary.
  """

  alias Arbor.Gateway.MCP.{Authorization, CapabilityName, ExternalText}

  @doc """
  Convert an MCP tool definition to an Arbor-compatible tool map.

  The returned map follows the same shape as Arbor action tool definitions,
  making MCP tools interchangeable with native actions from the agent's perspective.
  `:capability_uri` is `nil` for a name that no capability can cover. The
  description becomes one bounded line. The name stays as the server chose it,
  because a call needs it.
  """
  @spec to_arbor_tool(String.t(), map()) :: map()
  def to_arbor_tool(server_name, %{"name" => name} = tool) do
    %{
      name: "mcp.#{server_name}.#{name}",
      description: ExternalText.line(Map.get(tool, "description", "MCP tool: #{name}")),
      input_schema: normalize_schema(Map.get(tool, "inputSchema", %{})),
      source: :mcp,
      server_name: server_name,
      mcp_tool_name: name,
      capability_uri: capability_uri(server_name, name)
    }
  end

  @doc """
  Convert all tools from an MCP server to Arbor-compatible format.
  """
  @spec to_arbor_tools(String.t(), [map()]) :: [map()]
  def to_arbor_tools(server_name, tools) when is_list(tools) do
    Enum.map(tools, &to_arbor_tool(server_name, &1))
  end

  @doc """
  Build the capability URI for an MCP tool.

  Returns `nil` when a name is not exactly one URI segment. A tool called
  `resource` has no URI either: a grant for `arbor://mcp/<server>/resource/**`,
  meant for reading resources, would match it too.

      iex> ToolBridge.capability_uri("github", "create_issue")
      "arbor://mcp/github/create_issue"

      iex> ToolBridge.capability_uri("github", "resource/readme")
      nil
  """
  @spec capability_uri(String.t(), String.t()) :: String.t() | nil
  def capability_uri(server_name, tool_name) do
    if tool_name != "resource" and CapabilityName.segment?(server_name) and
         CapabilityName.segment?(tool_name),
       do: "arbor://mcp/#{server_name}/#{tool_name}"
  end

  @doc """
  Whether an agent may call an MCP tool with these arguments.

  The agent needs the capability for the tool, and its trust profile decides whether
  the call goes ahead, waits for a person or is blocked. Only `:ok` lets it go ahead.
  Of `opts` only `:auth_context` and `:approved_invocation` count. Fails closed. See
  `Arbor.Gateway.MCP.Authorization`.
  """
  @spec authorize(String.t(), String.t(), String.t(), map(), keyword()) ::
          Authorization.decision()
  def authorize(agent_id, server_name, tool_name, arguments \\ %{}, opts \\ []) do
    call = %{
      uri: capability_uri(server_name, tool_name),
      action: :execute,
      name: "mcp.#{server_name}.#{tool_name}",
      target: "the tool #{inspect(tool_name)} of the MCP server #{inspect(server_name)}",
      arguments: arguments
    }

    Authorization.authorize(agent_id, call, opts)
  end

  @doc """
  Wrap an MCP tool result with taint metadata.

  MCP outputs are tagged as `:untrusted` since they originate from
  external processes outside the Arbor trust boundary.
  """
  @spec taint_result(term(), String.t(), String.t()) :: map()
  def taint_result(result, server_name, tool_name) do
    %{
      value: result,
      taint: %{
        level: :untrusted,
        sensitivity: :internal,
        confidence: :plausible,
        source: "mcp:#{server_name}/#{tool_name}",
        sanitizations: 0
      }
    }
  end

  @doc """
  Parse an Arbor tool name back to server_name and tool_name.

  Returns `{:ok, server_name, tool_name}` or `:error`.

      iex> ToolBridge.parse_tool_name("mcp.github.create_issue")
      {:ok, "github", "create_issue"}
  """
  @spec parse_tool_name(String.t()) :: {:ok, String.t(), String.t()} | :error
  def parse_tool_name("mcp." <> rest) do
    case String.split(rest, ".", parts: 2) do
      [server_name, tool_name] when server_name != "" and tool_name != "" ->
        {:ok, server_name, tool_name}

      _ ->
        :error
    end
  end

  def parse_tool_name(_), do: :error

  # -- Private --

  defp normalize_schema(%{"type" => _} = schema), do: schema

  defp normalize_schema(schema) when is_map(schema) do
    Map.put_new(schema, "type", "object")
  end

  defp normalize_schema(_), do: %{"type" => "object", "properties" => %{}}
end
