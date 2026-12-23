defmodule Arbor.Gateway.RateLimiterTableOwnerSecurityRegressionTest do
  @moduledoc """
  Security regression: the Gateway rate limiter must count across request
  processes, and must refuse a request it cannot count.

  `Arbor.Gateway.RateLimiter` used to create its ETS table lazily in whichever
  process ran the plug. Under Plug.Cowboy that is a short-lived request
  process, and ETS deletes a table with its owner, so the counts were lost
  whenever the request that had created the table ended. Requests that did not
  overlap each started again from a count of one and were never refused:
  API-key guessing and anonymous login floods were not throttled. Tests that
  build every conn in the test process cannot see this, because the test
  process then owns the table for the whole test.

  These tests therefore run each request in a process of its own (one Task per
  request, and real Cowboy request processes), and confirm that process is
  dead before the next request starts. They fail on a build where the plug
  creates the table, and pass once `Arbor.Gateway.RateLimiter.Owner`, a child
  of the Gateway application supervisor, owns it.
  """
  # async: false: the named limiter table, its supervised owner, the app-env
  # limit and GATEWAY_RATE_LIMIT are shared with every other Router test.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog
  import Plug.Test
  import Plug.Conn, only: [get_resp_header: 2, put_req_header: 3]

  alias Arbor.Gateway.Router

  @moduletag :fast
  @moduletag :security_regression

  @table Arbor.Gateway.RateLimiter
  @owner Arbor.Gateway.RateLimiter.Owner
  @supervisor Arbor.Gateway.Supervisor
  @api_key "rate-limiter-owner-regression-key"
  @path "/api/rate-limiter-owner-regression"
  @limit 3
  # Larger than any Unix time these tests can run at: every request falls in
  # window 0, so no window boundary can split one test's requests.
  @window_seconds 4_000_000_000

  setup do
    previous_config =
      Map.new([:api_key, :rate_limit], &{&1, Application.fetch_env(:arbor_gateway, &1)})

    previous_env =
      Map.new(["ARBOR_GATEWAY_API_KEY", "GATEWAY_RATE_LIMIT"], &{&1, System.get_env(&1)})

    Application.put_env(:arbor_gateway, :api_key, @api_key)
    Enum.each(Map.keys(previous_env), &System.delete_env/1)
    restart_owner()

    on_exit(fn ->
      for {key, value} <- previous_config do
        case value do
          {:ok, value} -> Application.put_env(:arbor_gateway, key, value)
          :error -> Application.delete_env(:arbor_gateway, key)
        end
      end

      for {name, value} <- previous_env do
        if value, do: System.put_env(name, value), else: System.delete_env(name)
      end

      # Hand the next module an empty table and the real environment's limit.
      restart_owner()
    end)

    :ok
  end

  describe "counting across request processes" do
    test "security regression: failed credential attempts from separate request processes share one count and attempt N+1 is refused with 429" do
      limit(@limit)
      peer = {203, 0, 113, 10}

      statuses =
        for _ <- 1..(@limit + 1) do
          in_request_process(fn -> request(peer, "wrong-key").status end)
        end

      assert statuses == List.duplicate(401, @limit) ++ [429]
    end

    test "security regression: once separate request processes have used up the limit, a concurrent burst is refused entirely" do
      limit(@limit)
      peer = {203, 0, 113, 11}

      for _ <- 1..@limit do
        assert in_request_process(fn -> request(peer, "wrong-key").status end) == 401
      end

      burst =
        1..20
        |> Enum.map(fn _ -> Task.async(fn -> request(peer, "wrong-key").status end) end)
        |> Task.await_many()

      assert burst == List.duplicate(429, 20)
    end

    @tag :integration
    @tag fast: false
    test "security regression: over a real Cowboy listener the count outlives every request process and request N+1 is refused with 429" do
      limit(@limit)
      listener = {__MODULE__, make_ref()}

      {:ok, _} = Plug.Cowboy.http(Router, [], ref: listener, ip: {127, 0, 0, 1}, port: 0)
      on_exit(fn -> Plug.Cowboy.shutdown(listener) end)
      port = :ranch.get_port(listener)

      statuses = for _ <- 1..(@limit + 1), do: http_status(port, "wrong-key")

      assert statuses == List.duplicate(401, @limit) ++ [429]

      # Every one of those request processes is gone; the table they counted
      # in is still here, held by the supervised owner.
      assert is_pid(Process.whereis(@owner))
      assert :ets.info(@table, :owner) == Process.whereis(@owner)
    end
  end

  describe "table ownership" do
    test "security regression: the limiter table belongs to a child of the Gateway application supervisor, never to a request process" do
      limit(@limit)
      owner = Process.whereis(@owner)

      assert is_pid(owner), "the Gateway application runs no rate limiter table owner"

      assert {@owner, ^owner, :worker, _modules} =
               List.keyfind(Supervisor.which_children(@supervisor), @owner, 0)

      assert :ets.info(@table, :owner) == owner

      request_process =
        in_request_process(fn ->
          request({203, 0, 113, 12}, "wrong-key")
          self()
        end)

      refute Process.alive?(request_process)
      assert :ets.info(@table, :owner) == owner
    end

    test "security regression: with the limiter table gone a request is refused with 503 instead of passing uncounted" do
      limit(1_000)
      peer = {203, 0, 113, 13}

      # Owner up: a valid credential reaches the router (404, no such route).
      assert in_request_process(fn -> request(peer, @api_key).status end) == 404

      # What an owner crash or restart leaves behind: no owner and no table.
      stop_owner()
      assert :ets.whereis(@table) == :undefined

      {refused, log} = with_log(fn -> request(peer, @api_key) end)

      assert refused.status == 503
      assert refused.halted
      assert Jason.decode!(refused.resp_body) == %{"error" => "rate_limiter_unavailable"}
      assert get_resp_header(refused, "x-ratelimit-limit") == []
      assert log =~ "rate limit table unavailable"

      # This request ran in the test process, so a table created by the plug
      # would still exist here. The plug must never create one.
      assert :ets.whereis(@table) == :undefined

      # The liveness probe is not rate limited and stays reachable.
      assert conn(:get, "/health") |> call() |> Map.fetch!(:status) == 200

      # Owner back: requests are admitted and counted again.
      assert is_pid(restart_owner())
      assert in_request_process(fn -> request(peer, @api_key).status end) == 404
    end
  end

  describe "the owner and a deleted table" do
    test "security regression: an owner whose table was deleted stops, and the owner that replaces it brings the limiter back" do
      Application.put_env(:arbor_gateway, :rate_limit,
        max_requests: 1_000,
        window_seconds: @window_seconds,
        cleanup_interval: 10
      )

      # Crash-test a private owner under the test supervisor, so that its
      # restart is not counted against the shared Gateway supervisor. The
      # application's own owner is stopped for the duration (on_exit starts it
      # again), because the table and the owner's name are node-wide.
      stop_owner()
      owner = start_supervised!(@owner)
      monitor = Process.monitor(owner)
      peer = {203, 0, 113, 16}

      assert in_request_process(fn -> request(peer, @api_key).status end) == 404

      # The table is public, so code other than its owner can delete it. The
      # owner's next cleanup tick finds it gone, and the owner stops.
      capture_log(fn ->
        :ets.delete(@table)
        assert_receive {:DOWN, ^monitor, :process, ^owner, _reason}, 1_000
      end)

      # Its supervisor starts a new owner, which creates a new table.
      replacement = await_new_table_owner(owner)
      {:ok, test_supervisor} = ExUnit.fetch_test_supervisor()

      assert [{@owner, ^replacement, :worker, _modules}] =
               Supervisor.which_children(test_supervisor)

      assert in_request_process(fn -> request(peer, @api_key).status end) == 404
    end
  end

  describe "GATEWAY_RATE_LIMIT" do
    test "security regression: a value that is not an integer is ignored with one warning instead of failing every request" do
      peer = {203, 0, 113, 14}

      for invalid <- ["100/min", "abc", "1e3", "5.0", "12 requests"] do
        limit(2)
        System.put_env("GATEWAY_RATE_LIMIT", invalid)
        start_log = capture_log(fn -> restart_owner() end)

        {conns, request_log} =
          with_log(fn -> for _ <- 1..3, do: request(peer, "wrong-key") end)

        # The configured limit applies: no 500s, and the third attempt is refused.
        assert Enum.map(conns, & &1.status) == [401, 401, 429],
               "GATEWAY_RATE_LIMIT=#{inspect(invalid)} must not change or break the limiter"

        assert get_resp_header(hd(conns), "x-ratelimit-limit") == ["2"]

        # Warned once, when the owner read the variable, not on every request.
        assert start_log =~ "GATEWAY_RATE_LIMIT"
        refute request_log =~ "GATEWAY_RATE_LIMIT"
      end
    end

    test "security regression: a value that is not an integer, with no configured limit, falls back to the default limit" do
      Application.delete_env(:arbor_gateway, :rate_limit)
      System.put_env("GATEWAY_RATE_LIMIT", "100/min")
      start_log = capture_log(fn -> restart_owner() end)

      conn = request({203, 0, 113, 15}, "wrong-key")

      assert conn.status == 401
      assert get_resp_header(conn, "x-ratelimit-limit") == ["100"]

      # The warning names the variable but does not echo what was in it.
      assert start_log =~ "GATEWAY_RATE_LIMIT"
      refute start_log =~ "100/min"
    end

    test "is read once, when the owner starts, not on every request" do
      limit(1_000)
      peer = {203, 0, 113, 17}

      # Set after the owner started: no effect on requests.
      System.put_env("GATEWAY_RATE_LIMIT", "1")
      first = request(peer, "wrong-key")
      assert get_resp_header(first, "x-ratelimit-limit") == ["1000"]
      assert request(peer, "wrong-key").status == 401

      # The next owner picks it up, surrounding whitespace included.
      System.put_env("GATEWAY_RATE_LIMIT", " 1\n")
      restart_owner()
      assert request(peer, "wrong-key").status == 401
      assert request(peer, "wrong-key").status == 429
    end

    test "an integer value is honoured as given, and an empty one counts as unset" do
      limit(2)
      peer = {203, 0, 113, 18}

      # Zero requests per window: everything but /health is refused, as before.
      System.put_env("GATEWAY_RATE_LIMIT", "0")
      refute capture_log(fn -> restart_owner() end) =~ "GATEWAY_RATE_LIMIT"
      assert request(peer, "wrong-key").status == 429
      assert conn(:get, "/health") |> call() |> Map.fetch!(:status) == 200

      System.put_env("GATEWAY_RATE_LIMIT", "")
      refute capture_log(fn -> restart_owner() end) =~ "GATEWAY_RATE_LIMIT"
      assert get_resp_header(request(peer, "wrong-key"), "x-ratelimit-limit") == ["2"]
    end
  end

  defp limit(max_requests) do
    Application.put_env(:arbor_gateway, :rate_limit,
      max_requests: max_requests,
      window_seconds: @window_seconds
    )
  end

  defp request(peer, key) do
    conn(:get, @path)
    |> put_req_header("x-api-key", key)
    |> Map.put(:remote_ip, peer)
    |> call()
  end

  defp call(conn), do: Router.call(conn, Router.init([]))

  # Runs `fun` the way Cowboy runs a request: in a process of its own that is
  # gone, with everything it owned, before the caller continues.
  defp in_request_process(fun) do
    task = Task.async(fun)
    monitor = Process.monitor(task.pid)
    result = Task.await(task)
    assert_receive {:DOWN, ^monitor, :process, _pid, _reason}, 1_000
    result
  end

  # One request on a connection of its own. Reading to end of stream matters:
  # Cowboy closes a `connection: close` socket only after the request process
  # has exited, so the next request cannot overlap this one.
  defp http_status(port, key) do
    {:ok, socket} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false], 1_000)

    :ok =
      :gen_tcp.send(socket, [
        "GET #{@path} HTTP/1.1\r\nhost: 127.0.0.1:#{port}\r\n",
        "x-api-key: #{key}\r\nconnection: close\r\n\r\n"
      ])

    response = read_until_closed(socket, <<>>)
    :ok = :gen_tcp.close(socket)
    [_, status] = Regex.run(~r|\AHTTP/1\.1 (\d\d\d) |, response)
    String.to_integer(status)
  end

  defp read_until_closed(socket, bytes) do
    case :gen_tcp.recv(socket, 0, 2_000) do
      {:ok, more} -> read_until_closed(socket, bytes <> more)
      {:error, :closed} -> bytes
    end
  end

  # A clean stop and start through the supervisor: unlike a kill, it does not
  # count against the Gateway supervisor's restart intensity. The new owner
  # has an empty table and has read GATEWAY_RATE_LIMIT again. A missing child
  # is tolerated so that a build without the owner fails these tests on their
  # security assertions, not in setup.
  defp restart_owner do
    case Supervisor.terminate_child(@supervisor, @owner) do
      :ok ->
        {:ok, pid} = Supervisor.restart_child(@supervisor, @owner)
        pid

      {:error, :not_found} ->
        nil
    end
  end

  defp stop_owner do
    _ = Supervisor.terminate_child(@supervisor, @owner)
    :ok
  end

  # The process that owns the limiter table, once that is no longer `previous`.
  defp await_new_table_owner(previous, attempts \\ 200) do
    case :ets.info(@table, :owner) do
      pid when is_pid(pid) and pid != previous ->
        pid

      _no_new_table when attempts > 0 ->
        Process.sleep(5)
        await_new_table_owner(previous, attempts - 1)

      _no_new_table ->
        flunk("no new owner created the rate limiter table")
    end
  end
end
