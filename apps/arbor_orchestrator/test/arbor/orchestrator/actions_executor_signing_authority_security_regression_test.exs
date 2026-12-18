defmodule Arbor.Orchestrator.ActionsExecutorSigningAuthoritySecurityRegressionTest do
  use ExUnit.Case, async: false

  defmodule TraversalStruct do
    defstruct [:payload]
  end

  @moduletag :isolated_repo
  @moduletag :security_regression
  @task_timeout 15_000
  @trace_timeout 2_000

  alias Arbor.Contracts.Security.Identity
  alias Arbor.Orchestrator.ActionsExecutor
  alias Arbor.Security

  setup do
    ensure_authority_stack!()
    assert :ok = Arbor.Trust.TestSupport.Runtime.restore_runtime_fixture()
    {:ok, _} = Application.ensure_all_started(:arbor_shell)

    previous = %{
      identity_verification: Application.get_env(:arbor_capabilities, :identity_verification),
      capability_signing: Application.get_env(:arbor_capabilities, :capability_signing_required),
      strict_identity: Application.get_env(:arbor_capabilities, :strict_identity_mode),
      uri_registry: Application.get_env(:arbor_capabilities, :uri_registry_enforcement),
      reflex: Application.get_env(:arbor_capabilities, :reflex_checking_enabled),
      escalation: Application.get_env(:arbor_capabilities, :consensus_escalation_enabled),
      approval_guard: Application.get_env(:arbor_trust, :approval_guard_enabled),
      policy_enforcer: Application.get_env(:arbor_trust, :policy_enforcer_enabled)
    }

    Application.put_env(:arbor_capabilities, :identity_verification, true)
    Application.put_env(:arbor_capabilities, :capability_signing_required, false)
    Application.put_env(:arbor_capabilities, :strict_identity_mode, false)
    Application.put_env(:arbor_capabilities, :uri_registry_enforcement, false)
    Application.put_env(:arbor_capabilities, :reflex_checking_enabled, false)
    Application.put_env(:arbor_capabilities, :consensus_escalation_enabled, false)
    Application.put_env(:arbor_trust, :approval_guard_enabled, false)
    Application.put_env(:arbor_trust, :policy_enforcer_enabled, true)

    {:ok, identity} = Identity.generate(name: "actions-executor-authority")
    public_identity = Identity.public_only(identity)
    :ok = Security.register_identity_fixture(public_identity)
    :ok = Arbor.Security.TestSigningKeys.store(identity.agent_id, identity.private_key)

    tmp_root = Path.join(System.tmp_dir!(), "actions-authority-#{System.unique_integer()}")
    File.mkdir_p!(tmp_root)
    {:ok, root} = Arbor.Common.SafePath.resolve_real(tmp_root)

    assert {:ok, _shell_capability} =
             Security.grant_fixture(
               principal: identity.agent_id,
               resource: "arbor://shell/exec/**"
             )

    assert {:ok, _workdir_capability} =
             Security.grant_fixture(
               principal: identity.agent_id,
               resource: "arbor://fs/read#{root}/**"
             )

    assert {:ok, _profile} =
             Arbor.Trust.ensure_trust_profile(identity.agent_id,
               baseline: :block,
               rules: %{
                 "arbor://shell/exec/**" => :auto,
                 "arbor://fs/read/**" => :auto
               }
             )

    {:ok, proof} =
      Security.build_signing_authority_acquisition_proof(
        identity.agent_id,
        identity.private_key,
        purpose: :actions_executor_test,
        owner: self()
      )

    {:ok, authority} = Security.open_signing_authority(proof)

    on_exit(fn ->
      _ = Security.close_signing_authority(authority)
      _ = Arbor.Orchestrator.TestCapabilities.revoke_all(identity.agent_id)
      _ = Arbor.Trust.delete_trust_profile(identity.agent_id)

      _ = Arbor.Security.TestSigningKeys.delete(identity.agent_id)
      _ = Security.deregister_identity_fixture(identity.agent_id)
      File.rm_rf(root)
      restore_env(:arbor_capabilities, :identity_verification, previous.identity_verification)
      restore_env(:arbor_capabilities, :capability_signing_required, previous.capability_signing)
      restore_env(:arbor_capabilities, :strict_identity_mode, previous.strict_identity)
      restore_env(:arbor_capabilities, :uri_registry_enforcement, previous.uri_registry)
      restore_env(:arbor_capabilities, :reflex_checking_enabled, previous.reflex)
      restore_env(:arbor_capabilities, :consensus_escalation_enabled, previous.escalation)
      restore_env(:arbor_trust, :approval_guard_enabled, previous.approval_guard)
      restore_env(:arbor_trust, :policy_enforcer_enabled, previous.policy_enforcer)
    end)

    %{
      agent_id: identity.agent_id,
      private_key: identity.private_key,
      authority: authority,
      root: root
    }
  end

  test "security regression: authority signs the canonical shell resource", ctx do
    assert {:ok, output} =
             ActionsExecutor.execute(
               "shell.execute",
               %{"command" => "echo authority-signed"},
               ctx.root,
               agent_id: ctx.agent_id,
               signing_authority: ctx.authority
             )

    assert output =~ "authority-signed"
  end

  test "security regression: session-signed JIT grant reaches an action without agent mutation authority",
       ctx do
    :ok = Arbor.Orchestrator.TestCapabilities.revoke_all(ctx.agent_id)

    {:ok, _profile} =
      Arbor.Trust.ensure_trust_profile(ctx.agent_id,
        baseline: :block,
        rules: %{
          "arbor://shell/exec/**" => :auto,
          "arbor://fs/read/**" => :auto
        }
      )

    %{principal_id: owner_id, required_capability: required_capability} =
      Arbor.Trust.capability_grant_owner_status()

    assert is_binary(owner_id)

    assert {:ok, owner_capability} =
             Security.grant_fixture(
               principal: owner_id,
               resource: required_capability,
               delegation_depth: 0
             )

    on_exit(fn ->
      _ = Security.revoke_fixture(owner_capability.id)
      _ = restart_grant_owner!()
    end)

    assert %{state: :ready} = restart_grant_owner!()
    assert {:ok, capabilities_before} = Security.list_capabilities(ctx.agent_id)
    assert capabilities_before == []

    session_id = "jit-action-#{System.unique_integer([:positive])}"
    path = Path.join(ctx.root, "session-jit.txt")
    File.write!(path, "session-jit-authorized")

    assert {:ok, output} =
             ActionsExecutor.execute(
               "file.read",
               %{"path" => path},
               ctx.root,
               agent_id: ctx.agent_id,
               session_id: session_id,
               signing_authority: ctx.authority
             )

    assert output =~ "session-jit-authorized"
    assert {:ok, capabilities_after} = Security.list_capabilities(ctx.agent_id)

    assert Enum.any?(capabilities_after, fn capability ->
             capability.session_id == session_id and
               String.starts_with?(capability.resource_uri, "arbor://fs/read/") and
               capability.metadata[:source] == :trust_policy_enforcer
           end)
  end

  test "security regression: authority plus signer key is rejected by presence", ctx do
    legacy_signer = fn resource ->
      send(self(), :legacy_signer_called)
      Security.make_signer(ctx.agent_id, ctx.private_key).(resource)
    end

    assert {:error, message} =
             ActionsExecutor.execute(
               "shell.execute",
               %{"command" => "echo must-not-run"},
               ctx.root,
               agent_id: ctx.agent_id,
               signer: legacy_signer,
               signing_authority: nil
             )

    assert message =~ "mixed_signing_credentials"
    refute_received :legacy_signer_called
  end

  test "security regression: authority rejects nil legacy credential keys", ctx do
    for legacy <- [[signer: nil], [signed_request: nil]] do
      assert {:error, message} =
               ActionsExecutor.execute(
                 "shell.execute",
                 %{"command" => "echo must-not-run"},
                 ctx.root,
                 [agent_id: ctx.agent_id, signing_authority: ctx.authority] ++ legacy
               )

      assert message =~ "mixed_signing_credentials"
    end
  end

  test "security regression: authority rejects recursively hidden caller credentials", ctx do
    marker = Path.join(ctx.root, "must-not-run")

    hidden_credentials = [
      %{"review_context" => %{"signed_request" => %{token: "caller"}}},
      %{metadata: [auth_context: %{signer: fn _ -> {:error, :caller} end}]},
      %{"payload" => %{"identityPrivateKey" => "caller-key"}},
      %{nested: [[authorizer: fn _, _ -> :ok end]]},
      %{"request" => %{"bearer-token" => "caller-token"}},
      {:wrapper, {:signer, fn _ -> {:error, :caller} end}},
      %{{:metadata, {:signed_request, :token}} => "caller"},
      %TraversalStruct{payload: %{access_token: "caller-token"}}
    ]

    for hidden <- hidden_credentials do
      assert {:error, message} =
               ActionsExecutor.execute(
                 "shell.execute",
                 %{"command" => "touch #{marker}", "input" => hidden},
                 ctx.root,
                 agent_id: ctx.agent_id,
                 signing_authority: ctx.authority
               )

      assert message =~ "caller_supplied_signing_credentials"
      refute File.exists?(marker)
    end

    assert {:error, message} =
             ActionsExecutor.execute(
               "shell.execute",
               %{"command" => "touch #{marker}"},
               ctx.root,
               agent_id: ctx.agent_id,
               signing_authority: ctx.authority,
               metadata: %{request: [signing_authority: :caller_controlled]}
             )

    assert message =~ "caller_supplied_signing_credentials"
    refute File.exists?(marker)
  end

  test "security regression: ordinary structs traverse without crashing", ctx do
    assert {:error, message} =
             ActionsExecutor.execute(
               "unknown.action",
               %{"input" => %URI{scheme: "https", host: "example.test", path: "/safe"}},
               ctx.root,
               agent_id: ctx.agent_id,
               signing_authority: ctx.authority
             )

    assert message == "Unknown action: unknown.action"
  end

  test "security regression: ordinary scalar values matching credential names remain values",
       ctx do
    assert {:error, message} =
             ActionsExecutor.execute(
               "unknown.action",
               %{"input" => {:wrapper, ["signer", :signed_request]}},
               ctx.root,
               agent_id: ctx.agent_id,
               signing_authority: ctx.authority
             )

    assert message == "Unknown action: unknown.action"
  end

  test "security regression: authority is absent from action context", ctx do
    :erlang.trace_pattern({Arbor.Actions, :authorize_and_execute, 4}, true, [])

    tracer = self()

    assert {:ok, _output} =
             Task.async(fn ->
               :erlang.trace(self(), true, [:call, {:tracer, tracer}])

               ActionsExecutor.execute(
                 "shell.execute",
                 %{"command" => "echo context-check"},
                 ctx.root,
                 agent_id: ctx.agent_id,
                 signing_authority: ctx.authority
               )
             end)
             |> Task.await(@task_timeout)

    assert_receive {:trace, _pid, :call,
                    {Arbor.Actions, :authorize_and_execute,
                     [_agent_id, Arbor.Actions.Shell.Execute, _params, context]}},
                   @trace_timeout

    refute Map.has_key?(context, :signing_authority)

    case Map.get(context, :nested_engine_opts) do
      nil -> :ok
      nested -> refute Keyword.has_key?(nested, :signing_authority)
    end

    :erlang.trace_pattern({Arbor.Actions, :authorize_and_execute, 4}, false, [])
  end

  test "security regression: trusted nested action gets a boundary without the bearer", ctx do
    :erlang.trace_pattern({Arbor.Actions, :authorize_and_execute, 4}, true, [])

    on_exit(fn ->
      :erlang.trace_pattern({Arbor.Actions, :authorize_and_execute, 4}, false, [])
    end)

    tracer = self()

    task =
      Task.async(fn ->
        :erlang.trace(self(), true, [:call, {:tracer, tracer}])

        ActionsExecutor.execute(
          "council_review_change",
          %{"diff" => "", "branch" => "review-boundary"},
          ctx.root,
          agent_id: ctx.agent_id,
          signing_authority: ctx.authority,
          max_depth: 3
        )
      end)

    assert_receive {:trace, _pid, :call,
                    {Arbor.Actions, :authorize_and_execute,
                     [_agent_id, Arbor.Actions.Council.ReviewChange, _params, context]}},
                   @trace_timeout

    nested = context.nested_engine_opts
    refute Keyword.has_key?(nested, :signing_authority)
    signer = Keyword.fetch!(nested, :signer)
    authorizer = Keyword.fetch!(nested, :authorizer)
    assert is_function(signer, 1)
    assert is_function(authorizer, 2)

    _result = Task.await(task, @task_timeout)

    assert {:error, :signing_boundary_unavailable} = signer.("arbor://shell/exec/retained")

    assert {:error, :signing_boundary_unavailable} =
             authorizer.(ctx.agent_id, :execute)
  end

  test "security regression: reviewed validation receives the ephemeral signing boundary", ctx do
    :erlang.trace_pattern({Arbor.Actions, :authorize_and_execute, 4}, true, [])

    on_exit(fn ->
      :erlang.trace_pattern({Arbor.Actions, :authorize_and_execute, 4}, false, [])
    end)

    tracer = self()

    task =
      Task.async(fn ->
        :erlang.trace(self(), true, [:call, {:tracer, tracer}])

        ActionsExecutor.execute(
          "coding_reviewed_validation",
          %{
            "pinned_action" => "mix_compile",
            "pinned_profile_id" => "invalid_test_profile",
            "pinned_params_json" => "{}"
          },
          ctx.root,
          agent_id: ctx.agent_id,
          signing_authority: ctx.authority,
          max_depth: 3
        )
      end)

    assert_receive {:trace, _pid, :call,
                    {Arbor.Actions, :authorize_and_execute,
                     [
                       _agent_id,
                       Arbor.Actions.Coding.ReviewedValidation,
                       _params,
                       context
                     ]}},
                   @trace_timeout

    nested = context.nested_engine_opts
    refute Keyword.has_key?(nested, :signing_authority)
    signer = Keyword.fetch!(nested, :signer)
    authorizer = Keyword.fetch!(nested, :authorizer)
    assert is_function(signer, 1)
    assert is_function(authorizer, 2)

    _result = Task.await(task, @task_timeout)

    assert {:error, :signing_boundary_unavailable} = signer.("arbor://action/mix/compile")

    assert {:error, :signing_boundary_unavailable} =
             authorizer.(ctx.agent_id, :execute)
  end

  test "security regression: generic actions never receive authority-derived closures", ctx do
    :erlang.trace_pattern({Arbor.Actions, :authorize_and_execute, 4}, true, [])

    on_exit(fn ->
      :erlang.trace_pattern({Arbor.Actions, :authorize_and_execute, 4}, false, [])
    end)

    tracer = self()

    assert {:ok, _output} =
             Task.async(fn ->
               :erlang.trace(self(), true, [:call, {:tracer, tracer}])

               ActionsExecutor.execute(
                 "shell.execute",
                 %{"command" => "echo generic-boundary-check"},
                 ctx.root,
                 agent_id: ctx.agent_id,
                 signing_authority: ctx.authority,
                 max_depth: 3
               )
             end)
             |> Task.await(@task_timeout)

    assert_receive {:trace, _pid, :call,
                    {Arbor.Actions, :authorize_and_execute,
                     [_agent_id, Arbor.Actions.Shell.Execute, _params, context]}},
                   @trace_timeout

    nested = context.nested_engine_opts
    refute Keyword.has_key?(nested, :signer)
    refute Keyword.has_key?(nested, :authorizer)
  end

  defp restart_grant_owner! do
    Arbor.Trust.TestSupport.Runtime.restart_capability_grant_owner_fixture()
  end

  defp restore_env(app, key, nil), do: Application.delete_env(app, key)
  defp restore_env(app, key, value), do: Application.put_env(app, key, value)

  # Canonical bootstrap: it freezes the authority root and starts the whole
  # topology in the required order, instead of a hand-copied subset that can
  # drift from it. Idempotent, so it also restores children a test stopped.
  defp ensure_authority_stack! do
    :ok = Arbor.Security.TestBootstrap.start!()
  end
end
