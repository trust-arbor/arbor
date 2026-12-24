defmodule Arbor.Historian.Config do
  @moduledoc false

  # Historian-owned EventLog targets for complete-history stream content
  # convergence (VP-05D2C3I0C4C). Static backend identity only — never
  # timeout/deadline keys. Remaining budget is applied by StreamContent via
  # Keyword.put at each Persistence call site.

  @app :arbor_historian
  @target_keys MapSet.new([:name, :backend, :opts, "name", "backend", "opts"])
  @allowed_static_opt_keys MapSet.new([:repo])
  @forbidden_static_opt_keys MapSet.new([
                               :timeout_ms,
                               :purge_timeout_ms,
                               :absence_timeout_ms,
                               :operation_timeout_ms,
                               :call_timeout_ms,
                               :sqlite_busy_deadline_ms,
                               :deadline_mono
                             ])

  @default_durable nil

  @default_hot %{
    name: Arbor.Historian.EventLog.ETS,
    backend: Arbor.Persistence.EventLog.ETS,
    opts: []
  }

  @type event_log_target :: %{name: atom(), backend: module(), opts: keyword()}

  @doc false
  def security_module, do: Arbor.Historian.Ports.AuthoritySource

  @doc "Trusted static authorizer; absent standalone wiring denies agent-facing reads."
  def authorizer, do: Application.get_env(@app, :authorizer)

  @doc "Trusted static cipher for security events; without one none are stored."
  def audit_cipher, do: Application.get_env(@app, :audit_cipher)

  @doc "Trusted static authority journal provider; invoked inline in the puller PID."
  def authority_source, do: Application.get_env(@app, :authority_source)

  @doc "Optional diagnostics provider; never an authority or durable acknowledgement."
  def event_provider, do: Application.get_env(@app, :event_provider)

  @spec durable_event_log_target() ::
          {:ok, event_log_target()} | {:error, :durable_unavailable}
  def durable_event_log_target do
    @app
    |> Application.get_env(:durable_event_log_target, @default_durable)
    |> normalize_event_log_target()
    |> map_target_error(:durable_unavailable)
  end

  @spec hot_event_log_target() :: {:ok, event_log_target()} | {:error, :hot_unavailable}
  def hot_event_log_target do
    @app
    |> Application.get_env(:hot_event_log_target, @default_hot)
    |> normalize_event_log_target()
    |> map_target_error(:hot_unavailable)
  end

  defp map_target_error({:ok, target}, _reason), do: {:ok, target}
  defp map_target_error({:error, :invalid_event_log_target}, reason), do: {:error, reason}

  defp normalize_event_log_target(target) when is_list(target) do
    if closed_keyword?(target) do
      target
      |> Map.new()
      |> normalize_event_log_target()
    else
      {:error, :invalid_event_log_target}
    end
  end

  defp normalize_event_log_target(target) when is_map(target) and not is_struct(target) do
    with :ok <- ensure_closed_keys(target),
         {:ok, name} <- fetch_field(target, :name),
         {:ok, backend} <- fetch_field(target, :backend),
         {:ok, opts} <- fetch_opts(target),
         true <- is_atom(name) and not is_nil(name),
         true <- is_atom(backend) and not is_nil(backend),
         true <- closed_keyword?(opts),
         :ok <- validate_static_opts(opts) do
      {:ok, %{name: name, backend: backend, opts: opts}}
    else
      _ -> {:error, :invalid_event_log_target}
    end
  end

  defp normalize_event_log_target(_target), do: {:error, :invalid_event_log_target}

  defp validate_static_opts(opts) do
    keys = Keyword.keys(opts)

    cond do
      Enum.any?(keys, &MapSet.member?(@forbidden_static_opt_keys, &1)) ->
        :error

      Enum.all?(keys, &MapSet.member?(@allowed_static_opt_keys, &1)) ->
        :ok

      true ->
        :error
    end
  end

  defp ensure_closed_keys(target) do
    if Enum.all?(Map.keys(target), &MapSet.member?(@target_keys, &1)), do: :ok, else: :error
  end

  defp fetch_field(target, atom_key) do
    string_key = Atom.to_string(atom_key)

    case {Map.fetch(target, atom_key), Map.fetch(target, string_key)} do
      {{:ok, _atom_value}, {:ok, _string_value}} -> :error
      {{:ok, value}, :error} -> {:ok, value}
      {:error, {:ok, value}} -> {:ok, value}
      {:error, :error} -> :error
    end
  end

  defp fetch_opts(target) do
    case fetch_field(target, :opts) do
      {:ok, opts} -> {:ok, opts}
      :error -> {:ok, []}
    end
  end

  defp closed_keyword?(list) when is_list(list) do
    with true <- length(list) <= 64,
         true <- Enum.all?(list, &match?({key, _value} when is_atom(key), &1)) do
      keys = Enum.map(list, &elem(&1, 0))
      length(keys) == MapSet.size(MapSet.new(keys))
    else
      _ -> false
    end
  end

  defp closed_keyword?(_list), do: false
end
