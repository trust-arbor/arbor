defmodule Arbor.Historian.PublicBoundaryTest do
  use ExUnit.Case, async: true

  alias Arbor.Historian
  alias Arbor.Historian.AuthorityAuditPuller

  test "authority audit puller stays behind the Historian facade" do
    view = Boundary.Mix.View.build()

    assert %{name: Historian, exports: exports} =
             Boundary.for_module(view, AuthorityAuditPuller)

    refute AuthorityAuditPuller in exports
    assert Code.ensure_loaded?(Historian)
    assert function_exported?(Historian, :flush_authority_audit, 0)
  end
end
