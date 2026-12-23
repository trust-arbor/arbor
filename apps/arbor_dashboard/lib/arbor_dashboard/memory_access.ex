defmodule Arbor.Dashboard.MemoryAccess do
  @moduledoc """
  Decides who may read an agent's memory in the dashboard: its goals and thoughts,
  what it knows and what it believes about itself.

  A person may if one of these holds:

  - They hold the permission `arbor://memory/read/<agent id>`, or
    `arbor://memory/read/**` for every agent, and their session proves who they are.
  - The operator listed them in `ARBOR_DASHBOARD_MEMORY_READERS`, and their session
    proves who they are.
  - They are the local operator of a development dashboard. It has no login, so
    there is one person and no proof to ask for.

  A page asks before every load, and for arriving signals anew at every refresh, so a
  permission counts only while it holds. Asking changes nothing: it grants nothing
  and requests no approval.
  """

  alias Arbor.Dashboard.{Config, OidcAuth, SessionAuth}

  @doc "Whether the person at this page may read one agent's memory, or that of `:every` agent."
  @spec may_read?(Phoenix.LiveView.Socket.t(), String.t() | :every) :: boolean()
  def may_read?(%{assigns: assigns}, agent_id) do
    person = assigns[:current_agent_id]
    token = assigns[:session_token]

    local_operator?(assigns) or listed?(person, token) or
      permitted?(person, agent_id, token) or permitted?(person, :every, token)
  rescue
    _ -> false
  catch
    _, _ -> false
  end

  @doc """
  Signals as the person at this page may see them, and the answers this took.

  What an agent thinks, looks up, writes down or answers travels in many kinds of
  signals, among them every step of its pipelines. So what a signal says is for
  those who may read the memory of the agent it names, or of every agent if it
  names none. Everybody else sees that it was sent and which permission it takes.

  Signals can arrive by the hundred, and one check costs the security kernel
  milliseconds. So a page that follows the bus hands the answers back in, and
  starts with none again at its next refresh.
  """
  @spec show_signals([map()], Phoenix.LiveView.Socket.t(), answers) :: {[map()], answers}
        when answers: %{optional(String.t() | :every) => boolean()}
  def show_signals(signals, socket, answers \\ %{}) do
    Enum.map_reduce(signals, answers, fn signal, answers ->
      {agent_id, named} = named_agent(signal.data)
      answers = Map.put_new_lazy(answers, agent_id, fn -> may_read?(socket, agent_id) end)
      {if(answers[agent_id], do: signal, else: hide(signal, agent_id, named)), answers}
    end)
  end

  defp hide(signal, agent_id, named) do
    target = if agent_id == :every, do: "**", else: agent_id
    hidden = Map.put(named, :hidden, "takes arbor://memory/read/#{target}")
    %{signal | data: hidden, metadata: %{}}
  end

  defp named_agent(%{agent_id: id}) when is_binary(id), do: {id, %{agent_id: id}}
  defp named_agent(%{"agent_id" => id}) when is_binary(id), do: {id, %{agent_id: id}}
  defp named_agent(_data), do: {:every, %{}}

  # The marker comes from `OidcAuth` and stays in the browser's cookie. It counts
  # only as long as this dashboard works without a login.
  defp local_operator?(assigns) do
    assigns[:local_dev_operator?] == true and
      assigns[:current_agent_id] == OidcAuth.local_dev_operator_id() and
      OidcAuth.local_dev_operator_enabled?()
  end

  defp permitted?(person, agent_id, token),
    do: Arbor.Security.authorize_memory_read(person, agent_id, token) == :ok

  defp listed?(person, token) do
    is_binary(person) and person in Config.memory_readers() and
      SessionAuth.verify(person, token) == :ok
  end
end
