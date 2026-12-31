defmodule Arbor.Memory.PersistenceClientRoutesTest do
  use ExUnit.Case, async: true

  alias Arbor.Memory.Events
  alias Arbor.Memory.MemoryStore
  alias Arbor.Memory.MutationAdmission
  alias Arbor.Persistence
  alias Arbor.Persistence.BufferedStore.Client, as: BufferedStoreClient
  alias Arbor.Persistence.Core
  alias Arbor.Persistence.Event
  alias Arbor.Persistence.EventLog.Client, as: EventLogClient
  alias Arbor.Persistence.EventLog.ETS

  @moduletag :fast

  @events_routes [
    {EventLogClient, :append, 4, :append},
    {EventLogClient, :append, 5, :append},
    {EventLogClient, :canonical_event_fingerprint, 2, :canonical_event_fingerprint},
    {EventLogClient, :reconcile_append, 4, :reconcile_append},
    {EventLogClient, :purge_stream, 4, :purge_stream},
    {EventLogClient, :event_stream_absent?, 4, :event_stream_absent?},
    {EventLogClient, :read_stream_range, 4, :read_stream_range},
    {EventLogClient, :event_identity, 5, :event_identity},
    {EventLogClient, :stream_version, 4, :stream_version},
    {Core, :durability_class, 3, :durability_class}
  ]

  @store_routes [
    {BufferedStoreClient, :authority_mode, 1, :buffered_store_authority_mode},
    {BufferedStoreClient, :authoritative_get, 2, :buffered_store_authoritative_get},
    {BufferedStoreClient, :authoritative_entries_matching, 2,
     :buffered_store_authoritative_entries},
    {BufferedStoreClient, :acknowledged_compare_and_swap, 4,
     :buffered_store_acknowledged_compare_and_swap},
    {BufferedStoreClient, :acknowledged_compare_and_delete, 3,
     :buffered_store_acknowledged_compare_and_delete}
  ]

  @admission_routes [
    {Core, :compare_and_swap, 6, :compare_and_swap},
    {Core, :get, 4, :get},
    {Core, :durability_class, 3, :durability_class},
    {Core, :supports_compare_and_swap?, 1, :supports_compare_and_swap?},
    {Core, :supports_durability_class?, 1, :supports_durability_class?}
  ]

  test "Events imports the package EventLog client and Core operations" do
    assert_routes(Events, @events_routes)
  end

  test "MemoryStore imports the package BufferedStore client operations" do
    assert_routes(MemoryStore, @store_routes)
  end

  test "MutationAdmission imports the package Core operations" do
    assert_routes(MutationAdmission, @admission_routes)
  end

  test "package clients preserve the host facade's event, store, and durability results" do
    event = Event.new("memory:agent_1", "identity_changed", %{"field" => "values"})

    fingerprint = EventLogClient.canonical_event_fingerprint(event.stream_id, event)
    assert is_binary(fingerprint)
    assert fingerprint == Persistence.canonical_event_fingerprint(event.stream_id, event)

    assert {:error, :invalid_store} = BufferedStoreClient.authority_mode(42)

    assert BufferedStoreClient.authority_mode(42) ==
             Persistence.buffered_store_authority_mode(42)

    assert {:ok, :process_lifetime} = Core.durability_class(:unused, ETS, [])

    assert Core.durability_class(:unused, ETS, []) ==
             Persistence.durability_class(:unused, ETS, [])
  end

  defp assert_routes(consumer, routes) do
    {:ok, {_module, chunks}} =
      consumer
      |> :code.which()
      |> :beam_lib.chunks([:imports])

    imports = Keyword.fetch!(chunks, :imports)

    for {client, client_function, arity, facade_function} <- routes do
      assert {:module, ^client} = Code.ensure_loaded(client)
      assert function_exported?(client, client_function, arity)
      assert {client, client_function, arity} in imports
      refute {Persistence, facade_function, arity} in imports
    end
  end
end
