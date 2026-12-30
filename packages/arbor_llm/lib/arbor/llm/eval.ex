defmodule Arbor.LLM.Eval do
  @moduledoc """
  LLM evaluation subject lookup and provider readiness observations.

  `subject/1` returns the implementation for an exact symbolic name, and
  `subject_names/0` lists those names. The existing subject module identity
  remains stable for callers of the `Arbor.Eval.Subject` contract.

  `preflight/2` observes readiness before a host creates an evaluation run.
  Only exact subscription routes use local account health without OAuth refresh. Other
  providers use the existing catalogue and its cached or bounded availability
  probes. No model inference is performed here. A successful observation is
  neither request admission nor operator identity, nor proof that a later dispatch will succeed.
  """

  alias Arbor.LLM.Eval.ProviderResolver

  @subjects %{"llm" => Arbor.LLM.Eval.Subject}

  @doc "Returns the LLM-owned subject for an exact symbolic name, or nil."
  @spec subject(String.t()) :: module() | nil
  def subject(name) when is_binary(name), do: Map.get(@subjects, name)
  def subject(_name), do: nil

  @doc "Returns all registered LLM-owned subject symbolic names."
  @spec subject_names() :: [String.t()]
  def subject_names, do: Map.keys(@subjects)

  @doc "Observes evaluation-provider readiness with the existing closed options."
  @spec preflight(String.t(), keyword()) :: :ok | {:error, term()}
  def preflight(provider, opts \\ []), do: ProviderResolver.preflight(provider, opts)
end
