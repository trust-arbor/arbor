defmodule Mix.Tasks.Arbor.Trust.GrantOwner do
  @shortdoc "Inspect or provision the trust grant owner of the running server"

  @moduledoc """
  Inspect or provision the trust grant owner of the running Arbor server.

      mix arbor.trust.grant_owner status
      mix arbor.trust.grant_owner provision --key-file ~/.arbor/operator.key

  When an agent needs a permission it does not hold, its trust profile decides
  whether Arbor refuses, asks a person or allows it. The grant owner is the
  process that hands out the permission. It never gives itself the right to do
  so. Until an operator grants that right it stays **dormant**, and Arbor refuses
  such a request without asking anybody.

  Provisioning grants the owner only its fixed mutation capability, by an exact,
  one-use request signed in this process from the operator key file. Only the
  signed proof crosses to the server, which never opens a caller-nominated path.
  The server then restarts the owner, so that it reads its provisioning again.

  The owner needs no second grant to take back what it minted when a trust
  profile is tightened, deleted or disabled: the security kernel lets a granter
  revoke its own grants.
  """

  use Mix.Task

  alias Mix.Tasks.Arbor.Helpers, as: Config

  @switches [key_file: :string]
  @usage "usage: mix arbor.trust.grant_owner status | provision --key-file PATH"

  @type command :: :status | {:provision, Path.t()}

  @typedoc "Performs one call on the Arbor server and returns its result."
  @type remote :: (module(), atom(), list() -> term())

  @impl Mix.Task
  def run(args) do
    command = parse!(args)

    Config.ensure_distribution()

    unless Config.server_running?() do
      Mix.shell().error("Arbor server is not running. Start it with: mix arbor.start")
      exit({:shutdown, 1})
    end

    execute(command, &rpc/3)
  end

  @doc false
  @spec parse!([String.t()]) :: command()
  def parse!(args) do
    case OptionParser.parse(args, strict: @switches) do
      {[], ["status"], []} -> :status
      {[key_file: path], ["provision"], []} when path != "" -> {:provision, Path.expand(path)}
      _other -> Mix.raise(@usage)
    end
  end

  @doc false
  # Everything after the checks in `run/1`. `remote` performs one call on the
  # server: `rpc/3` in production, a local call in tests.
  @spec execute(command(), remote()) :: :ok
  def execute(:status, remote), do: remote |> status() |> print_status()

  def execute({:provision, key_path}, remote) do
    case status(remote) do
      %{state: :ready} = status ->
        print_status(status)

      %{principal_id: principal_id, required_capability: resource} when is_binary(principal_id) ->
        grant!(principal_id, resource, key_path, remote)
        restart!(remote)

      status ->
        Mix.raise("grant owner identity is unavailable: #{inspect(status.reason)}")
    end
  end

  defp status(remote), do: remote.(Arbor.Trust, :capability_grant_owner_status, [])

  defp grant!(principal_id, resource, key_path, remote) do
    grant_opts = [
      principal: principal_id,
      resource: resource,
      delegation_depth: 0,
      metadata: %{source: :trust_grant_owner_operator_provisioning}
    ]

    with {:ok, capability, proof} <- prepare_grant(key_path, grant_opts),
         {:ok, _capability} <-
           remote.(Arbor.Security, :submit_signed_capability_grant, [capability, proof]) do
      Mix.shell().info("granted #{resource}")
    else
      {:error, {:read_failed, reason}} ->
        Mix.raise("cannot open operator key file #{key_path}: #{inspect(reason)}")

      {:error, reason} ->
        Mix.raise("grant owner provisioning denied: #{inspect(reason)}")
    end
  end

  # The facade reads an already-open device and never opens a path itself.
  defp prepare_grant(key_path, grant_opts) do
    case :file.open(String.to_charlist(key_path), [:read, :raw, :binary]) do
      {:ok, io_device} ->
        try do
          Arbor.Security.prepare_key_file_capability_grant(io_device, grant_opts)
        after
          :file.close(io_device)
        end

      {:error, reason} ->
        {:error, {:read_failed, reason}}
    end
  end

  defp restart!(remote) do
    case remote.(Arbor.Trust, :restart_capability_grant_owner, []) do
      {:ok, %{state: :ready} = status} ->
        print_status(status)

      {:ok, %{reason: reason}} ->
        Mix.raise(
          "the right was granted, but the grant owner is still dormant: #{inspect(reason)}"
        )

      {:error, reason} ->
        Mix.raise(
          "the right was granted, but the grant owner did not start again: #{inspect(reason)}. " <>
            "Restart Arbor with: mix arbor.restart"
        )
    end
  end

  defp print_status(status) do
    Mix.shell().info("state: #{status.state}")
    Mix.shell().info("principal_id: #{status.principal_id || "unavailable"}")
    Mix.shell().info("required_capability: #{status.required_capability}")

    if status.reason do
      Mix.shell().info("reason: #{inspect(status.reason)}")
    end

    :ok
  end

  defp rpc(module, function, args),
    do: Config.rpc!(Config.full_node_name(), module, function, args)
end
