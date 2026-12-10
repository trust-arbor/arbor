defmodule Arbor.RepoGuards.TrustGrantOwnerPublicStatusTest do
  use ExUnit.Case, async: true

  @moduletag :fast

  test "operator provisioning takes its capability URI from public Trust status" do
    task = Mix.Tasks.Arbor.Trust.GrantOwner
    assert Code.ensure_loaded?(task)

    beam_path = :code.which(task)
    assert is_list(beam_path)
    assert {:ok, {^task, [imports: imports]}} = :beam_lib.chunks(beam_path, [:imports])

    assert {Arbor.Trust, :capability_grant_owner_status, 0} in imports

    refute Enum.any?(imports, fn {module, _function, _arity} ->
             module == Arbor.Trust.CapabilityGrantOwner
           end)
  end
end
