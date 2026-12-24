defmodule Arbor.Persistence.QueryableStore.PostgresTest do
  @moduledoc """
  Tests for the PostgreSQL QueryableStore backend.

  ## Setup Required

  These tests require a running PostgreSQL database:

      mix ecto.create -r Arbor.Persistence.SQL.Repo
      mix ecto.migrate -r Arbor.Persistence.SQL.Repo

  ## Running

      mix test --include database

  Or for just this file:

      mix test test/arbor/persistence/queryable_store/postgres_test.exs --include database
  """

  # Uses the shared DatabaseCase template, which starts the Repo lazily and checks
  # out a `:manual` Sandbox connection per test with `shared: true` — so the
  # concurrent-upsert regression test's spawned Tasks see the same connection and
  # roll back cleanly. (Replaces the old hand-rolled `Repo.start_link` setup_all,
  # which assumed a non-manual sandbox mode and broke once any DatabaseCase module
  # flipped the Repo to `:manual` globally.)
  use Arbor.Persistence.SQL.TestSupport.DatabaseCase, async: false

  alias Arbor.Contracts.Persistence.Record
  alias Arbor.Persistence.Filter
  alias Arbor.Persistence.QueryableStore.Postgres
  alias Arbor.Persistence.Schemas.Record, as: RecordSchema

  @moduletag :integration
  @moduletag :database

  setup do
    # Clean up records table before each test (within the checked-out connection)
    Repo.delete_all(RecordSchema)
    {:ok, name: :test_store}
  end

  # ===========================================================================
  # CRUD Operations
  # ===========================================================================

  describe "put/3 and get/2" do
    test "stores and retrieves a record", %{name: name} do
      record = Record.new("user:1", %{"name" => "Alice", "role" => "admin"})
      assert :ok = Postgres.put("user:1", record, name: name, repo: Repo)

      assert {:ok, retrieved} = Postgres.get("user:1", name: name, repo: Repo)
      assert retrieved.key == "user:1"
      assert retrieved.data == %{"name" => "Alice", "role" => "admin"}
    end

    test "upserts on conflict — updates data and metadata", %{name: name} do
      record1 = Record.new("key", %{"version" => 1})
      assert :ok = Postgres.put("key", record1, name: name, repo: Repo)

      record2 = Record.new("key", %{"version" => 2}, metadata: %{"updated" => true})
      assert :ok = Postgres.put("key", record2, name: name, repo: Repo)

      assert {:ok, retrieved} = Postgres.get("key", name: name, repo: Repo)
      assert retrieved.data == %{"version" => 2}
      assert retrieved.metadata == %{"updated" => true}
    end

    test "namespaces are isolated", %{} do
      record = Record.new("same-key", %{"ns" => "a"})
      assert :ok = Postgres.put("same-key", record, name: :ns_a, repo: Repo)

      record2 = Record.new("same-key", %{"ns" => "b"})
      assert :ok = Postgres.put("same-key", record2, name: :ns_b, repo: Repo)

      assert {:ok, a} = Postgres.get("same-key", name: :ns_a, repo: Repo)
      assert {:ok, b} = Postgres.get("same-key", name: :ns_b, repo: Repo)

      assert a.data == %{"ns" => "a"}
      assert b.data == %{"ns" => "b"}
    end

    test "returns not_found for missing key", %{name: name} do
      assert {:error, :not_found} = Postgres.get("missing", name: name, repo: Repo)
    end
  end

  describe "delete/2" do
    test "removes a record", %{name: name} do
      record = Record.new("to-delete", %{})
      Postgres.put("to-delete", record, name: name, repo: Repo)

      assert :ok = Postgres.delete("to-delete", name: name, repo: Repo)
      assert {:error, :not_found} = Postgres.get("to-delete", name: name, repo: Repo)
    end

    test "succeeds even if key doesn't exist", %{name: name} do
      assert :ok = Postgres.delete("nonexistent", name: name, repo: Repo)
    end
  end

  describe "compare_and_delete/3" do
    test "stale and missing expectations conflict without deleting", %{name: name} do
      assert :ok =
               Postgres.put("fenced-delete", Record.new("fenced-delete", %{"n" => 1}),
                 name: name,
                 repo: Repo
               )

      assert {:ok, %Record{} = stale} =
               Postgres.get("fenced-delete", name: name, repo: Repo)

      assert :ok =
               Postgres.put("fenced-delete", Record.new("fenced-delete", %{"n" => 2}),
                 name: name,
                 repo: Repo
               )

      assert {:error, :conflict} =
               Postgres.compare_and_delete("fenced-delete", stale, name: name, repo: Repo)

      assert {:ok, %Record{data: %{"n" => 2}}} =
               Postgres.get("fenced-delete", name: name, repo: Repo)

      assert {:error, :conflict} =
               Postgres.compare_and_delete("missing", Record.new("missing"),
                 name: name,
                 repo: Repo
               )
    end

    test "soft-delete tombstone fences ABA reinsertion", %{name: name} do
      assert :ok =
               Postgres.put("aba-delete", Record.new("aba-delete", %{"n" => 1}),
                 name: name,
                 repo: Repo
               )

      assert {:ok, %Record{generation: 1, revision: 1} = generation_one} =
               Postgres.get("aba-delete", name: name, repo: Repo)

      assert :ok =
               Postgres.compare_and_delete("aba-delete", generation_one,
                 name: name,
                 repo: Repo
               )

      assert {:error, :not_found} = Postgres.get("aba-delete", name: name, repo: Repo)

      assert {:ok, %Record{generation: 2, revision: 1}} =
               Postgres.compare_and_swap(
                 "aba-delete",
                 :not_found,
                 Record.new("aba-delete", %{"n" => 2}),
                 name: name,
                 repo: Repo
               )

      assert {:error, :conflict} =
               Postgres.compare_and_delete("aba-delete", generation_one,
                 name: name,
                 repo: Repo
               )
    end

    test "delete is scoped by the true namespace and key pair" do
      assert :ok = Postgres.put("same", Record.new("same", %{"ns" => "a"}), name: "a", repo: Repo)
      assert :ok = Postgres.put("same", Record.new("same", %{"ns" => "b"}), name: "b", repo: Repo)

      assert {:ok, %Record{} = observed_a} = Postgres.get("same", name: "a", repo: Repo)
      assert :ok = Postgres.compare_and_delete("same", observed_a, name: "a", repo: Repo)

      assert {:error, :not_found} = Postgres.get("same", name: "a", repo: Repo)
      assert {:ok, %Record{data: %{"ns" => "b"}}} = Postgres.get("same", name: "b", repo: Repo)
    end
  end

  describe "list/1" do
    test "returns all keys in namespace", %{name: name} do
      for key <- ["c", "a", "b"] do
        Postgres.put(key, Record.new(key), name: name, repo: Repo)
      end

      {:ok, keys} = Postgres.list(name: name, repo: Repo)
      assert keys == ["a", "b", "c"]
    end

    test "returns empty list for empty namespace", %{name: name} do
      {:ok, keys} = Postgres.list(name: name, repo: Repo)
      assert keys == []
    end

    test "only returns keys from the correct namespace", %{} do
      Postgres.put("a", Record.new("a"), name: :ns1, repo: Repo)
      Postgres.put("b", Record.new("b"), name: :ns2, repo: Repo)

      {:ok, keys} = Postgres.list(name: :ns1, repo: Repo)
      assert keys == ["a"]
    end

    test "internal authoritative limit is applied by SQL and validated", %{name: name} do
      for key <- ["c", "a", "b"] do
        assert :ok = Postgres.put(key, Record.new(key), name: name, repo: Repo)
      end

      assert {:ok, ["a", "b"]} =
               Postgres.list(name: name, repo: Repo, authoritative_limit: 2)

      assert {:error, :invalid_authoritative_limit} =
               Postgres.list(name: name, repo: Repo, authoritative_limit: 10_002)
    end
  end

  describe "exists?/2" do
    test "returns true for existing key", %{name: name} do
      Postgres.put("here", Record.new("here"), name: name, repo: Repo)
      assert Postgres.exists?("here", name: name, repo: Repo)
    end

    test "returns false for missing key", %{name: name} do
      refute Postgres.exists?("nope", name: name, repo: Repo)
    end
  end

  # ===========================================================================
  # Query Operations
  # ===========================================================================

  describe "query/2" do
    setup %{name: name} do
      records = [
        {"job-1", %{"status" => "active", "priority" => "high", "score" => 10}},
        {"job-2", %{"status" => "active", "priority" => "normal", "score" => 20}},
        {"job-3", %{"status" => "completed", "priority" => "high", "score" => 30}},
        {"job-4", %{"status" => "failed", "priority" => "low", "score" => 5}}
      ]

      for {key, data} <- records do
        Postgres.put(key, Record.new(key, data), name: name, repo: Repo)
      end

      :ok
    end

    test "returns all with empty filter", %{name: name} do
      {:ok, results} = Postgres.query(Filter.new(), name: name, repo: Repo)
      assert length(results) == 4
    end

    test "filters by JSONB field equality", %{name: name} do
      filter = Filter.new() |> Filter.where(:status, :eq, "active")
      {:ok, results} = Postgres.query(filter, name: name, repo: Repo)

      assert length(results) == 2
      assert Enum.all?(results, &(&1.data["status"] == "active"))
    end

    test "filters by JSONB field inequality", %{name: name} do
      filter = Filter.new() |> Filter.where(:status, :neq, "active")
      {:ok, results} = Postgres.query(filter, name: name, repo: Repo)

      assert length(results) == 2
      statuses = Enum.map(results, & &1.data["status"])
      refute "active" in statuses
    end

    test "filters by JSONB field :in", %{name: name} do
      filter = Filter.new() |> Filter.where(:status, :in, ["active", "failed"])
      {:ok, results} = Postgres.query(filter, name: name, repo: Repo)

      assert length(results) == 3
    end

    test "filters by key equality", %{name: name} do
      filter = Filter.new() |> Filter.where(:key, :eq, "job-1")
      {:ok, results} = Postgres.query(filter, name: name, repo: Repo)

      assert length(results) == 1
      assert hd(results).key == "job-1"
    end

    test "filters by key :in", %{name: name} do
      filter = Filter.new() |> Filter.where(:key, :in, ["job-1", "job-3"])
      {:ok, results} = Postgres.query(filter, name: name, repo: Repo)

      assert length(results) == 2
      keys = Enum.map(results, & &1.key) |> Enum.sort()
      assert keys == ["job-1", "job-3"]
    end

    test "combines multiple conditions", %{name: name} do
      filter =
        Filter.new()
        |> Filter.where(:status, :eq, "active")
        |> Filter.where(:priority, :eq, "high")

      {:ok, results} = Postgres.query(filter, name: name, repo: Repo)

      assert length(results) == 1
      assert hd(results).key == "job-1"
    end

    test "orders by key", %{name: name} do
      filter = Filter.new() |> Filter.order_by(:key, :desc)
      {:ok, results} = Postgres.query(filter, name: name, repo: Repo)

      keys = Enum.map(results, & &1.key)
      assert keys == ["job-4", "job-3", "job-2", "job-1"]
    end

    test "orders by JSONB field", %{name: name} do
      filter = Filter.new() |> Filter.order_by(:priority, :asc)
      {:ok, results} = Postgres.query(filter, name: name, repo: Repo)

      priorities = Enum.map(results, & &1.data["priority"])
      assert priorities == ["high", "high", "low", "normal"]
    end

    test "applies limit", %{name: name} do
      filter = Filter.new() |> Filter.order_by(:key, :asc) |> Filter.limit(2)
      {:ok, results} = Postgres.query(filter, name: name, repo: Repo)

      assert length(results) == 2
      assert hd(results).key == "job-1"
    end

    test "authoritative snapshot limit is applied in the ordered SQL query", %{name: name} do
      filter = Filter.new() |> Filter.order_by(:key, :asc) |> Filter.limit(4)

      assert {:ok, [%Record{key: "job-1"}, %Record{key: "job-2"}]} =
               Postgres.query(filter,
                 name: name,
                 repo: Repo,
                 authoritative_limit: 2
               )

      assert {:error, :invalid_authoritative_limit} =
               Postgres.query(filter,
                 name: name,
                 repo: Repo,
                 authoritative_limit: 10_002
               )
    end

    test "applies offset", %{name: name} do
      filter =
        Filter.new()
        |> Filter.order_by(:key, :asc)
        |> Filter.offset(2)
        |> Filter.limit(2)

      {:ok, results} = Postgres.query(filter, name: name, repo: Repo)

      assert length(results) == 2
      keys = Enum.map(results, & &1.key)
      assert keys == ["job-3", "job-4"]
    end

    test "filters by time range", %{name: name} do
      # All records were just inserted, so since a minute ago should include all
      one_minute_ago = DateTime.add(DateTime.utc_now(), -60, :second)
      filter = Filter.new() |> Filter.since(one_minute_ago)
      {:ok, results} = Postgres.query(filter, name: name, repo: Repo)

      assert length(results) == 4

      # Since far in the future should include none
      future = DateTime.add(DateTime.utc_now(), 3600, :second)
      filter2 = Filter.new() |> Filter.since(future)
      {:ok, results2} = Postgres.query(filter2, name: name, repo: Repo)

      assert results2 == []
    end

    test "filters by JSONB contains text", %{name: name} do
      # Add a record with a description
      record = Record.new("job-5", %{"status" => "active", "title" => "Refactor comms module"})
      Postgres.put("job-5", record, name: name, repo: Repo)

      filter = Filter.new() |> Filter.where(:title, :contains, "comms")
      {:ok, results} = Postgres.query(filter, name: name, repo: Repo)

      assert length(results) == 1
      assert hd(results).key == "job-5"
    end
  end

  describe "query/2 with :starts_with" do
    test "matches the beginning of the key, not any other part of it", %{name: name} do
      put_all(name, [
        "goals:agent_1:a",
        "goals:agent_1:b",
        "goals:agent_10:a",
        "x:goals:agent_1:a"
      ])

      assert keys_starting_with(name, :key, "goals:agent_1:") == [
               "goals:agent_1:a",
               "goals:agent_1:b"
             ]

      assert keys_starting_with(name, :key, "goals:agent_2:") == []
    end

    test "is case-sensitive and takes LIKE wildcards literally", %{name: name} do
      put_all(name, ["agent_1:a", "agentx1:a", "AGENT_1:a", "100%:a", "1000:a", "back\\slash:a"])

      assert keys_starting_with(name, :key, "agent_1") == ["agent_1:a"]
      assert keys_starting_with(name, :key, "AGENT_1") == ["AGENT_1:a"]
      assert keys_starting_with(name, :key, "100%") == ["100%:a"]
      assert keys_starting_with(name, :key, "back\\") == ["back\\slash:a"]
    end

    test "counts characters, not bytes, in a non-ASCII prefix", %{name: name} do
      put_all(name, ["grüße:a", "grüß:a", "gruesse:a", "e\u0301tude:a", "日本語:a", "日本:a"])

      assert keys_starting_with(name, :key, "grüß") == ["grüß:a", "grüße:a"]
      assert keys_starting_with(name, :key, "grüß:") == ["grüß:a"]
      assert keys_starting_with(name, :key, "e\u0301t") == ["e\u0301tude:a"]
      assert keys_starting_with(name, :key, "日本語") == ["日本語:a"]
    end

    test "matches the record id independently of the key", %{name: name} do
      assert :ok =
               Postgres.put("alpha", Record.new("alpha", %{}, id: "memory:goals:alpha"),
                 name: name,
                 repo: Repo
               )

      assert :ok =
               Postgres.put("goals:beta", Record.new("goals:beta", %{}, id: "other:beta"),
                 name: name,
                 repo: Repo
               )

      assert keys_starting_with(name, :id, "memory:goals:") == ["alpha"]
      assert keys_starting_with(name, :key, "goals:") == ["goals:beta"]
    end

    test "matches a text field in the record data", %{name: name} do
      put = fn key, data ->
        assert :ok = Postgres.put(key, Record.new(key, data), name: name, repo: Repo)
      end

      put.("one", %{"title" => "Refactor the store"})
      put.("two", %{"title" => "refactor the store"})
      put.("three", %{"title" => "Do not Refactor"})
      put.("four", %{"other" => "Refactor"})

      assert keys_starting_with(name, :title, "Refactor") == ["one"]
    end

    test "stays within the named store and combines with order and limit", %{name: name} do
      put_all(name, ["p:3", "p:1", "p:2", "q:1"])

      assert :ok = Postgres.put("p:0", Record.new("p:0", %{}), name: :other_store, repo: Repo)

      filter =
        Filter.new()
        |> Filter.where(:key, :starts_with, "p:")
        |> Filter.order_by(:key, :asc)
        |> Filter.limit(2)

      assert {:ok, [%Record{key: "p:1"}, %Record{key: "p:2"}]} =
               Postgres.query(filter, name: name, repo: Repo)

      assert {:ok, 3} =
               Filter.new()
               |> Filter.where(:key, :starts_with, "p:")
               |> Postgres.count(name: name, repo: Repo)
    end

    defp put_all(name, keys) do
      for key <- keys do
        assert :ok = Postgres.put(key, Record.new(key, %{}), name: name, repo: Repo)
      end
    end

    defp keys_starting_with(name, field, prefix) do
      filter = Filter.where(Filter.new(), field, :starts_with, prefix)
      assert {:ok, records} = Postgres.query(filter, name: name, repo: Repo)

      records |> Enum.map(& &1.key) |> Enum.sort()
    end
  end

  # ===========================================================================
  # Count Operations
  # ===========================================================================

  describe "count/2" do
    test "counts all records with empty filter", %{name: name} do
      for i <- 1..5 do
        Postgres.put("r-#{i}", Record.new("r-#{i}", %{"type" => "test"}), name: name, repo: Repo)
      end

      {:ok, count} = Postgres.count(Filter.new(), name: name, repo: Repo)
      assert count == 5
    end

    test "counts matching records", %{name: name} do
      Postgres.put("a", Record.new("a", %{"status" => "active"}), name: name, repo: Repo)
      Postgres.put("b", Record.new("b", %{"status" => "done"}), name: name, repo: Repo)
      Postgres.put("c", Record.new("c", %{"status" => "active"}), name: name, repo: Repo)

      filter = Filter.new() |> Filter.where(:status, :eq, "active")
      {:ok, count} = Postgres.count(filter, name: name, repo: Repo)
      assert count == 2
    end

    test "returns 0 for no matches", %{name: name} do
      filter = Filter.new() |> Filter.where(:status, :eq, "nonexistent")
      {:ok, count} = Postgres.count(filter, name: name, repo: Repo)
      assert count == 0
    end
  end

  # ===========================================================================
  # Aggregate Operations
  # ===========================================================================

  describe "aggregate/4" do
    setup %{name: name} do
      records = [
        {"a", %{"score" => 10}},
        {"b", %{"score" => 20}},
        {"c", %{"score" => 30}}
      ]

      for {key, data} <- records do
        Postgres.put(key, Record.new(key, data), name: name, repo: Repo)
      end

      :ok
    end

    test "sum", %{name: name} do
      {:ok, result} = Postgres.aggregate(Filter.new(), :score, :sum, name: name, repo: Repo)
      assert_aggregate_equal(result, 60)
    end

    test "avg", %{name: name} do
      {:ok, result} = Postgres.aggregate(Filter.new(), :score, :avg, name: name, repo: Repo)
      assert_in_delta aggregate_float(result), 20.0, 0.01
    end

    test "min", %{name: name} do
      {:ok, result} = Postgres.aggregate(Filter.new(), :score, :min, name: name, repo: Repo)
      assert_aggregate_equal(result, 10)
    end

    test "max", %{name: name} do
      {:ok, result} = Postgres.aggregate(Filter.new(), :score, :max, name: name, repo: Repo)
      assert_aggregate_equal(result, 30)
    end

    test "returns nil for no matching records", %{name: name} do
      filter = Filter.new() |> Filter.where(:key, :eq, "nonexistent")
      {:ok, result} = Postgres.aggregate(filter, :score, :sum, name: name, repo: Repo)
      assert result == nil
    end

    test "aggregates with filter", %{name: name} do
      filter = Filter.new() |> Filter.where(:key, :in, ["a", "b"])
      {:ok, result} = Postgres.aggregate(filter, :score, :sum, name: name, repo: Repo)
      assert_aggregate_equal(result, 30)
    end
  end

  # ===========================================================================
  # Schema Conversion
  # ===========================================================================

  describe "Schemas.Record conversion" do
    test "from_record/2 converts Record to schema attrs" do
      record = Record.new("test-key", %{"data" => "value"}, metadata: %{"source" => "test"})
      attrs = Arbor.Persistence.Schemas.Record.from_record(record, "my_namespace")

      assert attrs.id == record.id
      assert attrs.namespace == "my_namespace"
      assert attrs.key == "test-key"
      assert attrs.data == %{"data" => "value"}
      assert attrs.metadata == %{"source" => "test"}
      assert attrs.revision == 0
      assert attrs.generation == 0
    end

    test "to_record/1 converts schema to Record" do
      now = DateTime.utc_now()

      schema = %Arbor.Persistence.Schemas.Record{
        id: "rec_123",
        namespace: "test",
        key: "my-key",
        data: %{"field" => "value"},
        metadata: %{"meta" => true},
        generation: 3,
        revision: 4,
        inserted_at: now,
        updated_at: now
      }

      record = Arbor.Persistence.Schemas.Record.to_record(schema)

      assert record.id == "rec_123"
      assert record.key == "my-key"
      assert record.data == %{"field" => "value"}
      assert record.metadata == %{"meta" => true}
      assert record.generation == 3
      assert record.revision == 4
      assert record.inserted_at == now
      assert record.updated_at == now
    end

    test "changeset rejects negative revision" do
      cs =
        RecordSchema.changeset(%RecordSchema{}, %{
          id: "rec_neg",
          namespace: "ns",
          key: "k",
          revision: -1
        })

      refute cs.valid?
      assert %{revision: _} = errors_on(cs)
    end
  end

  # ===========================================================================
  # Revision + generation + linearizable CAS (recovery fencing)
  # ===========================================================================

  describe "revision advancement on put" do
    test "first put sets generation/revision to 1 and subsequent puts advance revision",
         %{name: name} do
      assert :ok =
               Postgres.put("rev-key", Record.new("rev-key", %{"n" => 1}), name: name, repo: Repo)

      assert {:ok, %Record{generation: 1, revision: 1, data: %{"n" => 1}} = first} =
               Postgres.get("rev-key", name: name, repo: Repo)

      logical_id = first.id

      assert :ok =
               Postgres.put(
                 "rev-key",
                 Record.new("rev-key", %{"n" => 2}, revision: 0, generation: 0),
                 name: name,
                 repo: Repo
               )

      assert {:ok, %Record{id: ^logical_id, generation: 1, revision: 2, data: %{"n" => 2}}} =
               Postgres.get("rev-key", name: name, repo: Repo)
    end
  end

  describe "identity and delimiter collision" do
    test "(\"a\",\"b:c\") and (\"a:b\",\"c\") coexist under true namespace/key identity" do
      assert :ok =
               Postgres.put("b:c", Record.new("b:c", %{"pair" => "a/b:c"}),
                 name: "a",
                 repo: Repo
               )

      assert :ok =
               Postgres.put("c", Record.new("c", %{"pair" => "a:b/c"}),
                 name: "a:b",
                 repo: Repo
               )

      assert {:ok, %Record{data: %{"pair" => "a/b:c"}, key: "b:c"}} =
               Postgres.get("b:c", name: "a", repo: Repo)

      assert {:ok, %Record{data: %{"pair" => "a:b/c"}, key: "c"}} =
               Postgres.get("c", name: "a:b", repo: Repo)

      # Under the retired "#{namespace}:#{key}" scheme both would share "a:b:c".
      refute Repo.get_by(RecordSchema, id: "a:b:c")
    end

    test "put rejects Record.key != store key", %{name: name} do
      assert {:error, :key_mismatch} =
               Postgres.put("store-key", Record.new("other-key", %{}), name: name, repo: Repo)
    end

    test "put preserves logical id across update", %{name: name} do
      first = Record.new("k", %{"n" => 1}, id: "rec_logical_pg")
      assert :ok = Postgres.put("k", first, name: name, repo: Repo)

      second = Record.new("k", %{"n" => 2}, id: "rec_other_id")
      assert :ok = Postgres.put("k", second, name: name, repo: Repo)

      assert {:ok, %Record{id: "rec_logical_pg", generation: 1, revision: 2}} =
               Postgres.get("k", name: name, repo: Repo)
    end
  end

  describe "ABA generation tombstones" do
    test "delete/reinsert advances generation; stale CAS conflicts", %{name: name} do
      assert :ok =
               Postgres.put("aba", Record.new("aba", %{"n" => 1}), name: name, repo: Repo)

      assert {:ok, %Record{generation: 1, revision: 1} = gen1} =
               Postgres.get("aba", name: name, repo: Repo)

      assert :ok = Postgres.delete("aba", name: name, repo: Repo)
      assert {:error, :not_found} = Postgres.get("aba", name: name, repo: Repo)

      assert :ok =
               Postgres.put("aba", Record.new("aba", %{"n" => 2}), name: name, repo: Repo)

      assert {:ok, %Record{generation: 2, revision: 1}} =
               Postgres.get("aba", name: name, repo: Repo)

      assert {:error, :conflict} =
               Postgres.compare_and_swap(
                 "aba",
                 {:value, gen1},
                 Record.new("aba", %{"n" => 99}),
                 name: name,
                 repo: Repo
               )
    end

    test "put resurrection resets inserted_at; live update preserves it", %{name: name} do
      assert :ok =
               Postgres.put("ins-put", Record.new("ins-put", %{"n" => 1}), name: name, repo: Repo)

      assert {:ok, %Record{inserted_at: original_inserted} = first} =
               Postgres.get("ins-put", name: name, repo: Repo)

      # Live update must preserve original inserted_at
      Process.sleep(5)

      assert :ok =
               Postgres.put("ins-put", Record.new("ins-put", %{"n" => 2}), name: name, repo: Repo)

      assert {:ok, %Record{generation: 1, revision: 2, inserted_at: live_inserted}} =
               Postgres.get("ins-put", name: name, repo: Repo)

      assert DateTime.compare(live_inserted, original_inserted) == :eq

      assert :ok = Postgres.delete("ins-put", name: name, repo: Repo)
      Process.sleep(5)

      assert :ok =
               Postgres.put("ins-put", Record.new("ins-put", %{"n" => 3}), name: name, repo: Repo)

      assert {:ok, %Record{generation: 2, revision: 1, inserted_at: resurrected_inserted}} =
               Postgres.get("ins-put", name: name, repo: Repo)

      assert DateTime.compare(resurrected_inserted, original_inserted) == :gt,
             "put-resurrection must reset inserted_at (got #{inspect(resurrected_inserted)} vs original #{inspect(original_inserted)}; first=#{inspect(first)})"
    end
  end

  describe "compare_and_swap recovery fencing" do
    test "not_found CAS acknowledgement matches its DateTime-normalized read", %{name: name} do
      rec = Record.new("cas-nf", %{"x" => 1})

      assert {:ok,
              %Record{
                generation: 1,
                revision: 1,
                data: %{"x" => 1},
                inserted_at: %DateTime{},
                updated_at: %DateTime{}
              } = acknowledged} =
               Postgres.compare_and_swap("cas-nf", :not_found, rec, name: name, repo: Repo)

      assert {:ok, ^acknowledged} = Postgres.get("cas-nf", name: name, repo: Repo)

      assert {:error, :conflict} =
               Postgres.compare_and_swap("cas-nf", :not_found, rec, name: name, repo: Repo)
    end

    test "update CAS acknowledgement matches its DateTime-normalized read", %{name: name} do
      assert :ok =
               Postgres.put("cas-rev", Record.new("cas-rev", %{"v" => 1}), name: name, repo: Repo)

      assert {:ok, observed} = Postgres.get("cas-rev", name: name, repo: Repo)

      assert {:ok,
              %Record{
                generation: 1,
                revision: 2,
                data: %{"v" => 2},
                inserted_at: %DateTime{},
                updated_at: %DateTime{}
              } = acknowledged} =
               Postgres.compare_and_swap(
                 "cas-rev",
                 {:value, observed},
                 Record.new("cas-rev", %{"v" => 2}),
                 name: name,
                 repo: Repo
               )

      assert {:ok, ^acknowledged} = Postgres.get("cas-rev", name: name, repo: Repo)

      assert {:error, :conflict} =
               Postgres.compare_and_swap(
                 "cas-rev",
                 {:value, observed},
                 Record.new("cas-rev", %{"v" => 3}),
                 name: name,
                 repo: Repo
               )
    end

    test "insert-CAS resurrection resets inserted_at", %{name: name} do
      rec = Record.new("cas-ins", %{"x" => 1})

      assert {:ok, %Record{generation: 1, revision: 1}} =
               Postgres.compare_and_swap("cas-ins", :not_found, rec, name: name, repo: Repo)

      # Re-read via get so timestamps match RecordSchema conversion (DateTime).
      assert {:ok, %Record{inserted_at: original_inserted}} =
               Postgres.get("cas-ins", name: name, repo: Repo)

      assert :ok = Postgres.delete("cas-ins", name: name, repo: Repo)
      Process.sleep(5)

      resurrected = Record.new("cas-ins", %{"x" => 2})

      assert {:ok, %Record{generation: 2, revision: 1}} =
               Postgres.compare_and_swap("cas-ins", :not_found, resurrected,
                 name: name,
                 repo: Repo
               )

      assert {:ok, %Record{generation: 2, revision: 1, inserted_at: new_inserted}} =
               Postgres.get("cas-ins", name: name, repo: Repo)

      assert DateTime.compare(new_inserted, original_inserted) == :gt,
             "insert-CAS resurrection must reset inserted_at"
    end

    test "CAS rejects expected Record from another physical key", %{name: name} do
      assert :ok =
               Postgres.put("cas-key", Record.new("cas-key", %{"n" => 1}), name: name, repo: Repo)

      assert {:ok, %Record{generation: 1, revision: 1} = observed} =
               Postgres.get("cas-key", name: name, repo: Repo)

      expected_other_key = %{observed | key: "other-key"}

      assert {:error, :key_mismatch} =
               Postgres.compare_and_swap(
                 "cas-key",
                 {:value, expected_other_key},
                 Record.new("cas-key", %{"n" => 99}),
                 name: name,
                 repo: Repo
               )

      assert {:ok, %Record{generation: 1, revision: 1, data: %{"n" => 1}}} =
               Postgres.get("cas-key", name: name, repo: Repo)
    end

    test "durability_class is node_restart" do
      assert Postgres.durability_class([]) == :node_restart
    end
  end

  describe "concurrent upserts (shared sandbox)" do
    test "N concurrent upserts of the same fresh (namespace, key) all succeed", %{} do
      namespace = "regress_concurrent_ns"
      key = "hot-key"

      tasks =
        for i <- 1..25 do
          Task.async(fn ->
            record = Record.new(key, %{"writer" => i})
            Postgres.put(key, record, name: namespace, repo: Repo)
          end)
        end

      results = Enum.map(tasks, &Task.await(&1, 10_000))

      assert Enum.all?(results, &(&1 == :ok)),
             "expected all concurrent upserts to succeed, got: #{inspect(results)}"

      {:ok, keys} = Postgres.list(name: namespace, repo: Repo)
      assert keys == [key]
    end
  end

  # Shared-sandbox concurrent CAS is intentionally NOT the one-winner proof —
  # see PostgresConcurrentCASTest which uses independent DB sessions.
  defp errors_on(changeset) do
    Ecto.Changeset.traverse_errors(changeset, fn {msg, opts} ->
      Regex.replace(~r"%{(\w+)}", msg, fn _, key ->
        opts |> Keyword.get(String.to_existing_atom(key), key) |> to_string()
      end)
    end)
  end

  # Postgres `numeric` arrives as a Decimal. SQLite `REAL` aggregates arrive as
  # floats. Decimal 2.4 rejects implicit float conversion.
  defp assert_aggregate_equal(result, expected) when is_integer(expected) do
    assert Decimal.equal?(aggregate_decimal(result), Decimal.new(expected))
  end

  defp aggregate_float(%Decimal{} = result), do: Decimal.to_float(result)
  defp aggregate_float(result) when is_float(result), do: result
  defp aggregate_float(result) when is_integer(result), do: result / 1

  defp aggregate_decimal(%Decimal{} = result), do: result
  defp aggregate_decimal(result) when is_float(result), do: Decimal.from_float(result)
  defp aggregate_decimal(result) when is_integer(result), do: Decimal.new(result)
end
