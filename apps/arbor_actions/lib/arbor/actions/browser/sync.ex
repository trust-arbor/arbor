defmodule Arbor.Actions.Browser.Wait do
  alias Arbor.Actions.Observations, as: ActionObservations

  @moduledoc """
  Wait for a specified number of milliseconds. No session required.

  Requires `Arbor.Actions.authorized_principal/2`. Direct `run/2` without
  the facade-issued envelope fails closed and does not call `jido_browser`.
  The authorized path is `Arbor.Actions.authorize_and_execute/4`, then the
  existing Wait implementation. This surface never falls back to
  `Arbor.Shell.authorize_and_execute/3`.
  """

  use Jido.Action,
    name: "browser_wait",
    description: "Wait for a specified duration",
    category: "browser",
    tags: ["browser", "sync", "wait"],
    schema: [
      ms: [type: :integer, required: true, doc: "Milliseconds to wait"]
    ]

  alias Arbor.Actions.Browser

  @impl true
  def run(%{ms: ms} = params, context) do
    Browser.with_authorized_principal(context, __MODULE__, fn ->
      ActionObservations.emit_started(__MODULE__, %{ms: ms})

      result = JidoBrowser.Actions.Wait.run(params, %{})
      ActionObservations.emit_completed(__MODULE__, %{ms: ms})
      result
    end)
  end
end

defmodule Arbor.Actions.Browser.WaitForSelector do
  alias Arbor.Actions.Observations, as: ActionObservations

  @moduledoc """
  Wait for an element to reach a specified state (visible, hidden, attached, detached).

  Requires `Arbor.Actions.authorized_principal/2`. Direct `run/2` without
  the facade-issued envelope fails closed and does not call `jido_browser`.
  The authorized path is `Arbor.Actions.authorize_and_execute/4`, then the
  existing WaitForSelector implementation. This surface never falls back to
  `Arbor.Shell.authorize_and_execute/3`.
  """

  use Jido.Action,
    name: "browser_wait_for_selector",
    description: "Wait for an element to reach a specified state",
    category: "browser",
    tags: ["browser", "sync", "wait", "selector"],
    schema: [
      selector: [type: :string, required: true, doc: "CSS selector to wait for"],
      state: [
        type: {:in, [:attached, :visible, :hidden, :detached]},
        default: :visible,
        doc: "Target element state"
      ],
      timeout: [type: :integer, default: 30_000, doc: "Timeout in ms"]
    ]

  alias Arbor.Actions.Browser

  def taint_roles, do: %{selector: :control, state: :data, timeout: :data}

  @impl true
  def run(%{selector: selector} = params, context) do
    Browser.with_authorized_principal(context, __MODULE__, fn ->
      Browser.with_session(context, fn session ->
        ActionObservations.emit_started(__MODULE__, %{
          selector: selector,
          state: params[:state]
        })

        case JidoBrowser.Actions.WaitForSelector.run(Map.put(params, :session, session), %{}) do
          {:ok, result} ->
            ActionObservations.emit_completed(__MODULE__, %{selector: selector})
            {:ok, result}

          {:error, reason} ->
            ActionObservations.emit_failed(__MODULE__, reason)
            {:error, Browser.format_error(reason)}
        end
      end)
    end)
  end
end

defmodule Arbor.Actions.Browser.WaitForNavigation do
  alias Arbor.Actions.Observations, as: ActionObservations

  @moduledoc """
  Wait for a navigation event to complete.

  Requires `Arbor.Actions.authorized_principal/2`. Direct `run/2` without
  the facade-issued envelope fails closed and does not call `jido_browser`.
  The authorized path is `Arbor.Actions.authorize_and_execute/4`, then the
  existing WaitForNavigation implementation. This surface never falls back to
  `Arbor.Shell.authorize_and_execute/3`.
  """

  use Jido.Action,
    name: "browser_wait_for_navigation",
    description: "Wait for a page navigation to complete",
    category: "browser",
    tags: ["browser", "sync", "wait", "navigation"],
    schema: [
      url: [type: :string, doc: "Optional URL pattern to wait for"],
      timeout: [type: :integer, default: 30_000, doc: "Timeout in ms"]
    ]

  alias Arbor.Actions.Browser

  @impl true
  def run(params, context) do
    Browser.with_authorized_principal(context, __MODULE__, fn ->
      Browser.with_session(context, fn session ->
        ActionObservations.emit_started(__MODULE__, %{url: params[:url]})

        case JidoBrowser.Actions.WaitForNavigation.run(Map.put(params, :session, session), %{}) do
          {:ok, result} ->
            ActionObservations.emit_completed(__MODULE__, %{})
            {:ok, result}

          {:error, reason} ->
            ActionObservations.emit_failed(__MODULE__, reason)
            {:error, Browser.format_error(reason)}
        end
      end)
    end)
  end
end
