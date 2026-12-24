defmodule Arbor.Persistence.QueryableStore.Postgres do
  @moduledoc """
  PostgreSQL-backed implementation of the QueryableStore behaviour.

  Uses a single `records` table with namespace scoping. All domains
  (jobs, mailbox, sessions, etc.) share one table, differentiated by
  the `namespace` column. Domain-specific data lives in JSON columns
  (JSONB on Postgres, JSON text on SQLite). Query fragments are adapter-aware
  so `ARBOR_DB=sqlite` can persist nested maps and datetime fields.

  ## Identity

  - **Logical id** — `Record.id` is stored as the table primary key and is
    preserved on update. It is never rewritten as `namespace <> ":" <> key`.
  - **Physical identity** — unique `(namespace, key)`. All get/delete/CAS
    predicates bind those columns so `("a", "b:c")` and `("a:b", "c")` coexist.

  ## Fencing

  Backend-owned `generation` + `revision` (both `>= 0`). Put/CAS advance tokens
  from stored state; callers cannot roll them backward. Soft-delete sets
  `deleted_at` and retains generation so reinsert becomes a new incarnation
  (ABA-safe for structured Records).

  ## Configuration

  The Repo module must be configured and started:

      config :arbor_persistence_sql, Arbor.Persistence.SQL.Repo,
        database: "arbor_dev",
        username: "postgres",
        hostname: "localhost"

  ## Usage

      # Store a record
      record = Record.new("my-key", %{"status" => "active"})
      Postgres.put("my-key", record, name: :jobs)

      # Query records
      filter = Filter.new() |> Filter.where(:status, :eq, "active")
      {:ok, records} = Postgres.query(filter, name: :jobs)

  The `:name` option is used as the namespace. When called via the facade,
  this is the atom name passed to `Arbor.Persistence.Core.put(:jobs, Postgres, ...)`.

  Durability class: `:node_restart`. Supports linearizable compare-and-swap and
  compare-and-delete as atomic SQL decisions (generation+revision predicate +
  affected rows), scoped by true `(namespace, key)`.
  """

  use Boundary,
    top_level?: true,
    deps: [
      Arbor.Contracts,
      Arbor.Persistence.ContractProviders,
      Arbor.Persistence.SQL,
      Arbor.Persistence.Schemas,
      Ecto,
      Ecto.Adapters.Postgres,
      Ecto.Adapters.SQLite3,
      Jason,
      Logger
    ],
    exports: []

  @behaviour Arbor.Contracts.Persistence.Store

  import Ecto.Query

  alias Arbor.Persistence.ContractProviders
  alias Arbor.Persistence.Schemas.Record, as: RecordSchema

  require Logger

  # Every operation captures the complete trusted contract set before touching
  # the Repo. A host Record remains a structured, generation-fenced value.
  @impl true
  def put(key, record, opts \\ []) do
    bindings = ContractProviders.current!()

    if ContractProviders.record?(record, bindings) do
      if ContractProviders.call(bindings, :revision, :key_mismatch?, [key, record]) do
        {:error, :key_mismatch}
      else
        namespace = namespace_from_opts(opts)
        repo = repo_from_opts(opts)
        now = dump_datetime(repo, DateTime.utc_now() |> DateTime.truncate(:microsecond))
        data = dump_map(repo, record.data || %{})
        metadata = dump_map(repo, record.metadata || %{})

        case atomic_upsert(repo, record.id, namespace, key, data, metadata, now, bindings) do
          {:ok, _record} -> :ok
          {:error, reason} -> {:error, reason}
        end
      end
    else
      {:error, :invalid_record}
    end
  rescue
    e ->
      Logger.error("Failed to put record: #{inspect(e)}")
      {:error, {:put_failed, e}}
  end

  @impl true
  def compare_and_swap(key, expected, replacement, opts \\ []) do
    bindings = ContractProviders.current!()

    if ContractProviders.record?(replacement, bindings) do
      compare_and_swap_record(key, expected, replacement, opts, bindings)
    else
      {:error, :invalid_record}
    end
  rescue
    e ->
      Logger.error("Failed to compare_and_swap record: #{inspect(e)}")
      {:error, {:compare_and_swap_failed, e}}
  end

  @impl true
  def compare_and_delete(key, expected, opts \\ []) do
    bindings = ContractProviders.current!()

    cond do
      not ContractProviders.record?(expected, bindings) ->
        {:error, :conflict}

      ContractProviders.call(bindings, :revision, :key_mismatch?, [key, expected]) ->
        {:error, :key_mismatch}

      true ->
        compare_and_delete_record(key, expected, opts)
    end
  rescue
    e ->
      Logger.error("Failed to compare_and_delete record: #{inspect(e)}")
      {:error, {:compare_and_delete_failed, e}}
  end

  @impl true
  def durability_class(_opts), do: :node_restart

  @impl true
  def get(key, opts \\ []) do
    bindings = ContractProviders.current!()
    namespace = namespace_from_opts(opts)
    repo = repo_from_opts(opts)

    query =
      from(r in RecordSchema,
        where: r.namespace == ^namespace and r.key == ^key and is_nil(r.deleted_at)
      )

    case repo.one(query) do
      nil -> {:error, :not_found}
      schema -> {:ok, RecordSchema.to_record(schema, bindings)}
    end
  rescue
    e ->
      Logger.error("Failed to get record: #{inspect(e)}")
      {:error, {:get_failed, e}}
  end

  @impl true
  def delete(key, opts \\ []) do
    ContractProviders.current!()
    namespace = namespace_from_opts(opts)
    repo = repo_from_opts(opts)
    now = dump_datetime(repo, DateTime.utc_now() |> DateTime.truncate(:microsecond))

    from(r in RecordSchema,
      where: r.namespace == ^namespace and r.key == ^key and is_nil(r.deleted_at)
    )
    |> repo.update_all(set: [deleted_at: now, updated_at: now])

    :ok
  rescue
    e ->
      Logger.error("Failed to delete record: #{inspect(e)}")
      {:error, {:delete_failed, e}}
  end

  @impl true
  def list(opts \\ []) do
    bindings = ContractProviders.current!()
    namespace = namespace_from_opts(opts)
    repo = repo_from_opts(opts)

    with {:ok, limit} <-
           ContractProviders.call(bindings, :revision, :authoritative_list_limit, [opts]) do
      query =
        from(r in RecordSchema,
          where: r.namespace == ^namespace and is_nil(r.deleted_at),
          select: r.key,
          order_by: r.key
        )

      query = if is_integer(limit), do: limit(query, ^limit), else: query
      {:ok, repo.all(query)}
    end
  rescue
    e ->
      Logger.error("Failed to list keys: #{inspect(e)}")
      {:error, {:list_failed, e}}
  end

  @impl true
  def exists?(key, opts \\ []) do
    ContractProviders.current!()
    namespace = namespace_from_opts(opts)
    repo = repo_from_opts(opts)

    from(r in RecordSchema,
      where: r.namespace == ^namespace and r.key == ^key and is_nil(r.deleted_at)
    )
    |> repo.exists?()
  end

  @impl true
  def query(filter, opts \\ []) do
    bindings = ContractProviders.current!()

    with true <- ContractProviders.filter?(filter, bindings),
         {:ok, authoritative_limit} <-
           ContractProviders.call(bindings, :revision, :authoritative_list_limit, [opts]) do
      namespace = namespace_from_opts(opts)
      repo = repo_from_opts(opts)
      limit = effective_query_limit(filter.limit, authoritative_limit)
      adapter = adapter_kind(repo)

      records =
        base_query(namespace)
        |> apply_conditions(filter.conditions, adapter)
        |> apply_since(filter.since)
        |> apply_until(filter.until)
        |> apply_order(filter.order_by, adapter)
        |> apply_offset(filter.offset)
        |> apply_limit(limit)
        |> repo.all()
        |> Enum.map(&RecordSchema.to_record(&1, bindings))

      {:ok, records}
    else
      false -> {:error, :invalid_filter}
      error -> error
    end
  rescue
    e ->
      Logger.error("Failed to query records: #{inspect(e)}")
      {:error, {:query_failed, e}}
  end

  defp effective_query_limit(nil, nil), do: nil
  defp effective_query_limit(limit, nil), do: limit
  defp effective_query_limit(nil, authoritative_limit), do: authoritative_limit
  defp effective_query_limit(limit, authoritative_limit), do: min(limit, authoritative_limit)

  @impl true
  def count(filter, opts \\ []) do
    bindings = ContractProviders.current!()

    if ContractProviders.filter?(filter, bindings) do
      namespace = namespace_from_opts(opts)
      repo = repo_from_opts(opts)

      count =
        base_query(namespace)
        |> apply_conditions(filter.conditions, adapter_kind(repo))
        |> apply_since(filter.since)
        |> apply_until(filter.until)
        |> select([r], count(r.id))
        |> repo.one()

      {:ok, count || 0}
    else
      {:error, :invalid_filter}
    end
  rescue
    e ->
      Logger.error("Failed to count records: #{inspect(e)}")
      {:error, {:count_failed, e}}
  end

  @impl true
  def aggregate(filter, field, operation, opts \\ [])
      when operation in [:sum, :avg, :min, :max] do
    bindings = ContractProviders.current!()

    if ContractProviders.filter?(filter, bindings) do
      namespace = namespace_from_opts(opts)
      repo = repo_from_opts(opts)

      query =
        base_query(namespace)
        |> apply_conditions(filter.conditions, adapter_kind(repo))
        |> apply_since(filter.since)
        |> apply_until(filter.until)

      result = execute_aggregate(repo, query, to_string(field), operation, adapter_kind(repo))
      {:ok, result}
    else
      {:error, :invalid_filter}
    end
  rescue
    e ->
      Logger.error("Failed to aggregate records: #{inspect(e)}")
      {:error, {:aggregate_failed, e}}
  end

  defp compare_and_swap_record(key, expected, replacement, opts, bindings) do
    if ContractProviders.call(bindings, :revision, :cas_operands_key_mismatch?, [
         key,
         expected,
         replacement
       ]) do
      {:error, :key_mismatch}
    else
      namespace = namespace_from_opts(opts)
      repo = repo_from_opts(opts)
      now = dump_datetime(repo, DateTime.utc_now() |> DateTime.truncate(:microsecond))
      data = dump_map(repo, replacement.data || %{})
      metadata = dump_map(repo, replacement.metadata || %{})

      case expected do
        :not_found ->
          atomic_cas_insert(repo, replacement.id, namespace, key, data, metadata, now, bindings)

        {:value, %{generation: exp_gen, revision: exp_rev} = observed}
        when is_integer(exp_gen) and is_integer(exp_rev) and exp_gen >= 0 and exp_rev >= 0 ->
          if ContractProviders.record?(observed, bindings) do
            atomic_cas_update(
              repo,
              namespace,
              key,
              exp_gen,
              exp_rev,
              data,
              metadata,
              now,
              bindings
            )
          else
            {:error, :conflict}
          end

        {:value, _other} ->
          {:error, :conflict}
      end
    end
  end

  defp compare_and_delete_record(key, expected, opts) do
    case expected do
      %{generation: generation, revision: revision}
      when is_integer(generation) and generation >= 0 and is_integer(revision) and
             revision >= 0 ->
        namespace = namespace_from_opts(opts)
        repo = repo_from_opts(opts)
        now = dump_datetime(repo, DateTime.utc_now() |> DateTime.truncate(:microsecond))

        query =
          from(r in RecordSchema,
            where:
              r.namespace == ^namespace and r.key == ^key and
                r.generation == ^generation and r.revision == ^revision and
                is_nil(r.deleted_at)
          )

        case repo.update_all(query, set: [deleted_at: now, updated_at: now]) do
          {1, _rows} -> :ok
          {0, _rows} -> {:error, :conflict}
          _other -> {:error, :invalid_backend_response}
        end

      _ ->
        {:error, :conflict}
    end
  end

  defp namespace_from_opts(opts) do
    opts |> Keyword.fetch!(:name) |> to_string()
  end

  defp repo_from_opts(opts) do
    Keyword.get_lazy(opts, :repo, &Arbor.Persistence.SQL.default_repo/0)
  end

  defp adapter_kind(repo) do
    adapter =
      cond do
        is_atom(repo) and function_exported?(repo, :__adapter__, 0) ->
          repo.__adapter__()

        true ->
          Application.get_env(:arbor_persistence_sql, :repo_adapter, Ecto.Adapters.SQLite3)
      end

    case adapter do
      Ecto.Adapters.Postgres -> :postgres
      _ -> :sqlite
    end
  end

  defp dump_map(repo, map) when is_map(map) do
    case adapter_kind(repo) do
      :postgres ->
        map

      :sqlite ->
        map
        |> json_safe()
        |> Jason.encode!()
    end
  end

  defp dump_datetime(repo, %DateTime{} = datetime) do
    case adapter_kind(repo) do
      :postgres -> datetime
      :sqlite -> DateTime.to_iso8601(datetime)
    end
  end

  defp json_safe(%DateTime{} = dt), do: DateTime.to_iso8601(dt)
  defp json_safe(%NaiveDateTime{} = dt), do: NaiveDateTime.to_iso8601(dt)
  defp json_safe(list) when is_list(list), do: Enum.map(list, &json_safe/1)

  defp json_safe(map) when is_map(map) and not is_struct(map) do
    Map.new(map, fn {k, v} -> {to_string(k), json_safe(v)} end)
  end

  defp json_safe(other), do: other

  defp decode_map(map) when is_map(map), do: map

  defp decode_map(json) when is_binary(json) do
    case Jason.decode(json) do
      {:ok, map} when is_map(map) -> map
      _ -> %{}
    end
  end

  defp decode_map(_), do: %{}

  # Upsert bound to true (namespace, key). Logical id preserved on live update;
  # resurrected tombstones take the caller's logical id as a new incarnation.
  # Generation/revision are backend-owned (never taken from caller input).
  # Tombstone resurrection is a new incarnation: reset inserted_at; live updates
  # preserve the original inserted_at.
  defp atomic_upsert(repo, logical_id, namespace, key, data, metadata, now, bindings) do
    sql = """
    INSERT INTO records (
      id, namespace, key, data, metadata, generation, revision,
      deleted_at, inserted_at, updated_at
    )
    VALUES ($1, $2, $3, $4, $5, 1, 1, NULL, $6, $7)
    ON CONFLICT (namespace, key) DO UPDATE SET
      data = EXCLUDED.data,
      metadata = EXCLUDED.metadata,
      id = CASE
        WHEN records.deleted_at IS NULL THEN records.id
        ELSE EXCLUDED.id
      END,
      generation = CASE
        WHEN records.deleted_at IS NULL THEN records.generation
        ELSE records.generation + 1
      END,
      revision = CASE
        WHEN records.deleted_at IS NULL THEN records.revision + 1
        ELSE 1
      END,
      deleted_at = NULL,
      inserted_at = CASE
        WHEN records.deleted_at IS NULL THEN records.inserted_at
        ELSE EXCLUDED.inserted_at
      END,
      updated_at = EXCLUDED.updated_at
    RETURNING id, namespace, key, data, metadata, generation, revision,
              deleted_at, inserted_at, updated_at
    """

    case repo.query(sql, [logical_id, namespace, key, data, metadata, now, now]) do
      {:ok, %{num_rows: 1, rows: [row], columns: columns}} ->
        {:ok, row_to_record(columns, row, bindings)}

      {:ok, other} ->
        {:error, {:put_failed, other}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  # Insert-only CAS: succeeds when absent, or when only a soft-deleted tombstone
  # remains (new generation). Bound to true (namespace, key). Resurrection is a
  # new incarnation and therefore resets inserted_at.
  defp atomic_cas_insert(repo, logical_id, namespace, key, data, metadata, now, bindings) do
    sql = """
    INSERT INTO records (
      id, namespace, key, data, metadata, generation, revision,
      deleted_at, inserted_at, updated_at
    )
    VALUES ($1, $2, $3, $4, $5, 1, 1, NULL, $6, $7)
    ON CONFLICT (namespace, key) DO UPDATE SET
      id = EXCLUDED.id,
      data = EXCLUDED.data,
      metadata = EXCLUDED.metadata,
      generation = records.generation + 1,
      revision = 1,
      deleted_at = NULL,
      inserted_at = EXCLUDED.inserted_at,
      updated_at = EXCLUDED.updated_at
    WHERE records.deleted_at IS NOT NULL
    RETURNING id, namespace, key, data, metadata, generation, revision,
              deleted_at, inserted_at, updated_at
    """

    case repo.query(sql, [logical_id, namespace, key, data, metadata, now, now]) do
      {:ok, %{num_rows: 1, rows: [row], columns: columns}} ->
        {:ok, row_to_record(columns, row, bindings)}

      {:ok, %{num_rows: 0}} ->
        {:error, :conflict}

      {:ok, other} ->
        {:error, {:compare_and_swap_failed, other}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  # Expected generation+revision CAS on the true (namespace, key) row.
  defp atomic_cas_update(repo, namespace, key, exp_gen, exp_rev, data, metadata, now, bindings) do
    sql = """
    UPDATE records
    SET data = $1,
        metadata = $2,
        revision = revision + 1,
        updated_at = $3
    WHERE namespace = $4
      AND key = $5
      AND generation = $6
      AND revision = $7
      AND deleted_at IS NULL
    RETURNING id, namespace, key, data, metadata, generation, revision,
              deleted_at, inserted_at, updated_at
    """

    case repo.query(sql, [data, metadata, now, namespace, key, exp_gen, exp_rev]) do
      {:ok, %{num_rows: 1, rows: [row], columns: columns}} ->
        {:ok, row_to_record(columns, row, bindings)}

      {:ok, %{num_rows: 0}} ->
        {:error, :conflict}

      {:ok, other} ->
        {:error, {:compare_and_swap_failed, other}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  # Positional, NOT name-based.
  #
  # `ecto_sqlite3` returns `columns: []` for a RETURNING query even though the
  # row itself is complete. Zipping against an empty column list yielded an
  # EMPTY map, so every field read as nil and `inserted_at` — the first one
  # validated strictly — raised `invalid persisted record inserted_at: nil`.
  # The record was written correctly; only the read-back was broken, which is
  # why the row is present in the table after the failure.
  #
  # On a clean SQLite install this took down `Scheduler.Identity` and with it
  # the whole boot, so the default onboarding path could not start Arbor at
  # all (found 2026-08-19 on a fresh Debian 13 box).
  #
  # All three RETURNING clauses in this module pin the same explicit column
  # order, so position is authoritative for both adapters and does not depend
  # on the driver reporting names. Keep them in sync with @returning_columns.
  @returning_columns [
    :id,
    :namespace,
    :key,
    :data,
    :metadata,
    :generation,
    :revision,
    :deleted_at,
    :inserted_at,
    :updated_at
  ]

  defp row_to_record(columns, row, bindings) do
    map = zip_returning(columns, row)

    ContractProviders.record_struct(
      %{
        id: map[:id],
        key: map[:key],
        data: decode_map(map[:data]),
        metadata: decode_map(map[:metadata]),
        generation: map[:generation] || 0,
        revision: map[:revision] || 0,
        inserted_at: utc_datetime!(map[:inserted_at], :inserted_at),
        updated_at: utc_datetime!(map[:updated_at], :updated_at)
      },
      bindings
    )
  end

  defp zip_returning(columns, row) when length(row) == length(@returning_columns) do
    _ = columns
    @returning_columns |> Enum.zip(row) |> Map.new()
  end

  # A row that does not match the pinned arity means the SQL and
  # @returning_columns have drifted apart. Fail loudly rather than silently
  # mapping fields onto the wrong values.
  defp zip_returning(_columns, row) do
    raise ArgumentError,
          "RETURNING row has #{length(row)} values, expected " <>
            "#{length(@returning_columns)} (#{inspect(@returning_columns)})"
  end

  defp utc_datetime!(%DateTime{} = datetime, _field),
    do: DateTime.shift_zone!(datetime, "Etc/UTC")

  defp utc_datetime!(%NaiveDateTime{} = datetime, _field),
    do: DateTime.from_naive!(datetime, "Etc/UTC")

  defp utc_datetime!(value, field) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, datetime, _offset} ->
        DateTime.shift_zone!(datetime, "Etc/UTC")

      _ ->
        case NaiveDateTime.from_iso8601(value) do
          {:ok, naive} -> DateTime.from_naive!(naive, "Etc/UTC")
          _ -> raise ArgumentError, "invalid persisted record #{field}: #{inspect(value)}"
        end
    end
  end

  defp utc_datetime!(value, field),
    do: raise(ArgumentError, "invalid persisted record #{field}: #{inspect(value)}")

  defp base_query(namespace) do
    from(r in RecordSchema, where: r.namespace == ^namespace and is_nil(r.deleted_at))
  end

  # ---------------------------------------------------------------------------
  # Condition Translation
  #
  # Top-level Record fields (key, inserted_at, updated_at; id for :starts_with) →
  # direct column queries
  # Everything else → JSON data column queries (jsonb on Postgres, json_extract
  # on SQLite). Never use jsonb-only fragments on the SQLite path.
  # ---------------------------------------------------------------------------

  defp apply_conditions(query, [], _adapter), do: query

  defp apply_conditions(query, [{field, op, value} | rest], adapter) do
    query
    |> apply_condition(field, op, value, adapter)
    |> apply_conditions(rest, adapter)
  end

  # Key field — direct column
  defp apply_condition(query, :key, :eq, value, _adapter),
    do: where(query, [r], r.key == ^value)

  defp apply_condition(query, :key, :neq, value, _adapter),
    do: where(query, [r], r.key != ^value)

  defp apply_condition(query, :key, :in, values, _adapter) when is_list(values),
    do: where(query, [r], r.key in ^values)

  defp apply_condition(query, :key, :contains, value, :postgres),
    do: where(query, [r], ilike(r.key, ^"%#{escape_like(value)}%"))

  defp apply_condition(query, :key, :contains, value, _adapter) do
    escaped = "%#{escape_like(value)}%"
    where(query, [r], fragment("? LIKE ? ESCAPE '\\'", r.key, ^escaped))
  end

  # Exact and case-sensitive on both databases, unlike LIKE on SQLite. SQL counts
  # characters, so the prefix length is its number of codepoints.
  defp apply_condition(query, field, :starts_with, value, _adapter)
       when field in [:key, :id] do
    length = length(String.codepoints(value))

    where(query, [r], fragment("substr(?, 1, ?) = ?", field(r, ^field), ^length, ^value))
  end

  # Timestamp fields — direct columns
  defp apply_condition(query, :inserted_at, op, value, _adapter),
    do: apply_timestamp_condition(query, :inserted_at, op, value)

  defp apply_condition(query, :updated_at, op, value, _adapter),
    do: apply_timestamp_condition(query, :updated_at, op, value)

  # Data fields — JSON queries
  defp apply_condition(query, field, :eq, value, :postgres) do
    field_str = to_string(field)

    where(
      query,
      [r],
      fragment("? @> ?::jsonb", r.data, ^%{field_str => value})
    )
  end

  defp apply_condition(query, field, :eq, value, _adapter) do
    path = json_field_path(field)
    encoded = Jason.encode!(json_safe(value))

    where(
      query,
      [r],
      fragment("json_extract(?, ?) = json_extract(json(?), '$')", r.data, ^path, ^encoded)
    )
  end

  defp apply_condition(query, field, :neq, value, :postgres) do
    field_str = to_string(field)

    where(
      query,
      [r],
      fragment("NOT (? @> ?::jsonb)", r.data, ^%{field_str => value})
    )
  end

  defp apply_condition(query, field, :neq, value, _adapter) do
    path = json_field_path(field)
    encoded = Jason.encode!(json_safe(value))

    where(
      query,
      [r],
      fragment("json_extract(?, ?) != json_extract(json(?), '$')", r.data, ^path, ^encoded)
    )
  end

  defp apply_condition(query, field, :in, values, :postgres) when is_list(values) do
    field_str = to_string(field)
    str_values = Enum.map(values, &to_string/1)

    where(
      query,
      [r],
      fragment("?->>? = ANY(?)", r.data, ^field_str, ^str_values)
    )
  end

  defp apply_condition(query, field, :in, values, _adapter) when is_list(values) do
    path = json_field_path(field)
    str_values = Enum.map(values, &to_string/1)

    where(query, [r], fragment("json_extract(?, ?)", r.data, ^path) in ^str_values)
  end

  defp apply_condition(query, field, :contains, value, :postgres) do
    field_str = to_string(field)
    escaped = "%#{escape_like(value)}%"

    where(
      query,
      [r],
      fragment("?->>? ILIKE ?", r.data, ^field_str, ^escaped)
    )
  end

  defp apply_condition(query, field, :contains, value, _adapter) do
    path = json_field_path(field)
    escaped = "%#{escape_like(value)}%"

    where(
      query,
      [r],
      fragment("json_extract(?, ?) LIKE ? ESCAPE '\\'", r.data, ^path, ^escaped)
    )
  end

  defp apply_condition(query, field, :starts_with, value, :postgres) do
    field_str = to_string(field)
    length = length(String.codepoints(value))

    where(query, [r], fragment("substr(?->>?, 1, ?) = ?", r.data, ^field_str, ^length, ^value))
  end

  defp apply_condition(query, field, :starts_with, value, _adapter) do
    path = json_field_path(field)
    length = length(String.codepoints(value))

    where(
      query,
      [r],
      fragment("substr(json_extract(?, ?), 1, ?) = ?", r.data, ^path, ^length, ^value)
    )
  end

  defp apply_condition(query, field, op, value, adapter) when op in [:gt, :gte, :lt, :lte] do
    apply_numeric_condition(query, field, op, value, adapter)
  end

  defp apply_numeric_condition(query, field, op, value, :postgres) do
    field_str = to_string(field)

    case op do
      :gt ->
        where(query, [r], fragment("(?->>?)::numeric > ?::numeric", r.data, ^field_str, ^value))

      :gte ->
        where(query, [r], fragment("(?->>?)::numeric >= ?::numeric", r.data, ^field_str, ^value))

      :lt ->
        where(query, [r], fragment("(?->>?)::numeric < ?::numeric", r.data, ^field_str, ^value))

      :lte ->
        where(query, [r], fragment("(?->>?)::numeric <= ?::numeric", r.data, ^field_str, ^value))
    end
  end

  defp apply_numeric_condition(query, field, op, value, _adapter) do
    path = json_field_path(field)

    case op do
      :gt ->
        where(query, [r], fragment("CAST(json_extract(?, ?) AS REAL) > ?", r.data, ^path, ^value))

      :gte ->
        where(
          query,
          [r],
          fragment("CAST(json_extract(?, ?) AS REAL) >= ?", r.data, ^path, ^value)
        )

      :lt ->
        where(query, [r], fragment("CAST(json_extract(?, ?) AS REAL) < ?", r.data, ^path, ^value))

      :lte ->
        where(
          query,
          [r],
          fragment("CAST(json_extract(?, ?) AS REAL) <= ?", r.data, ^path, ^value)
        )
    end
  end

  defp json_field_path(field), do: "$." <> to_string(field)

  defp apply_timestamp_condition(query, :inserted_at, op, value),
    do: apply_inserted_at(query, op, value)

  defp apply_timestamp_condition(query, :updated_at, op, value),
    do: apply_updated_at(query, op, value)

  defp apply_inserted_at(query, :gt, value), do: where(query, [r], r.inserted_at > ^value)
  defp apply_inserted_at(query, :gte, value), do: where(query, [r], r.inserted_at >= ^value)
  defp apply_inserted_at(query, :lt, value), do: where(query, [r], r.inserted_at < ^value)
  defp apply_inserted_at(query, :lte, value), do: where(query, [r], r.inserted_at <= ^value)
  defp apply_inserted_at(query, :eq, value), do: where(query, [r], r.inserted_at == ^value)

  defp apply_updated_at(query, :gt, value), do: where(query, [r], r.updated_at > ^value)
  defp apply_updated_at(query, :gte, value), do: where(query, [r], r.updated_at >= ^value)
  defp apply_updated_at(query, :lt, value), do: where(query, [r], r.updated_at < ^value)
  defp apply_updated_at(query, :lte, value), do: where(query, [r], r.updated_at <= ^value)
  defp apply_updated_at(query, :eq, value), do: where(query, [r], r.updated_at == ^value)

  # ---------------------------------------------------------------------------
  # Time Range
  # ---------------------------------------------------------------------------

  defp apply_since(query, nil), do: query
  defp apply_since(query, %DateTime{} = dt), do: where(query, [r], r.inserted_at >= ^dt)

  defp apply_until(query, nil), do: query
  defp apply_until(query, %DateTime{} = dt), do: where(query, [r], r.inserted_at <= ^dt)

  # ---------------------------------------------------------------------------
  # Ordering
  # ---------------------------------------------------------------------------

  defp apply_order(query, nil, _adapter), do: query

  defp apply_order(query, {:inserted_at, dir}, _adapter),
    do: order_by(query, [r], [{^dir, r.inserted_at}])

  defp apply_order(query, {:updated_at, dir}, _adapter),
    do: order_by(query, [r], [{^dir, r.updated_at}])

  defp apply_order(query, {:key, dir}, _adapter),
    do: order_by(query, [r], [{^dir, r.key}])

  defp apply_order(query, {field, dir}, :postgres) do
    field_str = to_string(field)
    order_by(query, [r], [{^dir, fragment("?->>?", r.data, ^field_str)}])
  end

  defp apply_order(query, {field, dir}, _adapter) do
    path = json_field_path(field)
    order_by(query, [r], [{^dir, fragment("json_extract(?, ?)", r.data, ^path)}])
  end

  # ---------------------------------------------------------------------------
  # Pagination
  # ---------------------------------------------------------------------------

  defp apply_offset(query, 0), do: query
  defp apply_offset(query, nil), do: query
  defp apply_offset(query, n) when is_integer(n), do: offset(query, ^n)

  defp apply_limit(query, nil), do: query
  defp apply_limit(query, n) when is_integer(n), do: limit(query, ^n)

  # ---------------------------------------------------------------------------
  # Aggregation
  # ---------------------------------------------------------------------------

  defp execute_aggregate(repo, query, field_str, :sum, :postgres) do
    repo.one(select(query, [r], fragment("SUM((?->>?)::numeric)", r.data, ^field_str)))
  end

  defp execute_aggregate(repo, query, field_str, :avg, :postgres) do
    repo.one(select(query, [r], fragment("AVG((?->>?)::numeric)", r.data, ^field_str)))
  end

  defp execute_aggregate(repo, query, field_str, :min, :postgres) do
    repo.one(select(query, [r], fragment("MIN((?->>?)::numeric)", r.data, ^field_str)))
  end

  defp execute_aggregate(repo, query, field_str, :max, :postgres) do
    repo.one(select(query, [r], fragment("MAX((?->>?)::numeric)", r.data, ^field_str)))
  end

  defp execute_aggregate(repo, query, field_str, :sum, _adapter) do
    path = json_field_path(field_str)

    repo.one(select(query, [r], fragment("SUM(CAST(json_extract(?, ?) AS REAL))", r.data, ^path)))
  end

  defp execute_aggregate(repo, query, field_str, :avg, _adapter) do
    path = json_field_path(field_str)

    repo.one(select(query, [r], fragment("AVG(CAST(json_extract(?, ?) AS REAL))", r.data, ^path)))
  end

  defp execute_aggregate(repo, query, field_str, :min, _adapter) do
    path = json_field_path(field_str)

    repo.one(select(query, [r], fragment("MIN(CAST(json_extract(?, ?) AS REAL))", r.data, ^path)))
  end

  defp execute_aggregate(repo, query, field_str, :max, _adapter) do
    path = json_field_path(field_str)

    repo.one(select(query, [r], fragment("MAX(CAST(json_extract(?, ?) AS REAL))", r.data, ^path)))
  end

  # ---------------------------------------------------------------------------
  # LIKE Injection Prevention
  #
  # Escapes LIKE metacharacters (%, _, \) so user input is matched literally
  # when used in ILIKE patterns. Without this, a user passing "%" as a filter
  # value would match every row (full table scan + information disclosure).
  # ---------------------------------------------------------------------------

  defp escape_like(value) when is_binary(value) do
    value
    |> String.replace("\\", "\\\\")
    |> String.replace("%", "\\%")
    |> String.replace("_", "\\_")
  end
end
