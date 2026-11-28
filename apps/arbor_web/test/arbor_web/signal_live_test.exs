defmodule Arbor.Web.SignalLiveTest do
  use ExUnit.Case, async: false

  @moduletag :fast

  alias Arbor.Web.SignalLive

  defmodule SignalRecorder do
    def subscribe(pattern, handler, opts) do
      send(self(), {:web_subscription, pattern, handler, opts})
      {:ok, pattern}
    end

    def unsubscribe(id) do
      send(self(), {:web_unsubscription, id})
      :ok
    end
  end

  setup do
    previous = Application.fetch_env(:arbor_web, :signal_provider)
    Application.delete_env(:arbor_web, :signal_provider)

    on_exit(fn ->
      case previous do
        {:ok, provider} -> Application.put_env(:arbor_web, :signal_provider, provider)
        :error -> Application.delete_env(:arbor_web, :signal_provider)
      end
    end)
  end

  test "raw subscriptions deliver through the provider and clean up through the same provider" do
    Application.put_env(:arbor_web, :signal_provider, SignalRecorder)

    socket =
      build_socket()
      |> SignalLive.subscribe_raw("test.one", scope: :local)
      |> SignalLive.subscribe_raw("test.two")

    assert_received {:web_subscription, "test.one", handler, [scope: :local]}
    assert_received {:web_subscription, "test.two", _handler, []}
    signal = %{type: :sample}
    assert :ok = handler.(signal)
    assert_received {:signal_received, ^signal}

    Application.delete_env(:arbor_web, :signal_provider)
    assert :ok = SignalLive.unsubscribe(socket)
    assert_received {:web_unsubscription, "test.two"}
    assert_received {:web_unsubscription, "test.one"}
  end

  test "reload subscriptions use the configured provider" do
    Application.put_env(:arbor_web, :signal_provider, SignalRecorder)

    socket = SignalLive.subscribe(build_socket(), "test.reload", & &1)

    assert_received {:web_subscription, "test.reload", _handler, []}
    assert :ok = SignalLive.unsubscribe(socket)
    assert_received {:web_unsubscription, "test.reload"}
  end

  test "calls the provider only while its configured readiness process is registered" do
    ready_name = __MODULE__.ProviderReady
    Application.put_env(:arbor_web, :signal_provider, {SignalRecorder, ready_name})

    socket = build_socket()
    assert SignalLive.subscribe_raw(socket, "test.ready") == socket
    refute_received {:web_subscription, "test.ready", _, _}

    Process.register(self(), ready_name)
    subscribed = SignalLive.subscribe_raw(socket, "test.ready")
    assert_received {:web_subscription, "test.ready", _handler, []}

    Process.unregister(ready_name)
    assert :ok = SignalLive.unsubscribe(subscribed)
    refute_received {:web_unsubscription, "test.ready"}
  end

  # Build a minimal socket-like struct for testing.
  # SignalLive only reads/writes socket.assigns via Phoenix.Component.assign,
  # so we build a real %Phoenix.LiveView.Socket{} with empty assigns.
  defp build_socket(extra_assigns \\ %{}) do
    assigns =
      extra_assigns
      |> Map.put_new(:__changed__, %{})
      |> Map.put_new(:flash, %{})

    %Phoenix.LiveView.Socket{
      assigns: assigns,
      private: %{lifecycle: %Phoenix.LiveView.Lifecycle{}}
    }
  end

  describe "unsubscribe/1" do
    test "returns :ok when socket has no signal sub IDs" do
      socket = build_socket()
      assert SignalLive.unsubscribe(socket) == :ok
    end

    test "returns :ok when __signal_sub_ids__ is nil" do
      socket = build_socket(%{__signal_sub_ids__: nil})
      assert SignalLive.unsubscribe(socket) == :ok
    end

    test "returns :ok when __signal_sub_ids__ is empty list" do
      socket = build_socket(%{__signal_sub_ids__: []})
      assert SignalLive.unsubscribe(socket) == :ok
    end

    test "returns :ok for legacy IDs without a configured provider" do
      socket = build_socket(%{__signal_sub_ids__: ["sub-1", "sub-2"]})
      assert SignalLive.unsubscribe(socket) == :ok
    end

    test "cleans up legacy IDs through the configured provider" do
      Application.put_env(:arbor_web, :signal_provider, SignalRecorder)
      socket = build_socket(%{__signal_sub_ids__: ["legacy-id"]})

      assert :ok = SignalLive.unsubscribe(socket)
      assert_received {:web_unsubscription, "legacy-id"}
    end
  end

  describe "subscribe_raw/2" do
    test "returns the socket unchanged without a configured provider" do
      socket = build_socket()
      assert SignalLive.subscribe_raw(socket, "test.*") == socket
    end

    test "preserves existing assigns" do
      socket = build_socket(%{my_data: "hello"})
      result = SignalLive.subscribe_raw(socket, "test.*")

      assert result.assigns[:my_data] == "hello"
    end
  end

  describe "subscribe/3" do
    test "returns socket with reload hook attached when Signals unavailable" do
      socket = build_socket()

      reload_fn = fn sock -> sock end
      result = SignalLive.subscribe(socket, "test.*", reload_fn)

      # Should have the __signal_reload_pending__ assign set to false
      assert result.assigns[:__signal_reload_pending__] == false
    end

    test "attaches :signal_safety hook to lifecycle" do
      socket = build_socket()

      reload_fn = fn sock -> sock end
      result = SignalLive.subscribe(socket, "test.*", reload_fn)

      # The hook should be in the lifecycle as a map with :id field
      hooks = result.private.lifecycle.handle_info
      hook_ids = Enum.map(hooks, fn hook -> hook.id end)
      assert :signal_safety in hook_ids
    end

    test "sets __signal_reload_pending__ to false initially" do
      socket = build_socket()

      reload_fn = fn sock -> sock end
      result = SignalLive.subscribe(socket, "agent.*", reload_fn)

      assert result.assigns[:__signal_reload_pending__] == false
    end

    test "raises for non-function reload_fn" do
      socket = build_socket()

      assert_raise FunctionClauseError, fn ->
        SignalLive.subscribe(socket, "test.*", :not_a_function)
      end
    end

    test "raises for function with wrong arity" do
      socket = build_socket()

      assert_raise FunctionClauseError, fn ->
        SignalLive.subscribe(socket, "test.*", fn -> :ok end)
      end
    end
  end
end
