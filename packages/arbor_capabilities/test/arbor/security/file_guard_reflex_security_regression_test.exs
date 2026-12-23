defmodule Arbor.Security.FileGuardReflexSecurityRegressionTest do
  @moduledoc """
  Security regression: `Arbor.Security.FileGuard` must refuse the paths that a
  blocking reflex protects.

  Only `Arbor.Security.authorize/4` ran the reflexes. Comms attachments and the
  file callbacks of an ACP session ask FileGuard directly, so an agent with a
  grant for the home directory could still mail `~/.aws/credentials`, and an
  external coding agent could read or write it.

  `$HOME` points at a private directory with synthetic files.
  """

  use ExUnit.Case, async: false

  @moduletag :fast
  @moduletag security: :regression
  @moduletag spec: "SSEC-015"

  alias Arbor.Contracts.Security.Reflex
  alias Arbor.Security
  alias Arbor.Security.FileGuard
  alias Arbor.Security.Reflex.Registry

  @operations [:read, :write]

  # {reflex id, path below the home directory}: a file and a directory from
  # `Arbor.Common.HomeCredentialPaths`, and a reflex that is not in that list.
  @credentials [
    {"aws_credentials", ".aws/credentials"},
    {"gcloud_config", ".config/gcloud/credentials.db"},
    {"ssh_private_keys", ".ssh/id_ed25519"}
  ]

  setup do
    previous_reflexes = Application.get_env(:arbor_capabilities, :reflex_checking_enabled, true)
    previous_home = System.get_env("HOME")

    home =
      Path.join(System.tmp_dir!(), "file_guard_reflexes_#{System.unique_integer([:positive])}")

    for {_id, relative} <- [{nil, "notes.txt"} | @credentials] do
      path = Path.join(home, relative)
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, "synthetic")
    end

    on_exit(fn ->
      Application.put_env(:arbor_capabilities, :reflex_checking_enabled, previous_reflexes)
      if previous_home, do: System.put_env("HOME", previous_home), else: System.delete_env("HOME")
      File.rm_rf!(home)
    end)

    Application.put_env(:arbor_capabilities, :reflex_checking_enabled, true)
    System.put_env("HOME", home)

    agent_id = "agent_file_guard_reflexes_#{System.unique_integer([:positive])}"
    grant(agent_id, home <> "/**")

    {:ok, agent_id: agent_id, home: home}
  end

  describe "a grant for the home directory" do
    test "security regression: does not reach a credential file by its path",
         %{agent_id: agent_id, home: home} do
      assert_allowed(agent_id, Path.join(home, "notes.txt"))

      assert_refused(agent_id, for({id, path} <- @credentials, do: {id, Path.join(home, path)}))
    end

    test "security regression: does not reach a credential file through a symlink",
         %{agent_id: agent_id, home: home} do
      File.ln_s!(Path.join(home, "notes.txt"), Path.join(home, "to_notes"))
      assert_allowed(agent_id, Path.join(home, "to_notes"))

      links =
        for {id, path} <- @credentials do
          link = Path.join(home, "to_#{id}")
          File.ln_s!(Path.join(home, path), link)
          {id, link}
        end

      assert_refused(agent_id, links)
    end

    # A scoped grant resolves a relative request against its own root, so the
    # path FileGuard returns is not the one the request appears to name.
    test "security regression: does not reach a credential file by a path relative to the grant",
         %{agent_id: agent_id} do
      assert_allowed(agent_id, "notes.txt")
      assert_refused(agent_id, @credentials)
    end
  end

  test "security regression: a grant for every path does not reach a credential file", %{
    home: home
  } do
    agent_id = "agent_file_guard_reflexes_wildcard_#{System.unique_integer([:positive])}"
    {:ok, capability} = Security.grant_fixture(principal: agent_id, resource: "arbor://fs/**")
    on_exit(fn -> Security.revoke_fixture(capability.id) end)

    assert_allowed(agent_id, Path.join(home, "notes.txt"))

    for home <- [home, "~"] do
      assert_refused(agent_id, for({id, path} <- @credentials, do: {id, Path.join(home, path)}))
    end
  end

  # `Security.authorize/4` answers in the same order.
  test "security regression: a credential file is refused before a grant is looked for",
       %{home: home} do
    agent_id = "agent_file_guard_reflexes_no_grant_#{System.unique_integer([:positive])}"

    assert {:error, :no_capability} =
             FileGuard.authorize(agent_id, Path.join(home, "notes.txt"), :read)

    assert_refused(agent_id, for({id, path} <- @credentials, do: {id, Path.join(home, path)}))
  end

  test "security regression: a reflex that fails refuses the path",
       %{agent_id: agent_id, home: home} do
    path = Path.join(home, "notes.txt")

    for failure <- [
          fn -> raise "failure" end,
          fn -> throw(:failure) end,
          fn -> exit(:failure) end
        ] do
      reflex = Reflex.custom("fails", fn _context -> failure.() end, response: :block)
      :ok = Registry.register_fixture(:fails, reflex, force: true)
      on_exit(fn -> Registry.unregister_fixture(:fails) end)

      for operation <- @operations do
        assert {:error, {:reflex_check_failed, :exception}} =
                 FileGuard.authorize(agent_id, path, operation)

        refute FileGuard.can?(agent_id, path, operation)
      end
    end
  end

  test "a reflex that only warns does not refuse", %{agent_id: agent_id, home: home} do
    for relative <- [".git-credentials", "project/.env"] do
      path = Path.join(home, relative)

      assert {:warned, [_warning]} = Security.Reflex.check(%{path: path})
      assert_allowed(agent_id, path)
    end
  end

  test "nothing is refused while reflex checking is off", %{agent_id: agent_id, home: home} do
    Application.put_env(:arbor_capabilities, :reflex_checking_enabled, false)

    for {_id, relative} <- @credentials do
      assert_allowed(agent_id, Path.join(home, relative))
    end
  end

  test "a check records nothing", %{agent_id: agent_id, home: home} do
    test_pid = self()
    handler = "file-guard-reflexes-#{System.unique_integer([:positive])}"

    events =
      for event <- [:reflex_triggered, :reflex_warning, :reflex_logged, :authorization_denied],
          do: [:arbor, :security, event]

    :ok =
      :telemetry.attach_many(
        handler,
        events,
        fn [_, _, event], _measurements, _metadata, _config ->
          send(test_pid, {:event, event})
        end,
        nil
      )

    logging = Reflex.custom("logs", fn _context -> true end, response: :log)
    :ok = Registry.register_fixture(:logs, logging)

    on_exit(fn ->
      :telemetry.detach(handler)
      Registry.unregister_fixture(:logs)
    end)

    [blocked, warned, ordinary] =
      Enum.map([".aws/credentials", ".git-credentials", "notes.txt"], &Path.join(home, &1))

    refute FileGuard.can?(agent_id, blocked, :read)
    assert FileGuard.can?(agent_id, warned, :read)
    assert FileGuard.can?(agent_id, ordinary, :read)
    refute_received {:event, _event}

    # The same three requests through the facade are recorded.
    for path <- [blocked, warned, ordinary] do
      Security.authorize(agent_id, FileGuard.resource_uri(:read, path), :read,
        verify_identity: false
      )
    end

    for event <- [:reflex_triggered, :reflex_warning, :reflex_logged, :authorization_denied] do
      assert_received {:event, ^event}
    end
  end

  # A search authorizes its directory once and then decides file by file.
  describe "allows?/3" do
    setup %{home: home} do
      agent_id = "agent_file_guard_allows_#{System.unique_integer([:positive])}"

      {:ok, capability} =
        Security.grant_fixture(
          principal: agent_id,
          resource: FileGuard.resource_uri(:read, home <> "/**"),
          constraints: %{patterns: ["*"], exclude: ["*.secret"], max_depth: 2},
          max_uses: 1
        )

      on_exit(fn -> Security.revoke_fixture(capability.id) end)

      {:ok, ^home, ^capability} = FileGuard.authorize_with_capability(agent_id, home, :read)
      {:ok, agent_id: agent_id, capability: capability}
    end

    test "agrees with can?/3, and still answers once the grant is used up",
         %{agent_id: agent_id, capability: capability, home: home} do
      sibling = home <> "_sibling"
      on_exit(fn -> File.rm_rf!(sibling) end)

      for path <- [home <> "/a/b/deep.txt", home <> "/top.secret", sibling <> "/notes.txt"] do
        File.mkdir_p!(Path.dirname(path))
        File.write!(path, "synthetic")
      end

      File.ln_s!(sibling <> "/notes.txt", home <> "/to_sibling")
      File.ln_s!(home <> "/.aws/credentials", home <> "/to_credentials")

      table = [
        {home <> "/notes.txt", :read, true},
        {home <> "/a/missing.txt", :read, true},
        {"notes.txt", :read, true},
        {home, :read, true},
        {home <> "/notes.txt", :write, false},
        {home <> "/to_sibling", :read, false},
        {home <> "/../" <> Path.basename(sibling) <> "/notes.txt", :read, false},
        {sibling <> "/notes.txt", :read, false},
        {home <> "/top.secret", :read, false},
        {home <> "/a/b/deep.txt", :read, false},
        {home <> "/.aws/credentials", :read, false},
        {".aws/credentials", :read, false},
        {home <> "/to_credentials", :read, false}
      ]

      for {path, operation, expected} <- table do
        assert {path, operation, expected, expected} ==
                 {path, operation, FileGuard.can?(agent_id, path, operation),
                  FileGuard.allows?(capability, path, operation)}
      end

      assert {:ok, :authorized} =
               Security.authorize(agent_id, "arbor://fs/read", :read,
                 file_path: home,
                 verify_identity: false
               )

      for {path, operation, expected} <- table do
        refute FileGuard.can?(agent_id, path, operation)

        assert {path, operation, expected} ==
                 {path, operation, FileGuard.allows?(capability, path, operation)}
      end
    end

    test "is false outside the capability's validity, and for malformed input",
         %{capability: capability, home: home} do
      path = home <> "/notes.txt"
      assert FileGuard.allows?(capability, path, :read)

      day = 24 * 60 * 60

      for change <- [
            %{resource_uri: "arbor://shell/exec/**"},
            %{resource_uri: nil},
            %{expires_at: DateTime.add(DateTime.utc_now(), -day)},
            %{expires_at: "tomorrow"},
            %{not_before: DateTime.add(DateTime.utc_now(), day)},
            %{constraints: nil}
          ] do
        assert {change, false} ==
                 {change, FileGuard.allows?(struct!(capability, change), path, :read)}
      end

      for {capability, path, operation} <- [
            {nil, path, :read},
            {Map.from_struct(capability), path, :read},
            {capability, nil, :read},
            {capability, "", :read},
            {capability, path <> <<0>>, :read},
            {capability, home <> "/" <> <<0xFF>>, :read},
            {capability, path, :append}
          ] do
        assert {path, operation, false} ==
                 {path, operation, FileGuard.allows?(capability, path, operation)}
      end
    end
  end

  defp grant(agent_id, path) do
    for operation <- @operations do
      {:ok, capability} =
        Security.grant_fixture(
          principal: agent_id,
          resource: FileGuard.resource_uri(operation, path)
        )

      on_exit(fn -> Security.revoke_fixture(capability.id) end)
    end
  end

  # Shows that the grants are live, so a refusal beside it is not a missing grant.
  defp assert_allowed(agent_id, path) do
    for operation <- @operations do
      assert {:ok, resolved} = FileGuard.authorize(agent_id, path, operation)

      assert {:ok, ^resolved, _capability} =
               FileGuard.authorize_with_capability(agent_id, path, operation)

      assert FileGuard.can?(agent_id, path, operation)
    end
  end

  # Collects every leak first, so a failure lists all of them.
  defp assert_refused(agent_id, expected) do
    leaks =
      for {id, path} <- expected,
          operation <- @operations,
          function <- [:authorize, :authorize_with_capability, :can?],
          result = apply(FileGuard, function, [agent_id, path, operation]),
          not refused?(id, result) do
        {function, operation, path, result}
      end

    assert leaks == []
  end

  # The error that `Security.authorize/4` returns.
  defp refused?(id, {:error, {:reflex_blocked, id, "Blocked" <> _}}), do: true
  defp refused?(_id, result), do: result == false
end
