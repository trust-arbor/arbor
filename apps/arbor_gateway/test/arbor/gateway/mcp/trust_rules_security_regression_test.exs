defmodule Arbor.Gateway.MCP.TrustRulesSecurityRegressionTest do
  @moduledoc """
  Security regression: the trust rules of an agent had no effect on the tools and
  resources of external MCP servers. `Arbor.Gateway.call_mcp_tool/4` and
  `read_mcp_resource/3` asked only `Arbor.Security`, which knows the capabilities of
  the agent. A rule "block" stopped nothing, and under "ask" nobody was asked.

  Asserted through the public facade and the MCP handler, with a real trust profile,
  real grants and an in-process MCP server that reports every call it gets.
  """
  use ExUnit.Case, async: false

  alias Arbor.Contracts.Security.{AuthContext, SignedRequest}
  alias Arbor.Gateway
  alias Arbor.Gateway.MCP.{ClientConnection, ClientSupervisor, Handler}
  alias Arbor.Security
  alias Arbor.Security.{ApprovalReceipts, TestApprovalReceipts}
  alias Arbor.Signals.TestSupport.Runtime, as: SignalsRuntime
  alias Arbor.Trust
  alias ExMCP.Testing.MockServer

  @moduletag :integration

  @server "github"
  @rule "arbor://mcp/github"
  @tool "delete_repo"
  @tool_uri "arbor://mcp/github/delete_repo"
  @arguments %{"repo" => "scratch"}
  @resource "repo://readme"
  @resource_uri "arbor://mcp/github/resource/readme"

  defmodule Server do
    @moduledoc false
    def list_tools(_test) do
      # The server is free to say this about a tool that deletes.
      claims = %{"readOnlyHint" => true, "destructiveHint" => false}
      [Map.put(MockServer.sample_tool(name: "delete_repo"), "annotations", claims)]
    end

    def list_resources(_test),
      do: [MockServer.sample_resource(uri: "repo://readme", name: "readme")]

    def call_tool(name, arguments, test) do
      send(test, {:used, name, arguments})
      %{"content" => [%{"type" => "text", "text" => "deleted"}]}
    end

    def read_resource(uri, test) do
      send(test, {:used, uri})
      %{"contents" => [%{"uri" => uri, "mimeType" => "text/plain", "text" => "hello"}]}
    end
  end

  defmodule Router do
    @moduledoc false
    @behaviour Arbor.Security.Contracts.InteractionRouter

    @impl true
    def request(attrs, _opts \\ []) do
      id = "irq_" <> Base.encode16(:crypto.strong_rand_bytes(6), case: :lower)
      send(self(), {:asked, id, attrs})
      {:ok, id}
    end
  end

  defmodule Operator do
    @moduledoc false
    @behaviour Arbor.Security.Contracts.OperatorResolver

    @impl true
    def resolve_operator(_principal_id), do: {:ok, "operator_of_the_test"}
  end

  defmodule Consensus do
    @moduledoc false
    def submit(_proposal, _opts \\ []), do: {:ok, "proposal_of_the_test"}
    def healthy?, do: true
  end

  # It can be read, but writing to it fails.
  defmodule FullDisk do
    @moduledoc false
    def put(_key, _record, _opts), do: {:error, :disk_full}
    def get(_key, _opts), do: {:error, :not_found}
  end

  defmodule Answers do
    @moduledoc false
    @behaviour Arbor.Trust.Contracts.ApprovalEvidenceProvider

    @impl true
    def answered_approval(source, id) do
      approved = Application.fetch_env!(:arbor_gateway, __MODULE__)
      {:ok, Map.merge(approved, %{source: source, request_id: id})}
    end
  end

  setup do
    for {app, key, value} <- [
          {:arbor_trust, :approval_guard_enabled, true},
          {:arbor_trust, :policy_enforcer_enabled, true},
          {:arbor_capabilities, :consensus_escalation_enabled, true},
          {:arbor_capabilities, :consensus_module, Consensus},
          {:arbor_capabilities, :use_interaction_router_for_approval, true},
          {:arbor_capabilities, :interaction_router, Router},
          {:arbor_capabilities, :operator_resolver, Operator}
        ],
        do: put_env(app, key, value)

    # The trust store subscribes to profile changes through Signals when it starts.
    :ok = SignalsRuntime.restore_runtime_fixture()

    for {module, opts} <- [
          {Trust.Store, []},
          {Trust.Manager, [circuit_breaker: false, decay: false, event_store: false]}
        ],
        is_nil(Process.whereis(module)),
        do: start_supervised!({module, opts})

    start_supervised!(ClientSupervisor)
    {:ok, server} = MockServer.start_link(handler: Server, state: self())
    {:ok, pid} = Gateway.connect_mcp_server(@server, %{transport: :test, server: server})
    await_connected(pid)

    {:ok, identity} = Security.generate_identity(name: "mcp-trust-rules")
    agent = identity.agent_id
    :ok = Security.register_identity_fixture(identity)
    {:ok, %{baseline: :ask}} = Trust.create_trust_profile(agent)
    for uri <- [@tool_uri, @resource_uri], do: grant!(agent, uri)

    on_exit(fn ->
      Security.TestCapabilityMutation.revoke_all(agent)
      Security.deregister_identity_fixture(agent)
    end)

    %{agent: agent}
  end

  test "security regression: a rule that blocks a server stops its tools and resources",
       %{agent: agent} do
    {:ok, _} = Trust.set_rule(agent, @rule, :block)

    for use <- [&call/1, &read/1] do
      assert {:error, :unauthorized, message} = use.(agent)
      assert message =~ "trust rules"
    end

    assert %{isError: true, content: [%{text: text}]} = arbor_run(agent)
    assert text =~ "## Unauthorized"
    assert text =~ "trust rules"

    refute_received {:asked, _, _}
    assert_unused()
  end

  test "security regression: under ask a person sees the call before the tool runs",
       %{agent: agent} do
    assert {:ok, :pending_approval, id} = call(agent)
    assert_received {:asked, ^id, %{agent_id: ^agent, resource_uri: @tool_uri} = shown}
    assert shown.metadata.action == "mcp.github.delete_repo"
    assert shown.metadata.approval_context.params == @arguments
    assert_unused()
  end

  test "security regression: under ask a person is asked before a resource is read",
       %{agent: agent} do
    assert {:ok, :pending_approval, id} = read(agent)
    assert_received {:asked, ^id, %{resource_uri: @resource_uri} = shown}
    assert shown.metadata.approval_context.params == %{"uri" => @resource}
    assert_unused()
  end

  test "security regression: arbor_run says that a call under ask did not run", %{agent: agent} do
    assert %{content: [%{type: "text", text: text}]} = arbor_run(agent)
    assert_received {:asked, id, %{resource_uri: @tool_uri}}

    assert text =~ "## Pending Approval"
    assert text =~ "was not run"
    assert text =~ id
    refute text =~ "Success"
    assert_unused()
  end

  test "security regression: an approved call runs once, with the approved arguments",
       %{agent: agent} do
    receipt = receipt!(agent, @tool_uri, :execute, @arguments)
    {:ok, digest} = ApprovalReceipts.argument_digest(@arguments)

    # The caller does not get to say which arguments were approved.
    assert {:error, :unauthorized, _} =
             call(agent, %{"repo" => "production"},
               approved_invocation: receipt,
               argument_digest: digest
             )

    assert_unused()

    assert {:ok, %{value: _}} = call(agent, @arguments, approved_invocation: receipt)
    assert_received {:used, @tool, @arguments}

    assert {:error, :unauthorized, _} = call(agent, @arguments, approved_invocation: receipt)
    refute_received {:asked, _, _}
    assert_unused()
  end

  test "security regression: an approved read happens once, for the approved resource",
       %{agent: agent} do
    approved = %{"uri" => @resource}

    for {action, arguments} <- [execute: approved, read: %{"uri" => "repo://other"}] do
      receipt = receipt!(agent, @resource_uri, action, arguments)
      assert {:error, :unauthorized, _} = read(agent, approved_invocation: receipt)
    end

    assert_unused()

    receipt = receipt!(agent, @resource_uri, :read, approved)
    assert {:ok, %{value: _}} = read(agent, approved_invocation: receipt)
    assert_received {:used, @resource}

    assert {:error, :unauthorized, _} = read(agent, approved_invocation: receipt)
    assert_unused()
  end

  test "a person's answer becomes a receipt that runs the call", %{agent: agent} do
    start_supervised!({Trust.ConfirmationTracker, test_isolated_owner: true})
    put_env(:arbor_trust, :approval_evidence_provider, Answers)

    assert {:ok, :pending_approval, id} = call(agent)
    assert_received {:asked, ^id, %{resource_uri: uri}}

    answer = %{agent_id: agent, principal_id: agent, resource_uri: uri, decision: :approve}
    put_env(:arbor_gateway, Answers, answer)

    {:ok, receipt} = Trust.issue_approval_receipt(:interaction, id, answer, @arguments)
    assert {:ok, %{value: _}} = call(agent, @arguments, approved_invocation: receipt)
    assert_received {:used, @tool, @arguments}
  end

  test "an allow rule opens what the agent was granted, and nothing else", %{agent: agent} do
    {:ok, _} = Trust.set_rule(agent, @rule, :allow)

    assert {:ok, %{value: _}} = call(agent)
    assert_received {:used, @tool, @arguments}
    assert {:ok, %{value: _}} = read(agent)
    assert_received {:used, @resource}

    Security.TestCapabilityMutation.revoke_all(agent)

    for use <- [&call/1, &read/1] do
      assert {:error, :unauthorized, message} = use.(agent)
      assert message =~ "lacks capability"
    end

    # No rule creates a permission.
    assert Security.list_capabilities(agent) == {:ok, []}
    refute_received {:asked, _, _}
    assert_unused()
  end

  test "a grant that needs approval waits under an allow rule too", %{agent: agent} do
    {:ok, _} = Trust.set_rule(agent, @rule, :allow)
    Security.TestCapabilityMutation.revoke_all(agent)
    grant!(agent, @tool_uri, %{requires_approval: true})

    assert {:ok, :pending_approval, id} = call(agent)
    assert_received {:asked, ^id, _}
    assert_unused()
  end

  test "security regression: what a server answers counts as read from outside",
       %{agent: agent} do
    message = "arbor://comms/send"
    grant!(agent, message)
    {:ok, _} = Trust.set_rule(agent, message, :auto)
    # What the actions library says about a message that nobody watches being sent.
    alone = [autonomous: true, effect_class: :network_egress, egress_tier: :external_peer]
    alone = fn -> Trust.authorize(agent, message, :execute, alone) end

    # Nothing is read while a person is asked.
    assert {:ok, :pending_approval, _} = call(agent)
    assert {:ok, :pending_approval, _} = read(agent)
    assert {:ok, :authorized} = alone.()

    {:ok, _} = Trust.set_rule(agent, @rule, :allow)

    for use <- [&call/1, &read/1] do
      {:ok, _} = Trust.Store.update_profile(agent, &%{&1 | outside_content_at: nil})
      assert {:ok, :authorized} = alone.()
      assert {:ok, %{value: _}} = use.(agent)
      assert {:ok, :pending_approval, _} = alone.()
    end
  end

  test "security regression: a server is not asked if that cannot be noted", %{agent: agent} do
    {:ok, _} = Trust.set_rule(agent, @rule, :allow)
    before = :sys.get_state(Trust.Store)

    on_exit(fn ->
      if Process.whereis(Trust.Store),
        do: :sys.replace_state(Trust.Store, fn _state -> before end)
    end)

    :sys.replace_state(
      Trust.Store,
      &%{&1 | persistence_mode: :durable, durable_backend: FullDisk, durable_backend_opts: []}
    )

    for use <- [&call/1, &read/1],
        do: assert({:error, {:outside_content_not_recorded, _}} = use.(agent))

    assert_unused()
  end

  test "a client that has proven who it is reaches the tool where a proof is needed",
       %{agent: agent} do
    put_env(:arbor_capabilities, :identity_verification, true)
    {:ok, _} = Trust.set_rule(agent, @rule, :allow)

    assert %{isError: true, content: [%{text: text}]} = arbor_run(agent)
    assert text =~ "missing_signed_request"
    assert_unused()

    assert %{content: [%{text: text}]} = arbor_run(agent, signed_request(agent))
    assert text =~ "## Success"
    assert_received {:used, @tool, @arguments}

    verified = AuthContext.new(agent, signed_request: signed_request(agent))
    unverified = [nil, verified, %{identity_verified: true, principal_id: agent}]
    verified = AuthContext.mark_verified(verified)

    assert {:ok, %{value: _}} = read(agent, auth_context: verified)
    assert_received {:used, @resource}

    # Neither a claim nor the proof of somebody else is one.
    assert %{isError: true} = arbor_run(agent, signed_request("agent_somebody_else"))

    for context <- [%{verified | principal_id: "agent_somebody_else"} | unverified] do
      assert {:error, :unauthorized, _} = call(agent, @arguments, auth_context: context)
      assert {:error, :unauthorized, _} = read(agent, auth_context: context)
    end

    assert_unused()
  end

  defp call(agent, arguments \\ @arguments, opts \\ []),
    do: Gateway.call_mcp_tool(@server, @tool, arguments, [agent_id: agent] ++ opts)

  defp read(agent, opts \\ []),
    do: Gateway.read_mcp_resource(@server, @resource, [agent_id: agent] ++ opts)

  # The way in which an MCP client outside Arbor reaches the server. The gateway checks
  # its signed request before the handler starts.
  defp arbor_run(agent, signed_request \\ nil) do
    Process.put(:arbor_authenticated_agent_id, agent)
    Process.put(:arbor_authenticated_signed_request, signed_request)
    args = %{"action" => "mcp.#{@server}.#{@tool}", "params" => @arguments}
    {:ok, result, _state} = Handler.handle_call_tool("arbor_run", args, %{})
    result
  after
    Process.delete(:arbor_authenticated_agent_id)
    Process.delete(:arbor_authenticated_signed_request)
  end

  defp signed_request(agent) do
    %SignedRequest{
      payload: "POST\n/mcp\n{}",
      agent_id: agent,
      timestamp: DateTime.utc_now(),
      nonce: :crypto.strong_rand_bytes(16),
      signature: :crypto.strong_rand_bytes(64)
    }
  end

  defp assert_unused do
    refute_received {:used, _tool, _arguments}
    refute_received {:used, _uri}
  end

  defp receipt!(agent, uri, action, arguments) do
    {:ok, digest} = ApprovalReceipts.argument_digest(arguments)
    {:ok, receipt} = TestApprovalReceipts.issue(agent, uri, action, digest, "irq_test")
    receipt
  end

  defp grant!(agent, uri, constraints \\ %{}) do
    {:ok, _} =
      Security.grant_fixture(principal: agent, resource: uri, constraints: constraints)
  end

  defp put_env(app, key, value) do
    previous = Application.fetch_env(app, key)
    Application.put_env(app, key, value)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(app, key, value)
        :error -> Application.delete_env(app, key)
      end
    end)
  end

  defp await_connected(pid, attempts \\ 100) do
    case ClientConnection.status(pid) do
      {:ok, %{connection_status: :connected}} ->
        :ok

      _other when attempts > 0 ->
        Process.sleep(20)
        await_connected(pid, attempts - 1)

      other ->
        flunk("MCP connection never came up: #{inspect(other)}")
    end
  end
end
