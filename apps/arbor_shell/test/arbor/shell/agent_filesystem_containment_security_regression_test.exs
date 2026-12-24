defmodule Arbor.Shell.AgentFilesystemContainmentSecurityRegressionTest do
  use ExUnit.Case, async: false
  @moduletag :integration

  alias Arbor.Common.SafePath
  alias Arbor.Security
  alias Arbor.Shell

  # Only the lower app's test adapter omits Trust; production Actions owns it.
  defmodule Authorizer do
    def authorize_command(agent, _command, opts) do
      Security.authorize(
        agent,
        "arbor://shell/exec/#{opts[:prepared_command].command_name}",
        :execute,
        verify_identity: false
      )
    end

    def authorize_filesystem(agent, uri, operation, _capability_id, _opts) do
      Security.authorize(agent, uri, operation, verify_identity: false)
    end
  end

  defmodule Log do
    @behaviour Arbor.Security.Contracts.EventLogAdapter

    @impl true
    def persist_security_event(type, data) do
      send(:persistent_term.get(__MODULE__), {:stored, type, data})
      :ok
    end

    @impl true
    def read_security_events(_opts), do: {:ok, []}
  end

  setup do
    :ok = Security.TestBootstrap.start!()
    old = Application.get_env(:arbor_shell, :agent_authorizer)
    Application.put_env(:arbor_shell, :agent_authorizer, Authorizer)

    root =
      Path.join(
        System.tmp_dir!(),
        "arbor_agent_fs_" <> Base.encode16(:crypto.strong_rand_bytes(12))
      )

    :ok = File.mkdir(root)
    {:ok, root} = SafePath.resolve_real(root)
    cwd = Path.join(root, "work")
    :ok = File.mkdir(cwd)
    File.write!(Path.join(cwd, "input"), "permitted-data")
    File.write!(Path.join(root, "outside"), "outside-data")
    {:ok, identity} = Security.generate_identity(name: "synthetic-shell-containment")
    :ok = Security.register_identity_fixture(identity)

    {:ok, _} =
      Security.grant_fixture(principal: identity.agent_id, resource: "arbor://shell/exec/**")

    on_exit(fn ->
      Application.put_env(:arbor_shell, :agent_authorizer, old)
      {:ok, caps} = Security.list_capabilities(identity.agent_id)
      for cap <- caps, do: Security.revoke_fixture(cap.id)
      Security.deregister_identity_fixture(identity.agent_id)
      File.rm_rf!(root)
    end)

    %{agent: identity.agent_id, root: root, cwd: cwd}
  end

  test "security regression: a command capability alone grants no filesystem access", c do
    result = Shell.authorize_and_execute(c.agent, "cat input", cwd: c.cwd)
    assert {:error, _} = result
  end

  test "security regression: a directory that an agent may not use is recorded", c do
    protected = Path.join(c.root, ".aws")
    :ok = File.mkdir(protected)

    {:ok, _} =
      Security.grant_fixture(principal: c.agent, resource: "arbor://fs/read#{protected}/**")

    log = Application.fetch_env(:arbor_capabilities, :event_log_adapter)
    :persistent_term.put(Log, self())
    Application.put_env(:arbor_capabilities, :event_log_adapter, Log)

    on_exit(fn ->
      case log do
        {:ok, adapter} -> Application.put_env(:arbor_capabilities, :event_log_adapter, adapter)
        :error -> Application.delete_env(:arbor_capabilities, :event_log_adapter)
      end
    end)

    # The platform is refused before anything about the agent is looked at.
    if :os.type() == {:unix, :darwin} do
      for {cwd, reason} <- [
            {c.cwd, :agent_filesystem_unauthorized},
            {protected, :agent_filesystem_protected}
          ] do
        assert {:error, ^reason} = Shell.authorize_and_execute(c.agent, "cat input", cwd: cwd)
        assert_received {:stored, :authorization_denied, refused}
        assert refused.principal_id == c.agent
        assert refused.resource_uri == "arbor://fs/read" <> cwd
        assert refused.reason == inspect(reason)
        refute_received {:stored, :authorization_denied, _data}
      end
    end
  end

  test "security regression: sync async and streaming refuse unqualified platforms or deny outside reads",
       c do
    grant(c, :read)

    for mode <- [:sync, :async, :stream] do
      result = run(mode, c, "cat #{c.root}/outside")

      case :os.type() do
        {:unix, :darwin} ->
          assert {:ok, output, exit_code} = result
          assert exit_code != 0
          refute output =~ "outside-data"

        _ ->
          assert {:error, {:agent_containment_unavailable, :platform_not_qualified}} = result
      end
    end
  end

  test "permitted read and write are real public effects on qualified macOS", c do
    grant(c, :read)
    grant(c, :write)

    if :os.type() == {:unix, :darwin} do
      for mode <- [:sync, :async, :stream] do
        assert {:ok, "permitted-data", 0} = run(mode, c, "cat input")
        assert {:ok, _, 0} = run(mode, c, "touch output_#{mode}")
        assert File.regular?(Path.join(c.cwd, "output_#{mode}"))
      end
    else
      assert {:error, {:agent_containment_unavailable, :platform_not_qualified}} =
               Shell.authorize_and_execute(c.agent, "touch output", cwd: c.cwd)

      refute File.exists?(Path.join(c.cwd, "output"))
    end
  end

  test "security regression: write needs a distinct current filesystem grant", c do
    grant(c, :read)
    assert {:error, _} = Shell.authorize_and_execute(c.agent, "touch output", cwd: c.cwd)
    refute File.exists?(Path.join(c.cwd, "output"))
  end

  test "security regression: revoked read grant cannot be reused", c do
    cap = grant(c, :read)
    assert :ok = Security.revoke_fixture(cap.id)
    assert {:error, _} = Shell.authorize_and_execute(c.agent, "cat input", cwd: c.cwd)
  end

  test "security regression: global grants and caller supplied allow paths do not widen scope",
       c do
    {:ok, _} = Security.grant_fixture(principal: c.agent, resource: "arbor://fs/**")

    assert {:error, _} =
             Shell.authorize_and_execute(c.agent, "cat input",
               cwd: c.cwd,
               allowed_paths: [c.root],
               agent_containment: %{cwd: c.root, write: true},
               sandbox: :none
             )
  end

  test "security regression: protected credentials and symlink escapes remain unreadable", c do
    grant(c, :read)
    :ok = File.mkdir(Path.join(c.cwd, ".ssh"))
    File.write!(Path.join(c.cwd, ".ssh/id_ed25519"), "synthetic-key")
    :ok = File.ln_s(Path.join(c.root, "outside"), Path.join(c.cwd, "escape"))

    for target <- [".ssh/id_ed25519", ".SSH/ID_ED25519", ".ßh/id_ed25519", "escape"] do
      result = run(:sync, c, "cat #{target}")

      if :os.type() == {:unix, :darwin} do
        assert {:ok, output, code} = result
        assert code != 0
        refute output =~ "synthetic-key"
        refute output =~ "outside-data"
      else
        assert {:error, {:agent_containment_unavailable, :platform_not_qualified}} = result
      end
    end
  end

  test "security regression: anonymous prepared execution cannot bypass containment", c do
    {:ok, prepared} = Shell.prepare_agent_command("cat input", cwd: c.cwd)

    assert {:error, :agent_authority_required} =
             Shell.execute_prepared_authorized("cat input", prepared, cwd: c.cwd)
  end

  test "security regression: another directory grant and unsupported wildcard shapes cannot authorize cwd",
       c do
    for uri <- ["arbor://fs/read#{c.root}/outside/**", "arbor://fs/read#{c.cwd}/*"] do
      {:ok, _} = Security.grant_fixture(principal: c.agent, resource: uri)
    end

    assert {:error, _} = Shell.authorize_and_execute(c.agent, "cat input", cwd: c.cwd)
  end

  test "security regression: cwd must be explicit canonical and may not be a protected directory",
       c do
    grant(c, :read)

    for opts <- [[], [cwd: c.cwd <> "/.."], [cwd: "/"]] do
      assert {:error, _} = Shell.authorize_and_execute(c.agent, "cat input", opts)
    end
  end

  # The names are created as they are spelled, so this holds on every volume.
  test "security regression: a protected directory is refused in other letter case", c do
    grant(c, :read)

    for name <- [".aws", ".SSH", ".Kube", "Library/Keychains", "LIBRARY/KEYCHAINS2/../keychains"] do
      directory = Path.expand(Path.join(c.cwd, name))
      File.mkdir_p!(directory)
      File.write!(Path.join(directory, "input"), "synthetic")

      expected =
        if :os.type() == {:unix, :darwin},
          do: {:error, :agent_filesystem_protected},
          else: {:error, {:agent_containment_unavailable, :platform_not_qualified}}

      assert {name, expected} ==
               {name, Shell.authorize_and_execute(c.agent, "cat input", cwd: directory)}
    end
  end

  @tag :qualification_identity
  test "qualification identity binds the native bytes and loaded enforcement modules", c do
    assert {:ok, first} = Shell.agent_execution_identity()
    assert {:ok, ^first} = Shell.agent_execution_identity()
    assert {:ok, encoded} = Jason.encode(first)
    refute encoded =~ c.root
    assert first["schema_version"] == 1
    assert first["supported"] == (:os.type() == {:unix, :darwin})

    launcher =
      :arbor_shell |> :code.priv_dir() |> to_string() |> Path.join("arbor_shell_launcher")

    assert first["launcher"]["sha256"] ==
             Base.encode16(:crypto.hash(:sha256, File.read!(launcher)), case: :lower)

    assert first["loaded_modules"]["Elixir.Arbor.Shell"] ==
             Base.encode16(Shell.module_info(:md5), case: :lower)
  end

  @tag :qualification_identity
  test "qualification identity fails closed when its authorizer is unavailable" do
    Application.delete_env(:arbor_shell, :agent_authorizer)
    assert {:error, :agent_execution_identity_unavailable} = Shell.agent_execution_identity()
  end

  test "agent environment remains cleared in every mode despite caller overrides", c do
    grant(c, :read)
    key = "ARBOR_SYNTHETIC_" <> Base.encode16(:crypto.strong_rand_bytes(8))
    System.put_env(key, "synthetic-ambient")

    try do
      for mode <- [:sync, :async, :stream] do
        if :os.type() == {:unix, :darwin} do
          assert {:ok, "", code} = run(mode, c, "printenv #{key}")
          assert code != 0
        else
          assert {:error, {:agent_containment_unavailable, :platform_not_qualified}} =
                   run(mode, c, "printenv #{key}")
        end
      end
    after
      System.delete_env(key)
    end
  end

  test "explicit trusted host execution remains separate", c do
    assert {:ok, %{stdout: "outside-data", exit_code: 0}} =
             Shell.execute_direct("cat", [Path.join(c.root, "outside")],
               cwd: c.cwd,
               sandbox: :none
             )
  end

  defp grant(c, operation) do
    {:ok, cap} =
      Security.grant_fixture(
        principal: c.agent,
        resource: "arbor://fs/#{operation}#{c.cwd}/**"
      )

    cap
  end

  defp run(:sync, c, command) do
    case Shell.authorize_and_execute(c.agent, command,
           cwd: c.cwd,
           timeout: 5_000,
           clear_env: false,
           sandbox: :none
         ) do
      {:ok, r} -> {:ok, r.stdout, r.exit_code}
      other -> other
    end
  end

  defp run(:async, c, command) do
    with {:ok, id} <-
           Shell.authorize_and_execute_async(c.agent, command,
             cwd: c.cwd,
             timeout: 5_000,
             clear_env: false,
             sandbox: :none
           ),
         {:ok, r} <- Shell.get_result(id, wait: true, timeout: 7_000),
         do: {:ok, r.stdout, r.exit_code}
  end

  defp run(:stream, c, command) do
    case Shell.authorize_and_execute_streaming(c.agent, command,
           cwd: c.cwd,
           timeout: 5_000,
           stream_to: self(),
           clear_env: false,
           sandbox: :none
         ) do
      {:ok, id} ->
        assert_receive {:port_exit, ^id, code, output}, 7_000
        {:ok, output, code}

      other ->
        other
    end
  end
end
