# Runs in a fresh Elixir process with Persistence and PubSub ebins excluded.
# The invoking test owns code-path construction and checks this marker.
defmodule TrustProfileStoreNoPersistenceProbe do
  def assert_supervised_store!(pid) do
    true = is_pid(pid)
    {:ok, :arbor_trust} = :application.get_application(pid)

    true =
      Enum.any?(Supervisor.which_children(Arbor.Trust.Supervisor), fn
        {Arbor.Trust.Store, ^pid, :worker, _modules} -> true
        _child -> false
      end)

    :ok
  end

  def assert_persistence_absent! do
    unless :code.lib_dir(:phoenix_pubsub) == {:error, :bad_name} and
             :code.which(Phoenix.PubSub) == :non_existing and
             not Code.ensure_loaded?(Phoenix.PubSub) do
      raise "Optional PubSub unexpectedly available in the standalone peer"
    end

    for applications <- [Application.loaded_applications(), Application.started_applications()] do
      if Enum.any?(applications, fn {app, _, _} -> app == :phoenix_pubsub end) do
        raise "Optional PubSub unexpectedly loaded or started in the standalone peer"
      end
    end

    persistence_paths =
      :code.get_path()
      |> Enum.map(&List.to_string/1)
      |> Enum.filter(fn path ->
        path
        |> Path.dirname()
        |> Path.basename()
        |> String.starts_with?("arbor_persistence")
      end)

    if persistence_paths != [] do
      raise "Persistence ebin unexpectedly available: #{inspect(persistence_paths)}"
    end

    for {module, _path} <- :code.all_loaded(),
        String.starts_with?(Atom.to_string(module), "Elixir.Arbor.Persistence") do
      raise "Persistence BEAM unexpectedly loaded: #{inspect(module)}"
    end

    for applications <- [Application.loaded_applications(), Application.started_applications()],
        {app, _description, _version} <- applications,
        String.starts_with?(Atom.to_string(app), "arbor_persistence") do
      raise "Persistence application unexpectedly loaded or started: #{inspect(app)}"
    end

    for module <- [Arbor.Persistence.BufferedStore, Arbor.Persistence.Event] do
      unless :code.which(module) == :non_existing and not Code.ensure_loaded?(module) do
        raise "Persistence BEAM unexpectedly available: #{inspect(module)}"
      end
    end
  end
end

defmodule TrustProfileStoreNoPersistenceProbe.Backend do
  @records {__MODULE__, :records}

  def get(key, _opts) do
    case Map.fetch(:persistent_term.get(@records, %{}), key) do
      {:ok, value} -> {:ok, value}
      :error -> {:error, :not_found}
    end
  end

  def put(key, value, _opts) do
    :persistent_term.put(@records, Map.put(:persistent_term.get(@records, %{}), key, value))
    :ok
  end

  def delete(key, _opts) do
    :persistent_term.put(@records, Map.delete(:persistent_term.get(@records, %{}), key))
    :ok
  end

  def list(_opts), do: {:ok, Map.keys(:persistent_term.get(@records, %{}))}
end

unless :code.which(Arbor.Trust.TestSupport.ForeignBuildMarker) == :non_existing do
  raise "Foreign build BEAM unexpectedly available to the standalone peer"
end

TrustProfileStoreNoPersistenceProbe.assert_persistence_absent!()

config_path = Path.expand("../../config/test.exs", __DIR__)

for {app, entries} <- Config.Reader.read!(config_path), {key, value} <- entries do
  Application.put_env(app, key, value, persistent: true)
end

for {key, value} <- [
      runtime_host: nil,
      runtime: [start_profile: :full],
      start_children: true,
      profile_store: [
        mode: :durable,
        backend: TrustProfileStoreNoPersistenceProbe.Backend,
        backend_opts: [],
        collection: "trust_profiles"
      ],
      profile_sync_transport: nil,
      event_log: nil,
      pubsub: nil,
      action_profile_provider: nil
    ] do
  Application.put_env(:arbor_trust, key, value, persistent: true)
end

TrustProfileStoreNoPersistenceProbe.assert_persistence_absent!()

{:ok, _started} = Application.ensure_all_started(:arbor_trust)
first = Process.whereis(Arbor.Trust.Store)
:ok = TrustProfileStoreNoPersistenceProbe.assert_supervised_store!(first)

nil = Process.whereis(:arbor_trust_profiles)
TrustProfileStoreNoPersistenceProbe.assert_persistence_absent!()

{:ok, [{Arbor.Trust.Store, _store_opts}]} = Arbor.Trust.ProfileStore.child_specs()

{:ok, profile} = Arbor.Contracts.Trust.Profile.new("agent_isolated_durable")
:ok = Arbor.Trust.Store.store_profile(profile)
{:ok, ^profile} = Arbor.Trust.Store.get_profile(profile.agent_id)
:ok = Application.stop(:arbor_trust)
:ok = Arbor.Trust.PolicyHost.release_claim()
nil = Process.whereis(Arbor.Trust.Store)
:undefined = :ets.whereis(:trust_profile_cache)
TrustProfileStoreNoPersistenceProbe.assert_persistence_absent!()

{:ok, _restarted} = Application.ensure_all_started(:arbor_trust)
second = Process.whereis(Arbor.Trust.Store)
true = second != first
:ok = TrustProfileStoreNoPersistenceProbe.assert_supervised_store!(second)
{:ok, ^profile} = Arbor.Trust.Store.get_profile(profile.agent_id)
nil = Process.whereis(:arbor_trust_profiles)
TrustProfileStoreNoPersistenceProbe.assert_persistence_absent!()

:ok = Application.stop(:arbor_trust)
:ok = Arbor.Trust.PolicyHost.release_claim()

Application.put_env(:arbor_trust, :runtime, [start_profile: :activation_only], persistent: true)
{:ok, _activated} = Application.ensure_all_started(:arbor_trust)
true = is_pid(Process.whereis(Arbor.Trust.PolicyHost))
nil = Process.whereis(Arbor.Trust.Store)
nil = Process.whereis(Arbor.Trust.Supervisor)
TrustProfileStoreNoPersistenceProbe.assert_persistence_absent!()
:ok = Application.stop(:arbor_trust)
:ok = Arbor.Trust.PolicyHost.release_claim()

IO.puts("PERSISTENCE_BEAM_ABSENT_AND_DURABLE_RELOAD_OK")
IO.puts("OPTIONAL_PUBSUB_ABSENT_IN_FULL_AND_ACTIVATION_OK")
