Code.require_file(
  Path.expand(
    "../../../../../packages/arbor_capabilities/test/support/approval_answer_fixture.ex",
    __DIR__
  )
)

defmodule Arbor.Comms.InteractionRegistryDurableTest do
  use ExUnit.Case, async: false

  alias Arbor.Comms.InteractionRegistry
  alias Arbor.Comms.InteractionRegistry.Authority
  alias Arbor.Comms.InteractionRegistry.Dispatcher
  alias Arbor.Comms.InteractionRegistry.DurableLifecycleCore
  alias Arbor.Comms.InteractionRegistry.DurableStore
  alias Arbor.Comms.InteractionRouter
  alias Arbor.Comms.PresenceTracker
  alias Arbor.Contracts.Coding.PendingApprovalIdentity
  alias Arbor.Contracts.Comms.Interaction
  alias Arbor.Contracts.Persistence.Record
  alias Arbor.Security.TestSupport.ApprovalAnswerFixture, as: ApprovalFixture
  alias __MODULE__.Backend
  alias __MODULE__.ProcessLifetimeBackend

  @moduletag :fast

  defmodule TestAdapter do
    @behaviour Arbor.Contracts.Comms.ChannelAdapter

    def send_interaction(channel_meta, %Interaction{} = interaction) do
      send(Map.fetch!(channel_meta, :test_pid), {:durable_adapter_called, interaction})
      :ok
    end

    def parse_response(_raw), do: :not_interaction
    def channel_kind, do: :dashboard
  end

  defmodule DeadlineInspectingAdapter do
    @behaviour Arbor.Contracts.Comms.ChannelAdapter

    def send_interaction(channel_meta, %Interaction{} = interaction) do
      record = Arbor.Comms.InteractionRegistry.DurableStore.get(interaction.request_id)

      entry =
        :sys.get_state(Arbor.Comms.InteractionRegistry.Authority).entries[interaction.request_id]

      send(
        Map.fetch!(channel_meta, :test_pid),
        {:deadline_adapter_called, interaction, record, entry}
      )

      :ok
    end

    def parse_response(_raw), do: :not_interaction
    def channel_kind, do: :dashboard
  end

  defmodule BlockingAdapter do
    @behaviour Arbor.Contracts.Comms.ChannelAdapter

    def send_interaction(channel_meta, %Interaction{} = interaction) do
      test_pid = Map.fetch!(channel_meta, :test_pid)
      send(test_pid, {:blocking_adapter_started, self(), interaction})

      receive do
        {:finish_durable_delivery, request_id} when request_id == interaction.request_id ->
          :ok
      after
        5_000 ->
          {:error, :test_delivery_timeout}
      end
    end

    def parse_response(_raw), do: :not_interaction
    def channel_kind, do: :dashboard
  end

  defmodule HangingAdapter do
    @behaviour Arbor.Contracts.Comms.ChannelAdapter

    def send_interaction(channel_meta, %Interaction{} = interaction) do
      send(
        Map.fetch!(channel_meta, :test_pid),
        {:hanging_adapter_started, interaction.request_id}
      )

      receive do
        :never_sent -> :ok
      end
    end

    def parse_response(_raw), do: :not_interaction
    def channel_kind, do: :dashboard
  end

  setup do
    path =
      Path.join(System.tmp_dir!(), "arbor-comms-durable-#{System.unique_integer([:positive])}")

    Backend.start_link(path)
    original_store = Application.fetch_env(:arbor_comms, :durable_interaction_store)
    original_dispatch = Application.fetch_env(:arbor_comms, :durable_interaction_dispatch)
    original_adapters = Application.fetch_env(:arbor_comms, :interaction_adapters)

    Application.put_env(
      :arbor_comms,
      :durable_interaction_store,
      backend: Backend,
      namespace: :durable_interaction_integration_test,
      opts: [path: path],
      max_data_bytes: 65_536,
      max_items: 32
    )

    Application.put_env(
      :arbor_comms,
      :durable_interaction_dispatch,
      dispatch_config()
    )

    Application.put_env(:arbor_comms, :interaction_adapters, %{})

    restart_authority()
    InteractionRegistry.reset()

    on_exit(fn ->
      restore_env(:durable_interaction_store, original_store)
      restore_env(:durable_interaction_dispatch, original_dispatch)
      restore_env(:interaction_adapters, original_adapters)
      restart_authority()
      Backend.stop()
      File.rm(path)
    end)

    {:ok, path: path}
  end

  test "security regression: cold durable answer retains owner-verified human proof independently of metadata" do
    ctx = ApprovalFixture.setup!()
    ApprovalFixture.grant!(ctx.human_id, "arbor://approval/answer/#{ctx.agent_id}")

    assert {:ok, id} =
             Arbor.Comms.request_interaction(
               %{
                 kind: :approval,
                 agent_id: ctx.agent_id,
                 user_id: ctx.human_id,
                 resource_uri: "arbor://code/write/exact.ex",
                 description: "Review durable approval"
               },
               durability: :node_restart
             )

    assert :ok =
             Arbor.Comms.respond_to_interaction_authenticated(
               id,
               :approved,
               %{verified_human_id: ctx.human_id},
               ctx.human_id,
               ctx.token
             )

    assert {:ok, %{verified_human_id: human}} = Arbor.Comms.get_answered_approval(id)
    assert human == ctx.human_id

    restart_authority()

    assert {:ok, evidence} = Arbor.Comms.get_answered_approval(id)
    assert evidence.decision == :approve
    assert evidence.verified_human_id == ctx.human_id

    assert {:error, _} =
             Arbor.Comms.respond_to_interaction_authenticated(
               id,
               :approved,
               %{},
               ctx.human_id,
               ctx.token
             )

    assert {:ok, ^evidence} = Arbor.Comms.get_answered_approval(id)
  end

  test "the facade exposes durable readiness and rejects unsupported durability" do
    assert {:ok, %{durability: :node_restart}} = Arbor.Comms.durable_readiness()
    assert Arbor.Comms.durable_ready?()

    assert {:ok, "irq_facade_durable"} =
             Arbor.Comms.request_interaction(
               interaction_attrs("facade", request_id: "irq_facade_durable"),
               durability: :node_restart
             )

    assert {:error, :unsupported_durability} =
             InteractionRouter.request(
               interaction_attrs("unsupported", request_id: "irq_unsupported"),
               durability: :process_lifetime
             )

    assert {:error, :unsupported_durability} =
             InteractionRegistry.put(
               build_interaction(
                 interaction_attrs("unsupported direct", request_id: "irq_direct")
               ),
               durability: :process_lifetime
             )
  end

  test "a supervised sweep dispatches an admission after its caller exits before wakeup" do
    request_id = "irq_dispatch_admission_before_wakeup"
    user_id = "user_dispatch_admission_before_wakeup"
    deadline = now_ms() + 5_000
    interaction = durable_interaction(request_id, user_id, "caller exits before wakeup")
    Application.put_env(:arbor_comms, :interaction_adapters, %{dashboard: TestAdapter})
    track_dashboard(user_id)

    parent = self()

    caller =
      spawn(fn ->
        send(
          parent,
          {:admission_result, InteractionRegistry.admit_durable(interaction, deadline)}
        )
      end)

    monitor = Process.monitor(caller)

    assert_receive {:admission_result,
                    {:ok, :inserted, %Interaction{request_id: ^request_id}, _receipt}}

    assert_receive {:DOWN, ^monitor, :process, ^caller, :normal}
    assert :ok = Dispatcher.sweep_now()
    assert_receive {:durable_adapter_called, %Interaction{request_id: ^request_id}}
    assert_dispatch_status(request_id, "accepted")
  end

  test "scheduled sweep uses configured adapters after restart hydration" do
    request_id = "irq_dispatch_restart_hydration"
    user_id = "user_dispatch_restart_hydration"
    interaction = durable_interaction(request_id, user_id, "restart hydration")

    assert {:ok, :inserted, %Interaction{}, _receipt} =
             InteractionRegistry.admit_durable(interaction, now_ms() + 5_000)

    Application.put_env(:arbor_comms, :interaction_adapters, %{dashboard: TestAdapter})

    Application.put_env(
      :arbor_comms,
      :durable_interaction_dispatch,
      dispatch_config(startup_delay_ms: 100)
    )

    restart_authority()
    track_dashboard(user_id)

    assert_receive {:durable_adapter_called, %Interaction{request_id: ^request_id}}, 2_000
    assert_dispatch_status(request_id, "accepted")
  end

  test "accepted dispatch survives authority and dispatcher restart without resend" do
    request_id = "irq_dispatch_accepted_restart"
    user_id = "user_dispatch_accepted_restart"
    interaction = durable_interaction(request_id, user_id, "accepted restart")
    Application.put_env(:arbor_comms, :interaction_adapters, %{dashboard: TestAdapter})
    track_dashboard(user_id)

    assert {:ok, _receipt} =
             Arbor.Comms.request_durable_interaction(interaction,
               owner_deadline_unix_ms: now_ms() + 5_000,
               adapter_map: %{dashboard: TestAdapter}
             )

    assert_receive {:durable_adapter_called, %Interaction{request_id: ^request_id}}
    accepted_record = assert_dispatch_status(request_id, "accepted")

    restart_authority()
    track_dashboard(user_id)

    assert_dispatch_status(request_id, "accepted")
    assert :ok = Dispatcher.sweep_now()
    refute_receive {:durable_adapter_called, %Interaction{request_id: ^request_id}}, 100

    assert {:ok, after_restart} = DurableStore.get(request_id)
    assert after_restart.data["operation_id"] == accepted_record.data["operation_id"]

    assert after_restart.data["dispatch"]["accepted_at_unix_ms"] ==
             accepted_record.data["dispatch"]["accepted_at_unix_ms"]
  end

  test "duplicate admission wake cannot create concurrent dispatches" do
    request_id = "irq_dispatch_duplicate_claim"
    user_id = "user_dispatch_duplicate_claim"
    interaction = durable_interaction(request_id, user_id, "duplicate claim")
    track_dashboard(user_id)

    opts = [
      owner_deadline_unix_ms: now_ms() + 5_000,
      adapter_map: %{dashboard: BlockingAdapter}
    ]

    assert {:ok, first_receipt} = Arbor.Comms.request_durable_interaction(interaction, opts)

    assert_receive {:blocking_adapter_started, adapter_pid, %Interaction{request_id: ^request_id}}

    assert {:ok, ^first_receipt} = Arbor.Comms.request_durable_interaction(interaction, opts)
    assert {:ok, ^first_receipt} = Arbor.Comms.request_durable_interaction(interaction, opts)

    refute_receive {:blocking_adapter_started, _pid, %Interaction{request_id: ^request_id}}, 100

    send(adapter_pid, {:finish_durable_delivery, request_id})
    assert_dispatch_status(request_id, "accepted")
  end

  test "no presence releases the claim with backoff and later sweep retries" do
    request_id = "irq_dispatch_no_presence_retry"
    user_id = "user_dispatch_no_presence_retry"
    interaction = durable_interaction(request_id, user_id, "presence retry")

    Application.put_env(
      :arbor_comms,
      :durable_interaction_dispatch,
      dispatch_config(retry_base_ms: 10, retry_max_ms: 10)
    )

    Application.put_env(:arbor_comms, :interaction_adapters, %{dashboard: TestAdapter})
    restart_authority()

    assert {:ok, :inserted, %Interaction{}, _receipt} =
             InteractionRegistry.admit_durable(interaction, now_ms() + 15_000)

    assert :ok = Dispatcher.sweep_now()

    # Delivery is asynchronous, and the 10 ms backoff can retry before polling.
    assert_eventually(
      fn ->
        match?(
          {:ok, %Record{data: %{"dispatch" => %{"status" => "pending", "attempts" => attempts}}}}
          when is_integer(attempts) and attempts >= 1,
          DurableStore.get(request_id)
        )
      end,
      5_000
    )

    track_dashboard(user_id)

    assert_eventually(
      fn ->
        :ok = Dispatcher.sweep_now()

        case DurableStore.get(request_id) do
          {:ok, %Record{data: %{"dispatch" => %{"status" => "accepted"}}}} -> true
          _ -> false
        end
      end,
      2_000
    )

    assert_receive {:durable_adapter_called, %Interaction{request_id: ^request_id}}
    refute_receive {:durable_adapter_called, %Interaction{request_id: ^request_id}}, 100
    assert {:ok, record} = DurableStore.get(request_id)
    assert record.data["dispatch"]["attempts"] >= 1
  end

  test "terminal lifecycle before dispatch cancels delivery permanently" do
    request_id = "irq_dispatch_terminal_before_send"
    user_id = "user_dispatch_terminal_before_send"
    interaction = durable_interaction(request_id, user_id, "terminal before dispatch")
    Application.put_env(:arbor_comms, :interaction_adapters, %{dashboard: TestAdapter})
    track_dashboard(user_id)

    assert {:ok, :inserted, %Interaction{}, _receipt} =
             InteractionRegistry.admit_durable(interaction, now_ms() + 5_000)

    assert :ok = InteractionRouter.respond(request_id, :approved)
    terminal_record = assert_dispatch_status(request_id, "cancelled")
    assert terminal_record.data["status"] == "responded"

    assert :ok = Dispatcher.sweep_now()
    refute_receive {:durable_adapter_called, %Interaction{request_id: ^request_id}}, 100
  end

  test "stale opaque claim and authority epoch acknowledgements are no-ops" do
    request_id = "irq_dispatch_stale_claim"

    interaction =
      durable_interaction(request_id, "user_dispatch_stale_claim", "stale dispatch claim")

    assert {:ok, :inserted, %Interaction{}, _receipt} =
             InteractionRegistry.admit_durable(interaction, now_ms() + 5_000)

    assert {:ok, claim, %Interaction{request_id: ^request_id}} =
             Authority.claim_dispatch(request_id)

    forged_claim = %{claim | claim_id: make_ref()}
    assert {:error, :stale_dispatch_claim} = Authority.accept_dispatch(forged_claim)
    assert :already_claimed = Authority.claim_dispatch(request_id)

    old_epoch = claim.authority_epoch
    restart_authority()

    assert {:error, :stale_dispatch_claim} = Authority.accept_dispatch(claim)
    pending_record = assert_dispatch_status(request_id, "pending")
    refute pending_record.data["authority_epoch"] == old_epoch
    assert pending_record.data["dispatch"]["attempts"] == 0
  end

  test "v1 hydration persists conservative pending and terminal dispatch upgrades", %{path: path} do
    pending_id = "irq_dispatch_v1_pending"
    terminal_id = "irq_dispatch_v1_terminal"
    now = now_ms()

    pending_interaction =
      durable_interaction(pending_id, "user_dispatch_v1", "legacy pending dispatch")

    terminal_interaction =
      durable_interaction(terminal_id, "user_dispatch_v1", "legacy terminal dispatch")

    {:ok, pending_v2} =
      DurableLifecycleCore.new(
        pending_interaction,
        "op-v1-pending",
        Atom.to_string(node()),
        "epoch-v1",
        now
      )

    {:ok, terminal_v2} =
      DurableLifecycleCore.new(
        terminal_interaction,
        "op-v1-terminal",
        Atom.to_string(node()),
        "epoch-v1",
        now
      )

    {:ok, terminal_v2} =
      DurableLifecycleCore.respond(
        terminal_v2,
        :approved,
        %{},
        Atom.to_string(node()),
        "epoch-v1",
        now + 1
      )

    pending_v1 =
      pending_v2
      |> Map.put("schema_version", 1)
      |> Map.drop(["dispatch", "conversation_attachment", "verified_response"])

    terminal_v1 =
      terminal_v2
      |> Map.put("schema_version", 1)
      |> Map.drop(["dispatch", "conversation_attachment", "verified_response"])

    :ok = Backend.put_raw(pending_id, Record.new(pending_id, pending_v1), path)
    :ok = Backend.put_raw(terminal_id, Record.new(terminal_id, terminal_v1), path)

    restart_authority()

    pending_record = assert_dispatch_status(pending_id, "pending")
    terminal_record = assert_dispatch_status(terminal_id, "cancelled")
    assert pending_record.data["schema_version"] == 3
    assert terminal_record.data["schema_version"] == 3
    assert terminal_record.data["status"] == "responded"

    Application.put_env(:arbor_comms, :interaction_adapters, %{dashboard: TestAdapter})
    track_dashboard("user_dispatch_v1")
    assert :ok = Dispatcher.sweep_now()

    assert_receive {:durable_adapter_called, %Interaction{request_id: ^pending_id}}
    refute_receive {:durable_adapter_called, %Interaction{request_id: ^terminal_id}}, 100
    assert_dispatch_status(pending_id, "accepted")
  end

  test "send before failed acceptance CAS may redeliver the same request_id" do
    request_id = "irq_dispatch_send_before_cas"
    user_id = "user_dispatch_send_before_cas"
    interaction = durable_interaction(request_id, user_id, "send before acceptance CAS")
    Application.put_env(:arbor_comms, :interaction_adapters, %{dashboard: TestAdapter})
    track_dashboard(user_id)

    assert {:ok, :inserted, %Interaction{}, _receipt} =
             InteractionRegistry.admit_durable(interaction, now_ms() + 5_000)

    Backend.fail_next_cas(request_id, self())
    assert :ok = Dispatcher.sweep_now()
    assert_receive {:durable_adapter_called, %Interaction{request_id: ^request_id}}
    assert_receive {:backend_cas_failed_once, ^request_id}

    assert_eventually(fn ->
      claims = :sys.get_state(Authority).dispatch_claims
      not Map.has_key?(claims, request_id)
    end)

    assert_dispatch_status(request_id, "pending")
    assert :ok = Dispatcher.sweep_now()
    assert_receive {:durable_adapter_called, %Interaction{request_id: ^request_id}}
    assert_dispatch_status(request_id, "accepted")
  end

  test "hung adapter batch cannot block dispatcher readiness or wake and timeout releases claims" do
    user_id = "user_dispatch_hung_batch"
    request_ids = ["irq_dispatch_hung_a", "irq_dispatch_hung_b", "irq_dispatch_hung_queued"]

    Application.put_env(
      :arbor_comms,
      :durable_interaction_dispatch,
      dispatch_config(
        batch_size: 2,
        max_concurrency: 2,
        send_timeout_ms: 1_000,
        retry_base_ms: 60_000,
        retry_max_ms: 60_000
      )
    )

    Application.put_env(:arbor_comms, :interaction_adapters, %{dashboard: HangingAdapter})
    restart_authority()
    track_dashboard(user_id)

    for request_id <- request_ids do
      interaction = durable_interaction(request_id, user_id, "hung batch #{request_id}")

      assert {:ok, :inserted, %Interaction{}, _receipt} =
               InteractionRegistry.admit_durable(interaction, now_ms() + 5_000)
    end

    sweep_task = Task.async(fn -> Dispatcher.sweep_now() end)
    assert {:ok, :ok} = Task.yield(sweep_task, 250)

    assert_receive {:hanging_adapter_started, first_id}
    assert_receive {:hanging_adapter_started, second_id}
    assert MapSet.new([first_id, second_id]) == MapSet.new(Enum.take(request_ids, 2))

    responsiveness =
      Task.async(fn ->
        {
          Dispatcher.readiness(),
          Dispatcher.wake(List.last(request_ids), %{dashboard: HangingAdapter})
        }
      end)

    assert {:ok, {:ready, :queued}} = Task.yield(responsiveness, 250)
    assert :ok = InteractionRouter.respond(List.last(request_ids), :approved)

    assert_dispatch_attempts(first_id, 1, 2_000)
    assert_dispatch_attempts(second_id, 1, 2_000)

    claims = :sys.get_state(Authority).dispatch_claims
    refute Map.has_key?(claims, first_id)
    refute Map.has_key?(claims, second_id)
    assert_dispatch_status(List.last(request_ids), "cancelled")
  end

  test "durable readiness reports dispatcher failure and recovery" do
    assert {:ok, %{durability: :node_restart}} = Arbor.Comms.durable_readiness()
    registry_supervisor = registry_supervisor_pid()

    assert :ok = Supervisor.terminate_child(registry_supervisor, Dispatcher)
    assert {:error, :unavailable} = Arbor.Comms.durable_readiness()
    refute Arbor.Comms.durable_ready?()

    assert_registry_restart(Supervisor.restart_child(registry_supervisor, Dispatcher))

    assert_eventually(fn ->
      match?({:ok, %{durability: :node_restart}}, Arbor.Comms.durable_readiness())
    end)
  end

  test "durable request atomically persists its deadline and arms authority before dispatch" do
    request_id = "irq_phase_c_atomic_deadline"
    agent_id = "agent_phase_c_atomic_deadline"
    user_id = "user_phase_c_atomic_deadline"
    deadline = now_ms() + 5_000
    track_dashboard(user_id)

    interaction =
      build_interaction(
        interaction_attrs("atomic durable deadline",
          request_id: request_id,
          agent_id: agent_id,
          user_id: user_id
        )
      )

    assert {:ok,
            %{
              request_id: ^request_id,
              operation_id: operation_id,
              owner_deadline_unix_ms: ^deadline
            } = receipt} =
             Arbor.Comms.request_durable_interaction(interaction,
               owner_deadline_unix_ms: deadline,
               adapter_map: %{dashboard: DeadlineInspectingAdapter}
             )

    assert_receive {:deadline_adapter_called, ^interaction, {:ok, %Record{} = record}, entry}
    assert record.data["request_id"] == request_id
    assert record.data["operation_id"] == operation_id
    assert record.data["owner_deadline_unix_ms"] == deadline
    assert record.data["status"] == "pending"
    assert entry.operation_id == operation_id
    assert entry.owner_deadline == deadline
    assert is_reference(entry.timer_ref)
    assert receipt == durable_receipt(record)
  end

  test "duplicate durable request only shortens the stored deadline and never dispatches twice" do
    request_id = "irq_phase_c_duplicate_deadline"
    user_id = "user_phase_c_duplicate_deadline"
    first_deadline = now_ms() + 5_000
    earlier_deadline = first_deadline - 2_000
    later_deadline = first_deadline + 60_000
    track_dashboard(user_id)

    interaction =
      build_interaction(
        interaction_attrs("duplicate durable deadline",
          request_id: request_id,
          user_id: user_id
        )
      )

    opts = [
      owner_deadline_unix_ms: first_deadline,
      adapter_map: %{dashboard: TestAdapter}
    ]

    assert {:ok, first_receipt} = Arbor.Comms.request_durable_interaction(interaction, opts)
    assert_receive {:durable_adapter_called, %Interaction{request_id: ^request_id}}
    first_record = assert_dispatch_status(request_id, "accepted")

    assert {:ok, second_receipt} =
             Arbor.Comms.request_durable_interaction(interaction,
               owner_deadline_unix_ms: later_deadline,
               adapter_map: %{dashboard: TestAdapter}
             )

    refute_receive {:durable_adapter_called, _interaction}, 100
    assert {:ok, second_record} = DurableStore.get(request_id)
    assert second_receipt == first_receipt
    assert second_receipt.owner_deadline_unix_ms == first_deadline
    assert second_record == first_record

    assert {:ok, shortened_receipt} =
             Arbor.Comms.request_durable_interaction(interaction,
               owner_deadline_unix_ms: earlier_deadline,
               adapter_map: %{dashboard: TestAdapter}
             )

    refute_receive {:durable_adapter_called, _interaction}, 100
    assert {:ok, shortened_record} = DurableStore.get(request_id)
    assert shortened_receipt.operation_id == first_receipt.operation_id
    assert shortened_receipt.owner_deadline_unix_ms == earlier_deadline
    assert shortened_record.revision == first_record.revision + 1
    assert shortened_record.data["owner_deadline_unix_ms"] == earlier_deadline

    shortened_entry = :sys.get_state(Authority).entries[request_id]
    assert shortened_entry.owner_deadline == earlier_deadline
    assert shortened_entry.timer_deadline == earlier_deadline
    assert is_reference(shortened_entry.timer_ref)

    assert {:ok, final_receipt} =
             Arbor.Comms.request_durable_interaction(interaction,
               owner_deadline_unix_ms: later_deadline,
               adapter_map: %{dashboard: TestAdapter}
             )

    refute_receive {:durable_adapter_called, _interaction}, 100
    assert {:ok, final_record} = DurableStore.get(request_id)
    assert final_receipt == shortened_receipt
    assert final_record == shortened_record
  end

  test "earlier duplicate preserves the one dispatch retry after tracker recovery" do
    request_id = "irq_phase_c_shortened_mirror_retry"
    user_id = "user_phase_c_shortened_mirror_retry"
    first_deadline = now_ms() + 5_000
    earlier_deadline = first_deadline - 2_000
    track_dashboard(user_id)

    interaction =
      build_interaction(
        interaction_attrs("shortened mirror retry",
          request_id: request_id,
          user_id: user_id
        )
      )

    original_tracker = :sys.get_state(Authority).tracker

    :sys.replace_state(Authority, fn state ->
      %{state | tracker: __MODULE__.UnavailableInteractionTracker}
    end)

    assert {:error, :tracker_unavailable} =
             Arbor.Comms.request_durable_interaction(interaction,
               owner_deadline_unix_ms: first_deadline,
               adapter_map: %{dashboard: TestAdapter}
             )

    refute_receive {:durable_adapter_called, _interaction}, 100

    assert %{admission_state: :persisted_unmirrored} =
             :sys.get_state(Authority).entries[request_id]

    :sys.replace_state(Authority, fn state -> %{state | tracker: original_tracker} end)

    assert {:ok, receipt} =
             Arbor.Comms.request_durable_interaction(interaction,
               owner_deadline_unix_ms: earlier_deadline,
               adapter_map: %{dashboard: TestAdapter}
             )

    assert receipt.owner_deadline_unix_ms == earlier_deadline
    assert_receive {:durable_adapter_called, %Interaction{request_id: ^request_id}}

    assert %{admission_state: :admitted} =
             :sys.get_state(Authority).entries[request_id]

    assert {:ok, ^receipt} =
             Arbor.Comms.request_durable_interaction(interaction,
               owner_deadline_unix_ms: earlier_deadline,
               adapter_map: %{dashboard: TestAdapter}
             )

    refute_receive {:durable_adapter_called, _interaction}, 100
  end

  test "authority timer settles exactly one terminal without a waiter" do
    request_id = "irq_phase_c_timer_without_waiter"
    deadline = now_ms() + 100

    interaction =
      build_interaction(interaction_attrs("timer owns settlement", request_id: request_id))

    assert {:ok, receipt} =
             Arbor.Comms.request_durable_interaction(interaction,
               owner_deadline_unix_ms: deadline,
               adapter_map: %{}
             )

    assert receipt.owner_deadline_unix_ms == deadline

    assert_eventually(fn ->
      match?(
        {:ok,
         %Record{
           data: %{
             "status" => "abandoned",
             "terminal" => %{"reason" => "owner_timeout"}
           }
         }},
        DurableStore.get(request_id)
      )
    end)

    assert {:ok, terminal_record} = DurableStore.get(request_id)
    Process.sleep(100)
    assert {:ok, ^terminal_record} = DurableStore.get(request_id)
  end

  test "authority timer uses interaction expiry when it precedes the owner deadline" do
    request_id = "irq_phase_c_expiry_timer"
    expires_at_unix_ms = now_ms() + 200
    owner_deadline = expires_at_unix_ms + 5_000

    interaction =
      build_interaction(
        interaction_attrs("expiry owns settlement",
          request_id: request_id,
          expires_at: DateTime.from_unix!(expires_at_unix_ms, :millisecond)
        )
      )

    assert {:ok, _receipt} =
             Arbor.Comms.request_durable_interaction(interaction,
               owner_deadline_unix_ms: owner_deadline,
               adapter_map: %{}
             )

    entry = :sys.get_state(Authority).entries[request_id]
    assert entry.owner_deadline == owner_deadline
    assert entry.timer_deadline == expires_at_unix_ms
    assert is_reference(entry.timer_ref)

    assert_eventually(
      fn ->
        match?(
          {:ok,
           %Record{
             data: %{
               "status" => "expired",
               "terminal" => %{"reason" => "expires_at_elapsed"}
             }
           }},
          DurableStore.get(request_id)
        )
      end,
      2_000
    )
  end

  test "security regression: failed deadline CAS rearms and retries settlement" do
    request_id = "irq_phase_c_deadline_retry"
    deadline = now_ms() + 250

    interaction =
      build_interaction(interaction_attrs("retry deadline CAS", request_id: request_id))

    assert {:ok, _receipt} =
             Arbor.Comms.request_durable_interaction(interaction,
               owner_deadline_unix_ms: deadline,
               adapter_map: %{}
             )

    assert_dispatch_attempts(request_id, 1)
    Backend.fail_next_cas(request_id, self())

    assert_receive {:backend_cas_failed_once, ^request_id}, 1_000

    rearmed_entry = :sys.get_state(Authority).entries[request_id]
    assert rearmed_entry.status == :pending
    assert rearmed_entry.timer_deadline == deadline
    assert is_reference(rearmed_entry.timer_ref)

    assert_eventually(
      fn ->
        match?(
          {:ok,
           %Record{
             data: %{
               "status" => "abandoned",
               "terminal" => %{"reason" => "owner_timeout"}
             }
           }},
          DurableStore.get(request_id)
        )
      end,
      2_000
    )
  end

  test "security regression: already-dead owner admission persists terminal and never dispatches" do
    request_id = "irq_phase_c_already_dead_owner"
    user_id = "user_phase_c_already_dead_owner"
    deadline = now_ms() - 1
    track_dashboard(user_id)

    interaction =
      build_interaction(
        interaction_attrs("already-dead owner",
          request_id: request_id,
          user_id: user_id
        )
      )

    assert {:error, {:already_terminal, :abandoned}} =
             Arbor.Comms.request_durable_interaction(interaction,
               owner_deadline_unix_ms: deadline,
               adapter_map: %{dashboard: TestAdapter}
             )

    refute_receive {:durable_adapter_called, _interaction}, 100

    assert {:ok,
            %Record{
              revision: 1,
              data: %{
                "status" => "abandoned",
                "terminal" => %{"reason" => "owner_timeout"}
              }
            }} = DurableStore.get(request_id)

    terminal_entry = :sys.get_state(Authority).entries[request_id]
    assert terminal_entry.status == :abandoned
    assert is_nil(terminal_entry.timer_ref)
  end

  test "owner timer terminal publication wakes a durable observer" do
    request_id = "irq_phase_c_timer_wakes_observer"
    agent_id = "agent_phase_c_timer_wakes_observer"
    deadline = now_ms() + 150

    interaction =
      build_interaction(
        interaction_attrs("timer wakes observer", request_id: request_id, agent_id: agent_id)
      )

    assert {:ok, receipt} =
             Arbor.Comms.request_durable_interaction(interaction,
               owner_deadline_unix_ms: deadline,
               adapter_map: %{}
             )

    assert {:error, :timeout} =
             Arbor.Comms.await_durable_interaction_response(
               request_id,
               agent_id,
               durable_observer_opts(receipt, [])
             )

    assert {:ok, record} = DurableStore.get(request_id)
    assert record.data["status"] == "abandoned"
    assert record.data["terminal"]["reason"] == "owner_timeout"
  end

  test "stale timer fences are no-ops and early exact delivery rearms" do
    request_id = "irq_phase_c_timer_fences"
    deadline = now_ms() + 300
    interaction = build_interaction(interaction_attrs("timer fences", request_id: request_id))

    assert {:ok, receipt} =
             Arbor.Comms.request_durable_interaction(interaction,
               owner_deadline_unix_ms: deadline,
               adapter_map: %{}
             )

    assert_dispatch_attempts(request_id, 1)
    first_entry = :sys.get_state(Authority).entries[request_id]
    assert {:ok, first_record} = DurableStore.get(request_id)

    send(
      Authority,
      {:durable_owner_deadline, request_id, "op_stale", first_entry.authority_epoch, deadline}
    )

    send(
      Authority,
      {:durable_owner_deadline, request_id, receipt.operation_id, "epoch_stale", deadline}
    )

    Process.sleep(20)
    fenced_entry = :sys.get_state(Authority).entries[request_id]
    assert fenced_entry.timer_ref == first_entry.timer_ref
    assert {:ok, ^first_record} = DurableStore.get(request_id)

    send(
      Authority,
      {:durable_owner_deadline, request_id, receipt.operation_id, first_entry.authority_epoch,
       deadline}
    )

    assert_eventually(fn ->
      rearmed_entry = :sys.get_state(Authority).entries[request_id]
      is_reference(rearmed_entry.timer_ref) and rearmed_entry.timer_ref != first_entry.timer_ref
    end)

    assert {:ok, ^first_record} = DurableStore.get(request_id)

    assert_eventually(fn ->
      match?(
        {:ok, %Record{data: %{"status" => "abandoned"}}},
        DurableStore.get(request_id)
      )
    end)
  end

  test "authority restart rehydrates and rearms the persisted deadline" do
    request_id = "irq_phase_c_restart_rearm"
    deadline = now_ms() + 500
    interaction = build_interaction(interaction_attrs("restart timer", request_id: request_id))

    assert {:ok, receipt} =
             Arbor.Comms.request_durable_interaction(interaction,
               owner_deadline_unix_ms: deadline,
               adapter_map: %{}
             )

    before_entry = :sys.get_state(Authority).entries[request_id]
    assert is_reference(before_entry.timer_ref)
    old_epoch = before_entry.authority_epoch
    restart_authority()

    after_entry = :sys.get_state(Authority).entries[request_id]
    assert after_entry.operation_id == receipt.operation_id
    assert after_entry.owner_deadline == deadline
    refute after_entry.authority_epoch == old_epoch
    assert is_reference(after_entry.timer_ref)

    assert_eventually(
      fn ->
        match?(
          {:ok, %Record{data: %{"status" => "abandoned"}}},
          DurableStore.get(request_id)
        )
      end,
      2_000
    )

    assert {:ok, record} = DurableStore.get(request_id)
    assert record.data["terminal"]["reason"] == "owner_timeout"
  end

  test "killed observer can be replaced after the answer was persisted" do
    request_id = "irq_phase_c_replay_observer"
    agent_id = "agent_phase_c_replay_observer"
    deadline = now_ms() + 3_000

    interaction =
      build_interaction(
        interaction_attrs("replace observer", request_id: request_id, agent_id: agent_id)
      )

    assert {:ok, receipt} =
             Arbor.Comms.request_durable_interaction(interaction,
               owner_deadline_unix_ms: deadline,
               adapter_map: %{}
             )

    parent = self()

    observer =
      spawn(fn ->
        send(parent, {:observer_started, self()})

        Arbor.Comms.await_durable_interaction_response(
          request_id,
          agent_id,
          durable_observer_opts(receipt, timeout: 2_000)
        )
      end)

    monitor = Process.monitor(observer)
    assert_receive {:observer_started, ^observer}
    Process.sleep(30)
    assert Process.alive?(observer)
    Process.exit(observer, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^observer, :killed}

    assert :ok =
             Arbor.Comms.respond_to_interaction(request_id, :approved, %{
               "source" => "persisted"
             })

    assert {:ok, :approved, %{"source" => "persisted"}} =
             Arbor.Comms.await_durable_interaction_response(
               request_id,
               agent_id,
               durable_observer_opts(receipt, timeout: 500)
             )

    assert {:ok, record} = DurableStore.get(request_id)
    assert record.data["operation_id"] == receipt.operation_id
    assert record.data["status"] == "responded"
  end

  test "observer local timeout does not mutate or extend the durable record" do
    request_id = "irq_phase_c_observer_timeout"
    agent_id = "agent_phase_c_observer_timeout"
    deadline = now_ms() + 2_000

    interaction =
      build_interaction(
        interaction_attrs("observer timeout", request_id: request_id, agent_id: agent_id)
      )

    assert {:ok, receipt} =
             Arbor.Comms.request_durable_interaction(interaction,
               owner_deadline_unix_ms: deadline,
               adapter_map: %{}
             )

    assert_dispatch_attempts(request_id, 1)
    assert {:ok, before_record} = DurableStore.get(request_id)

    assert {:error, :timeout} =
             Arbor.Comms.await_durable_interaction_response(
               request_id,
               agent_id,
               durable_observer_opts(receipt, timeout: 10)
             )

    assert {:ok, after_record} = DurableStore.get(request_id)
    assert after_record == before_record
    assert after_record.data["owner_deadline_unix_ms"] == deadline
    assert after_record.data["status"] == "pending"
  end

  test "durable observer identity mismatches fail before waiting" do
    request_id = "irq_phase_c_observer_identity"
    agent_id = "agent_phase_c_observer_identity"
    deadline = now_ms() + 2_000

    interaction =
      build_interaction(
        interaction_attrs("observer identity", request_id: request_id, agent_id: agent_id)
      )

    assert {:ok, receipt} =
             Arbor.Comms.request_durable_interaction(interaction,
               owner_deadline_unix_ms: deadline,
               adapter_map: %{}
             )

    assert_dispatch_attempts(request_id, 1)
    assert {:ok, before_record} = DurableStore.get(request_id)

    assert {:error, :interaction_identity_mismatch} =
             Arbor.Comms.await_durable_interaction_response(
               request_id,
               "agent_wrong",
               durable_observer_opts(receipt, timeout: 1_000)
             )

    assert {:error, :interaction_identity_mismatch} =
             Arbor.Comms.await_durable_interaction_response(
               request_id,
               agent_id,
               durable_observer_opts(%{receipt | operation_id: "op_wrong"}, timeout: 1_000)
             )

    assert {:error, :interaction_identity_mismatch} =
             Arbor.Comms.await_durable_interaction_response(
               request_id,
               agent_id,
               durable_observer_opts(
                 %{receipt | owner_deadline_unix_ms: deadline + 1},
                 timeout: 1_000
               )
             )

    assert {:error, :not_found} =
             Arbor.Comms.await_durable_interaction_response(
               "irq_phase_c_missing",
               agent_id,
               durable_observer_opts(receipt, timeout: 1_000)
             )

    assert {:ok, ^before_record} = DurableStore.get(request_id)
  end

  test "automatic owner timeout and response race preserve the first terminal" do
    request_id = "irq_phase_c_response_timeout_race"
    deadline = now_ms() + 150
    interaction = build_interaction(interaction_attrs("automatic race", request_id: request_id))

    assert {:ok, receipt} =
             Arbor.Comms.request_durable_interaction(interaction,
               owner_deadline_unix_ms: deadline,
               adapter_map: %{}
             )

    responder =
      Task.async(fn ->
        Process.sleep(max(deadline - now_ms() - 2, 0))
        Arbor.Comms.respond_to_interaction(request_id, :approved, %{"winner" => "response"})
      end)

    response_result = Task.await(responder, 2_000)

    assert_eventually(fn ->
      match?(
        {:ok, %Record{data: %{"status" => status}}} when status != "pending",
        DurableStore.get(request_id)
      )
    end)

    assert {:ok, terminal_record} = DurableStore.get(request_id)
    assert terminal_record.data["operation_id"] == receipt.operation_id
    assert terminal_record.data["status"] in ["responded", "abandoned"]

    case terminal_record.data["status"] do
      "responded" -> assert response_result == :ok
      "abandoned" -> assert response_result == {:error, {:already_terminal, :abandoned}}
    end

    send(
      Authority,
      {:durable_owner_deadline, request_id, receipt.operation_id,
       terminal_record.data["authority_epoch"], deadline}
    )

    assert {:error, {:already_terminal, terminal_status}} =
             Arbor.Comms.respond_to_interaction(request_id, :rejected, %{"duplicate" => true})

    assert terminal_status in [:responded, :abandoned]
    Process.sleep(50)
    assert {:ok, ^terminal_record} = DurableStore.get(request_id)
  end

  test "durable admission is idempotent and rejects a different interaction" do
    attrs = interaction_attrs("duplicate", request_id: "irq_durable_duplicate")
    interaction = build_interaction(attrs)

    assert {:ok, request_id} =
             InteractionRouter.request(interaction, durability: :node_restart)

    assert {:ok, :existing, %Interaction{request_id: ^request_id}} =
             InteractionRegistry.admit(interaction, durability: :node_restart)

    assert {:ok, ^request_id} =
             InteractionRouter.request(interaction, durability: :node_restart)

    assert {:error, :already_tracked} =
             InteractionRouter.request(%{attrs | description: "different"},
               durability: :node_restart
             )
  end

  test "security regression: generated submission time does not change admission identity" do
    user_id = "generated_retry_user_#{System.unique_integer([:positive])}"
    track_dashboard(user_id)

    attrs =
      interaction_attrs("deterministic design checkpoint",
        request_id: "irq_generated_submission_retry",
        user_id: user_id,
        metadata: %{
          "task_id" => "task_generated_retry",
          "evidence" => %{"digest" => "sha256:exact"}
        },
        resource_uri: "arbor://action/coding/design_checkpoint",
        expires_at: ~U[2030-01-01 00:00:00Z]
      )
      |> Map.delete(:submitted_at)

    first = build_interaction(attrs)
    Process.sleep(2)
    second = build_interaction(attrs)
    refute first.submitted_at == second.submitted_at

    opts = [durability: :node_restart, adapter_map: %{dashboard: TestAdapter}]

    assert {:ok, first.request_id} == InteractionRouter.request(first, opts)
    assert_receive {:durable_adapter_called, %Interaction{request_id: first_id}}
    assert first_id == first.request_id

    assert {:ok, second.request_id} == InteractionRouter.request(second, opts)
    refute_receive {:durable_adapter_called, _interaction}, 100

    InteractionRegistry.reset()

    assert {:ok, :existing, %Interaction{request_id: "irq_generated_submission_retry"}} =
             InteractionRegistry.admit(second, durability: :node_restart)

    changed_evidence = put_in(second.metadata["evidence"]["digest"], "sha256:different")

    assert {:error, :already_tracked} =
             InteractionRegistry.admit(changed_evidence, durability: :node_restart)

    refute_receive {:durable_adapter_called, _interaction}, 100
  end

  test "security regression: volatile to durable admission cannot rebind an existing ID" do
    interaction =
      build_interaction(
        interaction_attrs("volatile owner", request_id: "irq_volatile_to_durable")
      )

    assert {:ok, interaction.request_id} ==
             InteractionRouter.request(interaction, adapter_map: %{})

    assert {:error, :already_tracked} =
             InteractionRouter.request(interaction,
               durability: :node_restart,
               adapter_map: %{}
             )

    assert {:error, :already_tracked} =
             InteractionRouter.request(%{interaction | description: "changed volatile payload"},
               adapter_map: %{}
             )

    assert {:ok, ^interaction} = InteractionRegistry.get(interaction.request_id)
    assert {:error, :not_found} = DurableStore.get(interaction.request_id)

    assert %{durability: :volatile} =
             :sys.get_state(Authority).entries[interaction.request_id]
  end

  test "security regression: durable to volatile and changed payload retries cannot rebind" do
    interaction =
      build_interaction(interaction_attrs("durable owner", request_id: "irq_durable_to_volatile"))

    assert {:ok, interaction.request_id} ==
             InteractionRouter.request(interaction,
               durability: :node_restart,
               adapter_map: %{}
             )

    assert_dispatch_attempts(interaction.request_id, 1)
    {:ok, record_before} = DurableStore.get(interaction.request_id)

    assert {:error, :already_tracked} =
             InteractionRouter.request(interaction, adapter_map: %{})

    assert {:error, :already_tracked} =
             InteractionRouter.request(%{interaction | description: "changed durable payload"},
               durability: :node_restart,
               adapter_map: %{}
             )

    assert {:ok, ^record_before} = DurableStore.get(interaction.request_id)

    assert %{durability: :node_restart, operation_id: operation_id} =
             :sys.get_state(Authority).entries[interaction.request_id]

    assert operation_id == record_before.data["operation_id"]
  end

  test "security regression: identical pending retry does not dispatch a second notification" do
    user_id = "durable_retry_user_#{System.unique_integer([:positive])}"
    track_dashboard(user_id)

    interaction =
      build_interaction(
        interaction_attrs("notify once",
          request_id: "irq_durable_notify_once",
          user_id: user_id
        )
      )

    opts = [durability: :node_restart, adapter_map: %{dashboard: TestAdapter}]

    assert {:ok, interaction.request_id} == InteractionRouter.request(interaction, opts)
    assert_receive {:durable_adapter_called, %Interaction{request_id: "irq_durable_notify_once"}}
    assert_dispatch_status(interaction.request_id, "accepted")

    assert {:ok, interaction.request_id} == InteractionRouter.request(interaction, opts)
    refute_receive {:durable_adapter_called, _interaction}, 100
  end

  test "security regression: tracker mirror failure preserves one dispatch-eligible retry" do
    user_id = "mirror_retry_user_#{System.unique_integer([:positive])}"
    track_dashboard(user_id)

    interaction =
      build_interaction(
        interaction_attrs("mirror retry",
          request_id: "irq_tracker_mirror_retry",
          user_id: user_id
        )
      )

    opts = [durability: :node_restart, adapter_map: %{dashboard: TestAdapter}]
    original_tracker = :sys.get_state(Authority).tracker

    :sys.replace_state(Authority, fn state ->
      %{state | tracker: __MODULE__.UnavailableInteractionTracker}
    end)

    assert {:error, :tracker_unavailable} = InteractionRouter.request(interaction, opts)
    refute_receive {:durable_adapter_called, _interaction}, 100
    assert {:ok, %Record{}} = DurableStore.get(interaction.request_id)

    assert %{admission_state: :persisted_unmirrored} =
             :sys.get_state(Authority).entries[interaction.request_id]

    :sys.replace_state(Authority, fn state -> %{state | tracker: original_tracker} end)

    assert {:ok, interaction.request_id} == InteractionRouter.request(interaction, opts)
    assert_receive {:durable_adapter_called, %Interaction{request_id: "irq_tracker_mirror_retry"}}

    assert %{admission_state: :admitted} =
             :sys.get_state(Authority).entries[interaction.request_id]

    assert {:ok, interaction.request_id} == InteractionRouter.request(interaction, opts)
    refute_receive {:durable_adapter_called, _interaction}, 100
  end

  test "security regression: durable terminal tombstone rejects re-admission without adapter dispatch" do
    user_id = "durable_terminal_user_#{System.unique_integer([:positive])}"
    track_dashboard(user_id)

    interaction =
      build_interaction(
        interaction_attrs("terminal tombstone",
          request_id: "irq_durable_terminal_tombstone",
          user_id: user_id
        )
      )

    opts = [durability: :node_restart, adapter_map: %{dashboard: TestAdapter}]

    assert {:ok, interaction.request_id} == InteractionRouter.request(interaction, opts)
    assert_receive {:durable_adapter_called, %Interaction{request_id: interaction_id}}
    assert interaction_id == interaction.request_id
    assert_dispatch_status(interaction.request_id, "accepted")
    assert :ok = InteractionRouter.respond(interaction.request_id, :approved)
    assert {:ok, terminal_record} = DurableStore.get(interaction.request_id)

    assert {:error, {:already_terminal, :responded}} =
             InteractionRouter.request(interaction, opts)

    assert {:error, {:already_terminal, :responded}} =
             InteractionRouter.request(%{interaction | description: "changed tombstone payload"},
               adapter_map: %{dashboard: TestAdapter}
             )

    refute_receive {:durable_adapter_called, _interaction}, 100
    assert {:ok, ^terminal_record} = DurableStore.get(interaction.request_id)
  end

  test "security regression: malformed hydration cannot report durable readiness", %{path: path} do
    request_id = "irq_malformed_hydration"
    malformed_record = Record.new(request_id, %{"unexpected" => true})
    :ok = Backend.put_raw(request_id, malformed_record, path)

    restart_authority()

    assert {:error, :malformed_record} = Arbor.Comms.durable_readiness()
    refute Arbor.Comms.durable_ready?()

    assert {:ok, "irq_volatile_after_bad_hydration"} =
             Arbor.Comms.request_interaction(
               interaction_attrs("volatile remains available",
                 request_id: "irq_volatile_after_bad_hydration"
               ),
               adapter_map: %{}
             )

    assert {:error, :durable_unavailable} =
             Arbor.Comms.request_interaction(
               interaction_attrs("durable fails closed",
                 request_id: "irq_durable_after_bad_hydration"
               ),
               durability: :node_restart,
               adapter_map: %{}
             )
  end

  test "security regression: partial hydration cannot prove mirrored approval absence", %{
    path: path
  } do
    request_id = "irq_a_partial_hydration_approval"

    interaction =
      build_interaction(
        interaction_attrs("approval hydrated before malformed record",
          request_id: request_id,
          agent_id: "agent_partial_hydration",
          user_id: "user_partial_hydration",
          resource_uri: "arbor://shell/exec",
          metadata: %{
            principal_id: "agent_partial_hydration",
            action: "execute",
            task_id: "task_partial_hydration"
          }
        )
      )

    assert {:ok, :inserted, %Interaction{} = stored, _receipt} =
             InteractionRegistry.admit_durable(interaction, now_ms() + 30_000)

    assert {:ok, expected} = PendingApprovalIdentity.from_interaction(stored)

    malformed_id = "irq_z_partial_hydration_malformed"
    :ok = Backend.put_raw(malformed_id, Record.new(malformed_id, %{"bad" => true}), path)
    restart_authority()

    fields = %{
      "resource_id" => expected["resource_id"],
      "expected_identity" => expected
    }

    assert {:error, :current_identity_unavailable} =
             Arbor.Comms.compare_and_settle_pending_approval(fields)

    assert {:ok, %Record{} = record} = DurableStore.get(request_id)
    assert {:ok, %{"status" => "pending"}} = DurableLifecycleCore.decode(record.data)
  end

  test "security regression: exact durable waiter returns response persisted before authority restart" do
    request_id = "irq_durable_missed_broadcast"

    interaction =
      build_interaction(
        interaction_attrs("persist before broadcast",
          request_id: request_id,
          agent_id: "agent_durable_waiter"
        )
      )

    assert {:ok, ^request_id} =
             InteractionRouter.request(interaction,
               durability: :node_restart,
               adapter_map: %{}
             )

    waiter =
      Task.async(fn ->
        Arbor.Comms.await_interaction_response(request_id, interaction.agent_id, timeout: 250)
      end)

    assert_eventually(fn ->
      case DurableStore.get(request_id) do
        {:ok, %Record{data: %{"owner_deadline_unix_ms" => deadline}}} ->
          is_integer(deadline)

        _ ->
          false
      end
    end)

    assert {:ok, %Interaction{request_id: ^request_id}} =
             InteractionRegistry.resolve(request_id,
               response: :approved,
               metadata: %{"source" => "persisted"}
             )

    assert {:ok, before_restart} = DurableStore.get(request_id)
    assert before_restart.data["status"] == "responded"
    operation_id = before_restart.data["operation_id"]

    restart_authority()

    assert {:ok, after_restart} = DurableStore.get(request_id)
    assert after_restart.data["operation_id"] == operation_id

    assert {:ok, :approved, %{"source" => "persisted"}} = Task.await(waiter, 2_000)
  end

  test "security regression: owner waiter death preserves the durable operation for a replacement waiter" do
    request_id = "irq_durable_owner_waiter_death"
    agent_id = "agent_durable_owner_waiter_death"

    assert {:ok, ^request_id} =
             Arbor.Comms.request_interaction(
               interaction_attrs("owner waiter can die without losing authority",
                 request_id: request_id,
                 agent_id: agent_id
               ),
               durability: :node_restart,
               adapter_map: %{}
             )

    parent = self()

    owner_waiter =
      spawn(fn ->
        send(parent, {:owner_waiter_started, self()})

        Arbor.Comms.await_interaction_response(request_id, agent_id, timeout: 5_000)
      end)

    owner_monitor = Process.monitor(owner_waiter)
    assert_receive {:owner_waiter_started, ^owner_waiter}

    assert_eventually(fn ->
      match?(
        {:ok, %Record{data: %{"status" => "pending", "owner_deadline_unix_ms" => deadline}}}
        when is_integer(deadline),
        DurableStore.get(request_id)
      )
    end)

    assert {:ok, before_owner_death} = DurableStore.get(request_id)
    operation_id = before_owner_death.data["operation_id"]
    owner_deadline = before_owner_death.data["owner_deadline_unix_ms"]

    Process.exit(owner_waiter, :kill)
    assert_receive {:DOWN, ^owner_monitor, :process, ^owner_waiter, :killed}

    assert {:ok, after_owner_death} = DurableStore.get(request_id)
    assert after_owner_death.data["operation_id"] == operation_id
    assert after_owner_death.data["owner_deadline_unix_ms"] == owner_deadline
    assert after_owner_death.data["status"] == "pending"

    replacement_waiter =
      Task.async(fn ->
        send(parent, :replacement_waiter_started)
        Arbor.Comms.await_interaction_response(request_id, agent_id, timeout: 5_000)
      end)

    assert_receive :replacement_waiter_started

    assert :ok =
             Arbor.Comms.respond_to_interaction(request_id, :approved, %{
               "source" => "replacement"
             })

    assert {:ok, :approved, %{"source" => "replacement"}} =
             Task.await(replacement_waiter, 2_000)

    assert {:ok, terminal_record} = DurableStore.get(request_id)
    assert terminal_record.data["operation_id"] == operation_id
    assert terminal_record.data["status"] == "responded"
  end

  test "security regression: duplicate durable answers have one terminal winner across restart" do
    request_id = "irq_durable_duplicate_answers"

    assert {:ok, ^request_id} =
             Arbor.Comms.request_interaction(
               interaction_attrs("conflicting operator answers", request_id: request_id),
               durability: :node_restart,
               adapter_map: %{}
             )

    parent = self()

    answer_task = fn response ->
      Task.async(fn ->
        send(parent, {:duplicate_answer_ready, response})

        receive do
          :submit_answer ->
            Arbor.Comms.respond_to_interaction(request_id, response, %{
              "answer" => Atom.to_string(response)
            })
        end
      end)
    end

    approved = answer_task.(:approved)
    rejected = answer_task.(:rejected)

    assert_receive {:duplicate_answer_ready, :approved}
    assert_receive {:duplicate_answer_ready, :rejected}
    send(approved.pid, :submit_answer)
    send(rejected.pid, :submit_answer)

    results = [approved: Task.await(approved), rejected: Task.await(rejected)]

    assert [{winner, :ok}] = Enum.filter(results, fn {_answer, result} -> result == :ok end)

    assert [{loser, {:error, {:already_terminal, :responded}}}] =
             Enum.reject(results, fn {_answer, result} -> result == :ok end)

    refute winner == loser

    assert {:ok, %{response: ^winner, metadata: %{"answer" => winner_metadata}}} =
             Arbor.Comms.get_interaction_response(request_id)

    assert winner_metadata == Atom.to_string(winner)
    assert {:ok, before_restart} = DurableStore.get(request_id)

    restart_authority()

    assert {:ok, %{response: ^winner, metadata: %{"answer" => ^winner_metadata}}} =
             Arbor.Comms.get_interaction_response(request_id)

    assert {:ok, after_restart} = DurableStore.get(request_id)
    assert after_restart.data["operation_id"] == before_restart.data["operation_id"]
    assert after_restart.data["status"] == "responded"
    assert after_restart.data["terminal"] == before_restart.data["terminal"]
  end

  test "security regression: a durable timeout rejects a late answer after authority restart" do
    request_id = "irq_durable_timeout_late_answer"
    agent_id = "agent_durable_timeout_late_answer"

    assert {:ok, ^request_id} =
             Arbor.Comms.request_interaction(
               interaction_attrs("late answer after timeout",
                 request_id: request_id,
                 agent_id: agent_id
               ),
               durability: :node_restart,
               adapter_map: %{}
             )

    assert {:error, :timeout} =
             Arbor.Comms.await_interaction_response(request_id, agent_id, timeout: 0)

    assert {:ok, before_restart} = DurableStore.get(request_id)
    assert before_restart.data["status"] == "abandoned"

    restart_authority()

    assert {:error, {:already_terminal, :abandoned}} =
             Arbor.Comms.respond_to_interaction(request_id, :approved, %{"source" => "late"})

    assert {:ok, after_restart} = DurableStore.get(request_id)
    assert after_restart.data["operation_id"] == before_restart.data["operation_id"]
    assert after_restart.data["status"] == "abandoned"
    assert after_restart.data["terminal"] == before_restart.data["terminal"]
  end

  test "security regression: degraded hydration rejects durable ID rebinding and late response",
       %{
         path: path
       } do
    request_id = "irq_durable_waiter_reused_id"

    durable_interaction =
      build_interaction(
        interaction_attrs("original durable operation",
          request_id: request_id,
          agent_id: "agent_reused_id_waiter"
        )
      )

    assert {:ok, ^request_id} =
             InteractionRouter.request(durable_interaction,
               durability: :node_restart,
               adapter_map: %{}
             )

    waiter =
      Task.async(fn ->
        Arbor.Comms.await_interaction_response(request_id, durable_interaction.agent_id,
          timeout: 1_000
        )
      end)

    assert_eventually(fn ->
      case DurableStore.get(request_id) do
        {:ok, %Record{data: %{"owner_deadline_unix_ms" => deadline}}} ->
          is_integer(deadline)

        _ ->
          false
      end
    end)

    terminal_id = "irq_degraded_terminal_tombstone"

    assert {:ok, ^terminal_id} =
             InteractionRouter.request(
               interaction_attrs("terminal before degraded hydration",
                 request_id: terminal_id,
                 agent_id: "agent_degraded_terminal"
               ),
               durability: :node_restart,
               adapter_map: %{}
             )

    assert {:ok, %Interaction{request_id: ^terminal_id}} =
             InteractionRegistry.resolve(terminal_id,
               response: :approved,
               metadata: %{"source" => "before restart"}
             )

    assert {:ok, pending_before_restart} = DurableStore.get(request_id)
    assert {:ok, terminal_before_restart} = DurableStore.get(terminal_id)

    malformed_id = "irq_reused_id_hydration_failure"
    :ok = Backend.put_raw(malformed_id, Record.new(malformed_id, %{"bad" => true}), path)
    restart_authority()

    reused_interaction = %{durable_interaction | description: "unrelated volatile operation"}

    assert {:error, :already_tracked} =
             InteractionRouter.request(reused_interaction, adapter_map: %{})

    assert {:error, {:already_terminal, :responded}} =
             InteractionRouter.request(
               build_interaction(
                 interaction_attrs("volatile terminal reuse",
                   request_id: terminal_id,
                   agent_id: "agent_degraded_terminal"
                 )
               ),
               adapter_map: %{}
             )

    assert {:error, :not_found} =
             InteractionRouter.respond(request_id, :rejected, %{"source" => "late response"})

    assert {:error, :timeout} = Task.await(waiter, 2_000)
    assert {:ok, pending_after_rejection} = DurableStore.get(request_id)

    assert pending_after_rejection.data["operation_id"] ==
             pending_before_restart.data["operation_id"]

    assert pending_after_rejection.data["interaction"] ==
             pending_before_restart.data["interaction"]

    assert pending_after_rejection.data["status"] == "pending"
    assert pending_after_rejection.data["terminal"] == nil

    assert {:ok, terminal_after_rejection} = DurableStore.get(terminal_id)

    assert terminal_after_rejection.data["operation_id"] ==
             terminal_before_restart.data["operation_id"]

    assert terminal_after_rejection.data["status"] == "responded"
    assert terminal_after_rejection.data["terminal"] == terminal_before_restart.data["terminal"]
    assert :not_found = InteractionRegistry.get(request_id)
  end

  test "security regression: ambiguous configured durable lookup blocks volatile admission" do
    assert {:error, :durable_unavailable} =
             InteractionRouter.request(
               interaction_attrs("ambiguous exact lookup",
                 request_id: "irq_ambiguous_durable_lookup"
               ),
               adapter_map: %{}
             )

    assert :not_found = InteractionRegistry.get("irq_ambiguous_durable_lookup")
  end

  test "durable pending state survives authority restart and claims a fresh epoch" do
    attrs = interaction_attrs("restart", request_id: "irq_durable_restart")
    assert {:ok, request_id} = InteractionRouter.request(attrs, durability: :node_restart)

    assert {:ok, first_capture, :armed} =
             InteractionRegistry.capture_timeout_authority(request_id, 5_000)

    {:ok, before_restart} = DurableStore.get(request_id)
    {:ok, before_data} = DurableLifecycleCore.decode(before_restart.data)
    old_authority = Process.whereis(Authority)
    restart_authority()

    assert old_authority != Process.whereis(Authority)
    assert {:ok, _interaction} = InteractionRegistry.get(request_id)

    assert {:ok, second_capture, :armed} =
             InteractionRegistry.capture_timeout_authority(request_id, 10_000)

    assert second_capture.operation_id == first_capture.operation_id
    refute second_capture.authority_epoch == first_capture.authority_epoch

    {:ok, after_restart} = DurableStore.get(request_id)
    {:ok, after_data} = DurableLifecycleCore.decode(after_restart.data)
    assert after_data["operation_id"] == before_data["operation_id"]
    assert after_data["owner_deadline_unix_ms"] == before_data["owner_deadline_unix_ms"]

    assert {:error, :authority_unavailable} =
             InteractionRegistry.finalize_timeout(first_capture, request_id)

    assert {:ok, %{status: :abandoned}} =
             InteractionRegistry.finalize_timeout(second_capture, request_id)
  end

  test "the earliest deadline remains in force across repeated arms and restart" do
    attrs = interaction_attrs("deadline", request_id: "irq_durable_deadline")
    assert {:ok, request_id} = InteractionRouter.request(attrs, durability: :node_restart)

    assert {:ok, first_capture, :armed} =
             InteractionRegistry.capture_timeout_authority(request_id, 2_000)

    {:ok, first_record} = DurableStore.get(request_id)
    {:ok, first_data} = DurableLifecycleCore.decode(first_record.data)

    assert {:ok, _second_capture, :armed} =
             InteractionRegistry.capture_timeout_authority(request_id, 60_000)

    {:ok, second_record} = DurableStore.get(request_id)
    {:ok, second_data} = DurableLifecycleCore.decode(second_record.data)
    assert second_data["owner_deadline_unix_ms"] == first_data["owner_deadline_unix_ms"]

    restart_authority()

    assert {:ok, _third_capture, :armed} =
             InteractionRegistry.capture_timeout_authority(request_id, 60_000)

    {:ok, third_record} = DurableStore.get(request_id)
    {:ok, third_data} = DurableLifecycleCore.decode(third_record.data)
    assert third_data["owner_deadline_unix_ms"] == first_data["owner_deadline_unix_ms"]
    assert is_binary(first_capture.authority_epoch)
  end

  test "response and timeout have one durable terminal winner" do
    attrs = interaction_attrs("race", request_id: "irq_durable_race")
    assert {:ok, request_id} = InteractionRouter.request(attrs, durability: :node_restart)

    assert {:ok, capture, :armed} =
             InteractionRegistry.capture_timeout_authority(request_id, 60_000)

    parent = self()

    responder =
      Task.async(fn ->
        send(parent, :response_ready)

        receive do
          :go ->
            InteractionRegistry.resolve(request_id,
              response: :approved,
              metadata: %{"decision" => "approve"}
            )
        end
      end)

    timer =
      Task.async(fn ->
        send(parent, :timeout_ready)

        receive do
          :go -> InteractionRegistry.finalize_timeout(capture, request_id)
        end
      end)

    assert_receive :response_ready
    assert_receive :timeout_ready
    send(responder.pid, :go)
    send(timer.pid, :go)
    results = [Task.await(responder), Task.await(timer)]
    assert Enum.count(results, &match?({:ok, _}, &1)) == 1
    assert {:ok, terminal} = InteractionRegistry.get_terminal(request_id)
    assert terminal.status in [:responded, :abandoned]
  end

  test "durable abandonment is reduced and fenced before publication" do
    attrs = interaction_attrs("abandon", request_id: "irq_durable_abandon")
    assert {:ok, request_id} = InteractionRouter.request(attrs, durability: :node_restart)

    assert {:ok, %Interaction{request_id: ^request_id}} =
             InteractionRegistry.abandon(request_id, :await_timeout)

    assert {:ok, %{status: :abandoned, reason: :await_timeout}} =
             InteractionRegistry.get_terminal(request_id)

    assert {:ok, record} = DurableStore.get(request_id)
    assert {:ok, %{"status" => "abandoned"}} = DurableLifecycleCore.decode(record.data)
  end

  test "security regression: already-expired admission is terminal before dispatch" do
    request_id = "irq_durable_expired"

    attrs =
      interaction_attrs("already expired",
        request_id: request_id,
        expires_at: DateTime.add(DateTime.utc_now(), -1, :second)
      )

    assert {:error, {:already_terminal, :expired}} =
             InteractionRouter.request(attrs, durability: :node_restart)

    assert :not_found = InteractionRegistry.get(request_id)

    assert {:ok, %{status: :expired, reason: :expires_at_elapsed}} =
             InteractionRegistry.get_terminal(request_id)

    assert {:ok, %Record{revision: 1} = record} = DurableStore.get(request_id)
    assert {:ok, %{"status" => "expired"}} = DurableLifecycleCore.decode(record.data)
  end

  test "security regression: pending durable CAS conflict is not proof of approval absence" do
    request_id = "irq_durable_reconciliation_conflict"

    interaction =
      build_interaction(
        interaction_attrs("durable reconciliation conflict",
          request_id: request_id,
          agent_id: "agent_durable_reconciliation",
          user_id: "user_durable_reconciliation",
          resource_uri: "arbor://shell/exec",
          metadata: %{
            principal_id: "agent_durable_reconciliation",
            action: "execute",
            task_id: "task_durable_reconciliation"
          }
        )
      )

    assert {:ok, :inserted, %Interaction{} = stored, _receipt} =
             InteractionRegistry.admit_durable(interaction, now_ms() + 30_000)

    assert {:ok, expected} = PendingApprovalIdentity.from_interaction(stored)

    :sys.replace_state(Authority, fn state ->
      %{durability: :node_restart, record: %Record{} = record} =
        Map.fetch!(state.entries, request_id)

      put_in(
        state.entries[request_id].record,
        %{record | revision: record.revision + 999}
      )
    end)

    fields = %{
      "resource_id" => expected["resource_id"],
      "expected_identity" => expected
    }

    assert {:error, :current_identity_unavailable} =
             Arbor.Comms.compare_and_settle_pending_approval(fields)

    assert {:ok, %Record{} = current_record} = DurableStore.get(request_id)
    assert {:ok, %{"status" => "pending"}} = DurableLifecycleCore.decode(current_record.data)
    assert {:ok, %Interaction{request_id: ^request_id}} = InteractionRegistry.get(request_id)
  end

  test "legacy timeout waiter consumes durable terminal notifications" do
    request_id = "irq_legacy_timeout_mailbox"
    agent_id = "agent_legacy_timeout_mailbox"

    assert {:ok, ^request_id} =
             InteractionRouter.request(
               interaction_attrs("legacy timeout mailbox",
                 request_id: request_id,
                 agent_id: agent_id
               ),
               durability: :node_restart
             )

    assert {:error, :timeout} =
             InteractionRouter.await_response(request_id, agent_id, timeout: 50)

    refute_received {:interaction_terminal, %{request_id: ^request_id}}
  end

  test "legacy zero-timeout capture drains its synchronously published terminal" do
    request_id = "irq_legacy_capture_terminal_mailbox"
    agent_id = "agent_legacy_capture_terminal_mailbox"

    assert {:ok, ^request_id} =
             InteractionRouter.request(
               interaction_attrs("legacy capture terminal mailbox",
                 request_id: request_id,
                 agent_id: agent_id
               ),
               durability: :node_restart
             )

    assert {:error, :timeout} =
             InteractionRouter.await_response(request_id, agent_id, timeout: 0)

    assert {:ok, %{status: :abandoned}} = InteractionRegistry.get_terminal(request_id)
    refute_received {:interaction_terminal, %{request_id: ^request_id}}
  end

  test "legacy response waiter consumes authority terminal before returning the response" do
    request_id = "irq_legacy_response_mailbox"
    agent_id = "agent_legacy_response_mailbox"

    assert {:ok, ^request_id} =
             InteractionRouter.request(
               interaction_attrs("legacy response mailbox",
                 request_id: request_id,
                 agent_id: agent_id
               ),
               durability: :node_restart
             )

    responder =
      Task.async(fn ->
        Process.sleep(30)
        InteractionRouter.respond(request_id, :approved, %{"source" => "test"})
      end)

    assert {:ok, :approved, %{"source" => "test"}} =
             InteractionRouter.await_response(request_id, agent_id, timeout: 1_000)

    assert :ok = Task.await(responder)
    refute_received {:interaction_terminal, %{request_id: ^request_id}}
  end

  test "approval and text terminal responses round-trip through restart" do
    assert {:ok, approval_id} =
             InteractionRouter.request(
               interaction_attrs("approval", request_id: "irq_durable_approval"),
               durability: :node_restart
             )

    assert :ok = InteractionRouter.respond(approval_id, :approved, %{"decision" => "approve"})
    restart_authority()
    assert {:ok, approval_terminal} = InteractionRegistry.get_terminal(approval_id)
    assert approval_terminal.status == :responded
    assert approval_terminal.response == :approved
    assert approval_terminal.authority_node == node()

    text_attrs = interaction_attrs("text", kind: :clarification, request_id: "irq_durable_text")

    assert {:ok, text_id} =
             InteractionRouter.request(
               text_attrs,
               durability: :node_restart
             )

    assert :ok =
             InteractionRouter.respond(text_id, {:text, "hello"}, %{"source" => "operator"})

    assert {:ok, text_terminal} = InteractionRegistry.get_terminal(text_id)
    assert text_terminal.response == {:text, "hello"}
    assert text_terminal.metadata == %{"source" => "operator"}
  end

  test "disabled storage permits volatile admission while configured degradation fails closed" do
    Application.delete_env(:arbor_comms, :durable_interaction_store)
    restart_authority()
    assert {:error, :disabled} = InteractionRegistry.durable_readiness()

    assert {:ok, _volatile_id} =
             InteractionRouter.request(interaction_attrs("volatile", request_id: "irq_volatile"))

    assert {:error, :durable_unavailable} =
             InteractionRouter.request(interaction_attrs("disabled", request_id: "irq_disabled"),
               durability: :node_restart
             )

    Application.put_env(
      :arbor_comms,
      :durable_interaction_store,
      backend: ProcessLifetimeBackend,
      namespace: :durable_interaction_integration_test,
      opts: [],
      max_data_bytes: 65_536,
      max_items: 32
    )

    restart_authority()
    assert {:error, :unsupported} = InteractionRegistry.durable_readiness()

    assert {:error, :durable_unavailable} =
             InteractionRouter.request(
               interaction_attrs("volatile again", request_id: "irq_volatile_2")
             )

    assert {:error, :durable_unavailable} =
             InteractionRouter.request(interaction_attrs("degraded", request_id: "irq_degraded"),
               durability: :node_restart
             )
  end

  test "hydration never claims a record owned by another node" do
    interaction = build_interaction(interaction_attrs("foreign", request_id: "irq_foreign"))

    {:ok, data} =
      DurableLifecycleCore.new(interaction, "op_foreign", "other@node", "epoch_foreign", now_ms())

    assert {:ok, _record} = DurableStore.insert_once(interaction.request_id, data)

    restart_authority()
    assert :not_found = InteractionRegistry.get(interaction.request_id)
    assert {:ok, record} = DurableStore.get(interaction.request_id)
    assert {:ok, decoded} = DurableLifecycleCore.decode(record.data)
    assert decoded["authority_node"] == "other@node"
    assert decoded["authority_epoch"] == "epoch_foreign"
  end

  defp interaction_attrs(description, overrides) do
    Map.merge(
      %{
        request_id: "irq_#{System.unique_integer([:positive])}",
        kind: :approval,
        agent_id: "agent_durable",
        user_id: "user_durable",
        description: description,
        submitted_at: ~U[2026-01-01 00:00:00Z]
      },
      Map.new(overrides)
    )
  end

  defp build_interaction(attrs) do
    {:ok, interaction} = Interaction.new(attrs)
    interaction
  end

  defp durable_interaction(request_id, user_id, description) do
    build_interaction(interaction_attrs(description, request_id: request_id, user_id: user_id))
  end

  defp durable_receipt(%Record{data: data}) do
    %{
      request_id: data["request_id"],
      operation_id: data["operation_id"],
      owner_deadline_unix_ms: data["owner_deadline_unix_ms"]
    }
  end

  defp durable_observer_opts(receipt, extra_opts) do
    [
      operation_id: receipt.operation_id,
      owner_deadline_unix_ms: receipt.owner_deadline_unix_ms
    ]
    |> Keyword.merge(extra_opts)
  end

  defp track_dashboard(user_id) do
    case PresenceTracker.track(self(), user_id, :dashboard, %{test_pid: self()}) do
      {:ok, _ref} ->
        :ok

      {:error, {:already_tracked, pid, _topic, :dashboard}} when pid == self() ->
        :ok
    end

    assert_eventually(fn ->
      match?([{:dashboard, _metadata}], PresenceTracker.active_channels(user_id))
    end)
  end

  defp assert_dispatch_status(request_id, status, timeout_ms \\ 1_000) do
    assert_eventually(
      fn ->
        match?(
          {:ok, %Record{data: %{"dispatch" => %{"status" => ^status}}}},
          DurableStore.get(request_id)
        )
      end,
      timeout_ms
    )

    assert {:ok, %Record{} = record} = DurableStore.get(request_id)
    record
  end

  defp assert_dispatch_attempts(request_id, attempts, timeout_ms \\ 1_000) do
    assert_eventually(
      fn ->
        match?(
          {:ok, %Record{data: %{"dispatch" => %{"attempts" => ^attempts}}}},
          DurableStore.get(request_id)
        )
      end,
      timeout_ms
    )
  end

  defp assert_eventually(fun, timeout_ms \\ 1_000) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms
    do_assert_eventually(fun, deadline)
  end

  defp do_assert_eventually(fun, deadline) do
    if fun.() do
      :ok
    else
      if System.monotonic_time(:millisecond) > deadline do
        flunk("condition not met within timeout")
      else
        receive do
        after
          10 -> do_assert_eventually(fun, deadline)
        end
      end
    end
  end

  defp restart_authority do
    old_pid = Process.whereis(Authority)

    if Process.whereis(Arbor.Comms.Supervisor) do
      :ok =
        Supervisor.terminate_child(
          Arbor.Comms.Supervisor,
          Arbor.Comms.InteractionRegistry
        )

      assert_registry_restart(
        Supervisor.restart_child(
          Arbor.Comms.Supervisor,
          Arbor.Comms.InteractionRegistry
        )
      )
    else
      case old_pid do
        pid when is_pid(pid) ->
          Process.exit(pid, :kill)

        nil ->
          {:ok, _} = start_supervised(Arbor.Comms.InteractionRegistry)
      end
    end

    if is_pid(old_pid) and not wait_for_new_authority(old_pid, 100) do
      raise "authority did not restart"
    end

    assert_eventually(fn -> Dispatcher.readiness() == :ready end)
  end

  defp assert_registry_restart({:ok, _pid}), do: :ok
  defp assert_registry_restart({:ok, _pid, _info}), do: :ok

  defp wait_for_new_authority(_old_pid, 0), do: is_pid(Process.whereis(Authority))

  defp wait_for_new_authority(old_pid, attempts) do
    case Process.whereis(Authority) do
      new_pid when is_pid(new_pid) and new_pid != old_pid ->
        true

      _ ->
        Process.sleep(10)
        wait_for_new_authority(old_pid, attempts - 1)
    end
  end

  defp now_ms, do: System.system_time(:millisecond)

  defp dispatch_config(overrides \\ []) do
    Keyword.merge(
      [
        sweep_interval_ms: 60_000,
        startup_delay_ms: 60_000,
        batch_size: 32,
        retry_base_ms: 60_000,
        retry_max_ms: 60_000,
        send_timeout_ms: 1_000,
        max_concurrency: 4
      ],
      overrides
    )
  end

  defp registry_supervisor_pid do
    case Enum.find(Supervisor.which_children(Arbor.Comms.Supervisor), fn
           {InteractionRegistry, _pid, _type, _modules} -> true
           _child -> false
         end) do
      {InteractionRegistry, pid, :supervisor, _modules} when is_pid(pid) -> pid
      _ -> flunk("interaction registry supervisor is not running")
    end
  end

  defp restore_env(key, {:ok, value}), do: Application.put_env(:arbor_comms, key, value)
  defp restore_env(key, :error), do: Application.delete_env(:arbor_comms, key)

  defmodule Backend do
    alias Arbor.Contracts.Persistence.Record

    def start_link(path) do
      case Process.whereis(__MODULE__) do
        nil -> Agent.start_link(fn -> load(path) end, name: __MODULE__)
        _pid -> {:ok, __MODULE__}
      end
    end

    def stop do
      if Process.whereis(__MODULE__), do: Agent.stop(__MODULE__)
      :ok
    catch
      :exit, _ -> :ok
    end

    def durability_class(_opts), do: :node_restart

    def get("irq_ambiguous_durable_lookup", _opts), do: {:error, :backend_unavailable}

    def get(key, _opts) do
      Agent.get(__MODULE__, fn state ->
        case Map.fetch(state, key) do
          {:ok, value} -> {:ok, value}
          :error -> {:error, :not_found}
        end
      end)
    end

    def list(_opts) do
      Agent.get(__MODULE__, fn state ->
        keys = state |> Map.keys() |> Enum.filter(&is_binary/1) |> Enum.sort()
        {:ok, keys}
      end)
    end

    def fail_next_cas(key, notify_pid) do
      Agent.update(__MODULE__, &Map.put(&1, {:fail_next_cas, key}, notify_pid))
    end

    def put_raw(key, %Record{} = record, path) do
      Agent.update(__MODULE__, fn state ->
        next = Map.put(state, key, record)
        persist([path: path], next)
        next
      end)
    end

    def compare_and_swap(key, :not_found, %Record{} = replacement, opts) do
      Agent.get_and_update(__MODULE__, fn state ->
        case Map.get(state, key) do
          nil ->
            stored = %{replacement | generation: 1, revision: 1}
            next = Map.put(state, key, stored)
            persist(opts, next)
            {{:ok, stored}, next}

          _ ->
            {{:error, :conflict}, state}
        end
      end)
    end

    def compare_and_swap(key, {:value, %Record{} = expected}, %Record{} = replacement, opts) do
      Agent.get_and_update(__MODULE__, fn state ->
        case Map.pop(state, {:fail_next_cas, key}) do
          {notify_pid, next} when is_pid(notify_pid) ->
            send(notify_pid, {:backend_cas_failed_once, key})
            {{:error, :backend_unavailable}, next}

          {nil, next} ->
            case Map.get(next, key) do
              %Record{generation: generation, revision: revision} = current
              when generation == expected.generation and revision == expected.revision ->
                stored = %{
                  replacement
                  | id: current.id,
                    key: current.key,
                    generation: current.generation,
                    revision: current.revision + 1,
                    inserted_at: current.inserted_at
                }

                next = Map.put(next, key, stored)
                persist(opts, next)
                {{:ok, stored}, next}

              _ ->
                {{:error, :conflict}, next}
            end
        end
      end)
    end

    def compare_and_swap(_key, _expected, _replacement, _opts), do: {:error, :conflict}

    defp persist(opts, state) do
      records = Map.filter(state, fn {key, _value} -> is_binary(key) end)
      File.write!(Keyword.fetch!(opts, :path), :erlang.term_to_binary(records))
    end

    defp load(path) do
      case File.read(path) do
        {:ok, binary} -> :erlang.binary_to_term(binary, [:safe])
        {:error, :enoent} -> %{}
      end
    end
  end

  defmodule ProcessLifetimeBackend do
    def durability_class(_opts), do: :process_lifetime
    def get(_key, _opts), do: {:error, :not_found}
    def list(_opts), do: {:ok, []}
    def compare_and_swap(_key, _expected, _replacement, _opts), do: {:error, :conflict}
  end
end
