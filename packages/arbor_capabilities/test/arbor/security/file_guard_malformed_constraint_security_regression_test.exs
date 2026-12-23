defmodule Arbor.Security.FileGuardMalformedConstraintSecurityRegressionTest do
  @moduledoc """
  Security regression: a path constraint that FileGuard cannot read refuses the path.

  FileGuard skipped such a constraint. A grant with `exclude: "*.key"`, a text
  where a list belongs, let the agent read every key, and nothing said so. The
  other constraints of a capability were already refused when malformed.
  """

  use ExUnit.Case, async: false

  @moduletag :fast
  @moduletag security: :regression
  @moduletag spec: "SSEC-015"

  alias Arbor.Security
  alias Arbor.Security.FileGuard

  @malformed [
    exclude: "*.key",
    exclude: [:key],
    exclude: ["*.key", nil],
    exclude: %{"0" => "*.key"},
    exclude: false,
    patterns: "*.txt",
    patterns: [~c"*.txt"],
    max_depth: "1",
    max_depth: 1.5,
    max_depth: false
  ]

  setup do
    {:ok, tmp} = Arbor.Common.SafePath.resolve_real(System.tmp_dir!())
    root = Path.join(tmp, "file_guard_malformed_#{System.unique_integer([:positive])}")
    path = Path.join(root, "notes.txt")
    File.mkdir_p!(root)
    File.write!(path, "notes")
    on_exit(fn -> File.rm_rf!(root) end)
    {:ok, path: path, resources: ["arbor://fs/read#{root}/**", "arbor://fs/**"]}
  end

  test "security regression: a constraint of the wrong type refuses the path", ctx do
    for resource <- ctx.resources, {key, value} <- @malformed, name <- [key, "#{key}"] do
      agent_id = grant(resource, %{name => value})
      refused = {:error, {:invalid_constraint, key}}

      assert {resource, name, value, refused} ==
               {resource, name, value, FileGuard.authorize(agent_id, ctx.path, :read)}

      refute FileGuard.can?(agent_id, ctx.path, :read)

      assert refused ==
               Security.authorize(agent_id, "arbor://fs/read", :read,
                 file_path: ctx.path,
                 verify_identity: false
               )

      assert {:error, _reason} =
               Security.read_authorized_file(agent_id, ctx.path, verify_identity: false)
    end
  end

  test "an absent or empty constraint still limits nothing", ctx do
    for resource <- ctx.resources,
        constraints <- [%{}, %{exclude: nil}, %{exclude: [], patterns: [], max_depth: nil}] do
      agent_id = grant(resource, constraints)

      assert {:ok, _path} = FileGuard.authorize(agent_id, ctx.path, :read)

      assert {:ok, "notes", _path} =
               Security.read_authorized_file(agent_id, ctx.path, verify_identity: false)
    end
  end

  defp grant(resource, constraints) do
    agent_id = "agent_file_guard_malformed_#{System.unique_integer([:positive])}"

    {:ok, capability} =
      Security.grant_fixture(principal: agent_id, resource: resource, constraints: constraints)

    on_exit(fn -> Security.revoke_fixture(capability.id) end)
    agent_id
  end
end
