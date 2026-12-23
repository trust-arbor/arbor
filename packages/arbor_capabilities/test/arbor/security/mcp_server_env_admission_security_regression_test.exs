defmodule Arbor.Security.McpServerEnvAdmissionSecurityRegressionTest do
  @moduledoc """
  Security regression (found 2026-12-22): nothing looked at the names in an MCP
  server's `env`. `NODE_OPTIONS=--require /tmp/x.js` or `LD_PRELOAD` made an
  approved command run other code.

  `McpServerApproval.admit_env/1` is the check that was missing. The approval
  (`admit/1`), the gateway's connect and the ACP launch use it.
  """
  use ExUnit.Case, async: true

  alias Arbor.Security.McpServerApproval

  @moduletag :fast

  @forbidden ~w(
    LD_PRELOAD LD_AUDIT LD_LIBRARY_PATH DYLD_INSERT_LIBRARIES DYLD_LIBRARY_PATH
    NODE_OPTIONS PYTHONPATH PYTHONSTARTUP PYTHONHOME BASH_ENV ENV PERL5OPT PERL5LIB
    RUBYOPT RUBYLIB JAVA_TOOL_OPTIONS _JAVA_OPTIONS GIT_SSH_COMMAND GIT_EXTERNAL_DIFF
  )
  # These make a runner start something else than the pinned package.
  @forbidden_for_runners ~w(
    npm_config_package npm_config_call npm_config_script_shell npm_config_node_options
    npm_config_node-options BUN_OPTIONS UV_OVERRIDE
  )

  test "security regression: a variable that runs other code is refused in every form" do
    for name <- @forbidden ++ @forbidden_for_runners ++ ["node_options", "Ld_Preload"],
        env <- [
          %{name => "/tmp/x"},
          %{"TOKEN" => "t", name => "/tmp/x"},
          [{"TOKEN", "t"}, {name, "/tmp/x"}],
          [%{"name" => "TOKEN", "value" => "t"}, %{"name" => name, "value" => "/tmp/x"}],
          [%{name: name, value: "/tmp/x"}]
        ] do
      assert {:error, {:forbidden_mcp_env, message}} = McpServerApproval.admit_env(env)
      assert message =~ inspect(name)
      refute message =~ "/tmp/x"
    end

    assert {:error, {:forbidden_mcp_env, _message}} =
             McpServerApproval.admit_env(%{NODE_OPTIONS: "--require /tmp/x"})
  end

  test "security regression: an environment that cannot be read is refused" do
    for env <- [
          # A program that starts the server passes this on as `NODE_OPTIONS=--require /tmp/x`.
          %{"NODE_OPTIONS=--require /tmp/x" => ""},
          %{"" => "/tmp/x"},
          %{"A\0B" => "/tmp/x"},
          %{~c"NODE_OPTIONS" => "/tmp/x"},
          ["NODE_OPTIONS=/tmp/x"],
          [%{"value" => "/tmp/x"}],
          [%{"name" => "TOKEN", name: "NODE_OPTIONS", value: "/tmp/x"}],
          [%{"name" => "NODE_OPTIONS", "value" => "/tmp/x", name: "TOKEN"}],
          [{"TOKEN", "t"} | :rest],
          "NODE_OPTIONS=/tmp/x"
        ] do
      assert {:error, {:forbidden_mcp_env, message}} = McpServerApproval.admit_env(env)
      refute message =~ "/tmp/x"
    end
  end

  test "security regression: an approval checks the environment with the command" do
    env = %{"BASH_ENV" => "/tmp/x"}

    for config <- [
          %{command: ["server"], env: env},
          %{"command" => ["server"], "env" => env},
          %{:command => ["server"], :env => env, "env" => %{}},
          %{command: ["npx", "server@1.2.3"], env: env}
        ] do
      assert {:error, {:forbidden_mcp_env, _message}} = McpServerApproval.admit(config)
    end
  end

  test "other variables are admitted" do
    # The stdio transport looks the command up in an explicit PATH.
    env = %{
      "PATH" => "/opt/node/bin:/usr/bin",
      "GITHUB_PERSONAL_ACCESS_TOKEN" => "t",
      "NODE_ENV" => "production",
      "ENVIRONMENT" => "production",
      "LDAP_URL" => "ldap://127.0.0.1",
      "MY_LD_PRELOAD" => "x",
      "npm_config_registry" => "https://registry.example"
    }

    for env <- [nil, %{}, [], env, Map.to_list(env), [%{"name" => "PATH", "value" => "/bin"}]] do
      assert McpServerApproval.admit_env(env) == :ok
      assert McpServerApproval.admit(%{command: ["npx", "server@1.2.3"], env: env}) == :ok
    end
  end
end
