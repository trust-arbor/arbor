defmodule Arbor.Gateway.FailedWriteSecurityRegressionTest do
  @moduledoc """
  Security regression: the Gateway reported writes that had not happened.

  Saving working memory, saving a chat alias and removing one ignored what the
  store answered and returned 200. An alias that its owner had removed could
  therefore stay active. Errors that were reported carried inspected internal
  terms.
  """
  use ExUnit.Case, async: false

  import Plug.Conn
  import Plug.Test

  alias Arbor.Gateway.Chat
  alias Arbor.Gateway.Memory, as: MemoryApi
  alias Arbor.Memory.MutationAdmission
  alias Arbor.Security

  @moduletag :fast

  defmodule FakeSecurity do
    def list_capabilities(_principal, _opts),
      do: {:ok, [%{resource_uri: "arbor://chat/agent/agent_a"}]}
  end

  defmodule FakeManager do
    def find_agent(_agent_id), do: :not_found
  end

  defmodule FakeLifecycle do
    def list_agents, do: []
  end

  # One stored alias map. `:fail` names the operation that fails, and how.
  defmodule FakeUserConfig do
    def get(_principal, :agent_aliases) do
      case Process.get(:fail) do
        {:get, how} -> how.()
        _ -> Process.get(:aliases)
      end
    end

    def put(_principal, :agent_aliases, aliases) do
      case Process.get(:fail) do
        {:put, how} ->
          how.()

        _ ->
          Process.put(:aliases, aliases)
          :ok
      end
    end
  end

  describe "working memory" do
    setup do
      caller = unique("caller")
      on_exit(fn -> Arbor.Memory.cleanup_for_agent(caller) end)
      %{caller: caller}
    end

    test "security regression: a save the store refuses is not reported as saved", ctx do
      # Memory accepts no agent ID over 256 bytes.
      target = unique(String.duplicate("a", 256))
      conn = save(ctx.caller, target)

      assert conn.status == 500
      assert body(conn) == %{"status" => "error", "reason" => "save_failed"}
    end

    test "security regression: a save during the deletion of the memory is a 503", ctx do
      target = unique("target")
      {:ok, _fence} = MutationAdmission.drain(target)
      conn = save(ctx.caller, target)

      assert conn.status == 503
      assert body(conn) == %{"status" => "error", "reason" => "store_unavailable"}
    end

    # A client that hears "none" stores a new one, and that replaces the stored one.
    test "security regression: one that cannot be read is not reported as absent", ctx do
      target = unique("target")
      grant(ctx.caller, "arbor://memory/read/#{target}")
      assert memory(ctx.caller, :get, "/working/#{target}").status == 404

      {:ok, _fence} = MutationAdmission.drain(target)
      conn = memory(ctx.caller, :get, "/working/#{target}")

      assert conn.status == 503
      assert body(conn) == %{"status" => "error", "reason" => "store_unavailable"}
    end

    test "an ID that no agent can have is absent", ctx do
      target = unique(String.duplicate("a", 256))
      grant(ctx.caller, "arbor://memory/read/#{target}")
      assert memory(ctx.caller, :get, "/working/#{target}").status == 404
    end

    test "security regression: a refusal does not describe the authorization", ctx do
      for conn <- [
            memory(ctx.caller, :get, "/working/agent_other"),
            memory(ctx.caller, :put, "/working/agent_other", working_memory()),
            memory(ctx.caller, :post, "/recall", %{agent_id: "agent_other", query: "x"}),
            memory(ctx.caller, :post, "/index", %{agent_id: "agent_other", content: "x"}),
            memory(ctx.caller, :post, "/summarize", %{agent_id: "agent_other", text: "x"})
          ] do
        assert conn.status == 403
        assert body(conn) == %{"status" => "error", "reason" => "Unauthorized memory access"}
      end
    end

    defp save(caller, target) do
      grant(caller, "arbor://memory/write/#{target}")
      memory(caller, :put, "/working/#{target}", working_memory())
    end

    defp grant(caller, resource) do
      {:ok, capability} = Security.grant_fixture(principal: caller, resource: resource)
      on_exit(fn -> Security.revoke_fixture(capability.id) end)
    end

    defp working_memory, do: %{working_memory: %{recent_thoughts: ["a thought"]}}

    defp memory(caller, method, path, payload \\ nil) do
      method
      |> conn(path, payload && Jason.encode!(payload))
      |> put_req_header("content-type", "application/json")
      |> assign(:agent_id, caller)
      |> MemoryApi.Router.call(MemoryApi.Router.init([]))
    end
  end

  describe "chat aliases" do
    setup do
      seams = [
        chat_security: FakeSecurity,
        chat_agent_manager: FakeManager,
        chat_lifecycle: FakeLifecycle,
        chat_user_config: FakeUserConfig
      ]

      previous = for {key, _} <- seams, do: {key, Application.fetch_env(:arbor_gateway, key)}
      for {key, module} <- seams, do: Application.put_env(:arbor_gateway, key, module)

      on_exit(fn ->
        for {key, value} <- previous do
          case value do
            {:ok, value} -> Application.put_env(:arbor_gateway, key, value)
            :error -> Application.delete_env(:arbor_gateway, key)
          end
        end
      end)

      Process.put(:aliases, %{"old" => "agent_a"})
      :ok
    end

    for {label, how} <- [
          {"answers with an error", quote(do: fn -> {:error, {:disk, "/private/path"}} end)},
          {"raises", quote(do: fn -> raise "disk /private/path" end)},
          {"exits", quote(do: fn -> exit({:timeout, "/private/path"}) end)}
        ],
        operation <- [:get, :put] do
      test "security regression: a store whose #{operation} #{label} changes no alias" do
        Process.put(:fail, {unquote(operation), unquote(how)})

        for conn <- [
              chat(:delete, "/aliases/old"),
              chat(:post, "/aliases", %{"name" => "new", "target" => "agent_a"})
            ] do
          assert conn.status == 503
          assert body(conn) == %{"error" => "store_unavailable"}
        end

        assert Process.get(:aliases) == %{"old" => "agent_a"}
      end
    end

    test "a store that works saves and removes" do
      saved = chat(:post, "/aliases", %{"name" => "new", "target" => "agent_a"})
      assert {saved.status, body(saved)} == {200, %{"name" => "new", "agent_id" => "agent_a"}}

      removed = chat(:delete, "/aliases/old")
      assert {removed.status, body(removed)} == {200, %{"name" => "old", "removed" => true}}

      assert Process.get(:aliases) == %{"new" => "agent_a"}
    end

    defp chat(method, path, params \\ %{}) do
      method
      |> conn(path)
      |> Map.put(:body_params, params)
      |> assign(:agent_id, "human_owner")
      |> Chat.Router.call(Chat.Router.init([]))
    end
  end

  defp unique(name), do: "agent_#{name}_#{System.unique_integer([:positive])}"

  defp body(conn), do: Jason.decode!(conn.resp_body)
end
