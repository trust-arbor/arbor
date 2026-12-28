defmodule Arbor.Memory.IntentsTest do
  use ExUnit.Case, async: false

  alias Arbor.Contracts.Memory.Intent
  alias Arbor.Memory.{Intents, IntentStore}
  alias Arbor.Persistence.BufferedStore

  @moduletag :fast

  setup do
    start_supervised!(
      {BufferedStore, name: :arbor_memory_durable, backend: nil, write_mode: :sync}
    )

    agent_id = "intent_surface_#{System.unique_integer([:positive])}"
    on_exit(fn -> IntentStore.clear(agent_id) end)
    %{agent_id: agent_id}
  end

  test "locked reads retain authoritative status and agent isolation", %{agent_id: agent_id} do
    locked = record!(agent_id)
    _pending = record!(agent_id)
    assert {:ok, _} = IntentStore.lock_intent(agent_id, locked.id)

    assert {:ok, [{^locked, %{status: :locked, locked_at: %DateTime{}}}]} =
             Intents.locked_intents(agent_id)

    assert Intents.locked_intents(agent_id) == IntentStore.locked_intents(agent_id)
    assert {:ok, []} = Intents.locked_intents(agent_id <> "_other")
  end

  test "blocking preserves the reason and prevents replay", %{agent_id: agent_id} do
    intent = record!(agent_id)
    assert {:ok, _} = IntentStore.lock_intent(agent_id, intent.id)

    assert :ok = Intents.block_intent(agent_id, intent.id, "authorization denied")
    assert {:ok, ^intent, status} = IntentStore.get_intent(agent_id, intent.id)
    assert status.status == :blocked
    assert status.last_failure_reason == "authorization denied"
    assert status.retry_count == 0
    assert {:ok, []} = Intents.locked_intents(agent_id)
    assert {:error, :not_lockable} = IntentStore.lock_intent(agent_id, intent.id)
    assert IntentStore.pending_intentions(agent_id) == []
  end

  test "blocking preserves terminal and missing-intent errors", %{agent_id: agent_id} do
    intent = record!(agent_id)
    assert :ok = IntentStore.complete_intent(agent_id, intent.id)
    assert {:error, :intent_terminal} = Intents.block_intent(agent_id, intent.id, "late")
    assert {:error, :not_found} = Intents.block_intent(agent_id, "int_missing", "missing")
    assert {:ok, ^intent, %{status: :completed}} = IntentStore.get_intent(agent_id, intent.id)
  end

  test "validation and unavailable-store results stay error-bearing", %{agent_id: agent_id} do
    intent = record!(agent_id)
    assert {:error, :invalid_request} = Intents.locked_intents("")
    assert {:error, :invalid_request} = Intents.block_intent(agent_id, intent.id, <<255>>)

    assert {:error, :invalid_request} =
             Intents.block_intent(agent_id, intent.id, String.duplicate("x", 4_097))

    store = Process.whereis(IntentStore)
    assert is_pid(store)
    assert Process.unregister(IntentStore)

    try do
      assert {:error, :store_unavailable} = Intents.locked_intents(agent_id)
      assert {:error, :store_unavailable} = Intents.block_intent(agent_id, intent.id, "blocked")
      assert {:error, :invalid_request} = Intents.locked_intents("")
      assert {:error, :invalid_request} = Intents.block_intent(agent_id, intent.id, <<255>>)
    after
      assert Process.register(store, IntentStore)
    end

    assert {:ok, ^intent, %{status: :pending}} = IntentStore.get_intent(agent_id, intent.id)
  end

  defp record!(agent_id) do
    assert {:ok, intent} =
             IntentStore.record_intent(agent_id, Intent.action(:file_read, %{"path" => "/tmp/x"}))

    intent
  end
end
