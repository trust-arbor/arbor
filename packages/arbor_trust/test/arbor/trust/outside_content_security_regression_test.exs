defmodule Arbor.Trust.OutsideContentSecurityRegressionTest do
  @moduledoc """
  An agent that acts alone has to ask before risky effects for a day after it has read
  something from outside.

  A web page can carry instructions. Until 2026-12-23 nothing remembered that an agent
  had read one, and whatever its rules let it do alone, it did on behalf of the page.

  These tests run the real store, trust policy and security kernel. What the rule covers
  is in `Arbor.Trust.AuthorityTest`.
  """

  use ExUnit.Case, async: false
  @moduletag :fast

  alias Arbor.Trust.Policy
  alias Arbor.Security
  alias Arbor.Trust
  alias Arbor.Trust.Store

  import Arbor.Trust.TestHelpers,
    only: [actor_authority!: 0, ensure_provisioned_grant_owner!: 0]

  @send "arbor://comms/send"
  # What the actions library says about a message to somebody outside.
  @message [verify_identity: false, effect_class: :network_egress, egress_tier: :external_peer]
  @alone [autonomous: true] ++ @message

  defmodule CapturingRouter do
    @behaviour Arbor.Security.Contracts.InteractionRouter

    @impl true
    def request(attrs, _opts \\ []) do
      request_id = "irq_" <> Base.encode16(:crypto.strong_rand_bytes(6), case: :lower)
      send(self(), {:asked, request_id, attrs})
      {:ok, request_id}
    end
  end

  defmodule Operator do
    @behaviour Arbor.Security.Contracts.OperatorResolver

    @impl true
    def resolve_operator(_principal_id), do: {:ok, "operator_test"}
  end

  defmodule Consensus do
    def submit(_proposal, _opts \\ []), do: {:ok, "proposal_test"}
    def healthy?, do: true
  end

  # A durable store in an ETS table that the test owns.
  defmodule Backend do
    def put(key, record, opts) do
      if opts[:fail_writes], do: {:error, :disk_full}, else: insert(key, record, opts)
    end

    def get(key, opts) do
      case {opts[:fail_reads], :ets.lookup(opts[:table], key)} do
        {true, _rows} -> {:error, :unavailable}
        {_ok, [{^key, record}]} -> {:ok, record}
        {_ok, []} -> {:error, :not_found}
      end
    end

    defp insert(key, record, opts) do
      true = :ets.insert(opts[:table], {key, record})
      :ok
    end
  end

  setup do
    for module <- [
          Arbor.Security.Identity.Registry,
          Arbor.Security.SystemAuthority,
          Arbor.Security.CapabilityStore,
          Arbor.Security.Reflex.Registry,
          Arbor.Security.Constraint.RateLimiter
        ],
        do: ensure_started(module)

    :ok = ensure_provisioned_grant_owner!()
    ensure_started(Store)

    for key <- [
          :reflex_checking_enabled,
          :capability_signing_required,
          :strict_identity_mode,
          :uri_registry_enforcement
        ],
        do: put_env(:arbor_capabilities, key, false)

    put_env(:arbor_trust, :approval_guard_enabled, true)
    put_env(:arbor_trust, :policy_enforcer_enabled, true)

    agent_id = "agent_" <> Base.encode16(:crypto.strong_rand_bytes(32), case: :lower)

    {:ok, _profile} =
      Trust.ensure_trust_profile(agent_id, baseline: :ask, rules: %{"arbor://comms" => :auto})

    {_identity, actor_authority} = actor_authority!()

    {:ok, grant} =
      Security.grant(principal: agent_id, resource: @send, actor_authority: actor_authority)

    {:ok, agent_id: agent_id, grant: grant}
  end

  test "security regression: what the rules allow alone needs an approval",
       %{agent_id: agent_id} do
    assert {:ok, :authorized} = Trust.authorize(agent_id, @send, :execute, @alone)

    before = DateTime.utc_now()
    assert :ok = Trust.note_outside_content(agent_id)
    ask_through_router()

    assert {:ok, :pending_approval, request_id} =
             Trust.authorize(agent_id, @send, :execute, @alone)

    # The person who is asked learns why.
    assert_received {:asked, ^request_id, %{metadata: metadata}}
    assert metadata.gate == :trust_policy
    assert metadata.reason == :outside_content
    assert %{user_mode: :auto, effective_mode: :ask, outside_content_at: at} = metadata.trust
    assert {:ok, at, 0} = DateTime.from_iso8601(at)
    assert DateTime.compare(at, before) != :lt
  end

  test "everything else goes on without a question", %{agent_id: agent_id} do
    :ok = Trust.note_outside_content(agent_id)

    # Somebody is watching, for example in a chat.
    assert {:ok, :authorized} = Trust.authorize(agent_id, @send, :execute, @message)

    # The message stays at home, or it is no message at all.
    for opts <- [[egress_tier: :on_premises], [effect_class: :read]] do
      assert {:ok, :authorized} =
               Trust.authorize(agent_id, @send, :execute, Keyword.merge(@alone, opts))
    end

    # It is the profile of this agent.
    assert %{outside_content_mode: :auto, outside_content_at: nil} =
             Policy.explain("agent_somebody_else", @send, @alone)
  end

  test "it is no change of the agent's policy", %{agent_id: agent_id, grant: grant} do
    {:ok, before} = Trust.get_trust_profile(agent_id)
    :ok = Trust.note_outside_content(agent_id)
    {:ok, noted} = Trust.get_trust_profile(agent_id)

    # A suggestion for more autonomy is bound to `updated_at`.
    assert %{noted | outside_content_at: nil} == before
    assert {:ok, [^grant]} = Security.list_capabilities(agent_id)
  end

  test "security regression: an agent whose reading cannot be stored must not read",
       %{agent_id: agent_id} do
    durable_store(fail_writes: true)
    assert {:error, {:trust_profile_persist_failed, :disk_full}} = note(agent_id)
    assert {:ok, %{outside_content_at: nil}} = Trust.get_trust_profile(agent_id)

    # Nobody can tell whether this agent has a profile.
    durable_store(fail_reads: true)
    :ets.delete(:trust_profile_cache, agent_id)
    assert {:error, :trust_profile_unavailable} = note(agent_id)

    stop_supervised(Store)

    if Process.whereis(Store) == nil,
      do: assert({:error, {:trust_store_exit, _}} = note(agent_id))
  end

  test "a profile that is not in the cache is found", %{agent_id: agent_id} do
    durable_store([])
    :ok = note(agent_id)

    # Another node has changed the profile.
    :ets.delete(:trust_profile_cache, agent_id)
    assert :ok = note(agent_id)
    :ets.delete(:trust_profile_cache, agent_id)

    assert {:ok, %{outside_content_at: %DateTime{}}} = Trust.get_trust_profile(agent_id)
  end

  test "there is nothing to store where every step is asked about, or none",
       %{agent_id: agent_id} do
    assert :ok = note("agent_without_a_profile")
    assert {:error, :not_found} = Trust.get_trust_profile("agent_without_a_profile")

    put_env(:arbor_trust, :approval_guard_enabled, false)
    assert :ok = note(agent_id)
    assert {:ok, %{outside_content_at: nil}} = Trust.get_trust_profile(agent_id)
  end

  test "a flag that is no yes or no is refused", %{agent_id: agent_id} do
    assert {:error, _reason} =
             Trust.authorize(agent_id, @send, :execute, [autonomous: "true"] ++ @message)
  end

  defp note(agent_id), do: Trust.note_outside_content(agent_id)

  defp durable_store(opts) do
    before = :sys.get_state(Store)

    on_exit(fn ->
      if Process.whereis(Store), do: :sys.replace_state(Store, fn _state -> before end)
    end)

    table = :ets.new(:profiles, [:public])

    for {key, profile} <- :ets.tab2list(:trust_profile_cache),
        do: :ets.insert(table, {key, Arbor.Trust.Authority.for_persistence(profile)})

    :sys.replace_state(
      Store,
      &%{
        &1
        | persistence_mode: :durable,
          durable_backend: Backend,
          durable_backend_opts: [table: table] ++ opts
      }
    )
  end

  defp ask_through_router do
    put_env(:arbor_capabilities, :consensus_escalation_enabled, true)
    put_env(:arbor_capabilities, :consensus_module, Consensus)
    put_env(:arbor_capabilities, :use_interaction_router_for_approval, true)
    put_env(:arbor_capabilities, :interaction_router, CapturingRouter)
    put_env(:arbor_capabilities, :operator_resolver, Operator)
  end

  defp put_env(app, key, value) do
    previous = Application.fetch_env(app, key)
    Application.put_env(app, key, value)

    on_exit(fn ->
      case previous do
        {:ok, old} -> Application.put_env(app, key, old)
        :error -> Application.delete_env(app, key)
      end
    end)
  end

  defp ensure_started(module) do
    if Process.whereis(module), do: :already_running, else: start_supervised!({module, []})
  end
end
