defmodule Arbor.Memory.BackgroundChecks do
  @moduledoc """
  Run the Memory library's background analysis for one agent.

  The host schedules calls and supplies action history through options. The
  library owns no heartbeat loop. Results contain actions, warnings and
  suggestions; analysis helpers remain internal.
  """

  @type action :: %{
          type: atom(),
          description: String.t(),
          priority: :high | :medium | :low,
          data: map()
        }

  @type warning :: %{
          type: atom(),
          message: String.t(),
          severity: :critical | :warning | :info,
          data: map()
        }

  @type suggestion :: %{
          type: atom(),
          content: String.t(),
          confidence: float(),
          proposal_id: String.t() | nil
        }

  @type check_result :: %{
          actions: [action()],
          warnings: [warning()],
          suggestions: [suggestion()]
        }

  @doc """
  Analyze consolidation, unused pins, decay, action patterns, introspection,
  insights and preconscious recall for an agent.

  Options:

  - `:action_history` — recent tool actions for pattern detection
  - `:last_consolidation` — the last consolidation DateTime
  - `:skip_consolidation` — skip consolidation analysis (default: false)
  - `:skip_patterns` — skip action pattern detection (default: false)
  - `:skip_insights` — skip insight detection (default: false)
  - `:skip_preconscious` — skip preconscious anticipation (default: false)

  Returns a map containing `:actions`, `:warnings` and `:suggestions` lists.
  Checks can create proposals for agent review; this call does not execute
  the returned actions. The host schedules analysis and supplies any action
  history. Pass `[]` to run with the existing default check options.
  """
  @spec run(String.t(), keyword()) :: check_result()
  defdelegate run(agent_id, opts), to: __MODULE__.Core
end
