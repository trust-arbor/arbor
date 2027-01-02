defmodule Arbor.Orchestrator.Observation do
  @moduledoc false

  alias Arbor.Contracts.Workflow.Observation, as: Contract
  alias Arbor.Orchestrator.Engine.Context

  # These bindings travel to :arbor_workflow in the atomic package move.
  @provider Application.compile_env(:arbor_orchestrator, :observation_provider, nil)
  @actor_key Application.compile_env(:arbor_orchestrator, :observation_actor_key, nil)

  def validate_configuration do
    if valid_provider?() and (is_nil(@actor_key) or is_binary(@actor_key)),
      do: :ok,
      else: {:error, :invalid_workflow_observation}
  end

  def provider do
    case validate_configuration() do
      :ok ->
        Map.fetch!(%{provider: @provider}, :provider)

      {:error, :invalid_workflow_observation} ->
        raise ArgumentError, "invalid workflow observation configuration"
    end
  end

  def emit_taint_reduced(from, to, reason, scope, context) do
    case provider() do
      nil ->
        :ok

      provider ->
        actor = if is_nil(@actor_key), do: nil, else: Context.get(context, @actor_key)
        apply(provider, :emit_taint_reduced, [from, to, reason, scope, actor])
    end
  end

  defp valid_provider? do
    is_nil(@provider) or
      (is_atom(@provider) and Code.ensure_loaded?(@provider) and
         Enum.all?(Contract.behaviour_info(:callbacks), fn {name, arity} ->
           function_exported?(@provider, name, arity)
         end))
  end
end
