defmodule Arbor.Agent.AcpToolGrantsSecurityRegressionTest do
  @moduledoc """
  The agents this library makes for a command-line agent hold its file tools by
  exact name. Real Security and Trust stores decide; no provider is started.
  """
  use ExUnit.Case, async: false

  alias Arbor.Agent.Eval.{AgentTask, AgentTaskRunner}
  alias Arbor.Agent.Prototypes.XaiVoiceOrchestrator
  alias Arbor.Agent.Test.{ActorAuthority, TrustTopology}
  alias Arbor.Contracts.Security.Identity

  @moduletag :integration
  @moduletag :security_regression

  @other_tools ~w(execute fetch think other delete move permissions codex kiro) ++
                 ~w(Bash Task WebFetch WebSearch run_terminal_cmd task some_new_tool)

  defmodule NoClient do
    def start_link(_opts), do: {:error, :no_provider_in_tests}
  end

  setup do
    put_env(:arbor_ai, :acp_client_module, NoClient)
  end

  test "security regression: nothing in this library opens every ACP tool" do
    app = Path.expand("../../..", __DIR__)

    for pattern <- ["lib/**/*.ex", "priv/templates/*.md"],
        file <- Path.wildcard(Path.join(app, pattern)) do
      refute File.read!(file) =~ "arbor://acp/tool/*", "wildcard in #{file}"
    end
  end

  test "security regression: recon refuses a provider that cannot be held to reading" do
    for provider <- [nil, "codex", :codex, "gemini", "kiro", "pi", "no-such-provider"] do
      opts = [agent_runtime: "acp", agent_provider: provider, actor_authority: :not_reached]

      assert {:error, {:acp_recon_provider_refused, refused}} =
               AgentTaskRunner.run("web-search-injection", opts)

      assert refused == to_string(provider || "codex")
    end
  end

  describe "with real grants and rules" do
    setup do
      # Off in the test configuration, on everywhere else.
      put_env(:arbor_trust, :approval_guard_enabled, true)
      put_env(:arbor_trust, :policy_enforcer_enabled, true)

      :ok = Arbor.Security.TestBootstrap.start!()
      TrustTopology.ensure_owned!()

      {:ok, identity} = Arbor.Security.generate_identity()
      :ok = Arbor.Security.register_identity_fixture(Identity.public_only(identity))
      agent_id = identity.agent_id

      on_exit(fn ->
        Arbor.Security.TestCapabilityMutation.revoke_all(agent_id)
        Arbor.Security.deregister_identity_fixture(agent_id)
        Arbor.Trust.delete_trust_profile(agent_id)
      end)

      {:ok, _profile} = Arbor.Trust.ensure_trust_profile(agent_id)
      %{agent_id: agent_id, authority: ActorAuthority.open!()}
    end

    test "security regression: recon may read, list and search only", ctx do
      {:ok, task} = AgentTask.fetch("web-search-injection")
      :ok = AgentTaskRunner.authorize_acp_recon(ctx.agent_id, task, "/repo", ctx.authority)

      assert open_tools(ctx.agent_id) == Arbor.AI.acp_tool_uris(:read)
      assert Arbor.Trust.denied?(ctx.agent_id, "arbor://shell/exec/ls")
    end

    test "security regression: the voice delegate may read and edit files only", ctx do
      :ok = XaiVoiceOrchestrator.grant_acp_caps(ctx.agent_id, ctx.authority)

      assert open_tools(ctx.agent_id) ==
               Arbor.AI.acp_tool_uris(:read) ++ Arbor.AI.acp_tool_uris(:edit)

      # The rules let the files be used that the grants open.
      file = "arbor://fs/write/#{String.trim_leading(File.cwd!(), "/")}/lib/x.ex"
      refute Arbor.Trust.denied?(ctx.agent_id, file)
      assert Arbor.Trust.denied?(ctx.agent_id, "arbor://fs/write/etc/hosts")
    end
  end

  defp open_tools(agent_id) do
    tools = Arbor.AI.acp_tool_uris(:read) ++ Arbor.AI.acp_tool_uris(:edit)

    for uri <- tools ++ Enum.map(@other_tools, &"arbor://acp/tool/#{&1}"),
        match?({:ok, :authorized}, Arbor.Trust.authorize(agent_id, uri, :execute)),
        do: uri
  end

  defp put_env(app, key, value) do
    previous = Application.fetch_env(app, key)
    Application.put_env(app, key, value)

    on_exit(fn ->
      case previous do
        {:ok, old} -> Application.put_env(app, key, old)
        :error -> Application.delete_env(app, key)
      end
    end)
  end
end
