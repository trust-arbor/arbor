defmodule Arbor.Gateway.Memory.RouterTest do
  use ExUnit.Case, async: false

  import Plug.Test
  import Plug.Conn

  alias Arbor.Gateway.Memory.Router
  alias Arbor.Memory
  alias Arbor.Memory.WorkingMemory

  @moduletag :fast

  @opts Router.init([])

  defmodule Model do
    def generate_text(_prompt, opts) do
      send(self(), {:asked, Keyword.take(opts, [:agent_id, :content_owner])})
      {:ok, %{text: "In short"}}
    end
  end

  # Start security infrastructure needed for M4 authorization checks
  setup_all do
    for child <- [
          {Arbor.Security.Identity.Registry, []},
          {Arbor.Security.Identity.NonceCache, []},
          {Arbor.Security.SystemAuthority, []},
          {Arbor.Security.Constraint.RateLimiter, []},
          {Arbor.Security.CapabilityStore, []},
          {Arbor.Security.Reflex.Registry, []}
        ] do
      Supervisor.start_child(Arbor.Security.Supervisor, child)
    end

    :ok
  end

  setup do
    # Use unique agent IDs to avoid test interference. Capability principals
    # must be `agent_`/`human_` ids or the grant is refused.
    agent_id = "agent_gateway_memory_test_#{System.unique_integer([:positive])}"

    # Grant memory capabilities for the test agent (M4 authorization) through
    # the Security facade. A hand-built Capability struct written straight into
    # CapabilityStore no longer persists: since the capability mutation audit
    # journal (2026-09-24) the write is refused with :invalid_audit_intent, so
    # every request here was a 403.
    caps =
      for action <- [:read, :write] do
        {:ok, cap} =
          Arbor.Security.grant_fixture(
            principal: agent_id,
            resource: "arbor://memory/#{action}/#{agent_id}"
          )

        cap
      end

    on_exit(fn ->
      Memory.cleanup_for_agent(agent_id)
      for cap <- caps, do: Arbor.Security.revoke_fixture(cap.id)
    end)

    {:ok, agent_id: agent_id}
  end

  describe "POST /recall" do
    test "returns results for initialized agent", %{agent_id: agent_id} do
      # Initialize agent memory and index some content
      {:ok, _pid} = Memory.init_for_agent(agent_id)
      {:ok, _entry_id} = Arbor.Memory.IndexOps.index(agent_id, "The sky is blue", %{type: :fact})

      body = %{agent_id: agent_id, query: "sky color"}

      conn =
        conn(:post, "/recall", Jason.encode!(body))
        |> put_req_header("content-type", "application/json")
        |> assign_caller(agent_id)
        |> Router.call(@opts)

      assert conn.status == 200
      response = Jason.decode!(conn.resp_body)
      assert response["status"] == "ok"
      assert is_list(response["results"])
    end

    test "returns 404 for uninitialized agent", %{agent_id: agent_id} do
      body = %{agent_id: agent_id, query: "test query"}

      conn =
        conn(:post, "/recall", Jason.encode!(body))
        |> put_req_header("content-type", "application/json")
        |> assign_caller(agent_id)
        |> Router.call(@opts)

      assert conn.status == 404
      response = Jason.decode!(conn.resp_body)
      assert response["status"] == "error"
      assert response["reason"] =~ "not initialized"
    end

    test "returns 400 if agent_id or query missing" do
      body = %{agent_id: "test"}

      conn =
        conn(:post, "/recall", Jason.encode!(body))
        |> put_req_header("content-type", "application/json")
        |> assign_caller("test")
        |> Router.call(@opts)

      assert conn.status == 400
      response = Jason.decode!(conn.resp_body)
      assert response["status"] == "error"
    end
  end

  describe "POST /index" do
    test "stores content for initialized agent", %{agent_id: agent_id} do
      {:ok, _pid} = Memory.init_for_agent(agent_id)

      body = %{
        agent_id: agent_id,
        content: "Important fact to remember",
        metadata: %{type: "fact", source: "user"}
      }

      conn =
        conn(:post, "/index", Jason.encode!(body))
        |> put_req_header("content-type", "application/json")
        |> assign_caller(agent_id)
        |> Router.call(@opts)

      assert conn.status == 200
      response = Jason.decode!(conn.resp_body)
      assert response["status"] == "ok"
      assert is_binary(response["entry_id"])
    end

    test "returns 404 for uninitialized agent", %{agent_id: agent_id} do
      body = %{agent_id: agent_id, content: "test content"}

      conn =
        conn(:post, "/index", Jason.encode!(body))
        |> put_req_header("content-type", "application/json")
        |> assign_caller(agent_id)
        |> Router.call(@opts)

      assert conn.status == 404
    end

    test "returns 400 if required fields missing" do
      body = %{agent_id: "test"}

      conn =
        conn(:post, "/index", Jason.encode!(body))
        |> put_req_header("content-type", "application/json")
        |> assign_caller("test")
        |> Router.call(@opts)

      assert conn.status == 400
    end
  end

  describe "GET /working/:agent_id" do
    test "returns working memory if exists", %{agent_id: agent_id} do
      # Create and save working memory
      wm =
        WorkingMemory.new(agent_id)
        |> WorkingMemory.add_thought("Test thought")
        |> WorkingMemory.Core.set_goals(["Test goal"])

      Arbor.Memory.WorkingMemoryOps.save_working_memory(agent_id, wm)

      conn =
        conn(:get, "/working/#{agent_id}")
        |> assign_caller(agent_id)
        |> Router.call(@opts)

      assert conn.status == 200
      response = Jason.decode!(conn.resp_body)
      assert response["status"] == "ok"
      assert response["working_memory"]["agent_id"] == agent_id
      thoughts = response["working_memory"]["recent_thoughts"]
      assert is_list(thoughts) and length(thoughts) == 1
      assert hd(thoughts)["content"] == "Test thought"
      goals = response["working_memory"]["active_goals"]
      assert is_list(goals) and length(goals) == 1
      assert hd(goals)["description"] == "Test goal"
    end

    test "returns 404 if no working memory exists", %{agent_id: agent_id} do
      conn =
        conn(:get, "/working/#{agent_id}")
        |> assign_caller(agent_id)
        |> Router.call(@opts)

      assert conn.status == 404
      response = Jason.decode!(conn.resp_body)
      assert response["status"] == "error"
    end
  end

  describe "PUT /working/:agent_id" do
    test "saves working memory", %{agent_id: agent_id} do
      body = %{
        working_memory: %{
          recent_thoughts: ["New thought"],
          active_goals: ["New goal"],
          engagement_level: 0.7
        }
      }

      conn =
        conn(:put, "/working/#{agent_id}", Jason.encode!(body))
        |> put_req_header("content-type", "application/json")
        |> assign_caller(agent_id)
        |> Router.call(@opts)

      assert conn.status == 200
      response = Jason.decode!(conn.resp_body)
      assert response["status"] == "ok"

      # Verify it was saved
      loaded = Arbor.Memory.WorkingMemoryOps.get_working_memory(agent_id)
      assert loaded.agent_id == agent_id
      assert length(loaded.recent_thoughts) == 1
      assert hd(loaded.recent_thoughts).content == "New thought"
      assert length(loaded.active_goals) == 1
      assert hd(loaded.active_goals).description == "New goal"
      assert loaded.engagement_level == 0.7
    end

    test "returns 400 if working_memory missing", %{agent_id: agent_id} do
      conn =
        conn(:put, "/working/#{agent_id}", Jason.encode!(%{}))
        |> put_req_header("content-type", "application/json")
        |> assign_caller(agent_id)
        |> Router.call(@opts)

      assert conn.status == 400
    end
  end

  describe "POST /summarize" do
    test "denies a caller without the target's read grant", %{agent_id: agent_id} do
      target_id = "agent_gateway_memory_target_#{System.unique_integer([:positive])}"
      body = %{agent_id: target_id, text: "Private text"}

      conn =
        conn(:post, "/summarize", Jason.encode!(body))
        |> put_req_header("content-type", "application/json")
        |> assign_caller(agent_id)
        |> Router.call(@opts)

      assert conn.status == 403
      assert Jason.decode!(conn.resp_body)["reason"] =~ "Unauthorized memory access"
    end

    test "returns fallback summary when LLM unavailable", %{agent_id: agent_id} do
      previous_provider = Application.fetch_env(:arbor_memory, :ai_provider_module)
      Application.delete_env(:arbor_memory, :ai_provider_module)

      on_exit(fn ->
        case previous_provider do
          {:ok, provider} -> Application.put_env(:arbor_memory, :ai_provider_module, provider)
          :error -> Application.delete_env(:arbor_memory, :ai_provider_module)
        end
      end)

      body = %{
        agent_id: agent_id,
        text:
          "This is a long text that needs to be summarized. " <>
            "It contains many important details that should be captured."
      }

      conn =
        conn(:post, "/summarize", Jason.encode!(body))
        |> put_req_header("content-type", "application/json")
        |> assign_caller(agent_id)
        |> Router.call(@opts)

      # Summarizer falls back to extractive summary when LLM unavailable
      assert conn.status == 200
      response = Jason.decode!(conn.resp_body)
      assert response["status"] == "ok"
      assert response["summary"] == body.text

      assert response["complexity"] ==
               to_string(Arbor.Memory.Summarizer.Core.assess_complexity(body.text))

      assert response["model_used"] == "fallback"
    end

    # A coding CLI that answers works with the tools and the rights of the `:agent_id`.
    test "security regression: who may read an agent's memory gets none of its rights", ctx do
      %{agent_id: agent_id} = ctx
      reader = "agent_memory_reader_#{System.unique_integer([:positive])}"

      {:ok, cap} =
        Arbor.Security.grant_fixture(
          principal: reader,
          resource: "arbor://memory/read/#{agent_id}"
        )

      on_exit(fn -> Arbor.Security.revoke_fixture(cap.id) end)

      previous_provider = Application.fetch_env(:arbor_memory, :ai_provider_module)
      Application.put_env(:arbor_memory, :ai_provider_module, Model)

      on_exit(fn ->
        case previous_provider do
          {:ok, provider} -> Application.put_env(:arbor_memory, :ai_provider_module, provider)
          :error -> Application.delete_env(:arbor_memory, :ai_provider_module)
        end
      end)

      conn =
        conn(:post, "/summarize", Jason.encode!(%{agent_id: agent_id, text: "A long text."}))
        |> put_req_header("content-type", "application/json")
        |> assign_caller(reader)
        |> Router.call(@opts)

      assert conn.status == 200
      assert Jason.decode!(conn.resp_body)["summary"] == "In short"
      assert_received {:asked, [content_owner: ^agent_id]}
    end

    test "returns 400 if required fields missing" do
      body = %{agent_id: "test"}

      conn =
        conn(:post, "/summarize", Jason.encode!(body))
        |> put_req_header("content-type", "application/json")
        |> assign_caller("test")
        |> Router.call(@opts)

      assert conn.status == 400
    end
  end

  describe "unknown routes" do
    test "returns 404" do
      conn =
        conn(:get, "/unknown")
        |> assign_caller("any_caller")
        |> Router.call(@opts)

      assert conn.status == 404
    end
  end

  describe "P0-4: cross-agent memory access (regression)" do
    test "security regression (P0-4): caller A cannot read caller B's memory" do
      # Two distinct agents. Each is granted memory caps for *its own* memory.
      # Neither has any cap for the other agent's memory.
      caller_a = "p0_4_attacker_#{System.unique_integer([:positive])}"
      target_b = "p0_4_victim_#{System.unique_integer([:positive])}"

      now = DateTime.utc_now()

      for {principal, target, action} <- [
            {caller_a, caller_a, :read},
            {caller_a, caller_a, :write},
            {target_b, target_b, :read},
            {target_b, target_b, :write}
          ] do
        cap = %Arbor.Contracts.Security.Capability{
          id: "cap_p0_4_#{principal}_#{action}_#{target}",
          principal_id: principal,
          resource_uri: "arbor://memory/#{action}/#{target}",
          granted_at: now,
          expires_at: DateTime.add(now, 3600, :second)
        }

        Arbor.Security.TestCapabilityMutation.put_capability(cap)
      end

      on_exit(fn ->
        Memory.cleanup_for_agent(caller_a)
        Memory.cleanup_for_agent(target_b)
      end)

      # caller_a is the authenticated principal; target_b is the agent whose
      # memory we're trying to reach via the request body.
      body = %{agent_id: target_b, query: "any"}

      conn =
        conn(:post, "/recall", Jason.encode!(body))
        |> put_req_header("content-type", "application/json")
        |> assign_caller(caller_a)
        |> Router.call(@opts)

      assert conn.status == 403,
             "Cross-agent memory access must be denied — P0-4 regression. " <>
               "Got status #{conn.status}, body: #{conn.resp_body}"

      response = Jason.decode!(conn.resp_body)
      assert response["status"] == "error"
      assert response["reason"] =~ "Unauthorized"
    end

    test "security regression (P0-4): missing authenticated caller is denied" do
      # No assign_caller call — simulates a request that bypassed the auth
      # pipeline (e.g. a misconfigured route). The router must NOT fall through
      # to authorizing the body's agent_id as the principal.
      body = %{agent_id: "any_target", query: "x"}

      conn =
        conn(:post, "/recall", Jason.encode!(body))
        |> put_req_header("content-type", "application/json")
        |> Router.call(@opts)

      assert conn.status == 403,
             "Request without authenticated caller must be denied — P0-4 regression. " <>
               "Got status #{conn.status}"
    end
  end

  describe "M1: working-memory endpoints require authorization (regression)" do
    test "security regression (M1): GET /working/:agent_id with no authenticated caller is denied" do
      # M1: the /working/:agent_id read endpoint must authorize the caller (via
      # conn.assigns.agent_id, set by the gateway auth pipeline) — never serve a
      # target's working memory to an unauthenticated request. authorize runs
      # before any read, so a missing caller is denied (403) without leaking data.
      conn =
        conn(:get, "/working/any_target")
        |> Router.call(@opts)

      assert conn.status == 403,
             "GET /working without an authenticated caller must be denied — M1 regression. " <>
               "Got #{conn.status}: #{conn.resp_body}"
    end

    test "security regression (M1): PUT /working/:agent_id with no authenticated caller is denied" do
      body = %{working_memory: %{agent_id: "any_target", recent_thoughts: []}}

      conn =
        conn(:put, "/working/any_target", Jason.encode!(body))
        |> put_req_header("content-type", "application/json")
        |> Router.call(@opts)

      assert conn.status == 403,
             "PUT /working without an authenticated caller must be denied — M1 regression. " <>
               "Got #{conn.status}: #{conn.resp_body}"
    end
  end

  defp assign_caller(conn, caller_id), do: assign(conn, :agent_id, caller_id)
end
