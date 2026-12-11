defmodule Arbor.Security.ApplicationStartProfileTest do
  @moduledoc """
  P1C-A: KernelRuntime `:activation_only` omits Security's authority-store
  children. CapabilityStore still starts with empty in-memory state.
  Persistent SystemAuthority first-boot without the signing-keys store
  stays in memory. `:full` keeps today's named stores.
  """

  use ExUnit.Case, async: false

  @moduletag :fast

  alias Arbor.Security.CapabilityStore
  alias Arbor.Security.Config
  alias Arbor.Security.Identity.Registry
  alias Arbor.Security.SystemAuthority
  alias Arbor.Security.TestBootstrap

  @named_stores [
    :arbor_security_capabilities,
    :arbor_security_identities,
    :arbor_security_signing_keys,
    :arbor_security_issuers
  ]

  setup do
    originals = %{
      start_children: Application.get_env(:arbor_capabilities, :start_children),
      system_authority_mode: Application.get_env(:arbor_capabilities, :system_authority_mode),
      kernel_runtime: Application.fetch_env(:arbor_capabilities, :runtime),
      runtime_host: Application.fetch_env(:arbor_capabilities, :runtime_host)
    }

    on_exit(fn -> restore_security_app(originals) end)
    :ok
  end

  test "security regression: arbor_security required apps omit JWT and HTTP providers" do
    applications = MapSet.new(Application.spec(:arbor_capabilities, :applications) || [])
    optional = Application.spec(:arbor_capabilities, :optional_applications) || []
    included = Application.spec(:arbor_capabilities, :included_applications) || []

    assert applications ==
             MapSet.new([
               :arbor_custody,
               :arbor_kernel,
               :crypto,
               :arbor_oauth,
               :arbor_support,
               :elixir,
               :jason,
               :kernel,
               :logger,
               :plug_crypto,
               :stdlib,
               :telemetry
             ])

    Enum.each(
      [:arbor_capabilities_oidc, :joken, :joken_jwks, :req, :jose, :tesla, :finch, :mint],
      fn app ->
        refute app in applications
        refute app in optional
        refute app in included
      end
    )

    assert optional == []
    assert included == []
  end

  test "activation_only omits named authority children and still starts CapabilityStore" do
    restart_security!(:activation_only)
    refute Process.whereis(Arbor.Security.ProviderGate)

    assert {:ok, %{start: {Arbor.Security.UriRegistry, :start_link, [uri_opts]}}} =
             :supervisor.get_childspec(Arbor.Security.Supervisor, Arbor.Security.UriRegistry)

    assert uri_opts[:start_profile] == :activation_only
    assert uri_opts[:bootstrap_providers] == []

    for provider <- uri_opts[:registration_providers] do
      assert {:error, :uri_mutation_unauthorized} =
               Arbor.Security.UriCatalog.register_provider(provider)
    end

    Enum.each(@named_stores, fn name ->
      assert Process.whereis(name) == nil
    end)

    refute_named_store_child_ids()

    assert Process.whereis(CapabilityStore)
    assert Process.whereis(Registry)
    assert Process.whereis(SystemAuthority)
    assert Process.whereis(Arbor.Security.AuditJournalOwner)

    assert {:ok, status} = Arbor.Security.AuthorityAuditStatus.journal_status()
    assert status["mode"] == "disabled"
    assert status["durability"] == "dormant"
    assert status["availability"] == "dormant"
    assert status["reason"] == "activation_only"
    assert status["last_error"] == "disabled"
    assert status["serving"] == false
    assert status["committed_frames"] == 0

    stats = CapabilityStore.stats()
    assert stats.active_capabilities == 0

    assert :skipped = TestBootstrap.start!()

    Enum.each(@named_stores, fn name ->
      assert Process.whereis(name) == nil
    end)
  end

  test "activation_only with persistent system authority starts without named stores" do
    Application.put_env(:arbor_capabilities, :system_authority_mode, :persistent)
    restart_security!(:activation_only)

    Enum.each(@named_stores, fn name ->
      assert Process.whereis(name) == nil
    end)

    refute_named_store_child_ids()

    assert Process.whereis(SystemAuthority)
    assert is_binary(SystemAuthority.agent_id())
    assert is_binary(SystemAuthority.public_key())
  end

  test ":full starts all named AuthorityStores" do
    assert {:ok, expected_uri_opts} = Config.uri_registry_start_opts(:full)
    restart_security!(:full)

    assert {:ok, %{start: {Arbor.Security.UriRegistry, :start_link, [uri_opts]}}} =
             :supervisor.get_childspec(Arbor.Security.Supervisor, Arbor.Security.UriRegistry)

    for key <- [:start_profile, :registration_providers, :bootstrap_providers] do
      assert uri_opts[key] == expected_uri_opts[key]
    end

    for provider <- expected_uri_opts[:bootstrap_providers],
        prefix <- provider.capability_uri_prefixes() do
      assert Arbor.Security.uri_registered?(prefix)
    end

    Enum.each(@named_stores, fn name ->
      assert is_pid(Process.whereis(name))
    end)

    assert Process.whereis(CapabilityStore)
    assert Process.whereis(Registry)
    assert Process.whereis(SystemAuthority)
    assert Process.whereis(Arbor.Security.AuditJournalOwner)

    children = Supervisor.which_children(Arbor.Security.Supervisor)

    # Supervisor.which_children/1 is reverse start order. Reverse first so
    # owner_index < broker_index documents the rest_for_one invariant.
    start_ids =
      children
      |> Enum.map(&elem(&1, 0))
      |> Enum.reverse()

    store_index = Enum.find_index(start_ids, &(&1 == :arbor_security_capabilities))
    owner_index = Enum.find_index(start_ids, &(&1 == Arbor.Security.AuditJournalOwner))
    broker_index = Enum.find_index(start_ids, &(&1 == Arbor.Security.DeliveryReceiptBroker))
    assert is_integer(store_index)
    assert is_integer(owner_index)
    assert is_integer(broker_index)
    assert owner_index < broker_index
    refute Process.whereis(Arbor.Security.ProviderGate)

    Enum.each(@named_stores, fn name ->
      assert {^name, _pid, :worker, [Arbor.Security.AuthorityStore]} =
               Enum.find(children, fn {id, _pid, _type, _modules} -> id == name end)
    end)
  end

  defp restart_security!(profile) do
    Application.put_env(:arbor_capabilities, :start_children, true)
    Application.put_env(:arbor_capabilities, :runtime_host, nil)
    put_kernel_runtime(start_profile: profile)

    _ = Application.stop(:arbor_capabilities)
    assert {:ok, _} = Application.ensure_all_started(:arbor_capabilities)
  end

  defp put_kernel_runtime(updates) do
    current = Application.get_env(:arbor_capabilities, :runtime, []) || []
    value = Enum.reduce(updates, current, fn {key, item}, acc -> Keyword.put(acc, key, item) end)
    Application.put_env(:arbor_capabilities, :runtime, value)
  end

  defp refute_named_store_child_ids do
    ids =
      Arbor.Security.Supervisor
      |> Supervisor.which_children()
      |> Enum.map(fn {id, _pid, _type, _modules} -> id end)
      |> MapSet.new()

    Enum.each(@named_stores, fn name ->
      refute MapSet.member?(ids, name)
    end)
  end

  defp restore_security_app(originals) do
    _ = Application.stop(:arbor_capabilities)

    restore_env(:arbor_capabilities, :start_children, originals.start_children)
    restore_env(:arbor_capabilities, :system_authority_mode, originals.system_authority_mode)

    case originals.kernel_runtime do
      {:ok, value} -> Application.put_env(:arbor_capabilities, :runtime, value)
      :error -> Application.delete_env(:arbor_capabilities, :runtime)
    end

    case originals.runtime_host do
      {:ok, value} -> Application.put_env(:arbor_capabilities, :runtime_host, value)
      :error -> Application.delete_env(:arbor_capabilities, :runtime_host)
    end

    {:ok, _} = Application.ensure_all_started(:arbor_capabilities)
    _ = TestBootstrap.start!()
    :ok
  end

  defp restore_env(_app, key, nil), do: Application.delete_env(:arbor_capabilities, key)
  defp restore_env(_app, key, value), do: Application.put_env(:arbor_capabilities, key, value)
end
