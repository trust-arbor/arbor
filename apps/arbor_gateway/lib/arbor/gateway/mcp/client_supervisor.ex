defmodule Arbor.Gateway.MCP.ClientSupervisor do
  @moduledoc """
  Supervises MCP client connections and finds the one that serves a caller.

  Each connected MCP server runs as a supervised `ClientConnection` process.
  Connections automatically reconnect on failure via OTP supervision.

  ## Ownership

  The `:agent_id` in a connection's config is its owner. A connection without one
  belongs to the operator. Connections are registered by owner and server name:

  - Agents may each have a server called `"github"`, running with their own
    credentials.
  - An owner has at most one connection per server name. Starting a second one
    returns `{:error, :already_connected}`, whatever state the first is in.
  - `find_connection/2` returns an agent's own connection or, if it has none, the
    operator's. It never returns another agent's.

  ## Usage

      # Connect to an MCP server
      {:ok, pid} = ClientSupervisor.start_connection("github", %{
        transport: :stdio,
        command: ["npx", "-y", "@modelcontextprotocol/server-github"],
        env: %{"GITHUB_TOKEN" => token}
      })

      # List active connections
      ClientSupervisor.list_connections()

      # Stop a connection
      ClientSupervisor.stop_connection("github")
  """

  use Supervisor

  alias Arbor.Gateway.MCP.{ClientConfigCore, ClientConnection}

  @registry __MODULE__.Registry
  @connections __MODULE__.Connections

  def start_link(opts \\ []) do
    Supervisor.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @impl true
  def init(_opts) do
    children = [
      {Registry, keys: :unique, name: @registry},
      {DynamicSupervisor,
       name: @connections, strategy: :one_for_one, max_restarts: 10, max_seconds: 60}
    ]

    # A connection registers once, when it starts, so none may outlive the registry.
    Supervisor.init(children, strategy: :rest_for_one)
  end

  @doc """
  Start a supervised MCP client connection.

  Returns `{:error, :already_connected}` if the owner already has a connection
  with this server name.

  ## Options

  - `:transport` — `:stdio`, `:http`, `:sse`, or `:beam` (required)
  - `:command` — command for stdio transport (string or list)
  - `:url` — URL for HTTP/SSE transport
  - `:env` — environment variables map for stdio transport
  - `:agent_id` — owning agent ID (default: the operator owns the connection)
  - `:auto_discover` — discover tools on connect (default: true)
  """
  @spec start_connection(String.t(), map()) :: {:ok, pid()} | {:error, term()}
  def start_connection(server_name, config) when is_binary(server_name) and is_map(config) do
    # Normalize atom/string keys and reject a config that can only fail
    # (Imp review D7) before a connection process exists.
    with {:ok, config} <- ClientConfigCore.normalize(server_name, config) do
      name = registered_name(server_name, Map.get(config, :agent_id))

      spec =
        Supervisor.child_spec({ClientConnection, config},
          start: {ClientConnection, :start_link, [config, [name: name]]}
        )

      case DynamicSupervisor.start_child(@connections, spec) do
        {:error, {:already_started, _pid}} -> {:error, :already_connected}
        result -> result
      end
    end
  end

  @doc """
  Stop the connection that `owner` has for a server name.

  `owner` is an agent ID, or `nil` for the operator.
  """
  @spec stop_connection(String.t(), String.t() | nil) :: :ok | {:error, :not_found}
  def stop_connection(server_name, owner \\ nil) do
    case lookup(server_name, owner) do
      {:ok, pid} ->
        DynamicSupervisor.terminate_child(@connections, pid)

      :error ->
        {:error, :not_found}
    end
  end

  @doc "List all active connections as `{server_name, pid, status}` tuples."
  @spec list_connections() :: [{String.t(), pid(), atom()}]
  def list_connections do
    if Process.whereis(__MODULE__) == nil, do: [], else: do_list_connections()
  end

  defp do_list_connections do
    @connections
    |> DynamicSupervisor.which_children()
    |> Enum.flat_map(fn
      {_, pid, :worker, _} when is_pid(pid) ->
        try do
          case ClientConnection.status(pid) do
            {:ok, status} -> [{status.server_name, pid, status.connection_status}]
            _ -> []
          end
        catch
          :exit, _ -> []
        end

      _ ->
        []
    end)
  catch
    :exit, _ -> []
  end

  @doc """
  Find the connection that serves an agent for a server name.

  That is the agent's own connection, connected or not, or the operator's if the
  agent has none. With `nil` only the operator's connection is found.
  """
  @spec find_connection(String.t(), String.t() | nil) :: {:ok, pid()} | :error
  def find_connection(server_name, agent_id \\ nil) do
    with :error <- lookup(server_name, agent_id), do: lookup(server_name, nil)
  end

  defp lookup(server_name, owner) do
    case GenServer.whereis(registered_name(server_name, owner)) do
      nil -> :error
      pid -> {:ok, pid}
    end
  rescue
    # No registry: the supervisor is not running, so nothing is connected.
    ArgumentError -> :error
  end

  defp registered_name(server_name, owner),
    do: {:via, Registry, {@registry, {owner, server_name}}}
end
