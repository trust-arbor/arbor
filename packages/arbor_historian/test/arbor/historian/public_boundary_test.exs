defmodule Arbor.Historian.PublicBoundaryTest do
  use ExUnit.Case, async: true

  alias Arbor.Historian
  alias Arbor.Historian.AuthorityAuditPuller
  alias Arbor.Historian.Config
  alias Arbor.Historian.StreamIds
  alias Arbor.Historian.Taint
  alias Arbor.Historian.TaintQuery

  @historian_source Path.expand("../../../lib/arbor/historian.ex", __DIR__)

  test "OTP Application is exported only for test fixtures" do
    {:defmodule, _, [_module, [do: body]]} =
      @historian_source |> File.read!() |> Code.string_to_quoted!()

    expressions =
      case body do
        {:__block__, _, nodes} -> nodes
        node -> [node]
      end

    branches =
      for {:if, _, [condition, branches]} <- expressions,
          Macro.to_string(condition) == "Mix.env() == :test",
          do: branches

    assert [branches] = branches

    test_opts = branches |> Keyword.fetch!(:do) |> boundary_opts()
    production_opts = branches |> Keyword.fetch!(:else) |> boundary_opts()

    assert Keyword.fetch!(test_opts, :top_level?) == true
    assert Keyword.fetch!(production_opts, :top_level?) == true

    assert Macro.to_string(Keyword.fetch!(test_opts, :deps)) ==
             Macro.to_string(Keyword.fetch!(production_opts, :deps))

    assert Enum.map(Keyword.fetch!(test_opts, :exports), &Macro.to_string/1) == [
             "Application",
             "Contracts.AuthoritySource",
             "Contracts.Authorizer",
             "Contracts.Observation",
             "Taint"
           ]

    assert Enum.map(Keyword.fetch!(production_opts, :exports), &Macro.to_string/1) == [
             "Contracts.AuthoritySource",
             "Contracts.Authorizer",
             "Contracts.Observation",
             "Taint"
           ]

    view = Boundary.Mix.View.build()

    assert %{name: Historian, exports: exports} =
             Boundary.for_module(view, Arbor.Historian.Application)

    assert Arbor.Historian.Application in exports
    assert Application.spec(:arbor_historian, :mod) == {Arbor.Historian.Application, []}
    assert Code.ensure_loaded?(Arbor.Historian.Application)
    assert function_exported?(Arbor.Historian.Application, :audit_puller_test_spec, 1)

    assert %{id: Arbor.Historian.AuthorityAuditPuller} =
             Arbor.Historian.Application.audit_puller_test_spec(poll_interval_ms: 25)
  end

  test "authority audit puller stays behind the Historian facade" do
    view = Boundary.Mix.View.build()

    assert %{name: Historian, exports: exports} =
             Boundary.for_module(view, AuthorityAuditPuller)

    refute AuthorityAuditPuller in exports
    assert Code.ensure_loaded?(Historian)
    assert function_exported?(Historian, :flush_authority_audit, 0)
  end

  test "agent stream IDs come from the facade while the builder stays private" do
    view = Boundary.Mix.View.build()

    assert %{name: Historian, exports: exports} = Boundary.for_module(view, StreamIds)
    refute StreamIds in exports
    assert Historian.agent_stream_id("agent_x") == "agent:agent_x"
  end

  test "configuration stays behind the facade" do
    view = Boundary.Mix.View.build()

    assert %{name: Historian, exports: exports} = Boundary.for_module(view, Config)
    refute Config in exports
    assert Code.ensure_loaded?(Historian)
    assert function_exported?(Historian, :read_authoritative_event_stream, 2)
  end

  test "taint queries have one public home and keep their implementation private" do
    view = Boundary.Mix.View.build()

    assert %{name: Historian, exports: exports} = Boundary.for_module(view, TaintQuery)
    assert Taint in exports
    refute TaintQuery in exports

    assert Code.ensure_loaded?(Taint)
    assert Code.ensure_loaded?(Historian)

    for {function, arities} <- [
          trace: [1, 2],
          flow: [1, 2],
          events: [0, 1],
          summary: [1, 2]
        ],
        arity <- arities do
      assert function_exported?(Taint, function, arity)
    end

    for {function, arities} <- [
          trace_taint: [1, 2],
          taint_flow: [1, 2],
          taint_events: [0, 1],
          taint_summary: [1, 2]
        ],
        arity <- arities do
      refute function_exported?(Historian, function, arity)
    end
  end

  test "Historian does not publish an Orchestrator-specific cluster query" do
    assert Code.ensure_loaded?(Historian)
    refute function_exported?(Historian, :cluster_pipeline_events, 1)
    refute function_exported?(Historian, :cluster_pipeline_events, 2)
    refute File.read!(@historian_source) =~ "orchestrator:pipeline:"
  end

  test "Historian leaves product channel reconstruction outside its generic facade" do
    assert Code.ensure_loaded?(Historian)

    for function <- [:channel_history, :channel_membership, :agent_channels],
        arity <- [1, 2] do
      refute function_exported?(Historian, function, arity)
    end

    assert function_exported?(Historian, :query, 1)
    assert function_exported?(Historian, :for_category, 2)
  end

  test "Historian exposes local recent queries without an unowned cluster RPC helper" do
    assert Code.ensure_loaded?(Historian)
    refute function_exported?(Historian, :cluster_recent, 0)
    refute function_exported?(Historian, :cluster_recent, 1)
    assert function_exported?(Historian, :recent, 0)
    assert function_exported?(Historian, :recent, 1)
  end

  test "unused agent-authorized query shortcuts stay off the public facade" do
    assert Code.ensure_loaded?(Historian)

    for {function, arities} <- [
          authorize_for_category: [2, 3, 4],
          authorize_for_agent: [2, 3, 4],
          authorize_recent: [1, 2, 3]
        ],
        arity <- arities do
      refute function_exported?(Historian, function, arity)
    end

    for arity <- [1, 2, 3] do
      assert function_exported?(Historian, :authorize_query, arity)
    end
  end

  defp boundary_opts({:use, _, [{:__aliases__, _, [:Boundary]}, opts]}), do: opts
end
