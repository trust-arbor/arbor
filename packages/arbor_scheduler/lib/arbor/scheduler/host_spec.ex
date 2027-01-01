defmodule Arbor.Scheduler.HostSpec do
  @moduledoc """
  Pure validation of the literal Scheduler host contract and its effect paths.

  Validation returns the original map without normalization or policy defaults.
  Config owns compiled capture; the kernel retains authority-purpose admission.
  This module does not load configuration, acquire authority, or authorize work.
  Readiness must explicitly include the configured invocation's recursive capability.

  Limits are byte counts: general text 256, routine IDs 128, schemes 32,
  capability URIs 2,048, directory components 128, filename prefixes 128 and
  suffixes 64. There may be at most 128 required capabilities, 32 routines,
  64 ordered unique resource-directory pairs, 128 effect rules, 16 directory
  components, and 128 lowercase ASCII hex digits. Complete filenames are at
  most 255 bytes and matched relative paths at most 4,096 bytes.

  Initial arguments are a plain string-keyed JSON map. Nested empty maps,
  arrays and strings are valid JSON values. Bounds are depth 16 (root depth 0),
  4,096 nodes including object keys, 256 entries per container, 4,096 bytes per
  string/key, signed 64-bit integers, finite floats, and a conservative 64 KiB
  JSON encoding budget. Each string byte costs six budget bytes, so escaped
  controls and UTF-8 bytes cannot bypass that budget. No encoder or user
  protocol is invoked.

  Matcher dates must be valid ISO Date values. Custom calendar modules are
  not invoked. The caller still owns canonical-workdir equality, current-day
  binding, principal/owner checks, live capability checks, and proof checks.
  """

  alias Arbor.Contracts.Security.CapabilityUri

  @text_bytes 256
  @routine_id_bytes 128
  @scheme_bytes 32
  @uri_bytes 2_048
  @capabilities 128
  @routines 32
  @directories 64
  @rules 128
  @segments 16
  @component_bytes 128
  @prefix_bytes 128
  @suffix_bytes 64
  @hex_digits 128
  @filename_bytes 255
  @relative_path_bytes 4_096
  @json_depth 16
  @json_nodes 4_096
  @json_entries 256
  @json_string_bytes 4_096
  @json_bytes 65_536
  @integer_min -9_223_372_036_854_775_808
  @integer_max 9_223_372_036_854_775_807
  @float_max 1.7976931348623157e308

  @top_keys [:identity, :resources, :run_identity, :owned_run_id_prefix, :routines]
  @identity_keys [
    :name,
    :legacy_signing_locator,
    :authority_purpose,
    :required_capabilities,
    :trust_rule_prefix
  ]
  @resources_keys [:scheme, :invocation, :file_operations]
  @run_identity_keys [:name_prefix, :runtime_id_default]
  @routine_keys [
    :graph_hash,
    :action_resource,
    :initial_args,
    :resource_directories,
    :effect_paths
  ]

  @type key_path :: [atom() | binary() | non_neg_integer()]
  @type reason ::
          :missing_key
          | :unexpected_key
          | :invalid_type
          | :empty
          | :too_long
          | :too_many_items
          | :improper_list
          | :duplicate
          | :invalid_utf8
          | :nul_byte
          | :invalid_uri
          | :scheme_mismatch
          | :uri_mismatch
          | :missing_invocation_capability
          | :wildcard_not_allowed
          | :invalid_hash
          | :invalid_operation
          | :invalid_component
          | :invalid_resource_directory
          | :invalid_rule
          | :invalid_filename_rule
          | :out_of_bounds
          | :filename_too_long
          | :undeclared_resource_directory
          | :invalid_json_literal
          | :json_depth_exceeded
          | :json_node_limit
          | :json_byte_limit
  @type error :: {:error, {:invalid_scheduler_host_spec, key_path(), reason()}}

  @doc "Validate the complete closed schema, retaining the exact input on success."
  @spec validate(term()) :: {:ok, map()} | error()
  def validate(spec) do
    with :ok <- exact_keys(spec, @top_keys, []),
         :ok <- resources(spec.resources, [:resources]),
         :ok <-
           identity(
             spec.identity,
             spec.resources.scheme,
             spec.resources.invocation,
             [:identity]
           ),
         :ok <- run_identity(spec.run_identity, [:run_identity]),
         :ok <- text(spec.owned_run_id_prefix, @text_bytes, [:owned_run_id_prefix]),
         :ok <- routines(spec.routines, spec.resources.scheme, [:routines]) do
      {:ok, spec}
    end
  end

  @doc """
  Match a complete relative path against closed literal effect rules.

  No expansion, trimming, decoding, separator normalization, prefix search, or
  path-depth relaxation occurs. Invalid rules or inputs return false. Rule
  operation/directory linkage is checked by validate/1, which has access to
  the complete host specification.
  """
  @spec matches_effect?(term(), term(), term(), term()) :: boolean()
  def matches_effect?(rules, operation, relative_path, day)
      when operation in [:read, :write] and is_binary(relative_path) do
    with :ok <- effect_rules(rules, :unlinked, []),
         :ok <- text(relative_path, @relative_path_bytes, []),
         {:ok, date} <- iso_date(day),
         components <- String.split(relative_path, "/", trim: false),
         {directories, [filename]} <- Enum.split(components, -1),
         :ok <- directory_segments(directories, []) do
      Enum.any?(rules, fn
        {^operation, ^directories, pattern} -> filename_matches?(pattern, filename, date)
        _other -> false
      end)
    else
      _other -> false
    end
  end

  def matches_effect?(_rules, _operation, _relative_path, _day), do: false

  defp resources(value, path) do
    with :ok <- exact_keys(value, @resources_keys, path),
         :ok <- text(value.scheme, @scheme_bytes, path ++ [:scheme]),
         :ok <- uri(value.invocation, value.scheme, :concrete, path ++ [:invocation]),
         :ok <- exact_keys(value.file_operations, [:read, :write], path ++ [:file_operations]),
         :ok <-
           uri(
             value.file_operations.read,
             value.scheme,
             :concrete,
             path ++ [:file_operations, :read]
           ),
         :ok <-
           uri(
             value.file_operations.write,
             value.scheme,
             :concrete,
             path ++ [:file_operations, :write]
           ) do
      :ok
    end
  end

  defp identity(value, scheme, invocation, path) do
    with :ok <- exact_keys(value, @identity_keys, path),
         :ok <- text(value.name, @text_bytes, path ++ [:name]),
         :ok <- text(value.legacy_signing_locator, @text_bytes, path ++ [:legacy_signing_locator]),
         :ok <- literal_atom(value.authority_purpose, path ++ [:authority_purpose]),
         :ok <-
           capabilities(value.required_capabilities, scheme, path ++ [:required_capabilities]),
         :ok <- invocation_capability(value.required_capabilities, invocation, path),
         :ok <- uri(value.trust_rule_prefix, scheme, :concrete, path ++ [:trust_rule_prefix]) do
      if value.trust_rule_prefix == invocation,
        do: :ok,
        else: invalid(path ++ [:trust_rule_prefix], :uri_mismatch)
    end
  end

  # Deliberately no purpose allowlist: this is not a kernel grant selector.
  defp literal_atom(value, _path) when is_atom(value), do: :ok
  defp literal_atom(_value, path), do: invalid(path, :invalid_type)

  defp invocation_capability(capabilities, invocation, path) do
    if (invocation <> "/**") in capabilities,
      do: :ok,
      else: invalid(path ++ [:required_capabilities], :missing_invocation_capability)
  end

  defp capabilities(value, scheme, path) do
    with :ok <- bounded_list(value, @capabilities, path) do
      value
      |> Enum.with_index()
      |> Enum.reduce_while({:ok, MapSet.new()}, fn {capability, index}, {:ok, seen} ->
        item_path = path ++ [index]

        with :ok <- uri(capability, scheme, :pattern, item_path),
             false <- MapSet.member?(seen, capability) do
          {:cont, {:ok, MapSet.put(seen, capability)}}
        else
          true -> {:halt, invalid(item_path, :duplicate)}
          error -> {:halt, error}
        end
      end)
      |> only_ok()
    end
  end

  defp run_identity(value, path) do
    with :ok <- exact_keys(value, @run_identity_keys, path),
         :ok <- text(value.name_prefix, @text_bytes, path ++ [:name_prefix]),
         :ok <- text(value.runtime_id_default, @text_bytes, path ++ [:runtime_id_default]) do
      :ok
    end
  end

  defp routines(value, scheme, path) when is_map(value) and not is_struct(value) do
    cond do
      map_size(value) == 0 ->
        invalid(path, :empty)

      map_size(value) > @routines ->
        invalid(path, :too_many_items)

      true ->
        value
        |> Map.to_list()
        |> Enum.reduce_while(:ok, fn {id, definition}, :ok ->
          with :ok <- text(id, @routine_id_bytes, path ++ [:key]),
               :ok <- routine(definition, scheme, path ++ [id]) do
            {:cont, :ok}
          else
            error -> {:halt, error}
          end
        end)
    end
  end

  defp routines(_value, _scheme, path), do: invalid(path, :invalid_type)

  defp routine(value, scheme, path) do
    with :ok <- exact_keys(value, @routine_keys, path),
         :ok <- graph_hash(value.graph_hash, path ++ [:graph_hash]),
         :ok <- uri(value.action_resource, scheme, :concrete, path ++ [:action_resource]),
         :ok <- initial_args(value.initial_args, path ++ [:initial_args]),
         {:ok, declared} <-
           resource_directories(value.resource_directories, path ++ [:resource_directories]),
         :ok <- effect_rules(value.effect_paths, declared, path ++ [:effect_paths]) do
      :ok
    end
  end

  defp graph_hash(value, path) when is_binary(value) do
    if byte_size(value) == 64 and lowercase_hex?(value),
      do: :ok,
      else: invalid(path, :invalid_hash)
  end

  defp graph_hash(_value, path), do: invalid(path, :invalid_type)

  defp resource_directories(value, path) do
    with :ok <- bounded_list(value, @directories, path) do
      value
      |> Enum.with_index()
      |> Enum.reduce_while({:ok, MapSet.new()}, fn {entry, index}, {:ok, seen} ->
        item_path = path ++ [index]

        with :ok <- resource_directory(entry, item_path),
             false <- MapSet.member?(seen, entry) do
          {:cont, {:ok, MapSet.put(seen, entry)}}
        else
          true -> {:halt, invalid(item_path, :duplicate)}
          error -> {:halt, error}
        end
      end)
    end
  end

  defp resource_directory({operation, directories}, path) do
    with :ok <- operation(operation, path ++ [0]),
         :ok <- directory_segments(directories, path ++ [1]) do
      :ok
    end
  end

  defp resource_directory(_value, path), do: invalid(path, :invalid_resource_directory)

  defp effect_rules(value, declared, path) do
    with :ok <- bounded_list(value, @rules, path) do
      value
      |> Enum.with_index()
      |> Enum.reduce_while(:ok, fn {entry, index}, :ok ->
        case effect_rule(entry, declared, path ++ [index]) do
          :ok -> {:cont, :ok}
          error -> {:halt, error}
        end
      end)
    end
  end

  defp effect_rule({operation, directories, pattern}, declared, path) do
    with :ok <- operation(operation, path ++ [0]),
         :ok <- directory_segments(directories, path ++ [1]),
         :ok <- filename_pattern(pattern, path ++ [2]),
         :ok <- declared_directory(declared, {operation, directories}, path ++ [1]) do
      :ok
    end
  end

  defp effect_rule(_value, _declared, path), do: invalid(path, :invalid_rule)

  defp declared_directory(:unlinked, _entry, _path), do: :ok

  defp declared_directory(declared, entry, path) do
    if MapSet.member?(declared, entry),
      do: :ok,
      else: invalid(path, :undeclared_resource_directory)
  end

  defp operation(value, _path) when value in [:read, :write], do: :ok
  defp operation(_value, path), do: invalid(path, :invalid_operation)

  defp directory_segments(value, path) do
    with :ok <- bounded_list(value, @segments, path) do
      value
      |> Enum.with_index()
      |> Enum.reduce_while(:ok, fn {segment, index}, :ok ->
        case component(segment, @component_bytes, path ++ [index]) do
          :ok -> {:cont, :ok}
          error -> {:halt, error}
        end
      end)
    end
  end

  defp filename_pattern({:utc_date, suffix}, path),
    do: component(suffix, @suffix_bytes, path ++ [1])

  defp filename_pattern({:hex_token, prefix, count, suffix}, path) do
    with :ok <- component(prefix, @prefix_bytes, path ++ [1]),
         :ok <- hex_count(count, path ++ [2]),
         :ok <- component(suffix, @suffix_bytes, path ++ [3]) do
      if byte_size(prefix) + count + byte_size(suffix) <= @filename_bytes,
        do: :ok,
        else: invalid(path, :filename_too_long)
    end
  end

  defp filename_pattern(_value, path), do: invalid(path, :invalid_filename_rule)

  defp hex_count(value, _path) when is_integer(value) and value > 0 and value <= @hex_digits,
    do: :ok

  defp hex_count(_value, path), do: invalid(path, :out_of_bounds)

  defp filename_matches?({:utc_date, suffix}, filename, date),
    do: filename == date <> suffix

  defp filename_matches?({:hex_token, prefix, count, suffix}, filename, _date) do
    prefix_size = byte_size(prefix)
    suffix_size = byte_size(suffix)

    if byte_size(filename) == prefix_size + count + suffix_size do
      binary_part(filename, 0, prefix_size) == prefix and
        binary_part(filename, prefix_size + count, suffix_size) == suffix and
        lowercase_hex?(binary_part(filename, prefix_size, count))
    else
      false
    end
  end

  defp iso_date(%Date{calendar: Calendar.ISO, year: year, month: month, day: day})
       when is_integer(year) and year >= -9_999 and year <= 9_999 and is_integer(month) and
              is_integer(day) do
    case Date.new(year, month, day) do
      {:ok, date} -> {:ok, Date.to_iso8601(date)}
      _other -> :error
    end
  end

  defp iso_date(_value), do: :error

  defp component(value, maximum, path) do
    with :ok <- text(value, maximum, path) do
      if value in [".", ".."] or :binary.match(value, "/") != :nomatch,
        do: invalid(path, :invalid_component),
        else: :ok
    end
  end

  defp uri(value, scheme, kind, path) do
    with :ok <- text(value, @uri_bytes, path) do
      case CapabilityUri.parse(value) do
        {:ok, %{scheme: actual}} when actual != scheme ->
          invalid(path, :scheme_mismatch)

        {:ok, %{wildcard: wildcard}} when kind == :concrete and wildcard != :none ->
          invalid(path, :wildcard_not_allowed)

        {:ok, _parsed} ->
          :ok

        {:error, _reason} ->
          invalid(path, :invalid_uri)
      end
    end
  end

  defp text(value, maximum, path) when is_binary(value) do
    cond do
      byte_size(value) == 0 -> invalid(path, :empty)
      byte_size(value) > maximum -> invalid(path, :too_long)
      not String.valid?(value) -> invalid(path, :invalid_utf8)
      :binary.match(value, <<0>>) != :nomatch -> invalid(path, :nul_byte)
      true -> :ok
    end
  end

  defp text(_value, _maximum, path), do: invalid(path, :invalid_type)

  defp exact_keys(value, expected, path) when is_map(value) and not is_struct(value) do
    case Enum.find(expected, &(not Map.has_key?(value, &1))) do
      nil ->
        if map_size(value) == length(expected) do
          :ok
        else
          unexpected_key(value, expected, path)
        end

      key ->
        invalid(path ++ [key], :missing_key)
    end
  end

  defp exact_keys(_value, _expected, path), do: invalid(path, :invalid_type)

  defp unexpected_key(value, expected, path) when map_size(value) <= length(expected) + 1 do
    key = Enum.find(Map.keys(value), &(&1 not in expected))

    if is_atom(key) or (is_binary(key) and byte_size(key) <= @routine_id_bytes) do
      invalid(path ++ [key], :unexpected_key)
    else
      invalid(path, :unexpected_key)
    end
  end

  defp unexpected_key(_value, _expected, path), do: invalid(path, :unexpected_key)

  defp bounded_list([], _maximum, path), do: invalid(path, :empty)

  defp bounded_list([_head | _tail] = value, maximum, path),
    do: list_tail(value, 0, maximum, path)

  defp bounded_list(_value, _maximum, path), do: invalid(path, :invalid_type)

  defp list_tail([], _count, _maximum, _path), do: :ok

  defp list_tail([_head | _tail], count, maximum, path) when count >= maximum,
    do: invalid(path, :too_many_items)

  defp list_tail([_head | tail], count, maximum, path),
    do: list_tail(tail, count + 1, maximum, path)

  defp list_tail(_tail, _count, _maximum, path), do: invalid(path, :improper_list)

  defp initial_args(value, path) when is_map(value) and not is_struct(value) do
    case json_value(value, path, 0, 0, 0) do
      {:ok, _nodes, _bytes} -> :ok
      error -> error
    end
  end

  defp initial_args(_value, path), do: invalid(path, :invalid_type)

  defp json_value(_value, path, depth, _nodes, _bytes) when depth > @json_depth,
    do: invalid(path, :json_depth_exceeded)

  defp json_value(value, path, _depth, nodes, bytes) when is_binary(value),
    do: json_string(value, path, nodes, bytes)

  defp json_value(value, path, _depth, nodes, bytes)
       when is_integer(value) and value >= @integer_min and value <= @integer_max,
       do: json_budget(path, nodes, bytes, 20)

  defp json_value(value, path, _depth, nodes, bytes)
       when is_float(value) and value >= -@float_max and value <= @float_max,
       do: json_budget(path, nodes, bytes, 32)

  defp json_value(value, path, _depth, nodes, bytes) when value in [nil, true, false],
    do: json_budget(path, nodes, bytes, 5)

  defp json_value(value, path, depth, nodes, bytes)
       when is_map(value) and not is_struct(value) do
    if map_size(value) <= @json_entries do
      with {:ok, nodes, bytes} <- json_budget(path, nodes, bytes, 2 + map_size(value) * 2) do
        json_pairs(Map.to_list(value), path, depth, nodes, bytes)
      end
    else
      invalid(path, :too_many_items)
    end
  end

  defp json_value(value, path, depth, nodes, bytes) when is_list(value) do
    with {:ok, nodes, bytes} <- json_budget(path, nodes, bytes, 2) do
      json_items(value, path, depth, 0, nodes, bytes)
    end
  end

  defp json_value(_value, path, _depth, _nodes, _bytes),
    do: invalid(path, :invalid_json_literal)

  defp json_pairs([], _path, _depth, nodes, bytes), do: {:ok, nodes, bytes}

  defp json_pairs([{key, value} | tail], path, depth, nodes, bytes) when is_binary(key) do
    with {:ok, nodes, bytes} <- json_string(key, path ++ [:key], nodes, bytes),
         {:ok, nodes, bytes} <- json_value(value, path ++ [key], depth + 1, nodes, bytes) do
      json_pairs(tail, path, depth, nodes, bytes)
    end
  end

  defp json_pairs(_pairs, path, _depth, _nodes, _bytes),
    do: invalid(path ++ [:key], :invalid_json_literal)

  defp json_items([], _path, _depth, _index, nodes, bytes), do: {:ok, nodes, bytes}

  defp json_items([_head | _tail], path, _depth, index, _nodes, _bytes)
       when index >= @json_entries,
       do: invalid(path, :too_many_items)

  defp json_items([head | tail], path, depth, index, nodes, bytes) do
    with {:ok, nodes, bytes} <- json_budget_bytes(path, nodes, bytes, 1),
         {:ok, nodes, bytes} <- json_value(head, path ++ [index], depth + 1, nodes, bytes) do
      json_items(tail, path, depth, index + 1, nodes, bytes)
    end
  end

  defp json_items(_tail, path, _depth, _index, _nodes, _bytes),
    do: invalid(path, :improper_list)

  defp json_string(value, path, nodes, bytes) do
    cond do
      byte_size(value) > @json_string_bytes -> invalid(path, :too_long)
      not String.valid?(value) -> invalid(path, :invalid_utf8)
      true -> json_budget(path, nodes, bytes, byte_size(value) * 6 + 2)
    end
  end

  defp json_budget(path, nodes, _bytes, _cost) when nodes >= @json_nodes,
    do: invalid(path, :json_node_limit)

  defp json_budget(path, nodes, bytes, cost),
    do: json_budget_bytes(path, nodes + 1, bytes, cost)

  defp json_budget_bytes(path, _nodes, bytes, cost) when bytes + cost > @json_bytes,
    do: invalid(path, :json_byte_limit)

  defp json_budget_bytes(_path, nodes, bytes, cost), do: {:ok, nodes, bytes + cost}

  defp lowercase_hex?(<<>>), do: true

  defp lowercase_hex?(<<c, rest::binary>>) when c in ?0..?9 or c in ?a..?f,
    do: lowercase_hex?(rest)

  defp lowercase_hex?(_value), do: false

  defp only_ok({:ok, _value}), do: :ok
  defp only_ok(error), do: error

  defp invalid(path, reason),
    do: {:error, {:invalid_scheduler_host_spec, path, reason}}
end
