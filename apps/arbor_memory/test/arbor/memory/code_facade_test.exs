defmodule Arbor.Memory.CodeFacadeTest do
  use ExUnit.Case, async: true

  alias Arbor.Memory.Code, as: MemoryCode
  alias Arbor.Memory.CodeStore

  @moduletag :fast

  @exports [
    delete_code: 2,
    find_code_by_purpose: 2,
    get_code: 2,
    list_code: 1,
    list_code: 2,
    store_code: 2
  ]

  setup do
    agent_id = "code_facade_#{System.unique_integer([:positive])}"
    on_exit(fn -> CodeStore.clear(agent_id) end)
    %{agent_id: agent_id}
  end

  test "Code owns the exact six arities without root or SessionOps aliases" do
    facade = Arbor.Memory.Code
    assert Code.ensure_loaded?(facade)
    assert Enum.sort(facade.__info__(:functions)) == Enum.sort(@exports)

    for {function, arity} <- @exports do
      refute function_exported?(Arbor.Memory, function, arity)
      refute function_exported?(Arbor.Memory.SessionOps, function, arity)
    end
  end

  test "facade preserves CodeStore entries, filters, search and deletion", %{agent_id: agent_id} do
    params = %{
      code: "def checkpoint, do: :ok",
      language: "elixir",
      purpose: "Checkpoint helper",
      metadata: %{source: "reviewed"}
    }

    assert {:ok, entry} = MemoryCode.store_code(agent_id, params)
    assert String.starts_with?(entry.id, "code_")
    assert {:ok, ^entry} = CodeStore.get(agent_id, entry.id)
    assert {:ok, ^entry} = MemoryCode.get_code(agent_id, entry.id)
    assert [^entry] = MemoryCode.list_code(agent_id)

    opts = [language: "elixir", limit: 1]
    assert MemoryCode.list_code(agent_id, opts) == CodeStore.list(agent_id, opts)
    assert MemoryCode.list_code(agent_id, language: "python") == []
    assert [^entry] = MemoryCode.find_code_by_purpose(agent_id, "CHECKPOINT")

    assert :ok = MemoryCode.delete_code(agent_id, entry.id)
    assert CodeStore.list(agent_id) == []
    assert {:error, :not_found} = MemoryCode.get_code(agent_id, entry.id)
    assert {:error, :missing_fields} = MemoryCode.store_code(agent_id, %{})
  end

  test "facade preserves explicit nil metadata and defaults only when omitted", %{
    agent_id: agent_id
  } do
    params = %{
      code: "def metadata, do: nil",
      language: "elixir",
      purpose: "Explicit metadata",
      metadata: nil
    }

    assert {:ok, entry} = MemoryCode.store_code(agent_id, params)
    assert entry.metadata == nil
    assert {:ok, ^entry} = CodeStore.get(agent_id, entry.id)
    assert {:ok, ^entry} = MemoryCode.get_code(agent_id, entry.id)

    without_metadata = params |> Map.put(:purpose, "Omitted metadata") |> Map.delete(:metadata)
    assert {:ok, defaulted} = MemoryCode.store_code(agent_id, without_metadata)

    assert defaulted.metadata == %{}
    assert {:ok, ^defaulted} = CodeStore.get(agent_id, defaulted.id)
  end
end
