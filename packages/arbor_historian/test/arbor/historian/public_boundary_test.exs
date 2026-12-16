defmodule Arbor.Historian.PublicBoundaryTest do
  use ExUnit.Case, async: true

  alias Arbor.Historian
  alias Arbor.Historian.AuthorityAuditPuller
  alias Arbor.Historian.Config
  alias Arbor.Historian.StreamIds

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
             "Contracts.Observation"
           ]

    assert Enum.map(Keyword.fetch!(production_opts, :exports), &Macro.to_string/1) == [
             "Contracts.AuthoritySource",
             "Contracts.Authorizer",
             "Contracts.Observation"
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

  defp boundary_opts({:use, _, [{:__aliases__, _, [:Boundary]}, opts]}), do: opts
end
