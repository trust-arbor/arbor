defmodule Arbor.Actions.AcpSessionAddressSecurityRegressionTest do
  @moduledoc """
  Security regression: the send, status and close actions took a PID as
  `session_pid`. An agent with `arbor://acp/tool` could call or kill any process
  of the node with it, and reach the session of another agent. The handle in
  `worker_session_id` is the only address, and it answers to its owner.
  """
  use ExUnit.Case, async: false

  alias Arbor.Actions
  alias Arbor.Actions.Acp.{CloseSession, SendMessage, SessionStatus}
  alias Arbor.Security

  @moduletag :fast
  @moduletag :security_regression

  @calls [
    {SendMessage, %{prompt: "hello"}},
    {SessionStatus, %{}},
    {CloseSession, %{}},
    {CloseSession, %{return_to_pool: true}}
  ]

  # Stands for any process of the node. It reports every call that reaches it.
  defmodule Bystander do
    use GenServer

    def start_link(test_pid), do: GenServer.start_link(__MODULE__, test_pid)

    @impl true
    def init(test_pid), do: {:ok, test_pid}

    @impl true
    def handle_call(request, _from, test_pid) do
      send(test_pid, {:called, self(), request})
      {:reply, {:ok, %{}}, test_pid}
    end
  end

  # The session behind a managed handle, without a coding agent.
  defmodule ManagedSession do
    use GenServer

    def start_link(opts), do: GenServer.start_link(__MODULE__, opts)
    def create_session(pid, _opts), do: GenServer.call(pid, :create)
    def send_message(pid, prompt, _opts), do: GenServer.call(pid, {:prompt, prompt})
    def status(pid), do: GenServer.call(pid, :status)
    def close(pid), do: GenServer.stop(pid)

    @impl true
    def init(_opts), do: {:ok, []}

    @impl true
    def handle_call(:create, _from, prompts), do: {:reply, {:ok, %{"sessionId" => "p1"}}, prompts}

    def handle_call({:prompt, prompt}, _from, prompts),
      do: {:reply, {:ok, %{"text" => "done"}}, [prompt | prompts]}

    def handle_call(:status, _from, prompts),
      do: {:reply, %{status: :ready, usage: %{"prompts" => length(prompts)}}, prompts}
  end

  setup do
    previous = Application.fetch_env(:arbor_actions, :ai_module)
    Application.put_env(:arbor_actions, :ai_module, Arbor.AI)

    on_exit(fn ->
      case previous do
        {:ok, module} -> Application.put_env(:arbor_actions, :ai_module, module)
        :error -> Application.delete_env(:arbor_actions, :ai_module)
      end
    end)

    {:ok, agent_id: agent_with_acp()}
  end

  test "security regression: a PID reaches no process of the node", %{agent_id: agent_id} do
    bystander = start_supervised!({Bystander, self()})

    results =
      for {action, params} <- @calls,
          key <- [:session_pid, "session_pid"],
          address <- [bystander, inspect(bystander)],
          do: Actions.authorize_and_execute(agent_id, action, Map.put(params, key, address))

    refute_received {:called, ^bystander, _request}
    for result <- results, do: assert_names_the_handle(result)
  end

  test "security regression: closing a PID does not kill the process", %{agent_id: agent_id} do
    # It answers no call. The close waited five seconds for it and then killed it.
    bystander = spawn(fn -> Process.sleep(:infinity) end)
    on_exit(fn -> Process.exit(bystander, :kill) end)

    result = Actions.authorize_and_execute(agent_id, CloseSession, %{session_pid: bystander})

    assert Process.alive?(bystander)
    assert_names_the_handle(result)
  end

  test "security regression: a PID next to a handle is refused, not left out", ctx do
    {:ok, %{worker_session_id: handle}} = start_managed(ctx.agent_id, "task_1")

    for {action, params} <- @calls, address <- [self(), "", nil] do
      params = Map.merge(params, %{:worker_session_id => handle, "session_pid" => address})
      assert_names_the_handle(run(ctx.agent_id, action, params, "task_1"))
    end

    assert prompts_seen(ctx.agent_id, handle) == 0
  end

  test "the tool descriptions offer the handle and no PID" do
    for {action, _params} <- @calls do
      schema = action.to_tool().parameters_schema
      names = Enum.map(Map.keys(schema["properties"]), &to_string/1)

      assert "worker_session_id" in names
      refute "session_pid" in names
      assert "worker_session_id" in Enum.map(schema["required"], &to_string/1)
      refute Map.has_key?(action.taint_roles(), :session_pid)
    end
  end

  # `Arbor.AI` keeps the owner of a session: the process that started it, or the
  # same agent and task in another process. The actions only pass on who asks.
  test "a handle answers only to the agent and task that started the session", ctx do
    {:ok, %{worker_session_id: handle}} = start_managed(ctx.agent_id, "task_1")
    other_agent = agent_with_acp()

    for {agent_id, task_id} <- [
          {other_agent, "task_1"},
          {other_agent, "task_2"},
          {ctx.agent_id, "task_2"},
          {ctx.agent_id, nil}
        ],
        {action, params} <- @calls do
      params = Map.put(params, :worker_session_id, handle)

      assert {:error, "ACP error: :not_authorized"} =
               elsewhere(fn -> run(agent_id, action, params, task_id) end)
    end

    assert prompts_seen(ctx.agent_id, handle) == 0

    params = %{worker_session_id: handle, prompt: "hello"}
    send_message = fn -> run(ctx.agent_id, SendMessage, params, "task_1") end
    assert {:ok, %{text: "done"}} = elsewhere(send_message)
    assert prompts_seen(ctx.agent_id, handle) == 1
  end

  defp agent_with_acp do
    agent_id = "agent_acp_address_#{System.unique_integer([:positive])}"
    {:ok, _grant} = Security.grant_fixture(principal: agent_id, resource: "arbor://acp/tool")
    on_exit(fn -> Security.TestCapabilityMutation.revoke_all(agent_id) end)
    agent_id
  end

  defp start_managed(agent_id, task_id) do
    for child <- Arbor.AI.Application.managed_acp_children(),
        is_nil(Process.whereis(child)),
        do: start_supervised!(child)

    Arbor.AI.acp_managed_start_session(:claude,
      session_module: ManagedSession,
      principal_id: agent_id,
      task_id: task_id
    )
  end

  defp prompts_seen(agent_id, handle) do
    params = %{worker_session_id: handle}
    {:ok, status} = run(agent_id, SessionStatus, params, "task_1")
    status.usage["prompts"]
  end

  defp run(agent_id, action, params, task_id) do
    context = if task_id, do: %{task_id: task_id}, else: %{}
    Actions.authorize_and_execute(agent_id, action, params, context)
  end

  # A process that did not start the session.
  defp elsewhere(fun), do: fun |> Task.async() |> Task.await()

  defp assert_names_the_handle(result) do
    assert {:error, message} = result
    assert message =~ "session_pid"
    assert message =~ "worker_session_id"
  end
end
