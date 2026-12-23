defmodule Arbor.Gateway.Signals.IngestAttributionSecurityRegressionTest do
  @moduledoc """
  Security regression: `POST /api/signals/:source/:type` put anonymous signals
  on the bus.

  The route accepted every credential, including the shared API key, and did not
  record who sent the signal. The payload had no limit of its own, and the
  answer was 202 even when the bus had not taken the signal.
  """
  use ExUnit.Case, async: false

  import Plug.Conn
  import Plug.Test

  alias Arbor.Contracts.Security.SignedRequest
  alias Arbor.Gateway.Router
  alias Arbor.Gateway.Signals.Router, as: SignalsRouter
  alias Arbor.Security
  alias Arbor.Signals
  alias Arbor.Signals.TestSupport.Runtime, as: SignalsRuntime

  @moduletag :fast

  @env_var "ARBOR_GATEWAY_API_KEY"
  @api_key "signal-ingest-attribution-test-key"
  @path "/api/signals/claude/tool_used"

  setup do
    previous = Map.new([:api_key, :rate_limit], &{&1, Application.fetch_env(:arbor_gateway, &1)})
    previous_env = System.get_env(@env_var)

    System.delete_env(@env_var)
    Application.put_env(:arbor_gateway, :api_key, @api_key)
    Application.put_env(:arbor_gateway, :rate_limit, max_requests: 10_000, window_seconds: 60)

    :ok = SignalsRuntime.restore_runtime_fixture()
    {:ok, identity} = Security.generate_identity(name: "signal-ingest")
    :ok = Security.register_identity_fixture(identity)

    test = self()

    {:ok, subscription} =
      Signals.subscribe("claude.tool_used", fn signal ->
        send(test, {:ingested, signal})
        :ok
      end)

    on_exit(fn ->
      Signals.unsubscribe(subscription)
      Security.deregister_identity_fixture(identity.agent_id)
      if previous_env, do: System.put_env(@env_var, previous_env)

      for {key, value} <- previous do
        case value do
          {:ok, value} -> Application.put_env(:arbor_gateway, key, value)
          :error -> Application.delete_env(:arbor_gateway, key)
        end
      end
    end)

    %{identity: identity}
  end

  test "security regression: a signal names its signed sender, whatever the body says", ctx do
    body = Jason.encode!(%{tool_name: "Read", source_principal: "agent_forged"})
    conn = post(body, signature(ctx.identity, body))

    assert conn.status == 202
    assert_receive {:ingested, signal}
    assert signal.metadata.source_principal == ctx.identity.agent_id
    assert signal.data == %{"tool_name" => "Read"}
  end

  test "security regression: a caller with only the shared API key is refused" do
    conn = post(~s({"tool_name":"Read"}), {"x-api-key", @api_key})

    assert conn.status == 403
    assert Jason.decode!(conn.resp_body)["reason"] == "principal_required"
    refute_receive {:ingested, _signal}, 100
  end

  test "security regression: a payload over the limits does not reach the bus", ctx do
    large = Jason.encode!(%{prompt: String.duplicate("a", 65_536)})
    deep = String.duplicate(~s({"a":), 9) <> "1" <> String.duplicate("}", 9)

    for {body, status, reason} <- [
          {large, 413, "payload_too_large"},
          {deep, 400, "payload_too_deep"}
        ] do
      conn = post(body, signature(ctx.identity, body))

      assert conn.status == status
      assert Jason.decode!(conn.resp_body)["reason"] == reason
    end

    refute_receive {:ingested, _signal}, 100
  end

  test "a payload within the limits is delivered as it was sent", ctx do
    for payload <- [
          %{"prompt" => String.duplicate("a", 60_000)},
          Enum.reduce(1..8, 1, fn _level, inner -> %{"a" => inner} end)
        ] do
      body = Jason.encode!(payload)

      assert post(body, signature(ctx.identity, body)).status == 202
      assert_receive {:ingested, %{data: ^payload}}
    end
  end

  test "security regression: 503 when the bus does not take the signal" do
    conn =
      without_bus(fn ->
        # Straight to the sub-router: authentication emits signals of its own.
        :post
        |> conn("/claude/tool_used", "")
        |> Map.put(:body_params, %{"tool_name" => "Read"})
        |> assign(:agent_id, "agent_sender")
        |> SignalsRouter.call(SignalsRouter.init([]))
      end)

    assert conn.status == 503

    assert Jason.decode!(conn.resp_body) ==
             %{"status" => "rejected", "reason" => "signals_unavailable"}
  end

  # The bus process and its subscriptions stay. Only its name is gone.
  defp without_bus(fun) do
    bus = SignalsRuntime.bus_pid_fixture()
    Process.unregister(Arbor.Signals.Bus)

    try do
      fun.()
    after
      Process.register(bus, Arbor.Signals.Bus)
    end
  end

  defp signature(identity, body) do
    {:ok, signed} =
      SignedRequest.sign("POST\n#{@path}\n" <> body, identity.agent_id, identity.private_key)

    encoded =
      %{
        "agent_id" => signed.agent_id,
        "timestamp" => DateTime.to_iso8601(signed.timestamp),
        "nonce" => Base.encode64(signed.nonce),
        "signature" => Base.encode64(signed.signature)
      }
      |> Jason.encode!()
      |> Base.encode64(padding: false)

    {"authorization", "Signature " <> encoded}
  end

  defp post(body, {name, value}) do
    :post
    |> conn(@path, body)
    |> put_req_header("content-type", "application/json")
    |> put_req_header(name, value)
    |> Router.call(Router.init([]))
  end
end
