defmodule Arbor.Gateway do
  @moduledoc """
  Arbor Gateway — HTTP entry point and MCP integration hub.

  Provides:
  - **MCP Server**: Exposes Arbor actions as MCP tools (via `/mcp` endpoint)
  - **MCP Client**: Connects to external MCP servers, exposing their tools to agents
  - **Dev tools**: Runtime evaluation, recompile, system info (dev only)
  - **Health**: Liveness checks

  The HTTP `/api/bridge/authorize_tool` PreToolUse side door was removed.
  Harness tool authorization is the signed-MCP / ACP path.

  ## Architecture

  ```
  HTTP Request
       ↓
  Arbor.Gateway.Router
       ├── /health                      → liveness check
       ├── /mcp                         → MCP server (ExMCP.HttpPlug)
       └── /api/dev/*                   → development tools

  MCP Client Infrastructure
       ↓
  ClientSupervisor
       └── ClientConnection (per owner and external MCP server)
            ├── ExMCP.Client (transport: stdio/http/sse/beam)
            └── ToolBridge (MCP tools → Arbor capabilities)
  ```

  ## MCP Client Usage

      # Connect to an external MCP server
      {:ok, pid} = Arbor.Gateway.connect_mcp_server("filesystem", %{
        transport: :stdio,
        command: ["npx", "-y", "@modelcontextprotocol/server-filesystem@2.5.0", "/workspace"]
      })

      # List tools from all connected servers
      tools = Arbor.Gateway.list_mcp_tools()

      # Call a specific tool (capability-checked for the calling agent)
      {:ok, result} = Arbor.Gateway.call_mcp_tool("filesystem", "list_directory", %{
        "path" => "/workspace"
      }, agent_id: agent_id)

  ## Configuration

      config :arbor_gateway,
        port: 4000,
        mcp_workspace: "~/.arbor/workspace"
  """

  alias Arbor.Gateway.Bridge.ClaudeSession
  alias Arbor.Gateway.MCP.AgentEndpoint
  alias Arbor.Gateway.MCP.ClientConnection
  alias Arbor.Gateway.MCP.ClientSupervisor
  alias Arbor.Gateway.MCP.EndpointRegistry
  alias Arbor.Gateway.MCP.ResourceBridge
  alias Arbor.Gateway.MCP.ToolBridge

  # -- Bridge --

  @doc """
  Authorize a tool call from a Claude Code session.

  ## Returns

  - `{:ok, :authorized}` — tool is allowed
  - `{:ok, :authorized, updated_input}` — tool is allowed with modified parameters
  - `{:error, :unauthorized, reason}` — tool is blocked
  """
  defdelegate authorize(session_id, tool_name, tool_input, cwd),
    to: ClaudeSession,
    as: :authorize_tool

  @doc """
  Ensure a Claude session is registered as an Arbor agent.

  Sessions are automatically registered on first tool call, but this can be
  called explicitly to pre-register a session.
  """
  defdelegate register_session(session_id, cwd), to: ClaudeSession, as: :ensure_registered

  @doc """
  Get the Arbor agent ID for a Claude session.
  """
  defdelegate agent_id(session_id), to: ClaudeSession, as: :to_agent_id

  # -- MCP Client --

  @doc """
  Connect to an external MCP server.

  Starts a supervised connection that automatically discovers available tools.

  The connection belongs to the agent in `:agent_id` and serves only that agent.
  Without `:agent_id` it belongs to the operator and serves every agent that has
  the capability and no connection of its own with this server name. Each owner
  has at most one connection per server name; another one is refused with
  `{:error, :already_connected}`.

  ## Config

  - `:transport` — `:stdio`, `:http`, `:sse`, or `:beam` (required)
  - `:command` — command for stdio transport
  - `:url` — URL for HTTP/SSE transport
  - `:env` — environment variables for stdio transport. A variable that makes the
    command run other code, such as `NODE_OPTIONS`, is refused with
    `{:error, {:forbidden_mcp_env, message}}`, for the operator too
  - `:agent_id` — owning agent ID. An agent-bound connection requires that
    agent to hold the exact approval capability for this config
    (`Arbor.Security.McpServerApproval.resource_uri/2`, granted by
    `Arbor.Agent.set_mcp_config/3`); otherwise `{:error, :mcp_server_not_approved}`.
    That call also requires an exact version for a package that the command
    fetches. This function does not check versions.
    Operator connections without `:agent_id` are not gated here.
  """
  @spec connect_mcp_server(String.t(), map()) :: {:ok, pid()} | {:error, term()}
  def connect_mcp_server(server_name, config) do
    with {:ok, owner} <- authorize_mcp_server_connect(server_name, config) do
      # The owner that was checked is the one that is recorded: a connection
      # without an owner serves every agent.
      ClientSupervisor.start_connection(server_name, Map.put(config, :agent_id, owner))
    end
  end

  @doc """
  Disconnect from an external MCP server.

  Stops the operator's connection or, with `:agent_id`, the connection that this
  agent owns. Connections that others have with the same server name keep running.
  """
  @spec disconnect_mcp_server(String.t(), keyword()) :: :ok | {:error, :not_found}
  def disconnect_mcp_server(server_name, opts \\ []) do
    ClientSupervisor.stop_connection(server_name, Keyword.get(opts, :agent_id))
  end

  @doc """
  List all active MCP server connections with their status.

  Returns `[{server_name, pid, connection_status}]`.
  """
  @spec list_mcp_connections() :: [{String.t(), pid(), atom()}]
  def list_mcp_connections do
    ClientSupervisor.list_connections()
  end

  @doc """
  List tools from connected MCP servers in Arbor-compatible format.

  When `server_name` is given, returns tools from that server only.
  Otherwise returns tools from all connected servers.
  """
  @spec list_mcp_tools(String.t() | nil) :: [map()]
  def list_mcp_tools(server_name \\ nil)

  def list_mcp_tools(nil) do
    ClientSupervisor.list_connections()
    |> Enum.flat_map(fn
      {name, pid, :connected} ->
        case ClientConnection.list_tools(pid) do
          {:ok, tools} -> ToolBridge.to_arbor_tools(name, tools)
          _ -> []
        end

      # A disconnected/unhealthy server (e.g. retrying with backoff) must not
      # take down the listing for every other server (Imp review D7).
      _not_connected ->
        []
    end)
  end

  def list_mcp_tools(server_name) do
    case any_connection(server_name) do
      {:ok, pid} ->
        case ClientConnection.list_tools(pid) do
          {:ok, tools} -> ToolBridge.to_arbor_tools(server_name, tools)
          _ -> []
        end

      :error ->
        []
    end
  end

  @doc """
  Call a tool on a connected MCP server.

  The call goes to the agent's own connection with this server name or, if it has
  none, to the operator's. It never goes to another agent's connection.

  The result is wrapped with taint metadata (`:untrusted` level) since
  it originates from an external process.

  ## Options

  - `:timeout` — call timeout in ms (default: 30_000)
  - `:agent_id` — the agent whose capability and trust rules are checked
    (required). There is no option that skips the check.
  - `:auth_context` — the verified `Arbor.Contracts.Security.AuthContext` of the
    request that the call came with. Without it the call is refused wherever the
    `:identity_verification` of `:arbor_capabilities` is on, as in production.
  - `:approved_invocation` — the receipt for a call that a person approved. It opens
    that call once, with exactly the approved arguments.

  ## Pending approval

  `{:ok, :pending_approval, request_id}` means that the tool was not called. The trust
  rules of the agent, or its capability, want a person to approve the call first.
  Nothing calls the tool when the answer comes: the caller has to call again with the
  receipt for it. Without the receipt that call asks again.

  An operator's trust rule `arbor://mcp/<server>` decides for the whole server: `:allow`
  lets every tool pass that the agent holds a capability for, `:block` none.

  ## Errors

  - `{:error, :missing_agent_id}` — no agent id.
  - `{:error, :unauthorized, reason}` — the agent lacks the tool capability, or its
    trust rules block the call.
  - `{:error, {:not_connected, server_name}}` — no connection to the server
    serves this agent.
  - `{:error, {:outside_content_not_recorded, reason}}` — Arbor could not store that
    the agent gets something from outside (`Arbor.Trust.note_outside_content/1`). The
    tool was not called.
  - `{:error, %Arbor.Contracts.Tool.CallFailure{}}` — the call reached the
    connection and failed; `outcome` says whether it may have taken effect
    (see `Arbor.Gateway.MCP.ClientConnection.call_tool/4`).
  """
  @spec call_mcp_tool(String.t(), String.t(), map(), keyword()) ::
          {:ok, map()}
          | {:ok, :pending_approval, String.t()}
          | {:error,
             :missing_agent_id
             | {:not_connected, String.t()}
             | {:outside_content_not_recorded, term()}
             | Arbor.Contracts.Tool.CallFailure.t()}
          | {:error, :unauthorized, term()}
  def call_mcp_tool(server_name, tool_name, arguments, opts \\ []) do
    with {:ok, agent_id} <- fetch_agent_id(opts),
         :ok <- ToolBridge.authorize(agent_id, server_name, tool_name, arguments, opts),
         {:ok, pid} <- find_connection(server_name, agent_id),
         :ok <- note_outside_content(agent_id),
         {:ok, result} <- ClientConnection.call_tool(pid, tool_name, arguments, opts) do
      {:ok, ToolBridge.taint_result(result, server_name, tool_name)}
    end
  end

  # -- MCP Resources --

  @doc """
  List resources from connected MCP servers in Arbor-compatible format.

  When `server_name` is given, returns resources from that server only.
  Otherwise returns resources from all connected servers.
  """
  @spec list_mcp_resources(String.t() | nil) :: [map()]
  def list_mcp_resources(server_name \\ nil)

  def list_mcp_resources(nil) do
    ClientSupervisor.list_connections()
    |> Enum.flat_map(fn
      {name, pid, :connected} ->
        case ClientConnection.list_resources(pid) do
          {:ok, resources} -> ResourceBridge.to_arbor_resources(name, resources)
          _ -> []
        end

      # A disconnected/unhealthy server (e.g. retrying with backoff) must not
      # take down the listing for every other server (Imp review D7).
      _not_connected ->
        []
    end)
  end

  def list_mcp_resources(server_name) do
    case any_connection(server_name) do
      {:ok, pid} ->
        case ClientConnection.list_resources(pid) do
          {:ok, resources} -> ResourceBridge.to_arbor_resources(server_name, resources)
          _ -> []
        end

      :error ->
        []
    end
  end

  @doc """
  Read a resource from a connected MCP server.

  The connection is chosen as in `call_mcp_tool/4`. `resource_uri` must be a URI
  that the server advertised when it was last discovered, exactly as listed by
  `list_mcp_resources/1`. The agent needs the capability for the name advertised
  with it. The read is refused, without asking the server, when the URI is not
  advertised, when its name is ambiguous, or when no capability can cover the name
  (`capability_uri: nil` in the listing).

  The result is wrapped with taint metadata (`:untrusted` level) since
  it originates from an external process.

  ## Options

  - `:timeout` — read timeout in ms (default: 30_000)
  - `:agent_id` — the agent whose capability and trust rules are checked
    (required). There is no option that skips the check.
  - `:auth_context` — as in `call_mcp_tool/4`.
  - `:approved_invocation` — the receipt for a read that a person approved. It opens
    that read once, for exactly the approved URI.

  `{:ok, :pending_approval, request_id}` means that nothing was read, see
  `call_mcp_tool/4`.

  ## Errors

  - `{:error, :missing_agent_id}` — no agent id.
  - `{:error, {:not_connected, server_name_or_status}}` — no connection to the
    server serves this agent, or it is not connected.
  - `{:error, :unauthorized, reason}` — the read is refused.
  - `{:error, {:outside_content_not_recorded, reason}}` — as in `call_mcp_tool/4`.
  - `{:error, reason}` — the read reached the connection and failed.
  """
  @spec read_mcp_resource(String.t(), String.t(), keyword()) ::
          {:ok, map()}
          | {:ok, :pending_approval, String.t()}
          | {:error, term()}
          | {:error, :unauthorized, String.t()}
  def read_mcp_resource(server_name, resource_uri, opts \\ []) do
    arguments = %{"uri" => resource_uri}

    with {:ok, agent_id} <- fetch_agent_id(opts),
         {:ok, pid} <- find_connection(server_name, agent_id),
         {:ok, resources} <- ClientConnection.list_resources(pid),
         {:ok, resource_name} <- ResourceBridge.advertised_name(resources, resource_uri),
         :ok <- ResourceBridge.authorize(agent_id, server_name, resource_name, arguments, opts),
         :ok <- note_outside_content(agent_id),
         {:ok, contents} <- ClientConnection.read_resource(pid, resource_uri, opts) do
      {:ok, ResourceBridge.taint_contents(contents, server_name, resource_uri)}
    end
  end

  @doc """
  Get the status of a specific MCP server connection.

  For diagnosis: the name is looked up among the connections of every owner, and
  the `:agent_id` in the status says whose it is.
  """
  @spec mcp_server_status(String.t()) :: {:ok, map()} | {:error, :not_found}
  def mcp_server_status(server_name) do
    case any_connection(server_name) do
      {:ok, pid} -> ClientConnection.status(pid)
      :error -> {:error, :not_found}
    end
  end

  # -- Agent MCP Endpoints (BEAM-local agent-to-agent) --

  @doc """
  Start an MCP endpoint for an agent, exposing its actions as MCP tools.

  Other agents can then connect via ExMCP's BEAM-local transport
  for zero-serialization agent-to-agent communication.

  ## Options

  - `:actions` — list of action modules to expose (default: all available)
  - `:signed_request` — typed proof signed over
    `agent_endpoint_authentication_payload/1`; tool execution fails closed
    without a verified proof
  """
  @spec start_agent_endpoint(String.t(), keyword()) :: {:ok, pid()} | {:error, term()}
  def start_agent_endpoint(agent_id, opts \\ []) do
    endpoint_opts = Keyword.merge(opts, agent_id: agent_id)

    case AgentEndpoint.start_link(endpoint_opts) do
      {:ok, pid} ->
        tools = AgentEndpoint.list_tools(pid)
        EndpointRegistry.register(agent_id, pid, tools)
        {:ok, pid}

      error ->
        error
    end
  end

  @doc """
  Return the exact payload an agent must sign to authenticate an MCP endpoint.

  This function returns only the public challenge text. It does not load a key,
  sign on behalf of a scalar agent id, or grant action authority.
  """
  @spec agent_endpoint_authentication_payload(String.t()) :: String.t()
  def agent_endpoint_authentication_payload(agent_id) do
    AgentEndpoint.authentication_payload(agent_id)
  end

  @doc """
  Stop an agent's MCP endpoint.
  """
  @spec stop_agent_endpoint(String.t()) :: :ok | {:error, :not_found}
  def stop_agent_endpoint(agent_id) do
    case EndpointRegistry.lookup(agent_id) do
      {:ok, pid, _tools} ->
        EndpointRegistry.unregister(agent_id)
        GenServer.stop(pid, :normal)

      :error ->
        {:error, :not_found}
    end
  end

  @doc """
  List all active agent MCP endpoints.

  Returns `[{agent_id, endpoint_pid, tool_count}]`.
  """
  @spec list_agent_endpoints() :: [{String.t(), pid(), integer()}]
  def list_agent_endpoints do
    EndpointRegistry.list()
  end

  @doc """
  Connect to another agent's MCP endpoint as a client.

  Uses ExMCP's BEAM-local transport for zero-serialization
  communication. Returns an `ExMCP.Client` pid that can be used with
  `ExMCP.Client.call_tool/3`, `ExMCP.Client.list_tools/1`, etc.
  """
  @spec connect_to_agent(String.t(), keyword()) :: {:ok, pid()} | {:error, term()}
  def connect_to_agent(target_agent_id, _opts \\ []) do
    case EndpointRegistry.lookup(target_agent_id) do
      {:ok, endpoint_pid, _tools} ->
        ExMCP.Client.start_link(
          transport: :beam,
          server: endpoint_pid,
          protocol_mode: :legacy_only
        )

      :error ->
        {:error, {:agent_endpoint_not_found, target_agent_id}}
    end
  end

  # -- Private helpers --

  # Imp review D7 (2026-09-28): an agent-bound connection spawns the configured
  # command or dials the configured URL as that agent, so it needs the
  # operator's exact approval of this config. Before this, any mcp_servers entry
  # in profile metadata was connected unchecked on the agent's next start. The
  # check uses the kernel Security.authorize (no trust JIT-minting), so only an
  # explicit grant approves. A crash while checking denies.
  defp authorize_mcp_server_connect(server_name, config) do
    case Map.get(config, :agent_id) || Map.get(config, "agent_id") do
      nil ->
        {:ok, nil}

      agent_id when is_binary(agent_id) and agent_id != "" ->
        with {:ok, uri} <- Arbor.Security.McpServerApproval.resource_uri(server_name, config),
             {:ok, :authorized} <-
               Arbor.Security.authorize(agent_id, uri, :execute, verify_identity: false) do
          {:ok, agent_id}
        else
          _denied -> {:error, :mcp_server_not_approved}
        end

      _malformed ->
        {:error, :mcp_server_not_approved}
    end
  rescue
    _ -> {:error, :mcp_server_not_approved}
  catch
    _, _ -> {:error, :mcp_server_not_approved}
  end

  # FAIL CLOSED (Imp review D2, 2026-09-27): a missing or blank `:agent_id` is a
  # denial, never an implicit skip. The old `nil -> :ok` clause let any caller
  # that dropped the option reach an external MCP server with no authorization.
  defp fetch_agent_id(opts) do
    case Keyword.get(opts, :agent_id) do
      agent_id when is_binary(agent_id) and agent_id != "" -> {:ok, agent_id}
      _missing -> {:error, :missing_agent_id}
    end
  end

  defp find_connection(server_name, agent_id) do
    case ClientSupervisor.find_connection(server_name, agent_id) do
      {:ok, pid} -> {:ok, pid}
      :error -> {:error, {:not_connected, server_name}}
    end
  end

  # What a server answers can carry instructions. Trust asks before the riskier actions
  # of an agent that nobody watches once the agent has read something like that.
  defp note_outside_content(agent_id) do
    with {:error, reason} <- Arbor.Trust.note_outside_content(agent_id),
         do: {:error, {:outside_content_not_recorded, reason}}
  end

  # For listings and diagnosis only: ignores who owns the connection.
  defp any_connection(server_name) do
    Enum.find_value(ClientSupervisor.list_connections(), :error, fn
      {^server_name, pid, _status} -> {:ok, pid}
      _other -> nil
    end)
  end
end
