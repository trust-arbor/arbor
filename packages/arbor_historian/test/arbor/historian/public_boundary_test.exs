defmodule Arbor.Historian.PublicBoundaryTest do
  use ExUnit.Case, async: true

  alias Arbor.Historian
  alias Arbor.Historian.AuthorityAuditPuller
  alias Arbor.Historian.Config
  alias Arbor.Historian.StreamIds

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
end
