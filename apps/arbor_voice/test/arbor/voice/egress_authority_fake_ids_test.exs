defmodule Arbor.Voice.EgressAuthorityFakeIdsTest do
  use ExUnit.Case, async: false

  alias Arbor.Voice.EgressAuthority
  alias Arbor.Voice.Test.EgressAuthorityFakes
  alias Arbor.Voice.Test.EgressAuthorityFakes.Store

  @moduletag :fast
  @lifecycle_store :arbor_voice_egress_fake_store_lifecycle_test

  test "a delayed revoke from an earlier reset cannot revoke a later grant" do
    on_exit(fn -> EgressAuthorityFakes.reset() end)

    EgressAuthorityFakes.reset()
    store = Process.whereis(Store)
    earlier_id = EgressAuthorityFakes.next_capability_id()

    earlier = %{
      id: earlier_id,
      kind: :route,
      principal_id: "agent_earlier",
      resource_uri: "arbor://voice/test/earlier",
      revoked: false
    }

    EgressAuthorityFakes.put_capability(earlier)
    assert EgressAuthorityFakes.capability(earlier_id) == earlier

    EgressAuthorityFakes.reset()
    assert Process.whereis(Store) == store
    assert EgressAuthorityFakes.capabilities() == %{}

    current_id = EgressAuthorityFakes.next_capability_id()
    further_ids = for _ <- 1..16, do: EgressAuthorityFakes.next_capability_id()

    current = %{
      id: current_id,
      kind: :route,
      principal_id: "agent_current",
      resource_uri: "arbor://voice/test/current",
      revoked: false
    }

    EgressAuthorityFakes.put_capability(current)

    for id <- [earlier_id, current_id | further_ids] do
      assert EgressAuthority.canonical_capability_id?(id)
    end

    assert {:error, :not_found} = EgressAuthorityFakes.revoke_capability(earlier_id)
    assert EgressAuthorityFakes.capability(current_id) == current
    assert EgressAuthorityFakes.active_capabilities() == [current]
  end

  test "the named fake Store outlives the process that starts it" do
    test_process = self()

    on_exit(fn ->
      if pid = Process.whereis(@lifecycle_store) do
        Agent.stop(pid)
      end
    end)

    refute Process.whereis(@lifecycle_store)

    starter =
      Task.async(fn ->
        Store.ensure_started(@lifecycle_store)
        store = Process.whereis(@lifecycle_store)
        send(test_process, {:store_ready, store, Process.info(store, :links)})

        receive do
          :finish -> :ok
        end
      end)

    assert_receive {:store_ready, store, {:links, links}}
    refute starter.pid in links

    send(starter.pid, :finish)
    assert :ok = Task.await(starter)
    assert Process.alive?(store)
  end
end
