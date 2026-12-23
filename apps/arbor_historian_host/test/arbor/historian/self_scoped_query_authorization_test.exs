defmodule Arbor.Historian.SelfScopedQueryAuthorizationTest do
  use ExUnit.Case, async: false

  @moduletag :fast

  alias Arbor.Historian
  alias Arbor.Historian.TestHelpers
  alias Arbor.Persistence.EventLog.ETS, as: PersistenceETS

  # Trust mints the canonical `arbor://historian/query`; the facade gates the
  # scoped stream. Since 2026-08-25 the minted parent covers the agent's OWN
  # stream only. Found live: an agent discovered historian_query_events, was
  # minted the parent, and was refused on its own history.

  setup do
    # CapabilityStore refuses to hydrate unless the audit journal is already
    # up. Starting the store by itself crash-loops the security supervisor.
    :ok = Arbor.Security.TestBootstrap.start!()

    agent = "agent_hist_#{:erlang.unique_integer([:positive])}"

    on_exit(fn ->
      # Supervised Security processes are already down here when this test
      # started them; only clean up when a longer-lived store is present.
      if Process.whereis(Arbor.Security.CapabilityStore) do
        case Arbor.Security.list_capabilities(agent) do
          {:ok, caps} -> Enum.each(caps, &Arbor.Security.revoke_fixture(&1.id))
          _ -> :ok
        end
      end
    end)

    {:ok, _} = Arbor.Security.grant_fixture(principal: agent, resource: "arbor://historian/query")
    {:ok, agent: agent}
  end

  test "the minted parent authorizes the agent's own stream", %{agent: agent} do
    refute match?(
             {:error, {:unauthorized, _}},
             Historian.authorize_query(agent, stream: Historian.agent_stream_id(agent), limit: 5)
           )
  end

  test "security regression: the parent does not open another agent's stream", %{agent: agent} do
    assert {:error, {:unauthorized, _}} =
             Historian.authorize_query(agent,
               stream: Historian.agent_stream_id("agent_someone_else")
             )
  end

  test "security regression: the parent does not open the global stream", %{agent: agent} do
    assert {:error, {:unauthorized, _}} = Historian.authorize_query(agent, stream: "general")
  end

  test "security regression: the parent does not open a category (security)", %{agent: agent} do
    assert {:error, {:unauthorized, _}} = Historian.authorize_query(agent, category: :security)
  end

  test "security regression: a session-bound minted parent works only with its scope forwarded" do
    agent = "agent_hist_scoped_#{:erlang.unique_integer([:positive])}"
    own = Historian.agent_stream_id(agent)

    {:ok, _} =
      Arbor.Security.grant_fixture(
        principal: agent,
        resource: "arbor://historian/query",
        session_id: "sess_forwarded"
      )

    # Facade called without the scope (the pre-fix shape): the minted parent
    # cannot match, so the agent is refused on its own history.
    assert {:error, {:unauthorized, _}} = Historian.authorize_query(agent, stream: own)

    # With the executor's scope forwarded it authorizes.
    refute match?(
             {:error, {:unauthorized, _}},
             Historian.authorize_query(agent, [stream: own, limit: 5],
               session_id: "sess_forwarded"
             )
           )
  end

  # The tests above assert the gate only. These assert what the product
  # capability authority lets the query serve: the facade authorized the
  # agent's own stream and then read the all-agents `global` stream.
  describe "entries served through the product capability authority" do
    setup %{agent: agent} do
      # credo:disable-for-next-line Credo.Check.Security.UnsafeAtomConversion
      ctx = TestHelpers.start_test_historian(:"self_scope_#{System.unique_integer([:positive])}")
      original = Application.fetch_env(:arbor_historian, :durable_event_log_target)

      Application.put_env(:arbor_historian, :durable_event_log_target, %{
        name: ctx.event_log,
        backend: PersistenceETS,
        opts: []
      })

      on_exit(fn ->
        case original do
          {:ok, value} -> Application.put_env(:arbor_historian, :durable_event_log_target, value)
          :error -> Application.delete_env(:arbor_historian, :durable_event_log_target)
        end
      end)

      own = Historian.agent_stream_id(agent)
      other = Historian.agent_stream_id("agent_someone_else")

      for {stream, signal_id} <- [
            {own, "sig_own"},
            {other, "sig_other"},
            {"global", "sig_global"}
          ] do
        event = TestHelpers.build_event(id: signal_id, type: :agent_started)
        :ok = TestHelpers.insert_event_into(ctx, stream, event)
      end

      {:ok, own: own}
    end

    test "security regression: the minted parent is served the agent's own stream, not global",
         %{agent: agent, own: own} do
      for filter <- [[], [type: :agent_started], [limit: 5]] do
        assert {filter, served(Historian.authorize_query(agent, [stream: own] ++ filter))} ==
                 {filter, {:served, [{own, "sig_own"}]}}
      end
    end

    test "security regression: an empty or nil scope is not the minted parent", %{agent: agent} do
      # `arbor://historian/query/` parses to the minted parent itself, so an
      # empty stream or category was authorized by it and then read `global`.
      for {query_opts, reason} <- [
            {[stream: ""], :invalid_stream},
            {[stream: nil], :invalid_stream},
            {[stream: "", type: :agent_started], :invalid_stream},
            {[category: nil], :invalid_category},
            {[category: :""], :invalid_category}
          ] do
        assert {query_opts, served(Historian.authorize_query(agent, query_opts))} ==
                 {query_opts, {:error, {:invalid_query_options, reason}}}
      end
    end
  end

  # A successful read reduced to where each entry came from.
  defp served({:ok, entries}) when is_list(entries),
    do: {:served, Enum.map(entries, &{&1.stream_id, &1.signal_id})}

  defp served(other), do: other
end
