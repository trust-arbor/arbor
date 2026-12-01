defmodule Arbor.Trust.ProfileStore do
  @moduledoc "Explicit profile persistence composition. Durable writes remain acknowledged directly by Store; memory mode makes no durable claim."
  @base_keys [:mode, :backend, :backend_opts, :collection]
  @buffer_keys [:buffer_provider, :buffered_name]
  @callbacks [get: 2, put: 3, delete: 2, list: 1]

  def child_specs do
    case Application.get_env(:arbor_trust, :profile_store) do
      [mode: :memory] -> {:ok, [{Arbor.Trust.Store, [persistence: :memory]}]}
      nil -> {:error, :trust_profile_store_unconfigured}
      opts when is_list(opts) -> durable_specs(opts)
      _ -> {:error, :invalid_trust_profile_store}
    end
  end

  defp durable_specs(opts) do
    if valid_durable_config?(opts) do
      backend = opts[:backend]

      if Code.ensure_loaded?(backend) and
           Enum.all?(@callbacks, fn {name, arity} -> function_exported?(backend, name, arity) end) do
        with {:ok, buffer_children} <- buffer_children(opts) do
          {:ok,
           buffer_children ++
             [
               {Arbor.Trust.Store,
                [
                  persistence: :durable,
                  durable_backend: backend,
                  durable_backend_opts: opts[:backend_opts],
                  durable_collection: opts[:collection]
                ]}
             ]}
        end
      else
        {:error, :trust_profile_store_unavailable}
      end
    else
      {:error, :invalid_trust_profile_store}
    end
  rescue
    _ -> {:error, :invalid_trust_profile_store}
  catch
    _, _ -> {:error, :trust_profile_store_unavailable}
  end

  defp valid_durable_config?(opts) do
    Keyword.keyword?(opts) and valid_keys?(opts) and opts[:mode] == :durable and
      valid_module?(opts[:backend]) and is_list(opts[:backend_opts]) and
      Keyword.keyword?(opts[:backend_opts]) and is_binary(opts[:collection]) and
      byte_size(opts[:collection]) > 0 and valid_buffer_config?(opts)
  end

  defp valid_keys?(opts) do
    keys = Enum.sort(Keyword.keys(opts))
    keys == Enum.sort(@base_keys) or keys == Enum.sort(@base_keys ++ @buffer_keys)
  end

  defp valid_buffer_config?(opts) do
    case Keyword.fetch(opts, :buffer_provider) do
      :error -> true
      {:ok, provider} -> valid_module?(provider) and valid_module?(opts[:buffered_name])
    end
  end

  defp valid_module?(value), do: is_atom(value) and value not in [nil, true, false]

  defp buffer_children(opts) do
    case Keyword.fetch(opts, :buffer_provider) do
      :error -> {:ok, []}
      {:ok, provider} -> configured_buffer_child(provider, opts)
    end
  end

  defp configured_buffer_child(provider, opts) do
    if Code.ensure_loaded?(provider) and function_exported?(provider, :child_spec, 1) do
      name = opts[:buffered_name]

      provider_opts = [
        name: name,
        backend: opts[:backend],
        backend_opts: opts[:backend_opts],
        write_mode: :sync,
        collection: opts[:collection]
      ]

      case Supervisor.child_spec({provider, provider_opts}, id: name) do
        %{id: ^name, start: {module, function, args}} = child
        when is_atom(module) and is_atom(function) and is_list(args) ->
          {:ok, [child]}

        _ ->
          {:error, :trust_profile_store_unavailable}
      end
    else
      {:error, :trust_profile_store_unavailable}
    end
  rescue
    _ -> {:error, :trust_profile_store_unavailable}
  catch
    _, _ -> {:error, :trust_profile_store_unavailable}
  end
end
