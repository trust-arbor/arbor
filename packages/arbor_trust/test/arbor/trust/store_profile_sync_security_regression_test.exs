defmodule Arbor.Trust.StoreProfileSyncSecurityRegressionTest do
  @moduledoc """
  Security regression: the Trust Store's profile-sync handler.

  The Store receives `{:signal_received, signal}` from its profile-sync
  transport. It used to decide whether a signal was this node's own echo from
  `signal.data.origin_node`, a field the publisher writes into the payload.
  Any local publisher could therefore pass as a peer, a `profile_deleted`
  cleared a failed-deletion tombstone without checking that the durable row
  was gone, and a mis-shaped payload crashed the process that owns trust
  profiles.

  These tests drive the real Store process with messages in the shape the
  signal bus delivers. The bus stamps `origin_node` on the signal envelope; a
  publisher cannot choose it.
  """
  use ExUnit.Case, async: false

  alias Arbor.Contracts.Trust.Profile
  alias Arbor.Trust.{Manager, Policy, PolicyHost, Store}

  @moduletag :fast
  @moduletag :security_regression

  @peer :"peer@profile-sync.test"
  @forged :"forged@profile-sync.test"
  @sync_types [:profile_updated, :profile_deleted, :profile_disabled]
  @failed_deletions {Store, :failed_durable_deletions}
  @ignored_event [:arbor, :trust, :profile_sync, :ignored]
  @read_uri "arbor://fs/read"

  defmodule DurableBackend do
    @moduledoc false
    @state_key {__MODULE__, :state}
    @initial %{records: %{}, fail_deletes?: false, fail_reads?: false}

    def reset, do: :persistent_term.put(@state_key, @initial)
    def erase, do: :persistent_term.erase(@state_key)
    def fail_deletes?(value), do: update(&Map.put(&1, :fail_deletes?, value))
    def fail_reads?(value), do: update(&Map.put(&1, :fail_reads?, value))
    def row?(key), do: Map.has_key?(state().records, key)

    # What a peer does to a shared durable store behind this node's back.
    def peer_delete(key),
      do: update(fn state -> update_in(state.records, &Map.delete(&1, key)) end)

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
      if state().fail_reads? do
        {:error, :simulated_backend_failure}
      else
        case Map.fetch(state().records, key) do
          {:ok, record} -> {:ok, record}
          :error -> {:error, :not_found}
        end
      end
    end

    def list(_opts), do: {:ok, state().records |> Map.keys() |> Enum.sort()}

    defp state, do: :persistent_term.get(@state_key, @initial)
    defp update(update), do: :persistent_term.put(@state_key, update.(state()))
  end

  defmodule ObservationProbe do
    @moduledoc false
    @behaviour Arbor.Trust.Contracts.Observation
    @owner {__MODULE__, :owner}

    def watch(owner), do: :persistent_term.put(@owner, owner)
    def unwatch, do: :persistent_term.erase(@owner)

    @impl true
    def emit(category, type, data, _opts) do
      send(:persistent_term.get(@owner), {:observed, category, type, data})
      :ok
    end
  end

  setup do
    case GenServer.whereis(Store) do
      nil -> :ok
      pid -> GenServer.stop(pid, :normal)
    end

    if :ets.info(:trust_profile_cache) != :undefined do
      :ets.delete(:trust_profile_cache)
    end

    DurableBackend.reset()

    # The failed-deletion set outlives the Store on purpose. Put it back as
    # found so these tests leave no markers behind for other test modules.
    failed_before = :persistent_term.get(@failed_deletions, :unset)

    on_exit(fn ->
      DurableBackend.erase()

      case failed_before do
        :unset -> :persistent_term.erase(@failed_deletions)
        failed -> :persistent_term.put(@failed_deletions, failed)
      end
    end)

    {:ok, agent_id: "agent_profile_sync_#{System.unique_integer([:positive])}"}
  end

  describe "security regression: a failed-deletion tombstone" do
    setup %{agent_id: agent_id} do
      store = start_durable_store!()
      start_policy_path!()

      # An untouched agent with the same rules shows that a later :block is
      # this agent's tombstone and not a policy path that stopped answering.
      control_id = "#{agent_id}_control"
      :ok = Store.store_profile(permissive_profile(control_id))
      :ok = Store.store_profile(permissive_profile(agent_id))
      assert Policy.effective_mode(agent_id, @read_uri) == :auto

      DurableBackend.fail_deletes?(true)

      assert {:error, {:trust_profile_persist_failed, :simulated_backend_failure}} =
               Store.delete_profile(agent_id)

      assert DurableBackend.row?(agent_id)
      assert_denied(agent_id, control_id)

      {:ok, store: store, control_id: control_id}
    end

    test "survives a profile_deleted published on this node whose payload claims a remote origin",
         %{store: store, agent_id: agent_id, control_id: control_id} do
      deliver(store, local_forgery(:profile_deleted, agent_id))

      assert_denied(agent_id, control_id)
      # The marker, not only the cached entry, is what keeps a reload denied.
      restart_durable_store!()
      assert_denied(agent_id, control_id)
    end

    test "survives a profile_deleted published on this node with no payload origin",
         %{store: store, agent_id: agent_id, control_id: control_id} do
      # What a local observer emits: `%{agent_id: ...}` and nothing else.
      deliver(store, bus_signal(:profile_deleted, %{agent_id: agent_id}, node()))

      assert_denied(agent_id, control_id)
      restart_durable_store!()
      assert_denied(agent_id, control_id)
    end

    test "survives the profile_deleted that the trust event facade publishes on this node",
         %{store: store, agent_id: agent_id, control_id: control_id} do
      observe_trust_events()

      # No forgery involved: a public call makes Trust announce the event
      # under the topic the Store's sync subscription listens to.
      assert :ok = Arbor.Trust.record_trust_event(agent_id, :profile_deleted, %{})
      assert_receive {:observed, :trust, :profile_deleted, published}, 2_000
      assert published == %{agent_id: agent_id}

      # The bus stamps whatever this node publishes with this node.
      deliver(store, bus_signal(:profile_deleted, published, node()))

      assert_denied(agent_id, control_id)
      restart_durable_store!()
      assert_denied(agent_id, control_id)
    end

    test "survives a profile_deleted with no bus-stamped origin",
         %{store: store, agent_id: agent_id, control_id: control_id} do
      # The payload alone says "remote"; nothing the bus stamped backs it.
      deliver(store, :profile_deleted |> remote(agent_id) |> with_envelope_origin(:absent))

      assert_denied(agent_id, control_id)
      restart_durable_store!()
      assert_denied(agent_id, control_id)
    end

    test "survives a remote profile_deleted while the durable row still exists",
         %{store: store, agent_id: agent_id, control_id: control_id} do
      deliver(store, remote(:profile_deleted, agent_id))

      assert DurableBackend.row?(agent_id)
      assert_denied(agent_id, control_id)
      restart_durable_store!()
      assert_denied(agent_id, control_id)
    end

    test "survives a remote profile_deleted when the durable read cannot confirm the row is gone",
         %{store: store, agent_id: agent_id, control_id: control_id} do
      DurableBackend.fail_reads?(true)
      deliver(store, remote(:profile_deleted, agent_id))
      DurableBackend.fail_reads?(false)

      assert_denied(agent_id, control_id)
      restart_durable_store!()
      assert_denied(agent_id, control_id)
    end

    test "survives a remote profile_updated",
         %{store: store, agent_id: agent_id, control_id: control_id} do
      deliver(store, remote(:profile_updated, agent_id))

      assert_denied(agent_id, control_id)
      restart_durable_store!()
      assert_denied(agent_id, control_id)
    end

    test "reports a remote profile_deleted it could not confirm",
         %{store: store, agent_id: agent_id} do
      attach_ignored_telemetry()
      deliver(store, remote(:profile_deleted, agent_id))

      assert_receive {@ignored_event, %{count: 1},
                      %{
                        type: :profile_deleted,
                        reason: :deletion_unconfirmed,
                        agent_id: ^agent_id,
                        origin_node: @peer
                      }}
    end

    test "is cleared by a remote profile_deleted once a durable read confirms the row is gone",
         %{store: store, agent_id: agent_id} do
      {:ok, row} = DurableBackend.get(agent_id, [])

      # The peer's retry removed the shared durable row before it broadcast.
      DurableBackend.peer_delete(agent_id)
      deliver(store, remote(:profile_deleted, agent_id))

      assert {:error, :not_found} = Store.get_profile(agent_id)

      # The marker is gone too: a row a peer writes later is served as written.
      :ok = DurableBackend.put(agent_id, row, [])
      deliver(store, remote(:profile_updated, agent_id))

      assert {:ok, %Profile{baseline: :allow, frozen: false, rules: %{@read_uri => :auto}}} =
               Store.get_profile(agent_id)

      assert Policy.effective_mode(agent_id, @read_uri) == :auto
    end

    test "is still cleared by a later successful local deletion",
         %{store: store, agent_id: agent_id, control_id: control_id} do
      deliver(store, remote(:profile_deleted, agent_id))
      assert_denied(agent_id, control_id)

      DurableBackend.fail_deletes?(false)
      assert :ok = Store.delete_profile(agent_id)
      assert {:error, :not_found} = Store.get_profile(agent_id)

      restart_durable_store!()
      assert {:error, :not_found} = Store.get_profile(agent_id)
    end
  end

  describe "security regression: a tombstone installed by a remote profile_disabled" do
    test "is not dropped by a later remote profile_updated or profile_deleted on a store with no durable row",
         %{agent_id: agent_id} do
      store = start_memory_store!()
      :ok = Store.store_profile(permissive_profile(agent_id))

      deliver(store, remote(:profile_disabled, agent_id))
      assert_tombstone(agent_id)

      deliver(store, remote(:profile_updated, agent_id))
      assert_tombstone(agent_id)

      deliver(store, remote(:profile_deleted, agent_id))
      assert_tombstone(agent_id)
    end
  end

  describe "security regression: a mis-shaped profile sync signal" do
    setup %{agent_id: agent_id} do
      store = start_memory_store!()
      :ok = Store.store_profile(permissive_profile(agent_id))

      # A second agent that a genuine peer disable has tombstoned, so the
      # snapshot also catches a signal that would lift a tombstone.
      disabled_id = "#{agent_id}_disabled"
      deliver(store, remote(:profile_disabled, disabled_id))
      assert MapSet.member?(failed_deletions(), disabled_id)

      {:ok,
       store: store,
       disabled_id: disabled_id,
       targets: [agent_id, disabled_id],
       before: observable_state()}
    end

    test "with no bus-stamped origin leaves the Store alive and its state unchanged", ctx do
      for type <- @sync_types,
          target <- ctx.targets,
          envelope_origin <- [:absent, nil, Atom.to_string(@peer), 42, true, false] do
        signal = type |> remote(target) |> with_envelope_origin(envelope_origin)
        deliver(ctx.store, signal)

        assert observable_state() == ctx.before,
               "#{type} with envelope origin #{inspect(envelope_origin)} changed the Store"
      end

      assert_unchanged_targets(ctx)
    end

    test "with no payload origin leaves the Store alive and its state unchanged", ctx do
      for type <- @sync_types,
          target <- ctx.targets,
          envelope_origin <- [node(), @peer],
          data <- [%{agent_id: target}, %{agent_id: target, permanent: true}, %{}] do
        deliver(ctx.store, bus_signal(type, data, envelope_origin))

        assert observable_state() == ctx.before,
               "#{type} stamped #{envelope_origin} with payload #{inspect(data)} changed the Store"
      end

      assert_unchanged_targets(ctx)
    end

    test "whose payload origin disagrees with the bus-stamped origin leaves the Store alive and its state unchanged",
         ctx do
      for type <- @sync_types,
          target <- ctx.targets,
          {envelope_origin, payload_origin} <- [
            # A local publisher claiming to be a peer.
            {node(), @forged},
            # A remote envelope whose payload claims to be this node's echo.
            {@peer, node()},
            # A remote envelope whose payload names a third node.
            {@peer, @forged},
            # A remote envelope whose payload names the peer, but not as a node.
            {@peer, Atom.to_string(@peer)},
            {@peer, nil}
          ] do
        data = %{agent_id: target, origin_node: payload_origin, permanent: true}
        deliver(ctx.store, bus_signal(type, data, envelope_origin))

        assert observable_state() == ctx.before,
               "#{type} stamped #{envelope_origin} with payload origin " <>
                 "#{inspect(payload_origin)} changed the Store"
      end

      assert_unchanged_targets(ctx)
    end

    test "with a non-binary or empty agent_id leaves the Store alive and its state unchanged",
         %{agent_id: agent_id} = ctx do
      malformed_payloads = [
        %{origin_node: @peer},
        %{agent_id: nil, origin_node: @peer},
        %{agent_id: "", origin_node: @peer},
        %{agent_id: 42, origin_node: @peer},
        %{agent_id: :an_atom, origin_node: @peer},
        %{agent_id: ~c"charlist", origin_node: @peer},
        %{agent_id: [agent_id], origin_node: @peer},
        %{agent_id: {:tuple, agent_id}, origin_node: @peer},
        %{agent_id: %{id: agent_id}, origin_node: @peer},
        %{agent_id: self(), origin_node: @peer},
        %{"agent_id" => agent_id, "origin_node" => Atom.to_string(@peer)},
        %{"agent_id" => agent_id, origin_node: @peer},
        nil,
        "not a map",
        [agent_id: agent_id, origin_node: @peer]
      ]

      for type <- @sync_types, data <- malformed_payloads do
        deliver(ctx.store, bus_signal(type, data, @peer))

        assert observable_state() == ctx.before,
               "#{type} with payload #{inspect(data)} changed the Store"
      end

      assert_unchanged_targets(ctx)
    end

    test "whose type is not one of the sync atoms leaves the Store alive and its state unchanged",
         ctx do
      # The bus matches subscriptions on the stringified type, so a string
      # type reaches the same subscription as the atom a peer Store emits.
      for target <- ctx.targets,
          type <- [
            "profile_updated",
            "profile_deleted",
            "profile_disabled",
            :profile_created,
            nil
          ] do
        deliver(ctx.store, %{remote(:profile_deleted, target) | type: type})
        assert observable_state() == ctx.before, "type #{inspect(type)} changed the Store"
      end

      assert_unchanged_targets(ctx)
    end

    test "that is not a signal envelope at all leaves the Store alive and its state unchanged",
         ctx do
      for signal <- [nil, :garbage, "signal", 42, [], %{}, %{type: :profile_disabled}] do
        deliver(ctx.store, signal)
        assert observable_state() == ctx.before, "#{inspect(signal)} changed the Store"
      end

      assert_unchanged_targets(ctx)
    end

    test "is reported through telemetry", %{store: store, agent_id: agent_id} do
      attach_ignored_telemetry()

      for {reason, signal} <- [
            missing_origin: :profile_updated |> remote(agent_id) |> with_envelope_origin(:absent),
            origin_mismatch: local_forgery(:profile_updated, agent_id),
            missing_payload_origin: bus_signal(:profile_updated, %{agent_id: agent_id}, @peer),
            invalid_agent_id:
              bus_signal(:profile_updated, %{agent_id: 42, origin_node: @peer}, @peer),
            invalid_payload: bus_signal(:profile_updated, "not a map", @peer)
          ] do
        deliver(store, signal)

        assert_receive {@ignored_event, %{count: 1}, %{type: :profile_updated, reason: ^reason}}
      end

      # This node's own echo is expected traffic and is not reported.
      data = %{agent_id: agent_id, origin_node: node(), permanent: true}
      deliver(store, bus_signal(:profile_updated, data, node()))
      refute_received {@ignored_event, _measurements, _metadata}
    end
  end

  describe "security regression: profile_disabled signals published on this node" do
    test "install no tombstone and do not grow the failed-deletion set", %{agent_id: agent_id} do
      store = start_memory_store!()
      :ok = Store.store_profile(permissive_profile(agent_id))

      # Non-vacuous: a genuine remote disable is what grows this set.
      known_peer_disabled = "#{agent_id}_peer_disabled"
      deliver(store, remote(:profile_disabled, known_peer_disabled))
      assert MapSet.member?(failed_deletions(), known_peer_disabled)

      before = observable_state()

      for index <- 1..50 do
        fresh = "#{agent_id}_forged_#{index}"
        deliver(store, local_forgery(:profile_disabled, fresh))
        assert {:error, :not_found} = Store.get_profile(fresh)
        refute MapSet.member?(failed_deletions(), fresh)
      end

      # The stored profile itself is a target too.
      deliver(store, local_forgery(:profile_disabled, agent_id))

      assert observable_state() == before
      assert {:ok, %Profile{baseline: :allow, frozen: false}} = Store.get_profile(agent_id)
    end
  end

  describe "genuine cluster invalidation still works after the security regression fix" do
    test "a remote profile_updated invalidates the cached profile", %{agent_id: agent_id} do
      store = start_memory_store!()
      :ok = Store.store_profile(permissive_profile(agent_id))
      assert {:ok, _cached} = Store.get_profile(agent_id)

      deliver(store, remote(:profile_updated, agent_id))

      # Memory mode has nothing to reload from.
      assert {:error, :not_found} = Store.get_profile(agent_id)
    end

    test "a remote profile_updated makes the next read reload the durable row", %{
      agent_id: agent_id
    } do
      store = start_durable_store!()
      :ok = Store.store_profile(permissive_profile(agent_id))

      # A peer rewrote the shared durable row and then broadcast.
      {:ok, record} = DurableBackend.get(agent_id, [])
      peer_data = %{record.data | baseline: :block, rules: %{}}
      :ok = DurableBackend.put(agent_id, %{record | data: peer_data}, [])
      assert {:ok, %Profile{baseline: :allow}} = Store.get_profile(agent_id)

      deliver(store, remote(:profile_updated, agent_id))

      assert {:ok, %Profile{baseline: :block, rules: rules}} = Store.get_profile(agent_id)
      assert rules == %{}
    end

    test "a remote profile_deleted removes the cached profile", %{agent_id: agent_id} do
      store = start_memory_store!()
      :ok = Store.store_profile(permissive_profile(agent_id))

      deliver(store, remote(:profile_deleted, agent_id))

      assert {:error, :not_found} = Store.get_profile(agent_id)
    end

    test "a remote profile_disabled installs a deny-all tombstone that survives a restart", %{
      agent_id: agent_id
    } do
      store = start_durable_store!()
      :ok = Store.store_profile(permissive_profile(agent_id))

      deliver(store, remote(:profile_disabled, agent_id))

      assert_tombstone(agent_id)
      restart_durable_store!()
      assert_tombstone(agent_id)
    end

    test "this node's own echo is ignored", %{agent_id: agent_id} do
      store = start_memory_store!()
      :ok = Store.store_profile(permissive_profile(agent_id))
      before = observable_state()

      for type <- @sync_types do
        data = %{agent_id: agent_id, origin_node: node(), permanent: true}
        deliver(store, bus_signal(type, data, node()))
        assert observable_state() == before, "own #{type} echo changed the Store"
      end
    end
  end

  # The message a profile-sync transport hands the Store is
  # `{:signal_received, signal}`. `signal` mirrors the signal bus envelope:
  # the bus stamps `origin_node` and `emitter_pid` on it, while `data` is what
  # the publisher wrote, including the publisher's own `origin_node` copy.
  defp bus_signal(type, data, origin_node) do
    %{
      id: "sig_#{System.unique_integer([:positive])}",
      category: :trust,
      type: type,
      data: data,
      timestamp: DateTime.utc_now(),
      source: nil,
      cause_id: nil,
      correlation_id: nil,
      metadata: %{},
      emitter_pid: self(),
      scope: :cluster,
      origin_node: origin_node
    }
  end

  # A peer Store's broadcast as it arrives here: the relay stamps the sending
  # node on the envelope and overwrites the payload copy with the same node.
  defp remote(type, agent_id) do
    bus_signal(type, %{agent_id: agent_id, origin_node: @peer, permanent: true}, @peer)
  end

  # Published on this node (the bus stamps `node()`) with a payload that
  # claims to come from somewhere else.
  defp local_forgery(type, agent_id) do
    bus_signal(type, %{agent_id: agent_id, origin_node: @forged, permanent: true}, node())
  end

  defp with_envelope_origin(signal, :absent), do: Map.delete(signal, :origin_node)
  defp with_envelope_origin(signal, origin), do: %{signal | origin_node: origin}

  # Sends what the transport sends, then waits until the Store has handled it:
  # a call from the same process is queued behind the signal.
  defp deliver(store, signal) do
    send(store, {:signal_received, signal})

    try do
      _stats = Store.get_cache_stats()
    catch
      :exit, reason ->
        flunk("Trust.Store died handling #{inspect(signal)}: #{inspect(reason)}")
    end

    assert Process.whereis(Store) == store,
           "Trust.Store was restarted while handling #{inspect(signal)}"

    assert Process.alive?(store)
    :ok
  end

  defp observable_state do
    %{cache: Store.list_profiles(limit: 1_000), failed_deletions: failed_deletions()}
  end

  defp failed_deletions, do: :persistent_term.get(@failed_deletions, MapSet.new())

  defp assert_unchanged_targets(%{agent_id: agent_id, disabled_id: disabled_id}) do
    assert {:ok, %Profile{baseline: :allow, frozen: false, rules: %{@read_uri => :auto}}} =
             Store.get_profile(agent_id)

    assert_tombstone(disabled_id)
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

  # The tombstone is in place and the decision the rest of Arbor reads is
  # :block, while an untouched agent with the same rules still gets :auto.
  defp assert_denied(agent_id, control_id) do
    assert_tombstone(agent_id)
    assert Policy.effective_mode(agent_id, @read_uri) == :block
    assert Policy.effective_mode(control_id, @read_uri) == :auto
  end

  defp permissive_profile(agent_id) do
    {:ok, profile} = Profile.new(agent_id)
    %{profile | baseline: :allow, rules: %{@read_uri => :auto}}
  end

  defp start_memory_store!, do: start_supervised!({Store, [persistence: :memory]})

  defp start_durable_store! do
    start_supervised!({Store, [persistence: :durable, durable_backend: DurableBackend]})
  end

  defp restart_durable_store! do
    :ok = stop_supervised!(Store)
    start_durable_store!()
  end

  # `Policy.effective_mode/2` fails closed to :block without the policy host
  # and treats a missing Manager as an unavailable trust system.
  defp start_policy_path! do
    if Process.whereis(PolicyHost) == nil, do: start_supervised!(PolicyHost)

    if Process.whereis(Manager) == nil do
      start_supervised!({Manager, [circuit_breaker: false, decay: false, event_store: false]})
    end

    :ok
  end

  # Routes what Trust publishes through its optional observation port to this
  # test, in place of the product adapter that hands it to the signal bus.
  defp observe_trust_events do
    previous = Application.fetch_env(:arbor_trust, :observation)
    ObservationProbe.watch(self())
    Application.put_env(:arbor_trust, :observation, ObservationProbe)

    on_exit(fn ->
      case previous do
        {:ok, provider} -> Application.put_env(:arbor_trust, :observation, provider)
        :error -> Application.delete_env(:arbor_trust, :observation)
      end

      ObservationProbe.unwatch()
    end)
  end

  defp attach_ignored_telemetry do
    owner = self()
    handler = {__MODULE__, make_ref()}

    :ok =
      :telemetry.attach(
        handler,
        @ignored_event,
        fn event, measurements, metadata, _config ->
          send(owner, {event, measurements, metadata})
        end,
        nil
      )

    on_exit(fn -> :telemetry.detach(handler) end)
  end
end
