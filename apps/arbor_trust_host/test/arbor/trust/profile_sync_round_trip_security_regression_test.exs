defmodule Arbor.Trust.ProfileSyncRoundTripSecurityRegressionTest do
  @moduledoc """
  Security regression: Trust profile sync through the product transport.

  Nothing here is a double except the durable backend: the real Signals bus
  and relay admission, the real `Arbor.Trust.Host.ProfileSync` subscription
  and the real `Arbor.Trust.Store`.

  The Store used to decide whether a sync signal was its own echo from the
  `origin_node` a publisher writes into the payload. Any process on the node
  could publish `trust.profile_deleted` with a payload naming another node and
  have the Store drop a failed-deletion tombstone, so the next read served the
  undeleted durable profile with its old rules. The bus stamps the publishing
  node on the signal envelope whatever the payload says; a peer's signal is
  stamped by the relay with the peer it arrived from.
  """
  use ExUnit.Case, async: false

  alias Arbor.Contracts.Trust.Profile
  alias Arbor.Signals.TestSupport.Runtime, as: SignalsRuntime
  alias Arbor.Trust.Store

  @moduletag :fast
  @moduletag :security_regression

  @peer :"peer@profile-sync-round-trip.test"
  @forged :"forged@profile-sync-round-trip.test"
  @failed_deletions {Store, :failed_durable_deletions}
  @read_uri "arbor://fs/read"
  @arrival_timeout 5_000

  defmodule Backend do
    @moduledoc false
    @state_key {__MODULE__, :state}
    @initial %{records: %{}, fail_deletes?: false}

    def reset, do: :persistent_term.put(@state_key, @initial)
    def erase, do: :persistent_term.erase(@state_key)
    def fail_deletes?(value), do: update(&Map.put(&1, :fail_deletes?, value))
    def row?(key), do: Map.has_key?(state().records, key)

    # What a peer does to the shared durable store behind this node's back.
    def peer_delete(key) do
      update(fn state -> update_in(state.records, &Map.delete(&1, key)) end)
    end

    def put(key, record, _opts) do
      update(fn state -> put_in(state.records[key], record) end)
      :ok
    end

    def delete(key, _opts) do
      if state().fail_deletes? do
        {:error, :simulated_backend_failure}
      else
        peer_delete(key)
        :ok
      end
    end

    def get(key, _opts) do
      case Map.fetch(state().records, key) do
        {:ok, record} -> {:ok, record}
        :error -> {:error, :not_found}
      end
    end

    def list(_opts), do: {:ok, state().records |> Map.keys() |> Enum.sort()}

    defp state, do: :persistent_term.get(@state_key, @initial)
    defp update(update), do: :persistent_term.put(@state_key, update.(state()))
  end

  setup do
    assert :ok = SignalsRuntime.restore_runtime_fixture()

    assert Application.get_env(:arbor_trust, :profile_sync_transport) ==
             Arbor.Trust.Host.ProfileSync

    Backend.reset()

    # The failed-deletion set outlives the Store on purpose. Put it back as
    # found so these tests leave no markers behind for other test modules.
    failed_before = :persistent_term.get(@failed_deletions, :unset)

    on_exit(fn ->
      Backend.erase()

      case failed_before do
        :unset -> :persistent_term.erase(@failed_deletions)
        failed -> :persistent_term.put(@failed_deletions, failed)
      end
    end)

    store = start_store!()
    agent_id = "agent_profile_sync_round_trip_#{System.unique_integer([:positive])}"
    :ok = Store.store_profile(permissive_profile(agent_id))

    {:ok, store: store, agent_id: agent_id}
  end

  describe "security regression: the Store's own broadcast" do
    test "comes back stamped with this node and is ignored", %{store: store, agent_id: agent_id} do
      echo = await_arrival(store, :profile_updated, agent_id: agent_id)

      # The round trip the Store relies on: the envelope carries the bus stamp.
      assert echo.origin_node == node()
      assert echo.data.origin_node == node()
      assert Store.profile_exists?(agent_id)
    end
  end

  describe "security regression: a failed-deletion tombstone" do
    setup %{agent_id: agent_id} do
      Backend.fail_deletes?(true)

      assert {:error, {:trust_profile_persist_failed, :simulated_backend_failure}} =
               Store.delete_profile(agent_id)

      assert Backend.row?(agent_id)
      assert_tombstone(agent_id)
      :ok
    end

    test "survives a profile_deleted published on this node whose payload claims a remote origin",
         %{store: store, agent_id: agent_id} do
      delivered =
        publish_local(store, :profile_deleted, %{agent_id: agent_id, origin_node: @forged})

      # The publisher chose the payload. It did not get to choose the stamp.
      assert delivered.data.origin_node == @forged
      assert delivered.origin_node == node()

      assert_tombstone(agent_id)
      # The marker, not only the cached entry, is what keeps a reload denied.
      restart_store!()
      assert_tombstone(agent_id)
    end

    test "survives a profile_deleted published on this node with no payload origin",
         %{store: store, agent_id: agent_id} do
      # What `Arbor.Trust.Host.Observation` emits for a trust event.
      delivered = publish_local(store, :profile_deleted, %{agent_id: agent_id})

      refute Map.has_key?(delivered.data, :origin_node)
      assert delivered.origin_node == node()

      assert_tombstone(agent_id)
      restart_store!()
      assert_tombstone(agent_id)
    end

    test "survives a relayed profile_deleted while the durable row still exists",
         %{store: store, agent_id: agent_id} do
      delivered = relay_from_peer(store, :profile_deleted, %{agent_id: agent_id})

      assert delivered.origin_node == @peer
      assert delivered.data.origin_node == @peer

      assert_tombstone(agent_id)
      restart_store!()
      assert_tombstone(agent_id)
    end

    test "is cleared by a relayed profile_deleted once the durable row is really gone",
         %{store: store, agent_id: agent_id} do
      Backend.peer_delete(agent_id)
      relay_from_peer(store, :profile_deleted, %{agent_id: agent_id})

      assert {:error, :not_found} = Store.get_profile(agent_id)
      restart_store!()
      assert {:error, :not_found} = Store.get_profile(agent_id)
    end
  end

  describe "security regression: profile_disabled published on this node" do
    test "cannot tombstone an agent or grow the failed-deletion set",
         %{store: store, agent_id: agent_id} do
      failed_before = failed_deletions()
      {:ok, cached_before} = Store.list_profiles(limit: 1_000)

      publish_local(store, :profile_disabled, %{agent_id: agent_id, origin_node: @forged})

      for index <- 1..10 do
        fresh = "#{agent_id}_forged_#{index}"
        publish_local(store, :profile_disabled, %{agent_id: fresh, origin_node: @forged})
        assert {:error, :not_found} = Store.get_profile(fresh)
      end

      assert failed_deletions() == failed_before
      assert {:ok, ^cached_before} = Store.list_profiles(limit: 1_000)
      assert_permissive(agent_id)
    end
  end

  describe "security regression: a mis-shaped profile sync signal" do
    test "published on this node leaves the Store alive and the profile served",
         %{store: store, agent_id: agent_id} do
      for type <- [:profile_updated, :profile_deleted, :profile_disabled],
          data <- [
            %{agent_id: 42, origin_node: @forged},
            %{agent_id: "", origin_node: @forged},
            %{origin_node: @forged},
            %{agent_id: 42},
            %{}
          ] do
        publish_local(store, type, data)
        assert_permissive(agent_id)
      end
    end

    test "relayed from a peer leaves the Store alive and the profile served",
         %{store: store, agent_id: agent_id} do
      for type <- [:profile_updated, :profile_deleted, :profile_disabled],
          data <- [%{agent_id: 42}, %{agent_id: ""}, %{}] do
        relay_from_peer(store, type, data)
        assert_permissive(agent_id)
      end
    end
  end

  describe "genuine cluster invalidation still works after the security regression fix" do
    test "a relayed profile_updated makes the next read reload the durable row",
         %{store: store, agent_id: agent_id} do
      # A peer rewrote the shared durable row and then broadcast.
      {:ok, record} = Backend.get(agent_id, [])
      :ok = Backend.put(agent_id, %{record | data: %{record.data | baseline: :block}}, [])
      assert_permissive(agent_id)

      delivered = relay_from_peer(store, :profile_updated, %{agent_id: agent_id})

      assert delivered.origin_node == @peer
      assert {:ok, %Profile{baseline: :block, frozen: false}} = Store.get_profile(agent_id)
    end

    test "a relayed profile_disabled installs a deny-all tombstone that survives a restart",
         %{store: store, agent_id: agent_id} do
      relay_from_peer(store, :profile_disabled, %{agent_id: agent_id})

      assert_tombstone(agent_id)
      restart_store!()
      assert_tombstone(agent_id)
    end

    test "a relayed signal cannot pass as this node's echo", %{store: store, agent_id: agent_id} do
      # The relay overwrites whatever origin the peer wrote into the payload.
      delivered =
        relay_from_peer(store, :profile_disabled, %{agent_id: agent_id, origin_node: node()})

      assert delivered.origin_node == @peer
      assert delivered.data.origin_node == @peer
      assert_tombstone(agent_id)
    end
  end

  # Publishes through the public Signals facade, as any process on this node
  # can, and returns the signal exactly as the Store's subscription got it.
  defp publish_local(store, type, data) do
    probe = probe()
    assert :ok = Arbor.Signals.emit(:trust, type, Map.put(data, :probe, probe))
    await_arrival(store, type, probe: probe)
  end

  # Hands the relay a batch as if it had arrived from `@peer`. This is the
  # relay's own admission path: it stamps the peer on the envelope and
  # publishes through the bus with the relay's custody proof.
  defp relay_from_peer(store, type, data) do
    probe = probe()
    signal = SignalsRuntime.build_signal_fixture(:trust, type, Map.put(data, :probe, probe))
    assert :ok = SignalsRuntime.receive_relay_batch_fixture([signal], @peer)
    await_arrival(store, type, probe: probe)
  end

  defp probe, do: "probe_#{System.unique_integer([:positive])}"

  # Waits until the Store has taken the matching signal off its mailbox, then
  # until it has finished handling it: the call is queued behind the signal.
  defp await_arrival(store, type, [{key, value}]) do
    assert_receive {:store_received, ^store, %{type: ^type, data: %{^key => ^value}} = signal},
                   @arrival_timeout,
                   "the Store never received #{type} with #{key}=#{inspect(value)}"

    try do
      _stats = Store.get_cache_stats()
    catch
      :exit, reason ->
        flunk("Trust.Store died handling #{inspect(signal)}: #{inspect(reason)}")
    end

    assert Process.whereis(Store) == store,
           "Trust.Store was restarted while handling #{inspect(signal)}"

    signal
  end

  defp start_store! do
    store = start_supervised!({Store, [persistence: :durable, durable_backend: Backend]})
    observe_arrivals(store)
    store
  end

  defp restart_store! do
    :ok = stop_supervised!(Store)
    start_store!()
  end

  # Reports every sync signal the Store dequeues to the test process. `:sys`
  # raises the `{:in, message}` event just before the callback runs.
  defp observe_arrivals(store) do
    test = self()

    :ok =
      :sys.install(
        store,
        {fn
           state, {:in, {:signal_received, signal}}, _process ->
             send(test, {:store_received, store, signal})
             state

           state, _event, _process ->
             state
         end, nil}
      )
  end

  defp failed_deletions, do: :persistent_term.get(@failed_deletions, MapSet.new())

  defp assert_permissive(agent_id) do
    assert {:ok, %Profile{baseline: :allow, frozen: false, rules: %{@read_uri => :auto}}} =
             Store.get_profile(agent_id)
  end

  defp assert_tombstone(agent_id) do
    assert {:ok, %Profile{} = profile} = Store.get_profile(agent_id)
    assert profile.frozen
    assert profile.frozen_reason == :profile_deleted
    assert profile.baseline == :block
    assert profile.rules == %{}
    assert map_size(profile.egress_modes) > 0
    assert Enum.all?(profile.egress_modes, fn {_tier, mode} -> mode == :block end)
  end

  defp permissive_profile(agent_id) do
    {:ok, profile} = Profile.new(agent_id)
    %{profile | baseline: :allow, rules: %{@read_uri => :auto}}
  end
end
