defmodule Arbor.Actions.Runtime.Config do
  @moduledoc false

  @providers Application.compile_env(:arbor_action_runtime, :providers, %{})
  @host_applications Application.compile_env(:arbor_action_runtime, :host_applications, [])
  @topics Application.compile_env(:arbor_action_runtime, :topics, %{})

  alias Arbor.Contracts.ActionRuntime, as: Ports

  @interfaces %{
    authority: Ports.Authority,
    verified_context: Ports.VerifiedContext,
    uri_comparison: Ports.UriComparison,
    trust: Ports.Trust,
    policy: Ports.Policy,
    invocation_audit: Ports.InvocationAudit,
    approval_receipts: Ports.ApprovalReceipts,
    registry: Ports.Registry,
    taint: Ports.Taint,
    catalogue: Ports.Catalogue,
    resources: Ports.Resources,
    memory_write: Ports.MemoryWrite,
    special_admission: Ports.SpecialAdmission,
    observation_payload: Ports.ObservationPayload,
    durable_signals: Ports.DurableSignals,
    signals: Ports.Signals
  }
  @optional [:signals]
  @required Map.keys(@interfaces) -- @optional

  def module(role) do
    with {:ok, contract} <- Map.fetch(@interfaces, role),
         true <- is_map(@providers),
         provider when is_atom(provider) and not is_nil(provider) <- Map.get(@providers, role),
         true <- Code.ensure_loaded?(provider),
         true <-
           Enum.all?(contract.behaviour_info(:callbacks), fn {name, arity} ->
             function_exported?(provider, name, arity)
           end) do
      {:ok, provider}
    else
      _ -> {:error, :runtime_unconfigured}
    end
  end

  def module!(role) do
    case module(role) do
      {:ok, provider} -> provider
      {:error, :runtime_unconfigured} -> unavailable!()
    end
  end

  def check(roles) when is_list(roles) do
    Enum.reduce_while(roles, :ok, fn role, :ok ->
      case module(role) do
        {:ok, _provider} -> {:cont, :ok}
        {:error, :runtime_unconfigured} = error -> {:halt, error}
      end
    end)
  end

  def check_all do
    with :ok <- check(@required),
         true <- valid_topic?(:action) and valid_topic?(:security),
         do: :ok,
         else: (_ -> {:error, :runtime_unconfigured})
  end

  defp valid_topic?(kind),
    do:
      is_map(@topics) and is_atom(Map.get(@topics, kind)) and
        Map.get(@topics, kind) not in [nil, false]

  def snapshot_providers! do
    case check_all() do
      :ok -> :ok
      {:error, :runtime_unconfigured} -> unavailable!()
    end

    for role <- Map.keys(@interfaces),
        not (role in @optional and is_map(@providers) and is_nil(Map.get(@providers, role))),
        into: %{},
        do: {role, module!(role)}
  end

  def host_applications! do
    if is_list(@host_applications) and
         Enum.all?(@host_applications, &(is_atom(&1) and not is_nil(&1))) and
         Enum.uniq(@host_applications) == @host_applications do
      @host_applications
    else
      unavailable!()
    end
  end

  def topic!(kind) do
    case is_map(@topics) && Map.get(@topics, kind) do
      topic when is_atom(topic) and topic not in [nil, false] -> topic
      _ -> unavailable!()
    end
  end

  def unavailable!, do: raise(ArgumentError, "action runtime is not configured")
end
