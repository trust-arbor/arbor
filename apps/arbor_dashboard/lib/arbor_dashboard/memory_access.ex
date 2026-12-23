defmodule Arbor.Dashboard.MemoryAccess do
  @moduledoc """
  Decides who may read an agent's memory in the dashboard: its goals and thoughts,
  what it knows and what it believes about itself.

  A person may if one of these holds:

  - They hold the permission `arbor://memory/read/<agent id>`, and their session
    proves who they are.
  - The operator listed them in `ARBOR_DASHBOARD_MEMORY_READERS`, and their session
    proves who they are.
  - They are the local operator of a development dashboard. It has no login, so
    there is one person and no proof to ask for.

  A page asks before every load, so a permission counts only while it holds. Asking
  changes nothing: it grants nothing and requests no approval.
  """

  alias Arbor.Dashboard.{Config, OidcAuth, SessionAuth}

  @doc "Whether the person at this page may read one agent's memory, or that of `:every` agent."
  @spec may_read?(Phoenix.LiveView.Socket.t(), String.t() | :every) :: boolean()
  def may_read?(%{assigns: assigns}, agent_id) do
    person = assigns[:current_agent_id]
    token = assigns[:session_token]

    local_operator?(assigns) or listed?(person, token) or
      Arbor.Security.authorize_memory_read(person, agent_id, token) == :ok
  rescue
    _ -> false
  catch
    _, _ -> false
  end

  # The marker comes from `OidcAuth` and stays in the browser's cookie. It counts
  # only as long as this dashboard works without a login.
  defp local_operator?(assigns) do
    assigns[:local_dev_operator?] == true and
      assigns[:current_agent_id] == OidcAuth.local_dev_operator_id() and
      OidcAuth.local_dev_operator_enabled?()
  end

  defp listed?(person, token) do
    is_binary(person) and person in Config.memory_readers() and
      SessionAuth.verify(person, token) == :ok
  end
end
