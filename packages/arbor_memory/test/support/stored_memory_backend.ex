defmodule Arbor.Memory.Test.StoredMemoryBackend do
  @moduledoc false
  # A store with given records that can be switched off. Like in the SQL
  # adapter, an update keeps the ID of the stored record.
  @behaviour Arbor.Contracts.Persistence.Store

  alias Arbor.Contracts.Persistence.{Filter, Record}

  def start_link(records) do
    state = %{down?: false, records: Map.new(records, &{&1.key, &1})}
    Agent.start_link(fn -> state end, name: __MODULE__)
  end

  def child_spec(records), do: %{id: __MODULE__, start: {__MODULE__, :start_link, [records]}}
  def set_down(down?), do: Agent.update(__MODULE__, &%{&1 | down?: down?})
  def record(key), do: Agent.get(__MODULE__, & &1.records[key])

  # As left by the 2026-06-25 migration: the ID is the collection and the key.
  def migrated(key, data), do: Record.new(key, data, id: "arbor_memory_durable:" <> key)

  @impl true
  def durability_class(_opts), do: :node_restart

  @impl true
  def put(key, value, _opts), do: run(&{:ok, Map.put(&1, key, value)})

  @impl true
  def delete(key, _opts), do: run(&{:ok, Map.delete(&1, key)})

  @impl true
  def list(_opts), do: run(&{{:ok, Map.keys(&1)}, &1})

  @impl true
  def query(filter, _opts), do: run(&{{:ok, Filter.apply(filter, Map.values(&1))}, &1})

  @impl true
  def get(key, _opts) do
    run(fn records ->
      {with(:error <- Map.fetch(records, key), do: {:error, :not_found}), records}
    end)
  end

  @impl true
  def compare_and_swap(key, expected, replacement, _opts) do
    run(fn records ->
      case {expected, records[key]} do
        {:not_found, nil} ->
          {{:ok, replacement}, Map.put(records, key, replacement)}

        {{:value, %{revision: revision}}, %{revision: revision} = current} ->
          stored = %{replacement | id: current.id, revision: revision + 1}
          {{:ok, stored}, Map.put(records, key, stored)}

        _other ->
          {{:error, :conflict}, records}
      end
    end)
  end

  @impl true
  def compare_and_delete(key, %{revision: revision}, _opts) do
    run(fn records ->
      if match?(%{revision: ^revision}, records[key]),
        do: {:ok, Map.delete(records, key)},
        else: {{:error, :conflict}, records}
    end)
  end

  defp run(fun) do
    Agent.get_and_update(__MODULE__, fn
      %{down?: true} = state ->
        {{:error, :forced_outage}, state}

      state ->
        {reply, records} = fun.(state.records)
        {reply, %{state | records: records}}
    end)
  end
end
