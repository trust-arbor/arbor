defmodule Arbor.Memory.RelationshipPersistencePortTest do
  use ExUnit.Case, async: false

  alias Arbor.Memory.{
    Events,
    Relationship,
    RelationshipPersistenceProvider,
    RelationshipStore,
    Signals
  }

  @moduletag :fast

  defmodule SpyProvider do
    @moduledoc false

    @callbacks [
      put_relationship: 2,
      fetch_relationship: 2,
      fetch_relationship_by_name: 2,
      list_relationships: 2,
      update_relationship: 3,
      delete_relationship: 2,
      touch_relationship: 2,
      count_relationships: 1,
      fetch_primary_relationship: 1,
      delete_all_relationships: 1,
      relationships_absent?: 1
    ]

    for {callback, arity} <- @callbacks do
      args = Macro.generate_arguments(arity, __MODULE__)

      def unquote(callback)(unquote_splicing(args)),
        do: reply(unquote(callback), [unquote_splicing(args)])
    end

    defp reply(callback, args) do
      send(
        Application.fetch_env!(:arbor_memory, :relationship_provider_test_observer),
        {:relationship_provider_called, __MODULE__, callback, args}
      )

      case Process.get({__MODULE__, callback}, {:error, :not_found}) do
        {:swap_to, provider, result} ->
          Application.put_env(:arbor_memory, :relationship_provider, provider)
          result

        {:raise, message} ->
          raise message

        {:exit, reason} ->
          exit(reason)

        {:throw, reason} ->
          throw(reason)

        result ->
          result
      end
    end
  end

  defmodule AlternateProvider do
    @moduledoc false

    @callbacks [
      put_relationship: 2,
      fetch_relationship: 2,
      fetch_relationship_by_name: 2,
      list_relationships: 2,
      update_relationship: 3,
      delete_relationship: 2,
      touch_relationship: 2,
      count_relationships: 1,
      fetch_primary_relationship: 1,
      delete_all_relationships: 1,
      relationships_absent?: 1
    ]

    for {callback, arity} <- @callbacks do
      args = Macro.generate_arguments(arity, __MODULE__)

      def unquote(callback)(unquote_splicing(args)) do
        send(
          Application.fetch_env!(:arbor_memory, :relationship_provider_test_observer),
          {:relationship_provider_called, __MODULE__, unquote(callback), [unquote_splicing(args)]}
        )

        {:error, :wrong_provider}
      end
    end
  end

  defmodule IncompleteProvider do
    @moduledoc false
    def fetch_relationship(_agent_id, _relationship_id), do: {:error, :not_found}
  end

  setup do
    keys = [:relationship_provider, :relationship_provider_test_observer]
    previous = Map.new(keys, &{&1, Application.fetch_env(:arbor_memory, &1)})

    on_exit(fn ->
      for {key, value} <- previous do
        case value do
          {:ok, original} -> Application.put_env(:arbor_memory, key, original)
          :error -> Application.delete_env(:arbor_memory, key)
        end
      end
    end)

    Application.put_env(:arbor_memory, :relationship_provider, SpyProvider)
    Application.put_env(:arbor_memory, :relationship_provider_test_observer, self())
    :ok
  end

  test "missing and incomplete providers fail relationship operations closed" do
    agent_id = unique_agent("missing")
    relationship = Relationship.new("Ada")

    for provider <- [nil, IncompleteProvider, 123] do
      if is_nil(provider) do
        Application.delete_env(:arbor_memory, :relationship_provider)
      else
        Application.put_env(:arbor_memory, :relationship_provider, provider)
      end

      assert {:error, :backend_failure} = RelationshipPersistenceProvider.resolve()
      assert {:error, :backend_failure} = RelationshipStore.get(agent_id, relationship.id)
      assert {:error, :backend_failure} = RelationshipStore.get_by_name(agent_id, "Ada")
      assert {:error, :backend_failure} = RelationshipStore.get_primary(agent_id)
      assert {:error, :backend_failure} = RelationshipStore.list(agent_id, limit: 2)
      assert {:error, :backend_failure} = RelationshipStore.count(agent_id)
      assert {:error, :backend_failure} = RelationshipStore.put(agent_id, relationship)

      assert {:error, :backend_failure} =
               RelationshipStore.update(agent_id, relationship.id, %{salience: 0.9})

      assert {:error, :backend_failure} = RelationshipStore.touch(agent_id, relationship.id)
      assert {:error, :backend_failure} = RelationshipStore.delete(agent_id, relationship.id)
      assert {:error, :backend_failure} = RelationshipStore.save(agent_id, relationship)

      assert {:error, :backend_failure} =
               RelationshipStore.add_moment(agent_id, relationship.id, "Milestone")

      assert {:error, :backend_failure} =
               RelationshipStore.get_with_tracking(agent_id, relationship.id)

      assert {:error, :backend_failure} =
               RelationshipStore.get_by_name_with_tracking(agent_id, "Ada")

      assert {:error, :backend_failure} = RelationshipStore.get_primary_with_tracking(agent_id)
    end

    refute_receive {:relationship_provider_called, _, _, _}
  end

  test "plain records, ordered lists, count, and exact read options cross the port" do
    agent_id = unique_agent("reads")
    first = %{"id" => "rel-first", "name" => "Ada"}
    second = %{id: "rel-second", name: "Grace"}
    opts = [sort_by: :name, sort_dir: :asc, limit: 2]

    respond(:fetch_relationship, {:ok, first})
    respond(:fetch_relationship_by_name, {:ok, second})
    respond(:fetch_primary_relationship, {:ok, first})
    respond(:list_relationships, {:ok, [first, second]})
    respond(:count_relationships, {:ok, 2})

    assert {:ok, %Relationship{id: "rel-first", name: "Ada"}} =
             RelationshipStore.get(agent_id, "rel-first")

    assert {:ok, %Relationship{id: "rel-second", name: "Grace"}} =
             RelationshipStore.get_by_name(agent_id, "Grace")

    assert {:ok, %Relationship{id: "rel-first"}} = RelationshipStore.get_primary(agent_id)

    assert {:ok, [%Relationship{id: "rel-first"}, %Relationship{id: "rel-second"}]} =
             RelationshipStore.list(agent_id, opts)

    assert {:ok, 2} = RelationshipStore.count(agent_id)

    assert_called(:fetch_relationship, [agent_id, "rel-first"])
    assert_called(:fetch_relationship_by_name, [agent_id, "Grace"])
    assert_called(:fetch_primary_relationship, [agent_id])
    assert_called(:list_relationships, [agent_id, opts])
    assert_called(:count_relationships, [agent_id])
    refute_receive {:relationship_provider_called, _, _, _}
  end

  test "mutations forward one tenant and closed plain maps through the selected provider" do
    agent_id = unique_agent("writes")
    relationship = Relationship.new("Ada", preferred_name: "A")
    id = relationship.id
    plain = %{id: id, name: "Ada"}

    respond(:put_relationship, {:ok, plain})
    respond(:update_relationship, {:ok, plain})
    respond(:touch_relationship, {:ok, plain})
    respond(:delete_relationship, :ok)

    assert {:ok, %Relationship{id: ^id, name: "Ada"}} =
             RelationshipStore.put(agent_id, relationship)

    assert_receive {:relationship_provider_called, SpyProvider, :put_relationship,
                    [^agent_id, put_attrs]}

    assert put_attrs.id == id
    assert put_attrs.name == "Ada"
    assert put_attrs.preferred_name == "A"
    refute Map.has_key?(put_attrs, :__struct__)

    changes = %{salience: 0.9}

    assert {:ok, %Relationship{id: ^id}} =
             RelationshipStore.update(agent_id, id, changes)

    assert_called(:update_relationship, [agent_id, id, changes])

    assert {:ok, %Relationship{id: ^id}} = RelationshipStore.touch(agent_id, id)
    assert_called(:touch_relationship, [agent_id, id])

    assert :ok = RelationshipStore.delete(agent_id, id)
    assert_called(:delete_relationship, [agent_id, id])
    refute_receive {:relationship_provider_called, _, _, _}
  end

  test "all response kinds preserve valid errors and reject malformed success" do
    assert {:ok, SpyProvider} = RelationshipPersistenceProvider.resolve()

    cases = [
      {:fetch_relationship, ["agent", "rel"], :record, {:ok, %{id: "", name: "Ada"}}},
      {:fetch_relationship, ["agent", "rel"], :record,
       {:ok, %Relationship{id: "rel", name: "Ada"}}},
      {:list_relationships, ["agent", []], :records, {:ok, [%{id: "rel", name: "Ada"}, :bad]}},
      {:count_relationships, ["agent"], :count, {:ok, -1}},
      {:relationships_absent?, ["agent"], :boolean, {:ok, :yes}},
      {:delete_all_relationships, ["agent"], :unit, {:ok, true}}
    ]

    for {callback, args, kind, malformed} <- cases do
      respond(callback, malformed)

      assert {:error, :backend_failure} =
               RelationshipPersistenceProvider.call(SpyProvider, callback, args, kind)

      assert_called(callback, args)

      respond(callback, {:error, :host_unavailable})

      assert {:error, :host_unavailable} =
               RelationshipPersistenceProvider.call(SpyProvider, callback, args, kind)

      assert_called(callback, args)
    end

    respond(:relationships_absent?, {:ok, true})

    assert {:ok, true} =
             RelationshipPersistenceProvider.call(
               SpyProvider,
               :relationships_absent?,
               ["agent"],
               :boolean
             )

    assert_called(:relationships_absent?, ["agent"])
    respond(:delete_all_relationships, :ok)

    assert :ok =
             RelationshipPersistenceProvider.call(
               SpyProvider,
               :delete_all_relationships,
               ["agent"],
               :unit
             )

    assert_called(:delete_all_relationships, ["agent"])
    refute_receive {:relationship_provider_called, _, _, _}
  end

  test "provider exceptions, exits, throws, and undecodable records fail closed" do
    agent_id = unique_agent("failures")

    for failure <- [{:raise, "failed"}, {:exit, :failed}, {:throw, :failed}, :ok] do
      respond(:fetch_relationship, failure)
      assert {:error, :backend_failure} = RelationshipStore.get(agent_id, "rel")
      assert_called(:fetch_relationship, [agent_id, "rel"])
    end

    respond(:fetch_relationship, {:ok, %{id: "rel", name: "Ada", key_moments: [1]}})
    assert {:error, :backend_failure} = RelationshipStore.get(agent_id, "rel")
    assert_called(:fetch_relationship, [agent_id, "rel"])

    respond(:list_relationships, {:ok, [%{id: "rel", name: "Ada"}, %{id: "bad"}]})
    assert {:error, :backend_failure} = RelationshipStore.list(agent_id)
    assert_called(:list_relationships, [agent_id, []])
    refute_receive {:relationship_provider_called, _, _, _}
  end

  test "save and add_moment keep the first provider across a configuration swap" do
    agent_id = unique_agent("compound")
    relationship = Relationship.new("Ada")
    id = relationship.id
    plain = %{id: id, name: "Ada"}

    respond(:fetch_relationship, {:swap_to, AlternateProvider, {:error, :not_found}})
    respond(:put_relationship, {:ok, plain})

    assert {:ok, %Relationship{id: ^id}} = RelationshipStore.save(agent_id, relationship)
    assert_called(:fetch_relationship, [agent_id, id])

    assert_receive {:relationship_provider_called, SpyProvider, :put_relationship,
                    [^agent_id, %{id: ^id, name: "Ada"}]}

    refute_receive {:relationship_provider_called, AlternateProvider, _, _}

    Application.put_env(:arbor_memory, :relationship_provider, SpyProvider)
    respond(:fetch_relationship, {:swap_to, AlternateProvider, {:ok, plain}})

    assert {:ok, %Relationship{id: ^id}} =
             RelationshipStore.add_moment(agent_id, id, "Met again", emotional_markers: [:joy])

    assert_called(:fetch_relationship, [agent_id, id])

    assert_receive {:relationship_provider_called, SpyProvider, :put_relationship,
                    [^agent_id, %{id: ^id, key_moments: [moment]}]}

    assert moment.summary == "Met again"
    assert moment.emotional_markers == ["joy"]
    refute_receive {:relationship_provider_called, AlternateProvider, _, _}
  end

  test "all tracked reads keep the first provider for touch" do
    agent_id = unique_agent("tracked")
    plain = %{id: "rel-tracked", name: "Ada"}
    respond(:touch_relationship, {:ok, plain})

    routes = [
      {:fetch_relationship, fn -> RelationshipStore.get_with_tracking(agent_id, plain.id) end,
       [agent_id, plain.id]},
      {:fetch_relationship_by_name,
       fn -> RelationshipStore.get_by_name_with_tracking(agent_id, plain.name) end,
       [agent_id, plain.name]},
      {:fetch_primary_relationship,
       fn -> RelationshipStore.get_primary_with_tracking(agent_id) end, [agent_id]}
    ]

    for {callback, route, args} <- routes do
      Application.put_env(:arbor_memory, :relationship_provider, SpyProvider)
      respond(callback, {:swap_to, AlternateProvider, {:ok, plain}})

      assert {:ok, %Relationship{id: "rel-tracked", name: "Ada"}} = route.()
      assert_called(callback, args)
      assert_called(:touch_relationship, [agent_id, plain.id])
      refute_receive {:relationship_provider_called, AlternateProvider, _, _}
    end
  end

  test "read and write errors create no relationship signals or events" do
    agent_id = unique_agent("no_effects")
    relationship = Relationship.new("Ada")
    id = relationship.id
    plain = %{id: id, name: "Ada"}

    respond(:fetch_relationship, {:error, :host_unavailable})
    assert {:error, :host_unavailable} = RelationshipStore.save(agent_id, relationship)
    assert {:error, :host_unavailable} = RelationshipStore.add_moment(agent_id, id, "Nope")
    assert_called(:fetch_relationship, [agent_id, id])
    assert_called(:fetch_relationship, [agent_id, id])
    refute_receive {:relationship_provider_called, SpyProvider, :put_relationship, _}

    respond(:fetch_relationship, {:ok, plain})
    respond(:touch_relationship, {:error, :host_unavailable})

    assert {:error, :host_unavailable} = RelationshipStore.get_with_tracking(agent_id, id)
    assert_called(:fetch_relationship, [agent_id, id])
    assert_called(:touch_relationship, [agent_id, id])

    respond(:fetch_relationship, {:error, :not_found})
    respond(:put_relationship, {:ok, %{id: "", name: "Ada"}})
    assert {:error, :backend_failure} = RelationshipStore.save(agent_id, relationship)
    assert_called(:fetch_relationship, [agent_id, id])

    assert_receive {:relationship_provider_called, SpyProvider, :put_relationship,
                    [^agent_id, %{id: ^id}]}

    assert {:ok, []} =
             Signals.query_recent(agent_id,
               types: [
                 :relationship_created,
                 :relationship_updated,
                 :moment_added,
                 :relationship_accessed
               ]
             )

    assert {:ok, []} = Events.get_by_type(agent_id, :relationship_created)
    assert {:ok, []} = Events.get_by_type(agent_id, :relationship_moment)
    refute_receive {:relationship_provider_called, _, _, _}
  end

  test "cleanup never claims deletion or absence when its authority is unavailable" do
    agent_id = unique_agent("cleanup")
    Application.delete_env(:arbor_memory, :relationship_provider)

    assert {:error, _reason} = RelationshipStore.delete_all(agent_id)
    assert {:error, _reason} = RelationshipStore.absent?(agent_id)
    refute_receive {:relationship_provider_called, _, _, _}
  end

  defp respond(callback, response), do: Process.put({SpyProvider, callback}, response)

  defp assert_called(callback, args) do
    assert_receive {:relationship_provider_called, SpyProvider, ^callback, ^args}
  end

  defp unique_agent(suffix),
    do: "relationship_port_#{suffix}_#{System.unique_integer([:positive])}"
end
