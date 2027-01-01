defmodule Arbor.Actions.MemoryCognitive do
  @moduledoc """
  Cognitive adjustment actions for tuning memory behavior.

  ## Actions

  | Action | Description |
  |--------|-------------|
  | `AdjustPreference` | Adjust cognitive preferences (decay rate, quotas, etc.) |
  | `PinMemory` | Pin important memories to protect from decay |
  | `UnpinMemory` | Unpin memories to allow normal decay |
  """

  # ============================================================================
  # AdjustPreference
  # ============================================================================

  defmodule AdjustPreference do
    alias Arbor.Actions.Observations, as: ActionObservations

    @moduledoc """
    Adjust cognitive preferences.

    Parameters: decay_rate, max_pins, retrieval_threshold,
    consolidation_interval, attention_focus, type_quota.

    ## Parameters

    | Name | Type | Required | Description |
    |------|------|----------|-------------|
    | `param` | string | yes | Parameter name to adjust |
    | `value` | any | yes | New value for the parameter |
    """

    use Jido.Action,
      name: "memory_adjust_preference",
      description:
        "Adjust cognitive preferences. Parameters: decay_rate (0.01-0.50), max_pins (1-200), retrieval_threshold (0.0-1.0), type_quota ({type, pct}). Required: param, value.",
      category: "memory_cognitive",
      tags: ["memory", "cognitive", "preferences", "adjust"],
      schema: [
        param: [
          type: :string,
          required: true,
          doc: "Parameter to adjust: decay_rate, max_pins, retrieval_threshold, etc."
        ],
        value: [type: :any, required: true, doc: "New value for the parameter"]
      ]

    alias Arbor.Actions.Memory, as: MemoryHelpers

    @spec taint_roles() :: %{atom() => :control | :data}
    def taint_roles do
      %{param: :control, value: :data}
    end

    @impl true
    def run(params, context) do
      ActionObservations.emit_started(__MODULE__, params)

      with {:ok, agent_id} <- MemoryHelpers.extract_agent_id(context, params),
           :ok <- MemoryHelpers.ensure_memory(agent_id),
           param_atom <- MemoryHelpers.safe_to_atom(params.param),
           {:ok, _prefs} <-
             Arbor.Memory.IdentityOps.adjust_preference(agent_id, param_atom, params.value) do
        ActionObservations.emit_completed(__MODULE__, %{param: param_atom})

        {:ok,
         %{
           param: param_atom,
           value: params.value,
           adjusted: true,
           current: Arbor.Memory.IdentityOps.inspect_preferences(agent_id)
         }}
      else
        {:error, :missing_agent_id} = err ->
          err

        {:error, reason} ->
          ActionObservations.emit_failed(__MODULE__, reason)
          {:error, format_reason(reason)}
      end
    end

    defp format_reason(reason) when is_binary(reason), do: reason

    defp format_reason(reason) when is_atom(reason),
      do: "Preference adjustment failed: #{reason}."

    defp format_reason(reason), do: "Preference adjustment failed: #{inspect(reason)}"
  end

  # ============================================================================
  # PinMemory
  # ============================================================================

  defmodule PinMemory do
    alias Arbor.Actions.Observations, as: ActionObservations

    @moduledoc """
    Pin a memory to protect it from decay.

    Pinned memories maintain their relevance score even during consolidation.
    The number of pins is limited by the agent's trust level.

    ## Parameters

    | Name | Type | Required | Description |
    |------|------|----------|-------------|
    | `node_id` | string | yes | Memory node ID to pin |
    | `reason` | string | no | Why this memory is important |
    """

    use Jido.Action,
      name: "memory_pin",
      description:
        "Pin a memory to protect from decay. Limited pins per trust level. Required: node_id. Optional: reason.",
      category: "memory_cognitive",
      tags: ["memory", "cognitive", "pin", "protect"],
      schema: [
        node_id: [type: :string, required: true, doc: "Memory node ID to pin"],
        reason: [type: :string, doc: "Why this memory is important"]
      ]

    alias Arbor.Actions.Memory, as: MemoryHelpers

    @spec taint_roles() :: %{atom() => :control | :data}
    def taint_roles do
      %{node_id: :data, reason: :data}
    end

    @impl true
    def run(params, context) do
      ActionObservations.emit_started(__MODULE__, params)

      with {:ok, agent_id} <- MemoryHelpers.extract_agent_id(context, params),
           :ok <- MemoryHelpers.ensure_memory(agent_id),
           {:ok, _prefs} <- Arbor.Memory.IdentityOps.pin_memory(agent_id, params.node_id) do
        ActionObservations.emit_completed(__MODULE__, %{node_id: params.node_id})
        {:ok, %{node_id: params.node_id, pinned: true}}
      else
        {:error, :missing_agent_id} = err ->
          err

        {:error, :max_pins_reached} ->
          ActionObservations.emit_failed(__MODULE__, :max_pins_reached)

          {:error,
           "Maximum pins reached (limit 10). Unpin an existing memory first with memory_unpin."}

        {:error, reason} ->
          ActionObservations.emit_failed(__MODULE__, reason)
          {:error, format_reason(reason)}
      end
    end

    defp format_reason(reason) when is_binary(reason), do: reason
    defp format_reason(:not_found), do: "Memory node not found. Verify the node_id is correct."
    defp format_reason(reason) when is_atom(reason), do: "Pin memory failed: #{reason}."
    defp format_reason(reason), do: "Pin memory failed: #{inspect(reason)}"
  end

  # ============================================================================
  # UnpinMemory
  # ============================================================================

  defmodule UnpinMemory do
    alias Arbor.Actions.Observations, as: ActionObservations

    @moduledoc """
    Unpin a memory, allowing it to decay normally.

    ## Parameters

    | Name | Type | Required | Description |
    |------|------|----------|-------------|
    | `node_id` | string | yes | Memory node ID to unpin |
    """

    use Jido.Action,
      name: "memory_unpin",
      description: "Unpin a memory, allowing normal decay. Required: node_id.",
      category: "memory_cognitive",
      tags: ["memory", "cognitive", "unpin"],
      schema: [
        node_id: [type: :string, required: true, doc: "Memory node ID to unpin"]
      ]

    alias Arbor.Actions.Memory, as: MemoryHelpers

    @spec taint_roles() :: %{atom() => :control | :data}
    def taint_roles do
      %{node_id: :data}
    end

    @impl true
    def run(params, context) do
      ActionObservations.emit_started(__MODULE__, params)

      with {:ok, agent_id} <- MemoryHelpers.extract_agent_id(context, params),
           :ok <- MemoryHelpers.ensure_memory(agent_id),
           {:ok, _prefs} <- Arbor.Memory.IdentityOps.unpin_memory(agent_id, params.node_id) do
        ActionObservations.emit_completed(__MODULE__, %{node_id: params.node_id})
        {:ok, %{node_id: params.node_id, unpinned: true}}
      else
        {:error, :missing_agent_id} = err ->
          err

        {:error, reason} ->
          ActionObservations.emit_failed(__MODULE__, reason)
          {:error, format_reason(reason)}
      end
    end

    defp format_reason(reason) when is_binary(reason), do: reason
    defp format_reason(:not_found), do: "Memory node not found. Verify the node_id is correct."
    defp format_reason(reason) when is_atom(reason), do: "Unpin memory failed: #{reason}."
    defp format_reason(reason), do: "Unpin memory failed: #{inspect(reason)}"
  end
end
