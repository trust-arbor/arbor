defmodule Arbor.Security.FileGuardWildcardConstraintsSecurityRegressionTest do
  @moduledoc """
  Security regression: a bare `arbor://fs/**` grant must still honour the
  `:patterns`, `:exclude` and `:max_depth` constraints it carries.

  `FileGuard.authorize/3` and `FileGuard.authorize_with_capability/3`
  special-cased the bare wildcard: they returned `Path.expand(requested_path)`
  and never ran the pattern, exclude or depth checks that every scoped grant
  and the descriptor-bound read path apply. A wildcard grant issued with
  `exclude: [".env"]` therefore authorized `/workspace/.env`.

  `Arbor.Security.authorize/4` runs the same gate whenever a caller passes
  `file_path:`, which is how the file actions authorize. Each constraint is
  asserted through that route as well as through FileGuard directly.

  Checking only the expanded name is not enough. Scoped grants check their
  constraints against the symlink-resolved path, so the bare wildcard must too,
  or a link with an innocent name still reaches an excluded target. The symlink
  cases pin that, with the scoped behaviour asserted beside each one.

  The `/workspace/...` paths are never opened and need not exist.
  """

  use ExUnit.Case, async: false

  @moduletag :fast
  @moduletag security: :regression
  @moduletag spec: "SSEC-015"

  alias Arbor.Common.SafePath
  alias Arbor.Security
  alias Arbor.Security.FileGuard

  @operations [:read, :write, :execute, :delete, :list]

  setup do
    {:ok, agent_id: "agent_fg_wildcard_#{System.unique_integer([:positive])}"}
  end

  defp grant_wildcard(agent_id, constraints), do: grant(agent_id, "arbor://fs/**", constraints)

  defp grant(agent_id, resource, constraints) do
    {:ok, capability} =
      Security.grant_fixture(
        principal: agent_id,
        resource: resource,
        constraints: constraints
      )

    on_exit(fn -> Security.revoke_fixture(capability.id) end)
    capability
  end

  # The route the file actions take: a bare `arbor://fs/<op>` URI plus
  # `file_path:`, with identity already verified at the action layer.
  defp authorize_file_action(agent_id, operation, path) do
    Security.authorize(agent_id, "arbor://fs/#{operation}", :execute,
      file_path: path,
      verify_identity: false
    )
  end

  describe "security regression: exclude on a bare arbor://fs/** grant" do
    setup %{agent_id: agent_id} do
      {:ok, capability: grant_wildcard(agent_id, %{exclude: [".env", "*.secret"]})}
    end

    test "security regression: FileGuard.authorize/3 denies an excluded file for every operation",
         %{agent_id: agent_id} do
      # Positive control: the grant is live, so the denials below come from the
      # exclude constraint and not from a missing capability.
      assert {:ok, "/workspace/config.exs"} =
               FileGuard.authorize(agent_id, "/workspace/config.exs", :read)

      for operation <- @operations do
        assert {:error, :excluded_pattern} =
                 FileGuard.authorize(agent_id, "/workspace/.env", operation)

        assert {:error, :excluded_pattern} =
                 FileGuard.authorize(agent_id, "/workspace/api.secret", operation)

        refute FileGuard.can?(agent_id, "/workspace/.env", operation)
      end
    end

    test "security regression: FileGuard.authorize/3 applies the exclude to the expanded path",
         %{agent_id: agent_id} do
      # The wildcard branch expands the request; the constraint must be checked
      # against what it expands to, not against the spelling the caller chose.
      assert {:error, :excluded_pattern} =
               FileGuard.authorize(agent_id, "/workspace/sub/../.env", :read)

      assert {:error, :excluded_pattern} =
               FileGuard.authorize(agent_id, "/workspace/./nested/../api.secret", :write)
    end

    test "security regression: FileGuard.authorize_with_capability/3 denies an excluded file",
         %{agent_id: agent_id, capability: capability} do
      assert {:ok, "/workspace/config.exs", %{id: capability_id}} =
               FileGuard.authorize_with_capability(agent_id, "/workspace/config.exs", :read)

      assert capability_id == capability.id

      assert {:error, :excluded_pattern} =
               FileGuard.authorize_with_capability(agent_id, "/workspace/.env", :read)

      assert {:error, :excluded_pattern} =
               FileGuard.authorize_with_capability(agent_id, "/etc/app/api.secret", :list)
    end

    test "security regression: Security.authorize/4 with file_path: denies an excluded file",
         %{agent_id: agent_id} do
      assert {:ok, :authorized} =
               authorize_file_action(agent_id, :read, "/workspace/config.exs")

      assert {:error, :excluded_pattern} =
               authorize_file_action(agent_id, :read, "/workspace/.env")

      assert {:error, :excluded_pattern} =
               authorize_file_action(agent_id, :write, "/workspace/api.secret")
    end
  end

  describe "security regression: patterns on a bare arbor://fs/** grant" do
    setup %{agent_id: agent_id} do
      {:ok, capability: grant_wildcard(agent_id, %{patterns: ["*.ex", "*.exs"]})}
    end

    test "security regression: FileGuard.authorize/3 denies a file outside the patterns",
         %{agent_id: agent_id} do
      assert {:ok, "/workspace/file.ex"} =
               FileGuard.authorize(agent_id, "/workspace/file.ex", :read)

      for operation <- @operations do
        assert {:error, :pattern_mismatch} =
                 FileGuard.authorize(agent_id, "/workspace/file.txt", operation)

        refute FileGuard.can?(agent_id, "/workspace/file.txt", operation)
      end
    end

    test "security regression: FileGuard.authorize_with_capability/3 denies a file outside the patterns",
         %{agent_id: agent_id, capability: capability} do
      assert {:ok, "/workspace/mix.exs", %{id: capability_id}} =
               FileGuard.authorize_with_capability(agent_id, "/workspace/mix.exs", :read)

      assert capability_id == capability.id

      assert {:error, :pattern_mismatch} =
               FileGuard.authorize_with_capability(agent_id, "/workspace/id_ed25519", :read)
    end

    test "security regression: Security.authorize/4 with file_path: denies a file outside the patterns",
         %{agent_id: agent_id} do
      assert {:ok, :authorized} = authorize_file_action(agent_id, :read, "/workspace/file.ex")

      assert {:error, :pattern_mismatch} =
               authorize_file_action(agent_id, :read, "/workspace/file.txt")

      assert {:error, :pattern_mismatch} =
               authorize_file_action(agent_id, :write, "/workspace/notes.md")
    end
  end

  describe "security regression: max_depth on a bare arbor://fs/** grant" do
    # The bare wildcard has no directory root, so depth is counted from `/`:
    # `/workspace/file.ex` is depth 2 and `/workspace/src/file.ex` is depth 3.
    setup %{agent_id: agent_id} do
      {:ok, capability: grant_wildcard(agent_id, %{max_depth: 2})}
    end

    test "security regression: FileGuard.authorize/3 denies a path deeper than max_depth",
         %{agent_id: agent_id} do
      assert {:ok, "/top.ex"} = FileGuard.authorize(agent_id, "/top.ex", :read)

      assert {:ok, "/workspace/file.ex"} =
               FileGuard.authorize(agent_id, "/workspace/file.ex", :read)

      for operation <- @operations do
        assert {:error, :max_depth_exceeded} =
                 FileGuard.authorize(agent_id, "/workspace/src/file.ex", operation)

        refute FileGuard.can?(agent_id, "/workspace/src/file.ex", operation)
      end
    end

    test "security regression: FileGuard.authorize_with_capability/3 denies a path deeper than max_depth",
         %{agent_id: agent_id, capability: capability} do
      assert {:ok, "/workspace/file.ex", %{id: capability_id}} =
               FileGuard.authorize_with_capability(agent_id, "/workspace/file.ex", :read)

      assert capability_id == capability.id

      assert {:error, :max_depth_exceeded} =
               FileGuard.authorize_with_capability(agent_id, "/workspace/src/deep/file.ex", :read)
    end

    test "security regression: Security.authorize/4 with file_path: denies a path deeper than max_depth",
         %{agent_id: agent_id} do
      assert {:ok, :authorized} = authorize_file_action(agent_id, :read, "/workspace/file.ex")

      assert {:error, :max_depth_exceeded} =
               authorize_file_action(agent_id, :read, "/workspace/src/file.ex")

      assert {:error, :max_depth_exceeded} =
               authorize_file_action(agent_id, :write, "/workspace/src/deep/file.ex")
    end
  end

  describe "security regression: symlinks under a constrained bare arbor://fs/** grant" do
    # Scoped grants check their constraints against the symlink-resolved path.
    # Checking only the expanded name on the bare wildcard would leave it the
    # one grant shape where a link with an innocent name reaches an excluded
    # target, so each case pins the scoped behaviour next to the wildcard's.
    setup do
      root =
        Path.join(System.tmp_dir!(), "fg_wildcard_links_#{System.unique_integer([:positive])}")

      File.mkdir_p!(root)
      on_exit(fn -> File.rm_rf!(root) end)

      # Canonical, so only the links created below separate a name from its target.
      {:ok, root} = SafePath.resolve_real(root)
      {:ok, root: root}
    end

    test "security regression: an innocently named link to an excluded file is denied",
         %{agent_id: agent_id, root: root} do
      secret = Path.join(root, ".env")
      link = Path.join(root, "alias.txt")
      plain = Path.join(root, "config.exs")
      File.write!(secret, "SECRET")
      File.write!(plain, "config")
      File.ln_s!(secret, link)

      scoped_agent = "#{agent_id}_scoped"
      grant(scoped_agent, FileGuard.resource_uri(:read, root <> "/**"), %{exclude: [".env"]})
      assert {:error, :excluded_pattern} = FileGuard.authorize(scoped_agent, link, :read)

      grant_wildcard(agent_id, %{exclude: [".env"]})

      assert {:ok, ^plain} = FileGuard.authorize(agent_id, plain, :read)
      assert {:error, :excluded_pattern} = FileGuard.authorize(agent_id, link, :read)
      assert {:error, :excluded_pattern} = FileGuard.authorize(agent_id, link, :write)
      refute FileGuard.can?(agent_id, link, :read)

      assert {:error, :excluded_pattern} =
               FileGuard.authorize_with_capability(agent_id, link, :read)

      assert {:ok, :authorized} = authorize_file_action(agent_id, :read, plain)
      assert {:error, :excluded_pattern} = authorize_file_action(agent_id, :read, link)
    end

    test "security regression: a link named to fit the patterns cannot reach another file",
         %{agent_id: agent_id, root: root} do
      target = Path.join(root, "notes.txt")
      link = Path.join(root, "ok.ex")
      plain = Path.join(root, "real.ex")
      File.write!(target, "notes")
      File.write!(plain, "source")
      File.ln_s!(target, link)

      scoped_agent = "#{agent_id}_scoped"
      grant(scoped_agent, FileGuard.resource_uri(:read, root <> "/**"), %{patterns: ["*.ex"]})
      assert {:error, :pattern_mismatch} = FileGuard.authorize(scoped_agent, link, :read)

      grant_wildcard(agent_id, %{patterns: ["*.ex"]})

      assert {:ok, ^plain} = FileGuard.authorize(agent_id, plain, :read)
      assert {:error, :pattern_mismatch} = FileGuard.authorize(agent_id, link, :read)

      assert {:error, :pattern_mismatch} =
               FileGuard.authorize_with_capability(agent_id, link, :read)

      assert {:error, :pattern_mismatch} = authorize_file_action(agent_id, :read, link)
    end

    test "security regression: a link into a deeper directory cannot shorten max_depth",
         %{agent_id: agent_id, root: root} do
      deep_dir = Path.join(root, "a/b/c")
      File.mkdir_p!(deep_dir)
      File.write!(Path.join(deep_dir, "deep.txt"), "deep")
      File.write!(Path.join(root, "a/near.txt"), "near")
      File.ln_s!(deep_dir, Path.join(root, "short"))

      near = Path.join(root, "a/near.txt")
      through_link = Path.join(root, "short/deep.txt")

      scoped_agent = "#{agent_id}_scoped"
      grant(scoped_agent, FileGuard.resource_uri(:read, root <> "/**"), %{max_depth: 2})

      assert {:error, :max_depth_exceeded} =
               FileGuard.authorize(scoped_agent, through_link, :read)

      # `short/deep.txt` and `a/near.txt` are both two levels below the root by
      # name; the link's target is four levels below it.
      root_depth = length(Path.split(root)) - 1
      grant_wildcard(agent_id, %{max_depth: root_depth + 2})

      assert {:ok, ^near} = FileGuard.authorize(agent_id, near, :read)
      assert {:error, :max_depth_exceeded} = FileGuard.authorize(agent_id, through_link, :read)

      assert {:error, :max_depth_exceeded} =
               FileGuard.authorize_with_capability(agent_id, through_link, :read)

      assert {:error, :max_depth_exceeded} = authorize_file_action(agent_id, :read, through_link)
    end

    test "security regression: `..` after a link is checked where the request as written leads",
         %{agent_id: agent_id, root: root} do
      # `ws/link/../alias.txt` expands to the unremarkable, absent `ws/alias.txt`,
      # but the OS follows `link` first and opens `other/alias.txt`, a link to
      # the excluded file.
      File.mkdir_p!(Path.join(root, "ws"))
      File.mkdir_p!(Path.join(root, "other/sub"))
      File.write!(Path.join(root, "other/.env"), "SECRET")
      File.ln_s!(Path.join(root, "other/sub"), Path.join(root, "ws/link"))
      File.ln_s!(Path.join(root, "other/.env"), Path.join(root, "other/alias.txt"))

      as_written = Path.join(root, "ws/link/../alias.txt")
      assert File.read!(as_written) == "SECRET"
      refute File.exists?(Path.expand(as_written))

      grant_wildcard(agent_id, %{exclude: [".env"]})

      assert {:error, :excluded_pattern} = FileGuard.authorize(agent_id, as_written, :read)

      assert {:error, :excluded_pattern} =
               FileGuard.authorize_with_capability(agent_id, as_written, :read)
    end

    test "security regression: `..` after a link is checked where the returned path leads",
         %{agent_id: agent_id, root: root} do
      # The mirror case: as written the request leads to an absent file, but the
      # expanded path FileGuard hands back is a link to the excluded file.
      File.mkdir_p!(Path.join(root, "ws"))
      File.mkdir_p!(Path.join(root, "other/sub"))
      File.write!(Path.join(root, "ws/.env"), "SECRET")
      File.ln_s!(Path.join(root, "other/sub"), Path.join(root, "ws/link"))
      File.ln_s!(Path.join(root, "ws/.env"), Path.join(root, "ws/alias.txt"))

      as_written = Path.join(root, "ws/link/../alias.txt")
      assert {:error, :enoent} = File.read(as_written)
      assert File.read!(Path.expand(as_written)) == "SECRET"

      grant_wildcard(agent_id, %{exclude: [".env"]})

      assert {:error, :excluded_pattern} = FileGuard.authorize(agent_id, as_written, :read)

      assert {:error, :excluded_pattern} =
               FileGuard.authorize_with_capability(agent_id, as_written, :read)
    end

    test "security regression: a path that cannot be resolved is denied, not waved through",
         %{agent_id: agent_id, root: root} do
      loop = Path.join(root, "loop")
      File.ln_s!(loop, loop)
      through_loop = Path.join(loop, "file.txt")

      grant_wildcard(agent_id, %{exclude: [".env"]})

      assert {:error, {:invalid_path, _reason}} =
               FileGuard.authorize(agent_id, through_loop, :read)

      assert {:error, {:invalid_path, _reason}} =
               FileGuard.authorize_with_capability(agent_id, through_loop, :read)

      assert {:error, {:invalid_path, _reason}} =
               authorize_file_action(agent_id, :read, through_loop)
    end

    test "security regression: an unconstrained wildcard is not affected by links (control)",
         %{agent_id: agent_id, root: root} do
      secret = Path.join(root, ".env")
      link = Path.join(root, "alias.txt")
      loop = Path.join(root, "loop")
      File.write!(secret, "SECRET")
      File.ln_s!(secret, link)
      File.ln_s!(loop, loop)
      through_loop = Path.join(loop, "file.txt")

      grant_wildcard(agent_id, %{})

      # Still the expanded request, not the link's target, and no resolution.
      assert {:ok, ^link} = FileGuard.authorize(agent_id, link, :read)
      assert {:ok, ^through_loop} = FileGuard.authorize(agent_id, through_loop, :read)
      assert {:ok, :authorized} = authorize_file_action(agent_id, :read, link)
    end
  end

  describe "security regression: JSON-shaped constraints on a bare arbor://fs/** grant" do
    # Grants authored as JSON keep string keys for these constraints
    # (`Capability.new/1` only atomizes its own known keys).
    test "security regression: string-keyed exclude, patterns and max_depth are enforced",
         %{agent_id: agent_id} do
      grant_wildcard(agent_id, %{
        "exclude" => ["secret.*"],
        "patterns" => ["*.ex"],
        "max_depth" => 2
      })

      assert {:ok, "/workspace/file.ex"} =
               FileGuard.authorize(agent_id, "/workspace/file.ex", :read)

      assert {:error, :excluded_pattern} =
               FileGuard.authorize(agent_id, "/workspace/secret.ex", :read)

      assert {:error, :pattern_mismatch} =
               FileGuard.authorize(agent_id, "/workspace/file.txt", :read)

      assert {:error, :max_depth_exceeded} =
               FileGuard.authorize(agent_id, "/workspace/src/file.ex", :read)

      assert {:error, :excluded_pattern} =
               authorize_file_action(agent_id, :read, "/workspace/secret.ex")
    end
  end

  describe "security regression: unconstrained bare arbor://fs/** grant (control)" do
    setup %{agent_id: agent_id} do
      {:ok, capability: grant_wildcard(agent_id, %{})}
    end

    test "security regression: FileGuard still authorizes every operation on any path",
         %{agent_id: agent_id, capability: capability} do
      for operation <- @operations,
          path <- ["/workspace/.env", "/workspace/file.txt", "/workspace/src/deep/file.ex"] do
        assert {:ok, ^path} = FileGuard.authorize(agent_id, path, operation)
        assert FileGuard.can?(agent_id, path, operation)

        assert {:ok, ^path, %{id: capability_id}} =
                 FileGuard.authorize_with_capability(agent_id, path, operation)

        assert capability_id == capability.id
      end

      # The wildcard branch still only expands the request.
      assert {:ok, "/workspace/.env"} =
               FileGuard.authorize(agent_id, "/workspace/sub/../.env", :read)
    end

    test "security regression: Security.authorize/4 with file_path: still authorizes",
         %{agent_id: agent_id} do
      for path <- ["/workspace/.env", "/workspace/file.txt", "/workspace/src/deep/file.ex"] do
        assert {:ok, :authorized} = authorize_file_action(agent_id, :read, path)
        assert {:ok, :authorized} = authorize_file_action(agent_id, :write, path)
      end
    end
  end
end
