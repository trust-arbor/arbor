defmodule Arbor.Actions.HistorianCallerSecurityRegressionTest do
  @moduledoc """
  Security regression: `historian_reconstruct_state` and `historian_causality_tree`
  did not pass on who was asking. With `arbor://historian/query`, which is meant to
  open an agent's own stream, they read any stream. They return no event that
  `historian_query_events` would refuse to the same agent.
  """
  use ExUnit.Case, async: false

  alias Arbor.Actions
  alias Arbor.Actions.Historian.{CausalityTree, QueryEvents, ReconstructState}
  alias Arbor.Historian
  alias Arbor.Persistence.Event
  alias Arbor.Persistence.EventLog.ETS, as: EventLog
  alias Arbor.Security
  alias Arbor.Trust

  @moduletag :fast
  @moduletag :security_regression

  @start ~U[2026-12-23 12:00:00Z]
  @later "2026-12-24T00:00:00Z"

  defmodule Pending do
    @behaviour Arbor.Historian.Contracts.Authorizer

    @impl true
    def authorize(_principal, _resource, _action, _opts),
      do: {:ok, :pending_approval, "proposal_test"}

    @impl true
    def authorize_self_scoped(principal, resource, _owner, _parent, action, opts),
      do: authorize(principal, resource, action, opts)
  end

  setup do
    log = __MODULE__.Log
    start_supervised!({EventLog, name: log})
    put_env(:durable_event_log_target, %{name: log, backend: EventLog, opts: []})

    agent_id = "agent_history_#{System.unique_integer([:positive])}"
    on_exit(fn -> Security.TestCapabilityMutation.revoke_all(agent_id) end)
    grant(agent_id, "")

    own = Historian.agent_stream_id(agent_id)
    other = Historian.agent_stream_id("agent_someone_else")

    # In the global stream, `denial` is the only link between `request` and `retry`.
    for {{stream, id, type, cause}, second} <-
          Enum.with_index([
            {own, "own_1", "activity:agent_started", nil},
            {own, "own_2", "activity:agent_stopped", nil},
            {other, "other", "activity:agent_started", nil},
            {"shell:execution", "command", "shell:command_completed", nil},
            {"global", "request", "activity:agent_started", nil},
            {"global", "denial", "security:authorization_denied", "request"},
            {"global", "retry", "activity:agent_started", "denial"},
            {"global", "note", "activity:agent_stopped", "request"}
          ]) do
      event =
        Event.new(stream, "arbor.historian." <> type, %{},
          id: id,
          causation_id: cause,
          timestamp: DateTime.add(@start, second, :second)
        )

      {:ok, _events} = EventLog.append(stream, event, name: log)
    end

    {:ok, agent_id: agent_id, own: own, streams: [own, other, "shell:execution", "global"]}
  end

  test "security regression: a stream is reconstructed only for an agent that may query it",
       ctx do
    assert served(ctx, &reconstruct/2) == [["own_1", "own_2"], :refused, :refused, :refused]

    for scope <- ["/shell:execution", "/global", "/general", "/security"] do
      grant(ctx.agent_id, scope)
      assert {scope, served(ctx, &reconstruct/2)} == {scope, served(ctx, &query/2)}
    end
  end

  test "security regression: a causal chain needs the permission for the whole history", ctx do
    assert chain(ctx, "request") == :refused
    assert chain(ctx, "own_1") == :refused
  end

  test "security regression: a causal chain shows security events only with their permission",
       ctx do
    grant(ctx.agent_id, "/general")
    assert chain(ctx, "request") == ["request", "note"]
    assert chain(ctx, "retry") == ["retry"]

    grant(ctx.agent_id, "/security")
    assert chain(ctx, "request") == ["request", "denial", "retry", "note"]
    assert chain(ctx, "retry") == ["request", "denial", "retry"]
  end

  test "a grant for one session opens the history in that session only", ctx do
    for scope <- ["/global", "/general", "/security"],
        do: grant(ctx.agent_id, scope, session_id: "session_1")

    for {context, chain, global} <- [
          {%{}, :refused, :refused},
          {%{session_id: "session_2"}, :refused, :refused},
          {%{session_id: "session_1"}, ["request", "denial", "retry"],
           ["request", "denial", "retry", "note"]}
        ] do
      ctx = Map.put(ctx, :context, context)
      assert {context, chain(ctx, "retry")} == {context, chain}
      assert {context, reconstruct(ctx, "global")} == {context, global}
    end
  end

  test "a permission that a person has to confirm opens nothing yet", ctx do
    put_env(:authorizer, Pending)
    answer = {:ok, %{status: "pending_approval", proposal_id: "proposal_test"}}

    assert run(ctx, QueryEvents, %{stream: ctx.own}) == answer
    assert run(ctx, ReconstructState, %{stream: ctx.own, as_of: @later}) == answer
    assert run(ctx, CausalityTree, %{event_id: "request"}) == answer
  end

  test "a rule that blocks the agent's own stream holds, although the parent opens it", ctx do
    for {module, opts} <- [
          {Trust.EventStore, []},
          {Trust.Store, []},
          {Trust.Manager, [circuit_breaker: false, decay: false, event_store: true]}
        ],
        is_nil(Process.whereis(module)),
        do: start_supervised!({module, opts})

    query = "arbor://historian/query"
    rules = %{query => :auto, "#{query}/#{ctx.own}" => :block}
    {:ok, _profile} = Trust.create_trust_profile(ctx.agent_id)
    {:ok, _profile} = Trust.Store.update_profile(ctx.agent_id, &%{&1 | rules: rules})

    assert run(ctx, QueryEvents, %{}) == {:error, :unauthorized}

    assert run(ctx, ReconstructState, %{stream: ctx.own, as_of: @later}) ==
             {:error, :unauthorized}
  end

  test "the trusted host names no agent and reads everything", ctx do
    host = Map.put(ctx, :agent_id, nil)

    assert served(host, &reconstruct/2) == [
             ["own_1", "own_2"],
             ["other"],
             ["command"],
             ["request", "denial", "retry", "note"]
           ]

    assert chain(host, "retry") == ["request", "denial", "retry"]
  end

  test "the state is the one at the time that was asked for", ctx do
    params = %{stream: ctx.own, as_of: DateTime.to_iso8601(@start)}
    assert {:ok, %{event_count: 1, state: state}} = run(ctx, ReconstructState, params)
    assert %{last_event_type: :agent_started, event_types: [:agent_started]} = state

    assert {:ok, %{event_count: 2, state: state}} =
             run(ctx, ReconstructState, %{params | as_of: @later})

    assert %{last_event_type: :agent_stopped, event_types: [:agent_stopped, :agent_started]} =
             state
  end

  defp grant(agent_id, scope, opts \\ []) do
    fixture = [principal: agent_id, resource: "arbor://historian/query" <> scope] ++ opts
    {:ok, _grant} = Security.grant_fixture(fixture)
  end

  defp served(ctx, read), do: Enum.map(ctx.streams, &read.(ctx, &1))

  defp query(ctx, stream), do: ctx |> run(QueryEvents, %{stream: stream}) |> ids(:events)

  defp reconstruct(ctx, stream) do
    params = %{stream: stream, as_of: @later, include_events: true}
    ctx |> run(ReconstructState, params) |> ids(:events)
  end

  defp chain(ctx, id), do: ctx |> run(CausalityTree, %{event_id: id}) |> ids(:chain)

  defp run(%{agent_id: nil}, action, params), do: action.run(params, %{})

  defp run(ctx, action, params),
    do: Actions.authorize_and_execute(ctx.agent_id, action, params, ctx[:context] || %{})

  defp ids({:error, "Unauthorized: " <> _reason}, _key), do: :refused
  defp ids({:ok, result}, key), do: Enum.map(Map.fetch!(result, key), & &1.signal_id)

  defp put_env(key, value) do
    previous = Application.fetch_env(:arbor_historian, key)
    Application.put_env(:arbor_historian, key, value)

    on_exit(fn ->
      case previous do
        {:ok, old} -> Application.put_env(:arbor_historian, key, old)
        :error -> Application.delete_env(:arbor_historian, key)
      end
    end)
  end
end
