defmodule Arbor.Memory.PrivateAuthority do
  @moduledoc false

  alias Arbor.Memory.Config

  @callbacks %{
    authorize_private_memory_turn: {2, :scope},
    attest_private_memory_record: {2, :stamp},
    verify_private_memory_record: {2, :verify},
    attest_private_memory_source: {2, :stamp},
    verify_private_memory_source: {2, :verify},
    attest_private_memory_record_from_source: {4, :stamp},
    attest_private_goal_snapshot: {2, :stamp},
    verify_private_goal_snapshot: {2, :verify},
    attest_private_relationship_snapshot: {2, :stamp},
    verify_private_relationship_snapshot: {2, :verify}
  }
  @scope_keys [:agent_id, :human_id, :engagement_id, :session_id, :turn_id]

  @type unavailable ::
          :private_memory_security_unavailable
          | :private_goal_authority_unavailable
          | :private_relationship_authority_unavailable

  @spec call(atom(), [term()], unavailable()) :: {:ok, map()} | :ok | {:error, term()}
  def call(callback, args, unavailable) when is_atom(callback) and is_list(args) do
    with {:ok, kind} <- callback_kind(callback, length(args)),
         {:ok, provider} <- provider(callback, length(args)) do
      try do
        provider
        |> apply(callback, args)
        |> validate_result(kind, unavailable)
      rescue
        _error -> {:error, unavailable}
      catch
        _kind, _reason -> {:error, unavailable}
      end
    else
      _invalid -> {:error, unavailable}
    end
  end

  def call(_callback, _args, unavailable), do: {:error, unavailable}

  @doc false
  @spec require_callback(atom(), non_neg_integer(), unavailable()) ::
          :ok | {:error, unavailable()}
  def require_callback(callback, arity, unavailable) do
    with {:ok, _kind} <- callback_kind(callback, arity),
         {:ok, _provider} <- provider(callback, arity) do
      :ok
    else
      _invalid -> {:error, unavailable}
    end
  end

  defp callback_kind(callback, arity) do
    case Map.get(@callbacks, callback) do
      {^arity, kind} -> {:ok, kind}
      _other -> :error
    end
  end

  defp provider(callback, arity) do
    case Config.private_memory_security() do
      provider when is_atom(provider) and not is_nil(provider) ->
        if Code.ensure_loaded?(provider) and function_exported?(provider, callback, arity),
          do: {:ok, provider},
          else: :error

      _missing_or_invalid ->
        :error
    end
  rescue
    _error -> :error
  catch
    _kind, _reason -> :error
  end

  defp validate_result({:error, _reason} = denial, _kind, _unavailable), do: denial

  defp validate_result({:ok, scope}, :scope, unavailable) do
    if valid_scope?(scope), do: {:ok, scope}, else: {:error, unavailable}
  end

  defp validate_result({:ok, stamp}, :stamp, unavailable) do
    if is_map(stamp) and not is_struct(stamp) and map_size(stamp) > 0,
      do: {:ok, stamp},
      else: {:error, unavailable}
  end

  defp validate_result(:ok, :verify, _unavailable), do: :ok
  defp validate_result(_invalid, _kind, unavailable), do: {:error, unavailable}

  defp valid_scope?(scope) when is_map(scope) and not is_struct(scope) do
    Enum.all?(@scope_keys, fn key ->
      case Map.get(scope, key) do
        value when is_binary(value) ->
          value != "" and byte_size(value) <= 256 and String.valid?(value)

        _invalid ->
          false
      end
    end)
  end

  defp valid_scope?(_invalid), do: false
end
