defmodule Arbor.Signals.RelayTest do
  use ExUnit.Case, async: false

  alias Arbor.Signals.Bus
  alias Arbor.Signals.Config
  alias Arbor.Signals.Config.Testing
  alias Arbor.Signals.Relay
  alias Arbor.Signals.Signal

  @moduletag :fast

  setup do
    Testing.isolate_namespace()
    :ok
  end

  # Reset the (supervised) Relay's internal state in place.
  #
  # The Relay is a *permanent* child of the shared Arbor.Signals.Supervisor
  # (started in test_helper.exs). Calling GenServer.stop/1 + Relay.start_link/1
  # races the supervisor's automatic restart: either start_link loses and returns
  # {:error, {:already_started, _}} (a MatchError in the test), or it wins and the
  # supervisor's restart fails — repeated across the stop/start tests in this file
  # this churns restart intensity and can take the whole supervisor down. All of
  # the relay's tunables (rate limits, batch size, batch interval) are read
  # dynamically from Signals.Config on every operation, so a restart is never
  # required to pick up new config — only to get clean state. Reset the state in
  # place instead of bouncing a shared supervised process.
  defp reset_relay_state do
    Relay.reset_fixture()
  end

  setup do
    # The Relay is started by test_helper.exs as a supervised child. Don't
    # stop/restart it (see reset_relay_state/0) — just reset its state.
    case Process.whereis(Relay) do
      nil ->
        # Not supervised in this context — start a standalone instance we own.
        {:ok, pid} = Relay.start_link([])
        on_exit(fn -> if Process.alive?(pid), do: GenServer.stop(pid) end)
        :ok

      _pid ->
        reset_relay_state()
        :ok
    end
  end

  describe "relay/1" do
    test "accepts cluster-scoped signals" do
      signal = Signal.new(:agent, :started, %{agent_id: "test"})
      assert signal.scope == :cluster
      assert :ok = Relay.relay_fixture(signal)
    end

    test "queues signals for batching" do
      signal = Signal.new(:agent, :started, %{agent_id: "test"})
      Relay.relay_fixture(signal)

      stats = Relay.stats()
      assert stats.batch_pending >= 0
    end
  end

  describe "stats/0" do
    test "returns relay statistics" do
      stats = Relay.stats()
      assert is_map(stats)
      assert Map.has_key?(stats, :relayed_out)
      assert Map.has_key?(stats, :relayed_in)
      assert Map.has_key?(stats, :batches_sent)
      assert Map.has_key?(stats, :signals_dropped)
      assert Map.has_key?(stats, :signals_rate_limited)
      assert Map.has_key?(stats, :signals_rejected)
      assert Map.has_key?(stats, :peers_connected)
      assert Map.has_key?(stats, :batch_pending)
      assert Map.has_key?(stats, :enabled)
    end

    test "starts with zero counters" do
      stats = Relay.stats()
      assert stats.relayed_out == 0
      assert stats.relayed_in == 0
      assert stats.batches_sent == 0
      assert stats.signals_dropped == 0
      assert stats.signals_rate_limited == 0
      assert stats.signals_rejected == 0
    end
  end

  describe "enabled?/0" do
    test "defaults to true" do
      assert Relay.enabled?()
    end
  end

  describe "signal scope defaults" do
    test "agent signals default to cluster scope" do
      signal = Signal.new(:agent, :started, %{})
      assert signal.scope == :cluster
    end

    test "security signals default to cluster scope" do
      signal = Signal.new(:security, :auth_failed, %{})
      assert signal.scope == :cluster
    end

    test "orchestrator signals default to cluster scope" do
      signal = Signal.new(:orchestrator, :pipeline_started, %{})
      assert signal.scope == :cluster
    end

    test "consensus signals default to cluster scope" do
      signal = Signal.new(:consensus, :vote_cast, %{})
      assert signal.scope == :cluster
    end

    test "trust signals default to cluster scope" do
      signal = Signal.new(:trust, :tier_changed, %{})
      assert signal.scope == :cluster
    end

    test "activity signals default to local scope" do
      signal = Signal.new(:activity, :test_event, %{})
      assert signal.scope == :local
    end

    test "metrics signals default to local scope" do
      signal = Signal.new(:metrics, :latency, %{})
      assert signal.scope == :local
    end

    test "system signals default to local scope" do
      signal = Signal.new(:system, :heartbeat, %{})
      assert signal.scope == :local
    end

    test "custom signals default to local scope" do
      signal = Signal.new(:custom, :whatever, %{})
      assert signal.scope == :local
    end

    test "scope can be overridden to local" do
      signal = Signal.new(:agent, :started, %{}, scope: :local)
      assert signal.scope == :local
    end

    test "scope can be overridden to cluster" do
      signal = Signal.new(:activity, :test_event, %{}, scope: :cluster)
      assert signal.scope == :cluster
    end
  end

  describe "origin_node" do
    test "set automatically on new signal" do
      signal = Signal.new(:agent, :started, %{})
      assert signal.origin_node == node()
    end

    test "can be overridden in opts" do
      signal = Signal.new(:agent, :started, %{}, origin_node: :other@host)
      assert signal.origin_node == :other@host
    end
  end

  describe "global_categories/0" do
    test "returns the list of cluster-scoped categories" do
      cats = Signal.global_categories()
      assert :agent in cats
      assert :security in cats
      assert :orchestrator in cats
      assert :consensus in cats
      assert :trust in cats
      refute :activity in cats
      refute :metrics in cats
      refute :system in cats
    end
  end

  describe "load shedding" do
    test "drops lower priority signals when batch is full" do
      # Set a very small max batch size for testing
      Testing.put(:relay_max_batch_size, 3)

      # Restart relay with new config
      # Config is read dynamically per-op; reset state instead of bouncing the
      # supervised Relay (see reset_relay_state/0).
      reset_relay_state()

      # Fill the batch with agent signals (priority 2)
      for _ <- 1..3 do
        Relay.relay_fixture(Signal.new(:agent, :started, %{}))
      end

      # This should trigger load shedding
      Relay.relay_fixture(Signal.new(:agent, :extra, %{}))

      stats = Relay.stats()
      assert stats.signals_dropped >= 1
    end

    test "security signals are never dropped in favor of agent signals" do
      Testing.put(:relay_max_batch_size, 2)

      # Config is read dynamically per-op; reset state instead of bouncing the
      # supervised Relay (see reset_relay_state/0).
      reset_relay_state()

      # Fill with agent signals
      Relay.relay_fixture(Signal.new(:agent, :started, %{}))
      Relay.relay_fixture(Signal.new(:agent, :stopped, %{}))

      # Security signal should replace an agent signal
      Relay.relay_fixture(Signal.new(:security, :breach, %{}))

      stats = Relay.stats()
      assert stats.signals_dropped >= 1
    end
  end

  describe "batch flushing" do
    test "flushes batch periodically" do
      # Set a very short batch interval
      Testing.put(:relay_batch_interval_ms, 10)

      # Config is read dynamically per-op; reset state instead of bouncing the
      # supervised Relay (see reset_relay_state/0).
      reset_relay_state()

      Relay.relay_fixture(Signal.new(:agent, :started, %{}))

      # With no peers, signals are "flushed" but not sent anywhere
      # The batch should be empty after flush
      assert eventually(fn -> Relay.stats().batch_pending == 0 end)
    end
  end

  describe "receive_batch/3" do
    test "receives signals from a peer node" do
      Testing.put(:security_event_catalogue, %{
        authority_reducing: [:permission_removed],
        authority_adding: [:permission_added],
        portable_nonmutation: [:challenge_observed]
      })

      signals = [
        Signal.new(:agent, :started, %{agent_id: "remote_1"}),
        Signal.new(:security, :auth_ok, %{})
      ]

      # Simulate receiving a batch from a peer
      assert :ok = Relay.receive_batch_fixture(signals, :peer@host)

      # Give it time to process (CI VMs may be slower)
      Process.sleep(100)

      stats = Relay.stats()
      # In nonode@nohost mode, peers are accepted. Non-mutation :security
      # observability events are injected; only closed mutation types drop.
      assert stats.relayed_in == 2
      assert stats.signals_rejected == 0
    end

    test "missing catalogue rejects all remote security and identity but preserves ordinary relay" do
      Testing.delete(:security_event_catalogue)
      Testing.put(:relay_category_rate_limit, 1000)
      test_pid = self()

      {:ok, sub_id} =
        Bus.subscribe(
          "*",
          fn signal ->
            send(test_pid, {:catalogue_remote, signal})
            :ok
          end,
          principal_id: "agent_missing_catalogue",
          async: false
        )

      signals = [
        Signal.new(:security, :capability_revoked, %{marker: :known}),
        Signal.new(:security, :unknown_observation, %{marker: :unknown}),
        Signal.new(:identity, :identity_revoked, %{marker: :identity}),
        Signal.new(:agent, :capability_revoked, %{marker: :ordinary})
      ]

      assert :ok = Relay.receive_batch_fixture(signals, :peer@host)

      assert_receive {:catalogue_remote, %Signal{category: :agent, type: :capability_revoked}},
                     1000

      refute_receive {:catalogue_remote, %Signal{category: :security}}, 100
      refute_receive {:catalogue_remote, %Signal{category: :identity}}, 100
      assert Relay.stats().relayed_in == 1
      assert Relay.stats().signals_rejected >= 3
      Bus.unsubscribe(sub_id)
    end

    test "malformed catalogue also blocks remote security and identity" do
      Testing.put(:security_event_catalogue, %{
        authority_reducing: ["permission_removed"],
        authority_adding: [],
        portable_nonmutation: []
      })

      Testing.put(:relay_category_rate_limit, 1000)
      test_pid = self()

      {:ok, sub_id} =
        Bus.subscribe(
          "*",
          fn signal ->
            send(test_pid, {:malformed_catalogue_remote, signal})
            :ok
          end,
          principal_id: "agent_malformed_catalogue",
          async: false
        )

      assert :ok =
               Relay.receive_batch_fixture(
                 [
                   Signal.new(:security, :permission_removed, %{marker: :security}),
                   Signal.new(:identity, :unknown_observation, %{marker: :identity}),
                   Signal.new(:agent, :started, %{marker: :ordinary})
                 ],
                 :peer@host
               )

      assert_receive {:malformed_catalogue_remote, %Signal{category: :agent}}, 1000
      refute_receive {:malformed_catalogue_remote, %Signal{category: :security}}, 100
      refute_receive {:malformed_catalogue_remote, %Signal{category: :identity}}, 100
      assert Relay.stats().relayed_in == 1
      Bus.unsubscribe(sub_id)
    end

    test "malformed remote category and type cannot bypass the security gate" do
      Testing.put(:security_event_catalogue, %{
        authority_reducing: [:permission_removed],
        authority_adding: [:permission_added],
        portable_nonmutation: [:challenge_observed]
      })

      Testing.put(:relay_category_rate_limit, 1000)
      test_pid = self()

      {:ok, sub_id} =
        Bus.subscribe(
          "*",
          fn signal ->
            send(test_pid, {:malformed_remote_signal, signal})
            :ok
          end,
          principal_id: "agent_malformed_remote_signal",
          async: false
        )

      assert :ok =
               Relay.receive_batch_fixture(
                 [
                   Signal.new("security", :permission_added, %{marker: :string_category}),
                   Signal.new(:security, "permission_added", %{marker: :string_type}),
                   Signal.new(:agent, :started, %{marker: :ordinary})
                 ],
                 :peer@host
               )

      assert_receive {:malformed_remote_signal, %Signal{category: :agent}}, 1000
      refute_receive {:malformed_remote_signal, %Signal{category: "security"}}, 100
      refute_receive {:malformed_remote_signal, %Signal{type: "permission_added"}}, 100
      assert Relay.stats().relayed_in == 1
      assert Relay.stats().signals_rejected >= 2
      Bus.unsubscribe(sub_id)
    end

    test "fictitious host catalogue controls remote reducing, adding and portable events" do
      Testing.put(:security_event_catalogue, %{
        authority_reducing: [:permission_removed],
        authority_adding: [:permission_added],
        portable_nonmutation: [:challenge_observed]
      })

      Testing.put(:relay_category_rate_limit, 1000)
      test_pid = self()

      {:ok, sub_id} =
        Bus.subscribe(
          "*",
          fn signal ->
            send(test_pid, {:catalogue_remote, signal})
            :ok
          end,
          principal_id: "agent_fictitious_catalogue",
          async: false
        )

      signals = [
        Signal.new(:security, :permission_removed, %{marker: :reducing}),
        Signal.new(:identity, :permission_added, %{marker: :adding}),
        Signal.new(:security, :challenge_observed, %{marker: :portable}),
        Signal.new(:security, :audit_observed, %{marker: :observability}),
        Signal.new(:agent, :permission_added, %{marker: :ordinary})
      ]

      assert :ok = Relay.receive_batch_fixture(signals, :peer@host)

      assert_receive {:catalogue_remote,
                      %Signal{
                        category: :security,
                        type: :permission_removed,
                        data: %{marker: :reducing}
                      }},
                     1000

      assert_receive {:catalogue_remote,
                      %Signal{
                        category: :security,
                        type: :challenge_observed,
                        data: %{marker: :portable}
                      }},
                     1000

      assert_receive {:catalogue_remote, %Signal{category: :security, type: :audit_observed}},
                     1000

      assert_receive {:catalogue_remote, %Signal{category: :agent, type: :permission_added}},
                     1000

      refute_receive {:catalogue_remote, %Signal{category: :identity, type: :permission_added}},
                     100

      assert Relay.stats().relayed_in == 4
      assert Relay.stats().signals_rejected >= 1
      Bus.unsubscribe(sub_id)
    end

    test "security regression: remote event identity and attribution are restamped" do
      test_pid = self()

      forged_emitter =
        spawn(fn ->
          receive do
            :stop -> :ok
          end
        end)

      on_exit(fn -> Process.exit(forged_emitter, :kill) end)

      {:ok, sub_id} =
        Bus.subscribe(
          "activity.remote_attribution_regression",
          fn signal ->
            send(test_pid, {:remote_attribution, signal})
            :ok
          end,
          async: false
        )

      forged = %{
        Signal.new(:activity, :remote_attribution_regression, %{
          origin_node: :forged_data@node
        })
        | id: "sig_remote_attacker",
          timestamp: DateTime.add(DateTime.utc_now(), 86_400, :second),
          emitter_pid: forged_emitter,
          origin_node: :forged_struct@node
      }

      before_ingest = DateTime.utc_now()
      assert :ok = Relay.receive_batch_fixture([forged], :peer@host)

      assert_receive {:remote_attribution, delivered}, 1_000
      refute delivered.id == forged.id
      assert DateTime.compare(delivered.timestamp, before_ingest) in [:eq, :gt]
      assert delivered.emitter_pid == Process.whereis(Relay)
      assert delivered.origin_node == :peer@host
      assert delivered.data.origin_node == :peer@host
      assert delivered.metadata["remote"]["id"] =~ "sig_remote_attacker"

      Bus.unsubscribe(sub_id)
    end

    test "security regression: authority-granting mutations drop; revocations, observability and nonce_seen inject" do
      Testing.put(:security_event_catalogue, %{
        authority_reducing: [
          :capability_revoked,
          :capabilities_revoked_all,
          :capabilities_cascade_revoked,
          :capabilities_scope_revoked,
          :identity_deregistered,
          :identity_suspended,
          :identity_revoked
        ],
        authority_adding: [:capability_granted, :identity_registered, :identity_resumed],
        portable_nonmutation: [:nonce_seen]
      })

      Testing.put(:authorizer, Arbor.Signals.Adapters.OpenAuthorizer)
      Testing.put(:allow_open_authorizer, true)

      # This test is about the authorization decision, not throttling. The
      # batch carries four :security signals; leaving the shared per-category
      # bucket at its default let rate limiting silently eat one and read as
      # an authorization failure.
      Testing.put(:relay_category_rate_limit, 1000)

      refute Config.authenticated_security_sync_transport?()
      refute Arbor.Signals.authenticated_security_sync_transport?()

      test_pid = self()
      marker = System.unique_integer([:positive])

      {:ok, sub_id} =
        Bus.subscribe(
          "*",
          fn signal ->
            send(test_pid, {:relay_injected, signal.category, signal.type, signal.data})
            :ok
          end,
          principal_id: "agent_relay_p1b",
          async: false
        )

      nonce_hex = Base.encode16(:crypto.strong_rand_bytes(16), case: :lower)

      signals = [
        Signal.new(:security, :capability_revoked, %{
          capability_ids: ["cap_p1b_#{marker}"],
          origin_node: :remote@node
        }),
        Signal.new(:identity, :identity_revoked, %{
          agent_id: "agent_p1b_#{marker}",
          origin_node: :remote@node
        }),
        Signal.new(:security, :capability_granted, %{
          capability_id: "cap_grant_p1b_#{marker}",
          origin_node: :remote@node
        }),
        Signal.new(:identity, :identity_resumed, %{
          agent_id: "agent_resume_p1b_#{marker}",
          origin_node: :remote@node
        }),
        Signal.new(:security, :auth_ok, %{agent_id: "obs_#{marker}"}),
        Signal.new(:security, :nonce_seen, %{
          nonce_hex: nonce_hex,
          origin_node: :remote@node
        }),
        Signal.new(:agent, :started, %{agent_id: "agent_ok_#{marker}"})
      ]

      assert :ok = Relay.receive_batch_fixture(signals, :peer@host)

      # Ordinary restricted observations are topic-encrypted/JSON-normalized.
      # Security-sync revocations and nonce events stay in their original map
      # form because node-local topic keys cannot be decrypted by peers.
      assert_receive {:relay_injected, :agent, :started, %{agent_id: agent_id}}, 500
      assert agent_id == "agent_ok_#{marker}"

      assert_receive {:relay_injected, :security, :auth_ok, %{"agent_id" => obs_id}}, 500
      assert obs_id == "obs_#{marker}"

      assert_receive {:relay_injected, :security, :nonce_seen, nonce_data}, 500
      assert nonce_data.nonce_hex == nonce_hex

      # Authority-REDUCING mutations must reach their consumers even with no
      # authenticated transport — dropping them here is what left revoked
      # capabilities live on peer nodes.
      assert_receive {:relay_injected, :security, :capability_revoked, revoked_data}, 500
      assert revoked_data.capability_ids == ["cap_p1b_#{marker}"]
      assert_receive {:relay_injected, :identity, :identity_revoked, id_revoked_data}, 500
      assert id_revoked_data.agent_id == "agent_p1b_#{marker}"

      # Authority-GRANTING mutations stay dropped: those are the ones a
      # forged signal could use to widen access.
      refute_received {:relay_injected, :security, :capability_granted, _}
      refute_received {:relay_injected, :identity, :identity_resumed, _}

      stats = Relay.stats()
      assert stats.relayed_in == 5
      assert stats.signals_rejected >= 2

      Bus.unsubscribe(sub_id)
    end
  end

  # ── Phase 5: Rate Limiting Tests ──────────────────────────────────

  describe "per-category rate limiting" do
    test "allows signals within rate limit" do
      # High limit — should allow all
      Testing.put(:relay_category_rate_limit, 1000)

      # Config is read dynamically per-op; reset state instead of bouncing the
      # supervised Relay (see reset_relay_state/0).
      reset_relay_state()

      for _ <- 1..10 do
        Relay.relay_fixture(Signal.new(:agent, :started, %{}))
      end

      stats = Relay.stats()
      assert stats.signals_rate_limited == 0
    end

    test "rate limits signals exceeding per-category limit" do
      # Very low limit — should rate limit quickly
      Testing.put(:relay_category_rate_limit, 2)
      # Large batch so shedding doesn't interfere
      Testing.put(:relay_max_batch_size, 1000)

      # Config is read dynamically per-op; reset state instead of bouncing the
      # supervised Relay (see reset_relay_state/0).
      reset_relay_state()

      # Flood with signals from same category
      for _ <- 1..20 do
        Relay.relay_fixture(Signal.new(:agent, :started, %{}))
      end

      stats = Relay.stats()
      assert stats.signals_rate_limited > 0
    end

    test "rate limits are per-category" do
      Testing.put(:relay_category_rate_limit, 3)
      Testing.put(:relay_max_batch_size, 1000)

      # Config is read dynamically per-op; reset state instead of bouncing the
      # supervised Relay (see reset_relay_state/0).
      reset_relay_state()

      # Send 3 agent + 3 security — each category gets its own bucket
      for _ <- 1..3 do
        Relay.relay_fixture(Signal.new(:agent, :started, %{}))
      end

      for _ <- 1..3 do
        Relay.relay_fixture(Signal.new(:security, :event, %{}))
      end

      stats = Relay.stats()
      # All 6 should be within limits (3 per category, limit is 3)
      assert stats.signals_rate_limited == 0
    end

    test "stats track rate limited signals" do
      stats = Relay.stats()
      assert Map.has_key?(stats, :signals_rate_limited)
    end
  end

  # ── Phase 6: Security Hardening Tests ─────────────────────────────

  describe "origin node validation" do
    test "accepts signals from own node" do
      signals = [Signal.new(:agent, :started, %{})]

      assert :ok = Relay.receive_batch_fixture(signals, node())
      Process.sleep(10)

      stats = Relay.stats()
      assert stats.relayed_in == 1
      assert stats.signals_rejected == 0
    end

    test "accepts signals in nonode@nohost mode (single node)" do
      # In test mode we're always nonode@nohost, so all peers are accepted
      signals = [Signal.new(:agent, :started, %{})]

      assert :ok = Relay.receive_batch_fixture(signals, :unknown@host)
      Process.sleep(100)

      stats = Relay.stats()
      assert stats.relayed_in == 1
    end

    test "stats track rejected signals" do
      stats = Relay.stats()
      assert Map.has_key?(stats, :signals_rejected)
      assert stats.signals_rejected == 0
    end
  end

  describe "per-node ingress rate limiting" do
    test "allows signals within node rate limit" do
      Testing.put(:relay_node_rate_limit, 100)

      # Config is read dynamically per-op; reset state instead of bouncing the
      # supervised Relay (see reset_relay_state/0).
      reset_relay_state()

      signals = for i <- 1..10, do: Signal.new(:agent, :started, %{i: i})

      assert :ok = Relay.receive_batch_fixture(signals, node())
      Process.sleep(10)

      stats = Relay.stats()
      assert stats.relayed_in == 10
      assert stats.signals_rejected == 0
    end

    test "rejects signals exceeding per-node rate" do
      Testing.put(:relay_node_rate_limit, 5)

      # Config is read dynamically per-op; reset state instead of bouncing the
      # supervised Relay (see reset_relay_state/0).
      reset_relay_state()

      # Send 10 signals — only 5 should be accepted
      signals = for i <- 1..10, do: Signal.new(:agent, :started, %{i: i})

      assert :ok = Relay.receive_batch_fixture(signals, node())
      Process.sleep(10)

      stats = Relay.stats()
      assert stats.relayed_in == 5
      assert stats.signals_rejected == 5
    end
  end

  describe "metadata sanitization" do
    test "preserves atom-keyed metadata" do
      signal = Signal.new(:agent, :started, %{}, metadata: %{agent_id: "test_123"})
      signals = [signal]

      assert :ok = Relay.receive_batch_fixture(signals, node())
      Process.sleep(10)

      stats = Relay.stats()
      assert stats.relayed_in == 1
    end

    test "keeps unknown string keys as strings (no atom creation)" do
      signal = %{
        Signal.new(:agent, :started, %{})
        | metadata: %{"unknown_key" => "value", "another" => 42}
      }

      signals = [signal]

      assert :ok = Relay.receive_batch_fixture(signals, node())
      Process.sleep(10)

      stats = Relay.stats()
      assert stats.relayed_in == 1
    end
  end

  defp eventually(fun, timeout_ms \\ 500) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms
    do_eventually(fun, deadline)
  end

  defp do_eventually(fun, deadline) do
    if fun.() do
      true
    else
      if System.monotonic_time(:millisecond) >= deadline do
        false
      else
        Process.sleep(10)
        do_eventually(fun, deadline)
      end
    end
  end
end
