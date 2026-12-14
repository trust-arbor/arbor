defmodule Arbor.LLM.OpenCodeZen.Admission do
  @moduledoc """
  Pure view of recorded OpenCode Zen model-admission evidence.

  `new/1` builds a catalog from decoded data; it does not read or persist the
  catalog file. A passing tier 1 with no measured tier 2 failure is admitted,
  including when tier 2 is absent or skipped. A measured tier 2 failure remains
  rejected. The recorded status string is informational; the evidence decides.

  This module does not acknowledge disclosure or authorize a request. The
  OpenCode Zen provider retains those checks when it dispatches a model.
  """

  alias Arbor.LLM.OpenCodeZen.AdmissionCore

  @typedoc "A decoded catalog; version and timestamp are passed through from the input."
  @type t :: %{version: term(), recorded_at: term(), models: [map()]}

  @doc "Build catalog state from a decoded payload; a non-map becomes an empty catalog."
  @spec new(term()) :: t()
  defdelegate new(payload), to: AdmissionCore

  @doc "Return model IDs admitted by their evidence, in recorded order."
  @spec admitted_ids(t()) :: [String.t()]
  defdelegate admitted_ids(catalog), to: AdmissionCore

  @doc "Return records whose evidence does not admit them."
  @spec rejected(t()) :: [map()]
  defdelegate rejected(catalog), to: AdmissionCore

  @doc "Build a recorded evaluation row from tier results."
  @spec record(String.t(), map()) :: map()
  defdelegate record(id, attrs), to: AdmissionCore

  @doc "Check whether a completion contains a well-formed tool call."
  @spec well_formed_tool_call?(term()) :: boolean()
  defdelegate well_formed_tool_call?(response), to: AdmissionCore

  @doc "Show measured failures separately from unreachable models."
  @spec show(t()) :: String.t()
  defdelegate show(catalog), to: AdmissionCore
end
