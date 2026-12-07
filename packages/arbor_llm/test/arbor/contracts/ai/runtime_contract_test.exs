defmodule Arbor.Contracts.AI.RuntimeContractTest do
  use ExUnit.Case, async: true

  alias Arbor.Contracts.AI.{Capabilities, RuntimeContract}

  defmodule ProbeEndpoint do
    @behaviour Plug

    @impl true
    def init(opts), do: opts

    @impl true
    def call(conn, opts) do
      send(Keyword.fetch!(opts, :observer), {:runtime_probe, conn.method, conn.request_path})
      Plug.Conn.send_resp(conn, 200, "ok")
    end
  end

  describe "new/1" do
    test "creates contract from keyword list" do
      {:ok, contract} =
        RuntimeContract.new(
          provider: "anthropic",
          display_name: "Anthropic API",
          type: :api,
          env_vars: [%{name: "ANTHROPIC_API_KEY", required: true}]
        )

      assert contract.provider == "anthropic"
      assert contract.display_name == "Anthropic API"
      assert contract.type == :api
      assert length(contract.env_vars) == 1
    end

    test "creates contract from map" do
      {:ok, contract} =
        RuntimeContract.new(%{
          provider: "claude_cli",
          display_name: "Claude CLI",
          type: :cli,
          cli_tools: [%{name: "claude", install_hint: "npm i -g @anthropic-ai/claude-code"}]
        })

      assert contract.provider == "claude_cli"
      assert contract.type == :cli
      assert length(contract.cli_tools) == 1
    end

    test "defaults type to :api" do
      {:ok, contract} =
        RuntimeContract.new(provider: "test", display_name: "Test")

      assert contract.type == :api
    end

    test "defaults lists to empty" do
      {:ok, contract} =
        RuntimeContract.new(provider: "test", display_name: "Test")

      assert contract.env_vars == []
      assert contract.cli_tools == []
      assert contract.probes == []
    end

    test "accepts capabilities struct" do
      caps = Capabilities.new(streaming: true, thinking: true)

      {:ok, contract} =
        RuntimeContract.new(
          provider: "claude_cli",
          display_name: "Claude CLI",
          type: :cli,
          capabilities: caps
        )

      assert contract.capabilities.streaming == true
      assert contract.capabilities.thinking == true
    end

    test "validates required provider field" do
      assert {:error, {:missing_required_field, :provider}} =
               RuntimeContract.new(display_name: "Test")
    end

    test "validates required display_name field" do
      assert {:error, {:missing_required_field, :display_name}} =
               RuntimeContract.new(provider: "test")
    end

    test "validates type enum" do
      assert {:error, {:invalid_type, :invalid}} =
               RuntimeContract.new(provider: "test", display_name: "Test", type: :invalid)
    end

    test "accepts all valid types" do
      for type <- [:api, :cli, :local] do
        assert {:ok, _} =
                 RuntimeContract.new(provider: "test", display_name: "Test", type: type)
      end
    end
  end

  describe "check/1" do
    test "passes with no requirements" do
      {:ok, contract} = RuntimeContract.new(provider: "test", display_name: "Test")
      assert {:ok, results} = RuntimeContract.check(contract)
      assert results.env_vars == :skipped
      assert results.cli_tools == :skipped
      assert results.probes == :skipped
    end

    test "passes when env var is set" do
      System.put_env("ARBOR_TEST_CONTRACT_KEY", "test-value")

      {:ok, contract} =
        RuntimeContract.new(
          provider: "test",
          display_name: "Test",
          env_vars: [%{name: "ARBOR_TEST_CONTRACT_KEY", required: true}]
        )

      assert {:ok, results} = RuntimeContract.check(contract)
      assert results.env_vars == :ok

      System.delete_env("ARBOR_TEST_CONTRACT_KEY")
    end

    test "fails when required env var is missing" do
      {:ok, contract} =
        RuntimeContract.new(
          provider: "test",
          display_name: "Test",
          env_vars: [%{name: "ARBOR_DEFINITELY_NOT_SET_XYZ", required: true}]
        )

      assert {:error, failures} = RuntimeContract.check(contract)
      assert Keyword.has_key?(failures, :env_vars)
    end

    test "passes when optional env var is missing" do
      {:ok, contract} =
        RuntimeContract.new(
          provider: "test",
          display_name: "Test",
          env_vars: [%{name: "ARBOR_DEFINITELY_NOT_SET_XYZ", required: false}]
        )

      assert {:ok, results} = RuntimeContract.check(contract)
      assert results.env_vars == :ok
    end

    test "checks CLI tool availability" do
      {:ok, contract} =
        RuntimeContract.new(
          provider: "test",
          display_name: "Test",
          type: :cli,
          cli_tools: [
            %{name: "definitely_not_a_real_binary_xyz", install_hint: "brew install it"}
          ]
        )

      assert {:error, failures} = RuntimeContract.check(contract)
      assert Keyword.has_key?(failures, :cli_tools)
    end

    test "passes when CLI tool exists" do
      # "ls" should exist on any system
      {:ok, contract} =
        RuntimeContract.new(
          provider: "test",
          display_name: "Test",
          type: :cli,
          cli_tools: [%{name: "ls", install_hint: nil}]
        )

      assert {:ok, results} = RuntimeContract.check(contract)
      assert results.cli_tools == :ok
    end

    test "runs the default HTTP probe with the package's runtime dependencies" do
      ref = {__MODULE__, make_ref()}

      {:ok, _pid} =
        Plug.Cowboy.http(ProbeEndpoint, [observer: self()], ref: ref, port: 0, ip: {127, 0, 0, 1})

      on_exit(fn -> Plug.Cowboy.shutdown(ref) end)
      fixture_root = "http://127.0.0.1:#{:ranch.get_port(ref)}"
      assert :ok = await_http_fixture_ready(fixture_root <> "/fixture-ready", 10_000)
      assert_receive {:runtime_probe, "GET", "/fixture-ready"}
      url = fixture_root <> "/ready"

      {:ok, contract} =
        RuntimeContract.new(
          provider: "local_test",
          display_name: "Local Test",
          type: :local,
          probes: [%{type: :http, url: url}]
        )

      assert {:ok, %{probes: :ok}} = RuntimeContract.check(contract)
      assert_receive {:runtime_probe, "GET", "/ready"}
      assert :inets in Application.spec(:arbor_llm, :applications)
    end

    test "fails when HTTP probe doesn't respond" do
      {:ok, contract} =
        RuntimeContract.new(
          provider: "test",
          display_name: "Test",
          type: :local,
          probes: [%{type: :http, url: "http://localhost:59999/nonexistent", timeout_ms: 500}]
        )

      assert {:error, failures} = RuntimeContract.check(contract)
      assert Keyword.has_key?(failures, :probes)
    end
  end

  describe "available?/1" do
    test "returns true when all checks pass" do
      {:ok, contract} = RuntimeContract.new(provider: "test", display_name: "Test")
      assert RuntimeContract.available?(contract)
    end

    test "returns false when checks fail" do
      {:ok, contract} =
        RuntimeContract.new(
          provider: "test",
          display_name: "Test",
          env_vars: [%{name: "ARBOR_DEFINITELY_NOT_SET_XYZ", required: true}]
        )

      refute RuntimeContract.available?(contract)
    end
  end

  defp await_http_fixture_ready(url, timeout_ms) do
    {:ok, _} = Application.ensure_all_started(:inets)
    deadline = System.monotonic_time(:millisecond) + timeout_ms
    await_http_fixture_ready_until(url, deadline)
  end

  defp await_http_fixture_ready_until(url, deadline) do
    remaining = deadline - System.monotonic_time(:millisecond)

    if remaining <= 0 do
      flunk("HTTP fixture did not become ready at #{url}")
    else
      case :httpc.request(:get, {String.to_charlist(url), []}, [timeout: min(remaining, 500)], []) do
        {:ok, {{_, 200, _}, _, _}} ->
          :ok

        _ ->
          Process.sleep(25)
          await_http_fixture_ready_until(url, deadline)
      end
    end
  end
end
