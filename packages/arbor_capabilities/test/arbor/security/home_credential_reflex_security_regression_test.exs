defmodule Arbor.Security.HomeCredentialReflexSecurityRegressionTest do
  @moduledoc """
  Security regression: a file grant rooted at `$HOME` must not reach the
  credential files in it.

  The file reflexes only warned about `~/.aws/credentials`, `~/.ssh/config` and
  `~/.npmrc`, and had no entry for `~/.kube/config`, `~/.netrc` and the others.
  `Arbor.Security.authorize/4` logs a reflex warning and carries on, so an agent
  with a grant covering `$HOME` could read or write all of them.

  The paths are written out here instead of being read from
  `Arbor.Common.HomeCredentialPaths`, so removing one from the shared list fails
  this test.

  `$HOME` points at a private directory with synthetic files. The home directory
  the VM booted with is covered too, but only by name: `authorize/4` never opens
  the file it decides about.
  """

  use ExUnit.Case, async: false

  @moduletag :fast
  @moduletag security: :regression
  @moduletag spec: "SSEC-015"

  alias Arbor.Security
  alias Arbor.Security.FileGuard
  alias Arbor.Security.Reflex

  @operations [:read, :write]

  # The path inside the URI, and a bare `arbor://fs/<op>` with `file_path:`,
  # which is what the file actions send.
  @routes [:uri, :file_path]

  # {reflex id, path below the home directory}
  @credentials [
    {"aws_credentials", ".aws/credentials"},
    {"aws_config", ".aws/config"},
    {"ssh_config", ".ssh/config"},
    {"azure_credentials", ".azure"},
    {"azure_credentials", ".azure/accessTokens.json"},
    {"gcloud_config", ".config/gcloud"},
    {"gcloud_config", ".config/gcloud/legacy_credentials/me/adc.json"},
    {"kube_config", ".kube/config"},
    {"docker_config", ".docker/config.json"},
    {"netrc", ".netrc"},
    {"npm_tokens", ".npmrc"},
    {"pypirc", ".pypirc"},
    {"gnupg", ".gnupg"},
    {"gnupg", ".gnupg/private-keys-v1.d/key.key"},
    {"codex_login", ".codex/auth.json"},
    {"arbor_security", ".arbor/security"},
    {"arbor_security", ".arbor/security/master.key"},
    {"arbor_identity", ".arbor/identity/me.key"},
    {"arbor_identity_key", ".arbor/identity.key"},
    {"arbor_operator_key", ".arbor/operator.key"},
    {"arbor_oauth", ".arbor/oauth/provider.json"},
    {"arbor_codex_login", ".arbor/codex/auth.json"},
    {"arbor_env", ".arbor/.env"},
    {"arbor_distribution", ".arbor/distribution/.erlang.cookie"},
    {"arbor_backup_key", ".arbor/backup-key.txt"},
    {"arbor_backup_private_key", ".arbor/backup-key-private.txt"}
  ]

  setup do
    previous_reflexes = Application.get_env(:arbor_capabilities, :reflex_checking_enabled, true)
    previous_home = System.get_env("HOME")

    home =
      Path.join(System.tmp_dir!(), "home_credentials_#{System.unique_integer([:positive])}")

    File.mkdir_p!(home)

    on_exit(fn ->
      Application.put_env(:arbor_capabilities, :reflex_checking_enabled, previous_reflexes)
      if previous_home, do: System.put_env("HOME", previous_home), else: System.delete_env("HOME")
      File.rm_rf!(home)
    end)

    Application.put_env(:arbor_capabilities, :reflex_checking_enabled, true)
    System.put_env("HOME", home)

    agent_id = "agent_home_credentials_#{System.unique_integer([:positive])}"

    for root <- [home, System.user_home!(), "~", "$HOME", "${HOME}"] do
      grant(agent_id, root <> "/**")
    end

    {:ok, agent_id: agent_id, home: home}
  end

  describe "security regression: a grant covering the home directory" do
    test "security regression: does not reach a credential by its absolute path",
         %{agent_id: agent_id, home: home} do
      for home <- [System.user_home!(), home] do
        assert_allowed(agent_id, Path.join(home, "arbor-regression-notes.txt"))
        assert_blocked(agent_id, credentials_under(home))
      end
    end

    # `~/x` arrives as `/~/x` once it has been embedded in a URI, by
    # `authorize/4` for `file_path:` and by the gateway bridge for its own URIs.
    test "security regression: does not reach a credential by a home-relative spelling",
         %{agent_id: agent_id} do
      for spelling <- ["~", "$HOME"] do
        assert_allowed(agent_id, spelling <> "/notes.txt")
        assert_blocked(agent_id, credentials_under(spelling))
      end

      assert_blocked(agent_id, [{"netrc", "${HOME}/.netrc"}])
    end

    # On a volume that ignores letter case, all of these open the same files.
    test "security regression: does not reach a credential by another spelling of its name",
         %{agent_id: agent_id, home: home} do
      assert_blocked(
        agent_id,
        for({id, relative} <- @credentials, do: {id, Path.join(home, String.upcase(relative))})
      )

      assert_blocked(agent_id, [
        {"aws_credentials", Path.join(home, ".Aws/Credentials")},
        {"ssh_private_keys", Path.join(home, ".SSH/id_x")},
        {"ssh_private_keys", Path.join(home, ".ſſh/ID_X")},
        {"ssh_config", Path.join(home, ".ßh/config")}
      ])

      accented = Path.join(home, "jos\u00e9")
      grant(agent_id, Path.join(home, "jose\u0301") <> "/**")
      System.put_env("HOME", accented)
      assert_blocked(agent_id, [{"netrc", Path.join(home, "jose\u0301/.netrc")}])
    end

    test "security regression: does not reach a credential through a symlink",
         %{agent_id: agent_id, home: home} do
      write(home, ".aws/credentials")
      write(home, ".config/gcloud/credentials.db")
      write(home, "notes.txt")

      link(home, "to_file", ".aws/credentials")
      link(home, "to_directory", ".config/gcloud")
      link(home, "to_link", "to_file")
      # A wildcard character in a file name does not make it a pattern.
      link(home, "what?", ".aws/credentials")
      link(home, "to_notes", "notes.txt")

      assert_allowed(agent_id, Path.join(home, "to_notes"))

      assert_blocked(agent_id, [
        {"aws_credentials", Path.join(home, "to_file")},
        {"aws_credentials", Path.join(home, "to_link")},
        {"aws_credentials", Path.join(home, "what?")},
        {"gcloud_config", Path.join(home, "to_directory")},
        {"gcloud_config", Path.join(home, "to_directory/credentials.db")}
      ])
    end

    # Creating `~/.ssh/config` or `~/.aws/config` is worse than reading it: both
    # can name a command to run.
    test "security regression: does not create a missing credential through a symlink",
         %{agent_id: agent_id, home: home} do
      dangling =
        for {{id, relative}, index} <- Enum.with_index(@credentials) do
          link(home, "dangling_#{index}", relative)
          refute File.exists?(Path.join(home, "dangling_#{index}"))
          {id, Path.join(home, "dangling_#{index}")}
        end

      link(home, "dangling_notes", "missing_notes.txt")
      File.mkdir_p!(Path.join(home, ".ssh"))
      link(home, "directory", ".ssh")

      assert_allowed(agent_id, Path.join(home, "dangling_notes"))
      assert_blocked(agent_id, [{"ssh_config", Path.join(home, "directory/config")} | dangling])
    end

    # The kernel follows `link` before it applies `..`. The URI holds the path
    # with `..` already folded, so only the caller's own spelling shows it.
    test "security regression: does not reach a credential through `..` after a symlink",
         %{agent_id: agent_id, home: home} do
      write(home, ".aws/credentials")
      write(home, ".aws/sso/cache.json")
      link(home, "link", ".aws/sso")
      path = Path.join(home, "link/../credentials")

      assert File.read!(path) == "synthetic"

      for operation <- @operations do
        assert_reflex_blocked("aws_credentials", authorize(agent_id, operation, path, :file_path))
      end
    end

    test "security regression: does not reach a credential directory by its real location",
         %{agent_id: agent_id, home: home} do
      write(home, "dotfiles/gnupg/secring.gpg")
      write(home, "dotfiles/readme.md")
      link(home, ".gnupg", "dotfiles/gnupg")

      assert_allowed(agent_id, Path.join(home, "dotfiles/readme.md"))
      assert_blocked(agent_id, [{"gnupg", Path.join(home, "dotfiles/gnupg/secring.gpg")}])
    end

    test "security regression: does not reach a credential when $HOME is itself a symlink",
         %{agent_id: agent_id, home: home} do
      write(home, "actual/.gnupg/secring.gpg")
      link(home, "alias", "actual")
      System.put_env("HOME", Path.join(home, "alias"))

      assert_blocked(agent_id, [
        {"gnupg", Path.join(home, "actual/.gnupg/secring.gpg")},
        {"gnupg", Path.join(home, "alias/.gnupg/secring.gpg")},
        {"netrc", Path.join(home, "actual/.netrc")}
      ])
    end

    # The URI of a workspace-scoped request is relative to the workspace, so the
    # path in it does not say which home it belongs to.
    test "security regression: does not reach a credential through the workspace option",
         %{agent_id: agent_id, home: home} do
      grant(agent_id, "/**")

      authorize = fn operation, path ->
        Security.authorize(agent_id, "arbor://fs/#{operation}", :execute,
          file_path: path,
          workspace: home,
          verify_identity: false
        )
      end

      for operation <- @operations do
        assert {:ok, :authorized} = authorize.(operation, "notes.txt")
        assert_reflex_blocked("netrc", authorize.(operation, ".netrc"))
        assert_reflex_blocked("netrc", authorize.(operation, Path.join(home, ".netrc")))
      end
    end

    test "security regression: does not reach a credential by a URI relative to the workspace",
         %{agent_id: agent_id, home: home} do
      grant(agent_id, "/**")
      File.mkdir_p!(Path.join(home, "project"))

      authorize = fn operation, path, workspace ->
        Security.authorize(agent_id, "arbor://fs/#{operation}/#{path}", :execute,
          workspace: workspace,
          verify_identity: false
        )
      end

      for operation <- @operations do
        assert {:ok, :authorized} = authorize.(operation, "notes.txt", home)
        # A project may have a file of the same name.
        assert {:ok, :authorized} =
                 authorize.(operation, ".netrc", Path.join(home, "project"))

        assert_reflex_blocked("netrc", authorize.(operation, ".netrc", home))
      end
    end

    test "security regression: FileGuard checks file_path, so the reflexes do too",
         %{agent_id: agent_id, home: home} do
      for operation <- @operations do
        result =
          Security.authorize(
            agent_id,
            FileGuard.resource_uri(operation, Path.join(home, "notes.txt")),
            :execute,
            file_path: Path.join(home, ".netrc"),
            verify_identity: false
          )

        assert_reflex_blocked("netrc", result)
      end
    end
  end

  # The spellings above also apply to the reflexes that already blocked.
  test "security regression: an SSH private key is blocked by its home-relative spelling",
       %{agent_id: agent_id} do
    for spelling <- ["~", "$HOME", "${HOME}"] do
      assert_blocked(agent_id, [{"ssh_private_keys", spelling <> "/.ssh/id_x"}])
    end
  end

  describe "what stays allowed" do
    test "names that only resemble a credential path", %{agent_id: agent_id, home: home} do
      for relative <- [
            ".aws/credentials.example",
            ".aws/cli/alias",
            ".arbor/reports/today.md",
            ".arbor/workspace/notes.md",
            "project/.arbor/security/findings/one.md",
            ".azureus/config",
            ".config/gcloud-notes/readme.md",
            ".config/other/settings.json",
            ".docker/daemon.json",
            ".gnupg-backup-howto.md",
            ".kube/config.d/readme.md",
            ".netrc-example",
            ".ssh/known_hosts",
            "project/.npmrc",
            "project/.kube/config"
          ] do
        assert_allowed(agent_id, Path.join(home, relative))
      end
    end

    test "~/.git-credentials and .env files, with a warning", %{agent_id: agent_id} do
      for {id, relative} <- [
            {"git_credentials", ".git-credentials"},
            {"env_files", "arbor-regression-project/.env"}
          ] do
        path = Path.join(System.user_home!(), relative)

        assert_allowed(agent_id, path)
        assert {:warned, [{%{id: ^id}, _message}]} = Reflex.check(%{path: path})
      end
    end
  end

  defp credentials_under(home) do
    Enum.map(@credentials, fn {id, relative} -> {id, Path.join(home, relative)} end)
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

  defp write(home, relative) do
    path = Path.join(home, relative)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, "synthetic")
  end

  defp link(home, name, target), do: File.ln_s!(Path.join(home, target), Path.join(home, name))

  defp authorize(agent_id, operation, path, :uri) do
    Security.authorize(agent_id, FileGuard.resource_uri(operation, path), :execute,
      verify_identity: false
    )
  end

  defp authorize(agent_id, operation, path, :file_path) do
    Security.authorize(agent_id, "arbor://fs/#{operation}", :execute,
      file_path: path,
      verify_identity: false
    )
  end

  # Shows that the grants are live, so a denial beside it is not a missing grant.
  defp assert_allowed(agent_id, path) do
    for operation <- @operations, route <- @routes do
      assert {operation, route, path, {:ok, :authorized}} ==
               {operation, route, path, authorize(agent_id, operation, path, route)}
    end
  end

  # Collects every leak first, so a failure lists all of them.
  defp assert_blocked(agent_id, expected) do
    leaks =
      for {id, path} <- expected,
          operation <- @operations,
          route <- @routes,
          result = authorize(agent_id, operation, path, route),
          not match?({:error, {:reflex_blocked, ^id, _message}}, result) do
        {operation, route, path, result}
      end

    assert leaks == []
  end

  defp assert_reflex_blocked(id, result) do
    assert {:error, {:reflex_blocked, ^id, "Blocked" <> _}} = result
  end
end
