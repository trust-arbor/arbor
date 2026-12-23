defmodule Arbor.Gateway.CommittedDevKeySecurityRegressionTest do
  @moduledoc """
  Security regression: the gateway API key committed in `config/dev.exs` must
  only authenticate on a development node that is bound to loopback.

  The literal is public, so anyone who tries published keys against exposed
  gateways has it. `Arbor.Gateway.Auth` accepted whatever key was configured,
  so the literal worked under any Mix env and on any bind address, including
  wherever `ARBOR_GATEWAY_API_KEY` was set to it.

  The suite runs under `MIX_ENV=test`, which counts as not-dev, so the refusals
  are driven through `Auth`, the Router and `Application.start/2` as they are.
  What `:dev` admits is asserted on the policy function with an explicit env and
  bind address, and through `Auth` in a second VM that runs under `MIX_ENV=dev`.
  No test changes `Mix.env/0` in this VM.
  """
  # async: false: the configured key, the bind address and
  # ARBOR_GATEWAY_API_KEY are shared with every other gateway auth test.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog
  import Plug.Conn, only: [put_req_header: 3]
  import Plug.Test

  alias Arbor.Gateway.Application, as: GatewayApplication
  alias Arbor.Gateway.Auth
  alias Arbor.Gateway.CommittedDevKey
  alias Arbor.Gateway.Router

  @moduletag :fast
  @moduletag :security_regression

  @dev_key "arbor-dev-key"
  @unique_key "committed-dev-key-regression-unique-key"
  @loopback {127, 0, 0, 1}

  setup do
    previous_config =
      Map.new([:api_key, :bind_ip], &{&1, Application.fetch_env(:arbor_gateway, &1)})

    previous_env = System.get_env("ARBOR_GATEWAY_API_KEY")
    System.delete_env("ARBOR_GATEWAY_API_KEY")
    Application.put_env(:arbor_gateway, :bind_ip, @loopback)

    on_exit(fn ->
      for {key, value} <- previous_config do
        case value do
          {:ok, value} -> Application.put_env(:arbor_gateway, key, value)
          :error -> Application.delete_env(:arbor_gateway, key)
        end
      end

      if previous_env,
        do: System.put_env("ARBOR_GATEWAY_API_KEY", previous_env),
        else: System.delete_env("ARBOR_GATEWAY_API_KEY")
    end)

    :ok
  end

  describe "a request that presents the committed key" do
    test "security regression: it is not authenticated outside MIX_ENV=dev, by either header" do
      Application.put_env(:arbor_gateway, :api_key, @dev_key)

      for {header, value} <- [{"x-api-key", @dev_key}, {"authorization", "Bearer #{@dev_key}"}] do
        {conn, _log} = with_log(fn -> authenticate(header, value) end)

        assert conn.halted, "#{header}: the committed key must not authenticate under :test"
        assert conn.status == 503
      end
    end

    test "security regression: it is not authenticated when ARBOR_GATEWAY_API_KEY is set to it" do
      Application.put_env(:arbor_gateway, :api_key, @unique_key)
      System.put_env("ARBOR_GATEWAY_API_KEY", @dev_key)

      {conn, _log} = with_log(fn -> authenticate("x-api-key", @dev_key) end)

      assert conn.halted
      assert conn.status == 503
    end

    test "security regression: it does not get past the real Router pipeline" do
      Application.put_env(:arbor_gateway, :api_key, @dev_key)

      {conn, _log} = with_log(fn -> route(@dev_key) end)

      assert conn.status == 503
    end

    test "security regression: the 503 body says nothing about the node, the log has the reason" do
      Application.put_env(:arbor_gateway, :api_key, @dev_key)
      Application.put_env(:arbor_gateway, :bind_ip, {203, 0, 113, 10})

      {conn, log} = with_log(fn -> authenticate("x-api-key", @dev_key) end)

      assert conn.status == 503

      assert Jason.decode!(conn.resp_body) == %{
               "error" => "Committed development API key refused",
               "detail" => "Set a unique ARBOR_GATEWAY_API_KEY"
             }

      assert log =~ "MIX_ENV"
      assert log =~ ":test"
    end
  end

  describe "gateway boot" do
    test "security regression: Application.start/2 refuses the committed key outside MIX_ENV=dev" do
      supervisor = Process.whereis(Arbor.Gateway.Supervisor)
      assert is_pid(supervisor)
      Application.put_env(:arbor_gateway, :api_key, @dev_key)

      {result, log} = with_log(fn -> GatewayApplication.start(:normal, []) end)

      assert {:error, {:committed_dev_key_refused, message}} = result
      assert message =~ "ARBOR_GATEWAY_API_KEY"
      assert log =~ message

      # The running gateway was not touched.
      assert Process.whereis(Arbor.Gateway.Supervisor) == supervisor
    end

    test "a unique key gets past the boot check" do
      Application.put_env(:arbor_gateway, :api_key, @unique_key)
      supervisor = Process.whereis(Arbor.Gateway.Supervisor)

      # The application is already running, so its supervisor's registered name
      # is taken: this is how far a start gets once the key has been admitted.
      assert {:error, {:already_started, ^supervisor}} = GatewayApplication.start(:normal, [])
    end
  end

  describe "a unique key" do
    test "still authenticates, whatever the Mix env and the bind address" do
      Application.put_env(:arbor_gateway, :api_key, @unique_key)

      for bind_ip <- [@loopback, {0, 0, 0, 0}] do
        Application.put_env(:arbor_gateway, :bind_ip, bind_ip)

        refute authenticate("x-api-key", @unique_key).halted
        # 404: authenticated, and no such route.
        assert route(@unique_key).status == 404
      end
    end

    test "in ARBOR_GATEWAY_API_KEY replaces the committed key instead of being refused with it" do
      Application.put_env(:arbor_gateway, :api_key, @dev_key)
      System.put_env("ARBOR_GATEWAY_API_KEY", @unique_key)

      refute authenticate("x-api-key", @unique_key).halted
      assert authenticate("x-api-key", @dev_key).status == 401
    end
  end

  describe "a blank key" do
    test "security regression: it counts as none, so an empty header authenticates nobody" do
      for blank <- ["", " "] do
        Application.put_env(:arbor_gateway, :api_key, blank)

        assert authenticate("x-api-key", "").status == 503
        assert authenticate("authorization", "Bearer ").status == 503
      end
    end

    test "in ARBOR_GATEWAY_API_KEY leaves the configured key in force" do
      Application.put_env(:arbor_gateway, :api_key, @unique_key)
      System.put_env("ARBOR_GATEWAY_API_KEY", " ")

      refute authenticate("x-api-key", @unique_key).halted
      assert authenticate("x-api-key", "").status == 401
    end
  end

  describe "the policy" do
    test "security regression: only MIX_ENV=dev on a loopback bind admits the committed key" do
      for bind_ip <- [@loopback, {127, 0, 0, 53}, {0, 0, 0, 0, 0, 0, 0, 1}] do
        assert admit(env: :dev, bind_ip: bind_ip) == :ok
      end

      for env <- [:prod, :test, :staging, nil] do
        assert {:error, message} = admit(env: env, bind_ip: @loopback)
        assert message =~ inspect(env)
      end

      # Any address, a LAN address, their IPv6 forms, and anything the listener
      # could not bind as an IP tuple.
      for bind_ip <- [
            {0, 0, 0, 0},
            {10, 0, 0, 5},
            {0, 0, 0, 0, 0, 0, 0, 0},
            {0xFE80, 0, 0, 0, 0, 0, 0, 1},
            {128, 0, 0, 1},
            "127.0.0.1",
            nil
          ] do
        assert {:error, message} = admit(env: :dev, bind_ip: bind_ip)
        assert message =~ "non-loopback"
        assert message =~ inspect(bind_ip)
      end
    end
  end

  # What Mix.env/0 says is a property of the VM, so these use VMs of their own.
  describe "the running VM" do
    test "security regression: under MIX_ENV=dev the committed key authenticates on a loopback bind only" do
      vm = start_vm(:code.get_path(), [{~c"MIX_ENV", ~c"dev"}])
      {:ok, _} = :peer.call(vm, Application, :ensure_all_started, [:plug])
      # The VM would write its log to this console.
      :ok = :peer.call(vm, :logger, :set_primary_config, [:level, :none])

      # Mix can be loaded but is not running: nothing says this is :dev.
      assert authenticate_in(vm) == {:refused, 503}

      {:ok, _} = :peer.call(vm, Application, :ensure_all_started, [:mix])
      assert :peer.call(vm, Mix, :env, []) == :dev

      # No :bind_ip is configured, as in config/dev.exs: the default applies.
      assert authenticate_in(vm) == :authenticated

      :ok = :peer.call(vm, Application, :put_env, [:arbor_gateway, :bind_ip, {0, 0, 0, 0}])
      assert authenticate_in(vm) == {:refused, 503}
    end

    test "security regression: a VM without Mix, such as a release, refuses the committed key" do
      vm = start_vm(for app <- [:elixir, :arbor_gateway], do: :code.lib_dir(app) ++ ~c"/ebin")
      refute :peer.call(vm, Code, :ensure_loaded?, [Mix])

      assert {:error, message} =
               :peer.call(vm, CommittedDevKey, :admit, [[api_key: @dev_key, bind_ip: @loopback]])

      assert message =~ ":prod"
    end
  end

  defp start_vm(code_path, env \\ []) do
    {:ok, vm, _node} =
      :peer.start(%{
        connection: :standard_io,
        args: [~c"-pa" | code_path],
        env: env,
        wait_boot: 60_000
      })

    on_exit(fn -> :peer.stop(vm) end)
    vm
  end

  # One request with the committed key, authenticated inside `vm`.
  defp authenticate_in(vm) do
    {result, _bindings} =
      :peer.call(vm, Code, :eval_string, [
        """
        Application.put_env(:arbor_gateway, :api_key, key)

        conn =
          Plug.Test.conn(:get, "/")
          |> Plug.Conn.put_req_header("x-api-key", key)
          |> Arbor.Gateway.Auth.call([])

        if conn.halted, do: {:refused, conn.status}, else: :authenticated
        """,
        [key: @dev_key]
      ])

    result
  end

  defp admit(opts), do: CommittedDevKey.admit([api_key: @dev_key] ++ opts)

  defp authenticate(header, value) do
    conn(:get, "/")
    |> put_req_header(header, value)
    |> Auth.call(Auth.init([]))
  end

  defp route(key) do
    conn(:get, "/api/committed-dev-key-regression")
    |> put_req_header("x-api-key", key)
    |> Map.put(:remote_ip, {203, 0, 113, 41})
    |> Router.call(Router.init([]))
  end
end
