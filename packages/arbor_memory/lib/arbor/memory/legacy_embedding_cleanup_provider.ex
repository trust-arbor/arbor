defmodule Arbor.Memory.LegacyEmbeddingCleanupProvider do
  @moduledoc false

  @callbacks [destroy_legacy_embeddings: 2, legacy_embeddings_absent?: 2]

  @spec destroy(module(), String.t(), keyword()) :: :ok | {:error, term()}
  def destroy(provider, agent_id, repo_opts) do
    case dispatch(provider, :destroy_legacy_embeddings, [agent_id, repo_opts]) do
      :ok -> :ok
      {:error, reason} -> {:error, reason}
      _invalid -> {:error, :backend_failure}
    end
  end

  @spec absent?(module(), String.t(), keyword()) :: {:ok, boolean()} | {:error, term()}
  def absent?(provider, agent_id, repo_opts) do
    case dispatch(provider, :legacy_embeddings_absent?, [agent_id, repo_opts]) do
      {:ok, absent?} when is_boolean(absent?) -> {:ok, absent?}
      {:error, reason} -> {:error, reason}
      _invalid -> {:error, :backend_failure}
    end
  end

  defp dispatch(provider, callback, args) do
    try do
      apply(provider, callback, args)
    rescue
      _error -> {:error, :backend_failure}
    catch
      _kind, _reason -> {:error, :backend_failure}
    end
  end

  @spec resolve() :: {:ok, module()} | {:error, :backend_failure}
  def resolve do
    case Application.fetch_env(:arbor_memory, :legacy_embedding_cleanup_provider) do
      {:ok, provider} when is_atom(provider) and not is_nil(provider) ->
        if valid_provider?(provider), do: {:ok, provider}, else: {:error, :backend_failure}

      _missing_or_invalid ->
        {:error, :backend_failure}
    end
  end

  defp valid_provider?(provider) do
    Code.ensure_loaded?(provider) and
      Enum.all?(@callbacks, fn {callback, arity} ->
        function_exported?(provider, callback, arity)
      end)
  rescue
    _error -> false
  catch
    _kind, _reason -> false
  end
end
