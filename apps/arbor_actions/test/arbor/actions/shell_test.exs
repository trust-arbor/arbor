defmodule Arbor.Actions.ShellTest do
  use Arbor.Actions.ActionCase, async: false
  @moduletag :fast

  alias Arbor.Actions.Shell
  alias Arbor.Common.SafePath
  alias Arbor.Contracts.Security.SignedRequest
  alias Arbor.Security.TestApprovalReceipts

  defmodule ApprovalRequests do
    def submit(_proposal, _opts), do: {:ok, "prop_waiting"}
  end

  defp issued_shell_receipt(agent_id, resource_uri, arguments, request_id) do
    {:ok, digest} = Arbor.Security.ApprovalReceipts.argument_digest(arguments)

    {:ok, receipt} =
      TestApprovalReceipts.issue(
        agent_id,
        resource_uri,
        :execute,
        digest,
        request_id
      )

    receipt
  end

  defp run_execute(params, context) do
    agent_id = Map.get(context, :agent_id) || Map.get(context, "agent_id")
    private_key = Map.fetch!(context, :test_private_key)

    with {:ok, resource} <- Shell.Execute.authorization_resource(params),
         {:ok, signed_request} <- SignedRequest.sign(resource, agent_id, private_key) do
      context =
        context
        |> Map.delete(:test_private_key)
        |> Map.put(:signed_request, signed_request)

      params =
        Map.put_new(params, :cwd, Map.get(context, :test_cwd, Process.get(:shell_test_cwd)))

      Arbor.Actions.authorize_and_execute(agent_id, Shell.Execute, params, context)
    end
  end

  # Start shell system for tests
  setup_all do
    # Ensure shell system is running
    case Process.whereis(Arbor.Shell.ExecutionRegistry) do
      nil ->
        {:ok, _} = Application.ensure_all_started(:arbor_shell)

      _pid ->
        :ok
    end

    :ok
  end

  setup do
    {:ok, _} = Application.ensure_all_started(:arbor_capabilities)
    {:ok, _} = Application.ensure_all_started(:arbor_trust)

    if Process.whereis(Arbor.Trust.Store) == nil do
      start_supervised!(Arbor.Trust.Store)
    end

    previous = %{
      reflex: Application.get_env(:arbor_capabilities, :reflex_checking_enabled),
      signing: Application.get_env(:arbor_capabilities, :capability_signing_required),
      identity_verification: Application.get_env(:arbor_capabilities, :identity_verification),
      identity: Application.get_env(:arbor_capabilities, :strict_identity_mode),
      uri_registry: Application.get_env(:arbor_capabilities, :uri_registry_enforcement),
      escalation: Application.get_env(:arbor_capabilities, :consensus_escalation_enabled),
      trust_guard: Application.get_env(:arbor_trust, :approval_guard_enabled),
      trust_enforcer: Application.get_env(:arbor_trust, :policy_enforcer_enabled)
    }

    Application.put_env(:arbor_capabilities, :reflex_checking_enabled, false)
    Application.put_env(:arbor_capabilities, :capability_signing_required, false)
    Application.put_env(:arbor_capabilities, :identity_verification, false)
    Application.put_env(:arbor_capabilities, :strict_identity_mode, false)
    Application.put_env(:arbor_capabilities, :uri_registry_enforcement, false)
    Application.put_env(:arbor_capabilities, :consensus_escalation_enabled, false)
    Application.put_env(:arbor_trust, :approval_guard_enabled, false)
    Application.put_env(:arbor_trust, :policy_enforcer_enabled, true)

    on_exit(fn ->
      restore(:arbor_capabilities, :reflex_checking_enabled, previous.reflex)
      restore(:arbor_capabilities, :capability_signing_required, previous.signing)
      restore(:arbor_capabilities, :identity_verification, previous.identity_verification)
      restore(:arbor_capabilities, :strict_identity_mode, previous.identity)
      restore(:arbor_capabilities, :uri_registry_enforcement, previous.uri_registry)
      restore(:arbor_capabilities, :consensus_escalation_enabled, previous.escalation)
      restore(:arbor_trust, :approval_guard_enabled, previous.trust_guard)
      restore(:arbor_trust, :policy_enforcer_enabled, previous.trust_enforcer)
    end)

    {:ok, identity} = Arbor.Security.generate_identity(name: "shell-action-test")
    :ok = Arbor.Security.register_identity_fixture(identity)
    agent_id = identity.agent_id
    {:ok, profile} = Arbor.Contracts.Trust.Profile.new(agent_id)

    :ok =
      Arbor.Trust.Store.store_profile(%{
        profile
        | rules: Map.put(profile.rules, "arbor://shell/exec/**", :auto)
      })

    {:ok, _capability} =
      Arbor.Security.grant_fixture(principal: agent_id, resource: "arbor://shell/exec/**")

    on_exit(fn ->
      if Process.whereis(Arbor.Security.CapabilityStore) do
        Arbor.Security.TestCapabilityMutation.revoke_all(agent_id)
      end

      if Process.whereis(Arbor.Trust.Store), do: Arbor.Trust.Store.delete_profile(agent_id)

      if Process.whereis(Arbor.Security.Identity.Registry) do
        Arbor.Security.deregister_identity_fixture(agent_id)
      end
    end)

    root =
      Path.join(
        System.tmp_dir!(),
        "action_shell_mechanics_" <> Base.encode16(:crypto.strong_rand_bytes(12))
      )

    :ok = File.mkdir(root)
    {:ok, cwd} = SafePath.resolve_real(root)

    {:ok, _} =
      Arbor.Security.grant_fixture(principal: agent_id, resource: "arbor://fs/read#{cwd}/**")

    Process.put(:shell_test_cwd, cwd)
    previous_authorizer = Application.get_env(:arbor_shell, :agent_authorizer)
    Application.put_env(:arbor_shell, :agent_authorizer, Shell)

    on_exit(fn ->
      restore(:arbor_shell, :agent_authorizer, previous_authorizer)
      File.rm_rf!(cwd)
    end)

    {:ok,
     agent_context: %{agent_id: agent_id, test_private_key: identity.private_key, test_cwd: cwd}}
  end

  describe "Execute" do
    @describetag skip: :os.type() != {:unix, :darwin}
    test "runs a simple command", %{agent_context: context} do
      assert {:ok, result} = run_execute(%{command: "echo hello"}, context)
      assert result.exit_code == 0
      assert String.contains?(result.stdout, "hello")
      refute result.timed_out
    end

    test "security regression: timeout 0 falls back instead of exit 137", %{
      agent_context: context
    } do
      # Same class of bug as ACP create_session: optional tool args filled with
      # 0 must not become an immediate Port kill.
      assert {:ok, result} =
               run_execute(%{command: "echo not-killed", timeout: 0}, context)

      assert result.exit_code == 0
      refute result.timed_out
      assert result.stdout =~ "not-killed"
    end

    test "captures stderr", %{agent_context: context} do
      assert {:ok, result} =
               run_execute(%{command: "ls /nonexistent_path_12345"}, context)

      assert result.exit_code != 0
      assert result.stderr != "" or String.contains?(result.stdout, "No such file")
    end

    test "respects timeout", %{agent_context: context} do
      # Action boundary floors sub-second timeouts; use >= 1000ms here.
      assert {:ok, result} =
               run_execute(%{command: "sleep 5", timeout: 1000}, context)

      assert result.timed_out
    end

    test "uses working directory", %{agent_context: context} do
      assert {:ok, result} = run_execute(%{command: "pwd", cwd: context.test_cwd}, context)

      assert String.trim(result.stdout) == context.test_cwd
    end

    test "rejects environment overrides at the generic agent boundary", %{
      agent_context: context
    } do
      assert {:error, {:agent_shell_option_not_allowed, :env}} =
               run_execute(
                 %{command: "printenv TEST_VAR", env: %{"TEST_VAR" => "test_value"}},
                 context
               )
    end

    test "validates action metadata" do
      assert Shell.Execute.name() == "shell_execute"
      assert Shell.Execute.description() =~ "shell command"
      assert Shell.Execute.category() == "shell"
      assert "shell" in Shell.Execute.tags()
    end

    test "generates tool schema" do
      tool = Shell.Execute.to_tool()
      assert is_map(tool)
      assert tool[:name] == "shell_execute"
      assert is_map(tool[:parameters_schema])
    end

    test "context can override options", %{agent_context: agent_context} do
      # run_execute/2 defaults params.cwd to test_cwd, so only a context cwd
      # that differs from it proves the context value wins.
      override = Path.join(agent_context.test_cwd, "context_override")
      File.mkdir_p!(override)
      context = Map.put(agent_context, :cwd, override)

      assert {:ok, result} = run_execute(%{command: "pwd"}, context)
      assert String.trim(result.stdout) == override
    end

    test "schema declares max_output_bytes and forwards a tight ceiling", %{
      agent_context: context
    } do
      tool = Shell.Execute.to_tool()
      schema = tool[:parameters_schema] || tool["parameters_schema"] || %{}
      props = schema[:properties] || schema["properties"] || %{}

      assert Map.has_key?(props, :max_output_bytes) or Map.has_key?(props, "max_output_bytes")

      # Finite producer without shell metacharacters. 200 bytes crosses the
      # 128-byte ceiling.
      burst = String.duplicate("x", 200)

      assert {:ok, result} =
               run_execute(
                 %{
                   command: "printf #{burst}",
                   max_output_bytes: 128,
                   sandbox: :none,
                   timeout: 5_000
                 },
                 context
               )

      assert result.killed == true
      assert result.timed_out == false
      assert result.output_limit_exceeded == true
      assert result.output_truncated == true
      assert result.exit_code == 137
      assert byte_size(result.stdout) <= 128
      assert byte_size(result.stdout) > 0
      # stderr_to_stdout: retained stream is stdout; stderr result is empty.
      assert result.stderr == ""
    end

    test "security regression: adapter clamps max_output_bytes via Arbor.Shell facade", %{
      agent_context: context
    } do
      # Oversized positive ceiling must be accepted and clamped (not rejected)
      # through the public Shell facade — not a duplicated L6 hard-max constant.
      hard_max = Arbor.Shell.max_output_bytes_limit()
      assert hard_max == 16_777_216
      assert Arbor.Shell.normalize_max_output_bytes(hard_max * 2) == hard_max

      assert {:ok, result} =
               run_execute(
                 %{
                   command: "echo clamp-ok",
                   max_output_bytes: hard_max * 2,
                   sandbox: :none,
                   timeout: 5_000
                 },
                 context
               )

      assert result.exit_code == 0
      assert result.stdout =~ "clamp-ok"
      assert result.output_limit_exceeded == false
      assert result.output_truncated == false
      assert result.killed == false
    end

    test "returns additive killed/output-limit metadata on normal completion", %{
      agent_context: context
    } do
      assert {:ok, result} =
               run_execute(%{command: "echo meta", sandbox: :none}, context)

      assert result.exit_code == 0
      assert result.timed_out == false
      assert result.killed == false
      assert result.output_limit_exceeded == false
      assert result.output_truncated == false
    end

    test "security regression: retains original command through prepared revalidation", %{
      agent_context: context
    } do
      # execute_prepared_authorized/4 re-prepares the command string and demands
      # exact equality with the caller-supplied prepared map. Reconstructing argv
      # via inspect/1 is not a faithful inverse of prepare_agent_command/2.
      # A backslash-bearing printf operand is the behavioral proof: inspect doubles
      # the backslash, re-prepare yields different args, and the old Actions.Shell
      # path failed closed with :invalid_prepared_shell_command after a successful
      # first prepare. Retaining the original command keeps the binding (same
      # contract as ShellHandler / ToolHandler).
      command = "printf %s a\\b"

      assert {:ok, prepared} = Arbor.Shell.prepare_agent_command(command, sandbox: :basic)
      assert prepared.command_name == "printf"
      assert prepared.args == ["%s", "a\\b"]
      assert prepared.command_name == prepared.executable_identity.name

      inspect_rebuilt =
        Enum.map_join([prepared.command_name | prepared.args], " ", &inspect/1)

      # inspect/1 is not a faithful inverse — re-prepare diverges on the backslash.
      assert inspect_rebuilt != command

      assert {:ok, inspect_prepared} =
               Arbor.Shell.prepare_agent_command(inspect_rebuilt, sandbox: :basic)

      assert inspect_prepared.args != prepared.args

      # Old Actions.Shell path: pass inspect-rebuilt command with the original
      # prepared map → exact reprepare equality fails closed.
      assert {:error, :invalid_prepared_shell_command} =
               Arbor.Shell.execute_prepared_authorized(
                 context.agent_id,
                 inspect_rebuilt,
                 prepared,
                 sandbox: :basic
               )

      # Wrong command string is rejected even with a valid prepared map.
      assert {:error, :invalid_prepared_shell_command} =
               Arbor.Shell.execute_prepared_authorized(
                 context.agent_id,
                 "printf %s other",
                 prepared,
                 sandbox: :basic
               )

      # Caller-forged prepared map for a different binding fails closed.
      assert {:ok, other_prepared} =
               Arbor.Shell.prepare_agent_command("printf %s other-binding", sandbox: :basic)

      assert {:error, :invalid_prepared_shell_command} =
               Arbor.Shell.execute_prepared_authorized(
                 context.agent_id,
                 command,
                 other_prepared,
                 sandbox: :basic
               )

      # Pin name must match command_name (multi-call hosts: basename(path) may differ).
      forged = %{
        prepared
        | executable_identity: %{prepared.executable_identity | name: "not-printf"}
      }

      assert {:error, :invalid_prepared_shell_command} =
               Arbor.Shell.execute_prepared_authorized(context.agent_id, command, forged,
                 sandbox: :basic,
                 cwd: context.test_cwd
               )

      # Original command + its prepared map remains the authorized execution path.
      assert {:ok, result} =
               Arbor.Shell.execute_prepared_authorized(context.agent_id, command, prepared,
                 sandbox: :basic,
                 cwd: context.test_cwd
               )

      assert result.exit_code == 0
      assert result.stdout == "a\\b"

      # Full action surface (including sandbox: :none) keeps original-command retention.
      assert {:ok, action_result} =
               run_execute(%{command: command, sandbox: :none}, context)

      assert action_result.exit_code == 0
      assert action_result.stdout == "a\\b"
    end
  end

  describe "authorize_command/3" do
    setup do
      {:ok, _} = Application.ensure_all_started(:arbor_capabilities)
      {:ok, _} = Application.ensure_all_started(:arbor_trust)

      if Process.whereis(Arbor.Trust.Store) == nil do
        start_supervised!(Arbor.Trust.Store)
      end

      prev = %{
        reflex: Application.get_env(:arbor_capabilities, :reflex_checking_enabled),
        signing: Application.get_env(:arbor_capabilities, :capability_signing_required),
        identity: Application.get_env(:arbor_capabilities, :strict_identity_mode),
        uri_registry: Application.get_env(:arbor_capabilities, :uri_registry_enforcement),
        escalation: Application.get_env(:arbor_capabilities, :consensus_escalation_enabled),
        trust_guard: Application.get_env(:arbor_trust, :approval_guard_enabled),
        trust_enforcer: Application.get_env(:arbor_trust, :policy_enforcer_enabled)
      }

      Application.put_env(:arbor_capabilities, :reflex_checking_enabled, false)
      Application.put_env(:arbor_capabilities, :capability_signing_required, false)
      Application.put_env(:arbor_capabilities, :strict_identity_mode, false)
      Application.put_env(:arbor_capabilities, :uri_registry_enforcement, false)
      Application.put_env(:arbor_capabilities, :consensus_escalation_enabled, false)
      Application.put_env(:arbor_trust, :approval_guard_enabled, true)
      Application.put_env(:arbor_trust, :policy_enforcer_enabled, true)

      on_exit(fn ->
        restore(:arbor_capabilities, :reflex_checking_enabled, prev.reflex)
        restore(:arbor_capabilities, :capability_signing_required, prev.signing)
        restore(:arbor_capabilities, :strict_identity_mode, prev.identity)
        restore(:arbor_capabilities, :uri_registry_enforcement, prev.uri_registry)
        restore(:arbor_capabilities, :consensus_escalation_enabled, prev.escalation)
        restore(:arbor_trust, :approval_guard_enabled, prev.trust_guard)
        restore(:arbor_trust, :policy_enforcer_enabled, prev.trust_enforcer)
      end)

      {:ok, identity} = Arbor.Security.generate_identity(name: "shell-approval-test")
      :ok = Arbor.Security.register_identity_fixture(identity)
      agent_id = identity.agent_id
      resource_uri = "arbor://shell/exec/grep"

      {:ok, profile} = Arbor.Contracts.Trust.Profile.new(agent_id)
      rules = Map.put(profile.rules, resource_uri, :auto)
      :ok = Arbor.Trust.Store.store_profile(%{profile | rules: rules})
      {:ok, _cap} = Arbor.Security.grant_fixture(principal: agent_id, resource: resource_uri)

      on_exit(fn ->
        if Process.whereis(Arbor.Security.CapabilityStore) do
          Arbor.Security.TestCapabilityMutation.revoke_all(agent_id)
        end

        if Process.whereis(Arbor.Trust.Store), do: Arbor.Trust.Store.delete_profile(agent_id)

        if Process.whereis(Arbor.Security.Identity.Registry) do
          Arbor.Security.deregister_identity_fixture(agent_id)
        end
      end)

      {:ok, agent_id: agent_id, resource_uri: resource_uri, private_key: identity.private_key}
    end

    test "forwards approved invocation context into trust authorization", %{
      agent_id: agent_id,
      resource_uri: resource_uri
    } do
      command = "grep needle README.md"

      assert {:error, :unauthorized} = Shell.authorize_command(agent_id, command)

      assert {:ok, :authorized} =
               Shell.authorize_command(agent_id, command,
                 approved_invocation:
                   issued_shell_receipt(
                     agent_id,
                     resource_uri,
                     %{command: command},
                     "irq_validation"
                   )
               )
    end

    # `:unauthorized` says that a refusal is recorded. Here only the question to a person is,
    # so a caller that cannot wait has to record its refusal by itself.
    test "security regression: a question to a person does not pass for a refusal", %{
      agent_id: agent_id
    } do
      for {key, value} <- [
            consensus_escalation_enabled: true,
            consensus_module: ApprovalRequests,
            use_interaction_router_for_approval: false
          ] do
        previous = Application.get_env(:arbor_capabilities, key)
        Application.put_env(:arbor_capabilities, key, value)
        on_exit(fn -> restore(:arbor_capabilities, key, previous) end)
      end

      marked = "arbor://shell/exec/cat"
      {:ok, profile} = Arbor.Trust.Store.get_profile(agent_id)
      rules = Map.put(profile.rules, marked, :auto)
      :ok = Arbor.Trust.Store.store_profile(%{profile | rules: rules})

      {:ok, _cap} =
        Arbor.Security.grant_fixture(
          principal: agent_id,
          resource: marked,
          constraints: %{requires_approval: true}
        )

      assert {:error, :approval_required} = Shell.authorize_command(agent_id, "cat README.md")
    end

    test "security regression: an approved shell digest cannot authorize a different command", %{
      agent_id: agent_id,
      resource_uri: resource_uri
    } do
      approved_command = "grep needle README.md"
      different_command = "grep secret README.md"
      approved_params = %{command: approved_command}
      {:ok, approved_digest} = Arbor.Security.ApprovalReceipts.argument_digest(approved_params)

      receipt =
        issued_shell_receipt(
          agent_id,
          resource_uri,
          approved_params,
          "irq_shell_command_binding"
        )

      # `:unauthorized` would say that Trust refused, and had recorded that.
      assert {:error, :invalid_shell_parameters} =
               Shell.authorize_command(agent_id, different_command,
                 approved_invocation: receipt,
                 params: approved_params,
                 argument_digest: approved_digest
               )

      assert {:ok, :authorized} =
               Shell.authorize_command(agent_id, approved_command,
                 approved_invocation: receipt,
                 params: approved_params,
                 argument_digest: approved_digest
               )
    end

    @tag skip: :os.type() != {:unix, :darwin}
    test "security regression: Execute does not re-auth after approved_invocation", %{
      agent_id: agent_id,
      private_key: private_key
    } do
      # Shell is always-locked: even an :auto trust rule + held capability still
      # requires a one-shot approved_invocation marker. Pre-fix, authorize_command
      # accepted the marker but Shell.Execute then called Shell.authorize_and_execute,
      # which re-ran Security.authorize without Trust.ApprovalGuard — re-asking or
      # denying and leaving coding validation stuck at
      # "pending approval after approval".
      echo_uri = "arbor://shell/exec/echo"
      {:ok, profile} = Arbor.Trust.Store.get_profile(agent_id)

      :ok =
        Arbor.Trust.Store.store_profile(%{
          profile
          | rules: Map.put(profile.rules, echo_uri, :auto)
        })

      {:ok, _cap} = Arbor.Security.grant_fixture(principal: agent_id, resource: echo_uri)

      if Process.whereis(Arbor.Trust.Manager) == nil do
        start_supervised!(
          {Arbor.Trust.Manager, circuit_breaker: false, decay: false, event_store: false}
        )
      end

      cwd = Process.get(:shell_test_cwd)

      {:ok, _} =
        Arbor.Security.grant_fixture(principal: agent_id, resource: "arbor://fs/read#{cwd}/**")

      {:ok, _} = Arbor.Trust.set_rule(agent_id, "arbor://fs/read#{cwd}", :auto)
      command = "echo shell-approval-ok"
      approved_params = %{command: command, sandbox: :none, cwd: cwd}

      # No marker → gated: either pending_approval (escalated IRQ) or unauthorized.
      # Must NOT auto-run, and must NOT return the old misleading "try again and
      # the user will be prompted" string for plain :unauthorized.
      case run_execute(%{command: command, sandbox: :none}, %{
             agent_id: agent_id,
             test_private_key: private_key
           }) do
        {:ok, :pending_approval, proposal_id} ->
          assert is_binary(proposal_id)

        {:error, msg} when is_binary(msg) ->
          refute msg =~ "will be submitted for user review"

        {:error, :unauthorized} ->
          :ok

        other ->
          flunk("expected gated shell without marker, got: #{inspect(other)}")
      end

      # With the exact approved-invocation marker, Execute must run without a
      # second Trust/Security re-auth that would re-ask.
      assert {:ok, result} =
               run_execute(approved_params, %{
                 agent_id: agent_id,
                 test_private_key: private_key,
                 approved_invocation:
                   issued_shell_receipt(
                     agent_id,
                     echo_uri,
                     approved_params,
                     "irq_shell_exec_regression"
                   )
               })

      assert result.exit_code == 0
      assert result.stdout =~ "shell-approval-ok"
    end

    test "security regression: Execute with agent context rejects compounds as unavailable", %{
      agent_id: agent_id,
      private_key: private_key
    } do
      # Agent-authorized compounds always fail closed with the CapShell
      # unavailable error — independent of compound_shell_enabled.
      sleep_uri = "arbor://shell/exec/sleep"
      touch_uri = "arbor://shell/exec/touch"
      {:ok, profile} = Arbor.Trust.Store.get_profile(agent_id)

      :ok =
        Arbor.Trust.Store.store_profile(%{
          profile
          | rules:
              profile.rules
              |> Map.put(sleep_uri, :auto)
              |> Map.put(touch_uri, :auto)
              |> Map.put("arbor://shell/exec/**", :auto)
        })

      {:ok, _cap} =
        Arbor.Security.grant_fixture(principal: agent_id, resource: "arbor://shell/exec/**")

      prev = Application.get_env(:arbor_shell, :compound_shell_enabled)
      Application.delete_env(:arbor_shell, :compound_shell_enabled)

      marker =
        Path.join(
          System.tmp_dir!(),
          "actions_capshell_closed_#{System.unique_integer([:positive])}"
        )

      File.rm(marker)

      try do
        assert {:error, {:compound_shell_unavailable, :security_boundary_incomplete}} =
                 run_execute(
                   %{command: "sleep 1; touch #{marker}", sandbox: :basic},
                   %{
                     agent_id: agent_id,
                     test_private_key: private_key,
                     approved_invocation: %{
                       request_id: "irq_capshell_closed_regression",
                       principal_id: agent_id,
                       resource_uri: "arbor://shell/exec/sleep",
                       decision: :approved
                     }
                   }
                 )

        Process.sleep(1_500)
        refute File.exists?(marker), "action must not route compound to unbounded CapShell"
      after
        File.rm(marker)

        if is_nil(prev),
          do: Application.delete_env(:arbor_shell, :compound_shell_enabled),
          else: Application.put_env(:arbor_shell, :compound_shell_enabled, prev)
      end
    end
  end

  describe "ExecuteScript" do
    @unavailable "Compound shell execution is unavailable (security boundary incomplete). Use individual non-compound commands; CapShell is intentionally fail-closed."

    test "is fail-closed unavailable (intentional security API break)" do
      script = """
      echo "line 1"
      echo "line 2"
      """

      assert Shell.ExecuteScript.run(%{script: script}, %{}) == {:error, @unavailable}

      assert Shell.ExecuteScript.run(%{script: "exit 42", sandbox: :none}, %{}) ==
               {:error, @unavailable}
    end

    test "does not create temporary script files" do
      before =
        System.tmp_dir!()
        |> File.ls!()
        |> Enum.filter(&String.starts_with?(&1, "arbor_script_"))

      assert Shell.ExecuteScript.run(%{script: "echo test"}, %{}) == {:error, @unavailable}

      after_files =
        System.tmp_dir!()
        |> File.ls!()
        |> Enum.filter(&String.starts_with?(&1, "arbor_script_"))

      assert after_files == before
    end

    test "validates action metadata" do
      assert Shell.ExecuteScript.name() == "shell_execute_script"
      assert Shell.ExecuteScript.description() =~ "script"
      assert "script" in Shell.ExecuteScript.tags()
    end

    test "generates tool schema" do
      tool = Shell.ExecuteScript.to_tool()
      assert is_map(tool)
      assert tool[:name] == "shell_execute_script"
    end
  end

  describe "Execute sandbox" do
    test "blocks dangerous commands", %{agent_context: context} do
      assert {:error, {:agent_executable_not_allowed, "rm"}} =
               run_execute(%{command: "rm -rf /", sandbox: :basic}, context)
    end

    test "strict sandbox restricts to allowlist", %{agent_context: context} do
      assert {:error, {:agent_executable_not_allowed, "curl"}} =
               run_execute(%{command: "curl http://example.com", sandbox: :strict}, context)
    end
  end

  defp restore(app, key, nil), do: Application.delete_env(app, key)
  defp restore(app, key, value), do: Application.put_env(app, key, value)
end
