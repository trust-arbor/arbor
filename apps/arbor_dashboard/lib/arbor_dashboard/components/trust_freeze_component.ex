defmodule Arbor.Dashboard.Components.TrustFreezeComponent do
  @moduledoc """
  Socket-first control that freezes the trust of the selected agent, or lifts a freeze.

  An event names the operation and nothing else: the agent is the one the LiveView
  has selected. The person needs the permission to change its trust,
  `arbor://trust/write/<agent>`.
  """
  use Phoenix.Component

  import Arbor.Web.Components, only: [badge: 1]

  alias Arbor.Dashboard.MutationAuth
  alias Arbor.Trust

  def mount(socket), do: assign(socket, :trust_freeze_feedback, nil)

  def update_freeze(socket, operation) when operation in ["freeze", "lift"] do
    assign(
      socket,
      :trust_freeze_feedback,
      feedback(operation, change(socket, operation, socket.assigns.selected_agent))
    )
  end

  attr(:trust, :map, required: true)
  attr(:feedback, :string, default: nil)

  def freeze_control(assigns) do
    ~H"""
    <div id="trust-freeze" style="margin-top: 0.75rem;">
      <p :if={@trust.frozen} id="trust-frozen">
        <.badge label="frozen" color={:red} /> {frozen_since(@trust)}
      </p>
      <p style="font-size: 0.9em; color: var(--aw-text-muted, #888);">
        While its trust is frozen, the agent asks before everything it does. It can still
        think, use its own memory and answer. Its rules and capabilities stay as they are,
        and nothing but a person lifts the freeze.
      </p>
      <button :if={!@trust.frozen} phx-click="trust-freeze:freeze">Freeze trust</button>
      <button :if={@trust.frozen} phx-click="trust-freeze:lift">Lift the freeze</button>
      <p :if={@feedback} id="trust-freeze-feedback" role="status">{@feedback}</p>
    </div>
    """
  end

  defp change(socket, operation, agent_id) when is_binary(agent_id) do
    with :ok <- MutationAuth.authorize(socket, "arbor://trust/write/#{agent_id}", :write) do
      case operation do
        "freeze" -> Trust.freeze_trust(agent_id, :frozen_by_person)
        "lift" -> Trust.unfreeze_trust(agent_id)
      end
    end
  catch
    :exit, _ -> {:error, :trust_unavailable}
  end

  defp change(_socket, _operation, _no_agent), do: {:error, :not_found}

  defp feedback("freeze", :ok), do: "Frozen. The agent asks from now on."
  defp feedback("lift", :ok), do: "The freeze is lifted. Its trust rules count again."

  defp feedback(_operation, {:error, :unauthorized}),
    do: "Refused. This needs a login with the permission to change the trust of this agent."

  defp feedback(_operation, {:error, :not_found}), do: "This agent has no trust profile."
  defp feedback(_operation, _error), do: "That did not work. The trust system did not answer."

  defp frozen_since(%{frozen_at: %DateTime{} = at, frozen_reason: reason}),
    do: "since #{Calendar.strftime(at, "%Y-%m-%d %H:%M UTC")} (#{reason})"

  defp frozen_since(%{frozen_reason: reason}), do: "(#{reason})"
end
