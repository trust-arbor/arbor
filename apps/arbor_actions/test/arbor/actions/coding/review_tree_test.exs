defmodule Arbor.Actions.Coding.ReviewTreeTest do
  alias Arbor.Actions.Catalog, as: ActionCatalog

  use Arbor.Actions.ActionCase, async: true

  alias Arbor.Actions
  alias Arbor.Actions.Coding.ReviewTree
  alias Arbor.Actions.Coding.Workspace
  alias Arbor.Actions.Coding.WorkspaceLeaseRegistry
  alias Arbor.Actions.Git

  @moduletag :fast
  @owner_operation_timeout 10_000
  @owner_hold_timeout 30_000

  describe "discovery and canonical URIs" do
    test "review tree actions are registered under coding with precise URIs" do
      coding = ActionCatalog.list_actions().coding

      assert ReviewTree.Read in coding
      assert ReviewTree.Search in coding

      assert {:ok, ReviewTree.Read} =
               ActionCatalog.name_to_module("coding_review_tree_read")

      assert {:ok, ReviewTree.Search} =
               ActionCatalog.name_to_module("coding_review_tree_search")

      assert {:ok, ReviewTree.Read} =
               ActionCatalog.name_to_module("coding.review_tree.read")

      assert {:ok, ReviewTree.Search} =
               ActionCatalog.name_to_module("coding.review_tree.search")

      assert Actions.canonical_uri_for(ReviewTree.Read, %{}) ==
               "arbor://action/coding/review_tree/read"

      assert Actions.canonical_uri_for(ReviewTree.Search, %{}) ==
               "arbor://action/coding/review_tree/search"

      assert ReviewTree.Read.name() == "coding_review_tree_read"
      assert ReviewTree.Search.name() == "coding_review_tree_search"
      assert ReviewTree.Read.category() == "coding"
      assert ReviewTree.Search.category() == "coding"
      assert ReviewTree.Search.taint_roles().query == :data
    end
  end

  describe "review snapshot + tree read/search" do
    test "candidate and base reads cover unchanged related files; search finds them", %{
      tmp_dir: tmp_dir
    } do
      fixture = build_review_fixture(tmp_dir)

      assert {:ok, snap} =
               WorkspaceLeaseRegistry.open_review_snapshot(
                 fixture.lease.workspace_id,
                 fixture.candidate_commit,
                 fixture.context
               )

      assert Workspace.json_clean?(snap)
      refute_pid_like(snap)
      assert is_binary(snap.review_snapshot_id)
      assert String.starts_with?(snap.review_snapshot_id, "review_snap_")
      assert snap.candidate_commit == fixture.candidate_commit
      assert snap.base_commit == fixture.base_commit
      assert snap.candidate_tree_oid == fixture.candidate_tree_oid
      assert snap.base_tree_oid == fixture.base_tree_oid
      assert snap.active == true
      refute Map.has_key?(snap, :repo_path)

      # Candidate sees the changed module.
      assert {:ok, candidate_read} =
               ReviewTree.Read.run(
                 %{
                   review_snapshot_id: snap.review_snapshot_id,
                   revision: "candidate",
                   path: "lib/changed.ex"
                 },
                 fixture.context
               )

      assert candidate_read.content == "defmodule Changed do\n  def v, do: :candidate\nend\n"
      assert candidate_read.commit == fixture.candidate_commit
      assert candidate_read.revision == "candidate"
      assert candidate_read.size == byte_size(candidate_read.content)
      assert Workspace.json_clean?(candidate_read)

      # Base sees the pre-change content.
      assert {:ok, base_read} =
               ReviewTree.Read.run(
                 %{
                   review_snapshot_id: snap.review_snapshot_id,
                   revision: "base",
                   path: "lib/changed.ex"
                 },
                 fixture.context
               )

      assert base_read.content == "defmodule Changed do\n  def v, do: :base\nend\n"
      assert base_read.commit == fixture.base_commit

      # Unchanged related file is readable from both trees.
      assert {:ok, related_candidate} =
               ReviewTree.Read.run(
                 %{
                   review_snapshot_id: snap.review_snapshot_id,
                   revision: "candidate",
                   path: "lib/related.ex"
                 },
                 fixture.context
               )

      assert related_candidate.content =~ "RELATED_TOKEN_ALPHA"

      assert {:ok, related_base} =
               ReviewTree.Read.run(
                 %{
                   review_snapshot_id: snap.review_snapshot_id,
                   revision: "base",
                   path: "lib/related.ex"
                 },
                 fixture.context
               )

      assert related_base.content == related_candidate.content

      # Search across the full candidate tree finds the unchanged related file.
      assert {:ok, search} =
               ReviewTree.Search.run(
                 %{
                   review_snapshot_id: snap.review_snapshot_id,
                   revision: "candidate",
                   query: "RELATED_TOKEN_ALPHA",
                   limit: 10
                 },
                 fixture.context
               )

      assert search.match_count >= 1
      assert Enum.any?(search.matches, fn m -> m.path == "lib/related.ex" end)
      assert Workspace.json_clean?(search)
      assert search.truncated == false
    end

    test "security regression: public snapshot views do not expose repository paths", %{
      tmp_dir: tmp_dir
    } do
      fixture = build_review_fixture(tmp_dir)

      assert {:ok, snap} =
               WorkspaceLeaseRegistry.open_review_snapshot(
                 fixture.lease.workspace_id,
                 fixture.candidate_commit,
                 fixture.context
               )

      refute Map.has_key?(snap, :repo_path)
      refute Map.has_key?(snap, "repo_path")

      assert {:ok, resolved} =
               WorkspaceLeaseRegistry.resolve_review_snapshot(
                 snap.review_snapshot_id,
                 fixture.context
               )

      refute Map.has_key?(resolved, :repo_path)
      refute Map.has_key?(resolved, "repo_path")
    end

    test "reads and searches tracked colon and backslash filenames plus symlink blobs", %{
      tmp_dir: tmp_dir
    } do
      fixture = build_review_fixture(tmp_dir, prefix: "odd_paths")
      worktree = fixture.lease.worktree_path
      colon_path = "lib/colon:name.ex"
      backslash_path = "lib/back\\slash.ex"
      symlink_path = "lib/changed_link.ex"

      File.write!(Path.join(worktree, colon_path), "ODD_PATH_TOKEN colon\n")
      File.write!(Path.join(worktree, backslash_path), "ODD_PATH_TOKEN backslash\n")
      File.ln_s!("changed.ex", Path.join(worktree, symlink_path))
      git!(worktree, ["add", "--", colon_path, backslash_path, symlink_path])
      git!(worktree, ["commit", "-m", "add odd tracked paths"])
      candidate = git!(worktree, ["rev-parse", "HEAD"])

      assert {:ok, snap} =
               WorkspaceLeaseRegistry.open_review_snapshot(
                 fixture.lease.workspace_id,
                 candidate,
                 fixture.context
               )

      for {path, expected} <- [
            {colon_path, "ODD_PATH_TOKEN colon\n"},
            {backslash_path, "ODD_PATH_TOKEN backslash\n"},
            {symlink_path, "changed.ex"}
          ] do
        assert {:ok, read} =
                 ReviewTree.Read.run(
                   %{
                     review_snapshot_id: snap.review_snapshot_id,
                     revision: "candidate",
                     path: path
                   },
                   fixture.context
                 )

        assert read.content == expected
      end

      assert {:ok, search} =
               ReviewTree.Search.run(
                 %{
                   review_snapshot_id: snap.review_snapshot_id,
                   revision: "candidate",
                   query: "ODD_PATH_TOKEN",
                   limit: 10
                 },
                 fixture.context
               )

      paths = Enum.map(search.matches, & &1.path)
      assert colon_path in paths
      assert backslash_path in paths
    end

    test "rejects oversized, binary, and invalid UTF-8 tracked blobs", %{tmp_dir: tmp_dir} do
      fixture = build_review_fixture(tmp_dir, prefix: "blob_bounds")
      worktree = fixture.lease.worktree_path

      File.write!(
        Path.join(worktree, "oversized.txt"),
        String.duplicate("x", ReviewTree.max_content_bytes() + 1)
      )

      File.write!(Path.join(worktree, "binary.dat"), <<"text", 0, "binary">>)
      File.write!(Path.join(worktree, "invalid_utf8.txt"), <<"text", 0xFF, "invalid">>)
      git!(worktree, ["add", "--", "oversized.txt", "binary.dat", "invalid_utf8.txt"])
      git!(worktree, ["commit", "-m", "add bounded blob fixtures"])
      candidate = git!(worktree, ["rev-parse", "HEAD"])

      assert {:ok, snap} =
               WorkspaceLeaseRegistry.open_review_snapshot(
                 fixture.lease.workspace_id,
                 candidate,
                 fixture.context
               )

      assert {:error, :content_too_large} =
               read_candidate(snap, fixture.context, "oversized.txt")

      assert {:error, :binary_content} = read_candidate(snap, fixture.context, "binary.dat")

      assert {:error, :invalid_utf8} =
               read_candidate(snap, fixture.context, "invalid_utf8.txt")
    end

    test "authorized byte ranges page through an immutable large single-line snapshot", %{
      tmp_dir: tmp_dir
    } do
      fixture = build_review_fixture(tmp_dir, prefix: "large_range")
      path = "generated/payload.json"
      full_path = Path.join(fixture.lease.worktree_path, path)

      content =
        "{" <>
          String.duplicate("x", 65_534) <>
          "é" <>
          String.duplicate("x", 762_864) <> "}\n"

      assert byte_size(content) == 828_403

      File.mkdir_p!(Path.dirname(full_path))
      File.write!(full_path, content)

      File.write!(
        Path.join(fixture.lease.worktree_path, "generated/too-large.json"),
        String.duplicate("x", 1_048_577)
      )

      File.write!(
        Path.join(fixture.lease.worktree_path, "generated/binary.dat"),
        <<"text", 0, "binary">>
      )

      File.write!(
        Path.join(fixture.lease.worktree_path, "generated/invalid-utf8.dat"),
        <<"text", 0xFF>>
      )

      git!(fixture.lease.worktree_path, [
        "add",
        "--",
        path,
        "generated/too-large.json",
        "generated/binary.dat",
        "generated/invalid-utf8.dat"
      ])

      git!(fixture.lease.worktree_path, ["commit", "-m", "add large generated payload"])
      candidate = git!(fixture.lease.worktree_path, ["rev-parse", "HEAD"])

      assert {:ok, snapshot} =
               WorkspaceLeaseRegistry.open_review_snapshot(
                 fixture.lease.workspace_id,
                 candidate,
                 fixture.context
               )

      assert {:error, :content_too_large} =
               ReviewTree.Read.run(
                 %{
                   review_snapshot_id: snapshot.review_snapshot_id,
                   revision: "candidate",
                   path: path
                 },
                 fixture.context
               )

      assert {:ok, first} =
               ReviewTree.Read.run(
                 %{
                   review_snapshot_id: snapshot.review_snapshot_id,
                   revision: "candidate",
                   path: path,
                   byte_offset: 0,
                   byte_limit: ReviewTree.max_range_bytes()
                 },
                 fixture.context
               )

      assert first.commit == candidate
      assert first.byte_offset == 0
      assert first.next_byte_offset == ReviewTree.max_range_bytes() - 1
      assert first.total_size == byte_size(content)
      assert first.size == ReviewTree.max_range_bytes() - 1
      assert first.eof == false
      assert first.content == binary_part(content, 0, ReviewTree.max_range_bytes() - 1)

      File.write!(full_path, "live worktree mutation")

      last_offset = byte_size(content) - 17

      assert {:ok, last} =
               ReviewTree.Read.run(
                 %{
                   review_snapshot_id: snapshot.review_snapshot_id,
                   revision: "candidate",
                   path: path,
                   byte_offset: last_offset,
                   byte_limit: 64
                 },
                 fixture.context
               )

      assert last.content == binary_part(content, last_offset, 17)
      assert last.next_byte_offset == byte_size(content)
      assert last.eof == true
      assert Workspace.json_clean?(last)

      assert {:error, :invalid_utf8_boundary} =
               ReviewTree.Read.run(
                 %{
                   review_snapshot_id: snapshot.review_snapshot_id,
                   revision: "candidate",
                   path: path,
                   byte_offset: ReviewTree.max_range_bytes(),
                   byte_limit: 1
                 },
                 fixture.context
               )

      assert {:ok, at_end} =
               ReviewTree.Read.run(
                 %{
                   review_snapshot_id: snapshot.review_snapshot_id,
                   revision: "candidate",
                   path: path,
                   byte_offset: byte_size(content),
                   byte_limit: 1
                 },
                 fixture.context
               )

      assert at_end.content == ""
      assert at_end.next_byte_offset == byte_size(content)
      assert at_end.eof == true

      assert {:error, {:git_blob_read_failed, _reason}} =
               ReviewTree.Read.run(
                 %{
                   review_snapshot_id: snapshot.review_snapshot_id,
                   revision: "candidate",
                   path: "generated/too-large.json",
                   byte_offset: 0,
                   byte_limit: 1
                 },
                 fixture.context
               )

      assert {:error, :binary_content} =
               ReviewTree.Read.run(
                 %{
                   review_snapshot_id: snapshot.review_snapshot_id,
                   revision: "candidate",
                   path: "generated/binary.dat",
                   byte_offset: 0,
                   byte_limit: 16
                 },
                 fixture.context
               )

      assert {:error, :invalid_utf8} =
               ReviewTree.Read.run(
                 %{
                   review_snapshot_id: snapshot.review_snapshot_id,
                   revision: "candidate",
                   path: "generated/invalid-utf8.dat",
                   byte_offset: 0,
                   byte_limit: 16
                 },
                 fixture.context
               )

      unauthorized =
        Task.async(fn ->
          ReviewTree.Read.run(
            %{
              review_snapshot_id: snapshot.review_snapshot_id,
              revision: "candidate",
              path: path,
              byte_offset: 0,
              byte_limit: 16
            },
            %{
              task_id: fixture.task_id,
              agent_id: "agent_other",
              server: fixture.context.server
            }
          )
        end)

      assert {:error, :not_authorized} = Task.await(unauthorized)

      assert {:error, :invalid_read_range} =
               ReviewTree.Read.run(
                 %{
                   review_snapshot_id: snapshot.review_snapshot_id,
                   revision: "candidate",
                   path: path,
                   byte_offset: 0,
                   byte_limit: ReviewTree.max_range_bytes() + 1
                 },
                 fixture.context
               )

      assert {:error, :byte_offset_out_of_range} =
               ReviewTree.Read.run(
                 %{
                   review_snapshot_id: snapshot.review_snapshot_id,
                   revision: "candidate",
                   path: path,
                   byte_offset: byte_size(content) + 1,
                   byte_limit: 1
                 },
                 fixture.context
               )
    end

    test "security regression: blob size is checked before loading content" do
      parent = self()

      git_runner = fn
        _repo, ["cat-file", "-t", _object] ->
          {:ok, "blob\n"}

        _repo, ["cat-file", "-s", _object] ->
          {:ok, Integer.to_string(ReviewTree.max_content_bytes() + 1)}

        _repo, ["cat-file", "blob", _object] ->
          send(parent, :oversized_blob_loaded)
          {:ok, "should not load"}
      end

      assert {:error, :content_too_large} =
               ReviewTree.read_blob("/repo", String.duplicate("a", 40), "large.txt",
                 git_runner: git_runner
               )

      refute_receive :oversized_blob_loaded
    end

    test "search truncation preserves valid UTF-8", %{tmp_dir: tmp_dir} do
      fixture = build_review_fixture(tmp_dir, prefix: "utf8_search")
      worktree = fixture.lease.worktree_path
      line = "MATCH" <> String.duplicate("a", 1018) <> "é suffix"

      File.write!(Path.join(worktree, "utf8.txt"), line <> "\n")
      git!(worktree, ["add", "utf8.txt"])
      git!(worktree, ["commit", "-m", "add long utf8 line"])
      candidate = git!(worktree, ["rev-parse", "HEAD"])

      assert {:ok, snap} =
               WorkspaceLeaseRegistry.open_review_snapshot(
                 fixture.lease.workspace_id,
                 candidate,
                 fixture.context
               )

      assert {:ok, search} =
               ReviewTree.Search.run(
                 %{
                   review_snapshot_id: snap.review_snapshot_id,
                   revision: "candidate",
                   query: "MATCH",
                   limit: 1
                 },
                 fixture.context
               )

      assert [%{text: text}] = search.matches
      assert String.valid?(text)
      assert byte_size(text) == 1023
    end

    test "security regression: bounded search stops an excessive-output producer", %{
      tmp_dir: tmp_dir
    } do
      executable = Path.join(tmp_dir, "excessive-git")
      marker = Path.join(tmp_dir, "producer-finished")

      File.write!(executable, """
      #!/bin/sh
      set -e
      dd if=/dev/zero bs=1048576 count=8 2>/dev/null
      sleep 1
      : > '#{marker}'
      """)

      File.chmod!(executable, 0o755)

      assert {:ok, %{truncated: true}} =
               ReviewTree.search_tree(
                 tmp_dir,
                 String.duplicate("a", 40),
                 "needle",
                 1,
                 git_executable: executable
               )

      Process.sleep(50)
      refute File.exists?(marker)
    end

    test "snapshot is immutable after live worktree and HEAD change", %{tmp_dir: tmp_dir} do
      fixture = build_review_fixture(tmp_dir)

      assert {:ok, snap} =
               WorkspaceLeaseRegistry.open_review_snapshot(
                 fixture.lease.workspace_id,
                 fixture.candidate_commit,
                 fixture.context
               )

      # Mutate the live worktree and advance HEAD after the snapshot is bound.
      File.write!(
        Path.join(fixture.lease.worktree_path, "lib/changed.ex"),
        "defmodule Changed do\n  def v, do: :live_dirty\nend\n"
      )

      git!(fixture.lease.worktree_path, ["add", "lib/changed.ex"])
      git!(fixture.lease.worktree_path, ["commit", "-m", "post-snapshot mutation"])
      File.write!(Path.join(fixture.lease.worktree_path, "untracked_live.txt"), "live only\n")

      new_head = git!(fixture.lease.worktree_path, ["rev-parse", "HEAD"])
      refute new_head == fixture.candidate_commit

      assert {:ok, candidate_read} =
               ReviewTree.Read.run(
                 %{
                   review_snapshot_id: snap.review_snapshot_id,
                   revision: "candidate",
                   path: "lib/changed.ex"
                 },
                 fixture.context
               )

      assert candidate_read.content == "defmodule Changed do\n  def v, do: :candidate\nend\n"
      assert candidate_read.commit == fixture.candidate_commit

      assert {:ok, resolved} =
               WorkspaceLeaseRegistry.resolve_review_snapshot(
                 snap.review_snapshot_id,
                 fixture.context
               )

      assert resolved.candidate_commit == fixture.candidate_commit
      assert resolved.candidate_tree_oid == fixture.candidate_tree_oid
    end

    test "excludes untracked and .git content by construction", %{tmp_dir: tmp_dir} do
      fixture = build_review_fixture(tmp_dir)

      assert {:ok, snap} =
               WorkspaceLeaseRegistry.open_review_snapshot(
                 fixture.lease.workspace_id,
                 fixture.candidate_commit,
                 fixture.context
               )

      # Untracked content added after the snapshot must not become readable.
      File.write!(
        Path.join(fixture.lease.worktree_path, "secret_untracked.ex"),
        "UNTRACKED_SECRET\n"
      )

      assert {:error, :missing_path} =
               ReviewTree.Read.run(
                 %{
                   review_snapshot_id: snap.review_snapshot_id,
                   revision: "candidate",
                   path: "secret_untracked.ex"
                 },
                 fixture.context
               )

      assert {:error, :path_traversal} =
               ReviewTree.Read.run(
                 %{
                   review_snapshot_id: snap.review_snapshot_id,
                   revision: "candidate",
                   path: ".git/config"
                 },
                 fixture.context
               )

      assert {:ok, search} =
               ReviewTree.Search.run(
                 %{
                   review_snapshot_id: snap.review_snapshot_id,
                   revision: "candidate",
                   query: "UNTRACKED_SECRET"
                 },
                 fixture.context
               )

      assert search.matches == []
      assert search.match_count == 0
    end

    test "rejects traversal, absolute paths, bad revision, and unsupported inputs", %{
      tmp_dir: tmp_dir
    } do
      fixture = build_review_fixture(tmp_dir)

      assert {:ok, snap} =
               WorkspaceLeaseRegistry.open_review_snapshot(
                 fixture.lease.workspace_id,
                 fixture.candidate_commit,
                 fixture.context
               )

      assert {:error, :absolute_path} =
               ReviewTree.Read.run(
                 %{
                   review_snapshot_id: snap.review_snapshot_id,
                   revision: "candidate",
                   path: "/etc/passwd"
                 },
                 fixture.context
               )

      assert {:error, :path_traversal} =
               ReviewTree.Read.run(
                 %{
                   review_snapshot_id: snap.review_snapshot_id,
                   revision: "candidate",
                   path: "../outside.ex"
                 },
                 fixture.context
               )

      assert {:error, :path_traversal} =
               ReviewTree.Read.run(
                 %{
                   review_snapshot_id: snap.review_snapshot_id,
                   revision: "candidate",
                   path: "lib/../../etc/passwd"
                 },
                 fixture.context
               )

      assert {:error, :unsupported_revision} =
               ReviewTree.Read.run(
                 %{
                   review_snapshot_id: snap.review_snapshot_id,
                   revision: "HEAD",
                   path: "lib/related.ex"
                 },
                 fixture.context
               )

      assert {:error, :unsupported_revision} =
               ReviewTree.Search.run(
                 %{
                   review_snapshot_id: snap.review_snapshot_id,
                   revision: fixture.candidate_commit,
                   query: "RELATED"
                 },
                 fixture.context
               )

      assert {:error, :invalid_query} =
               ReviewTree.Search.run(
                 %{
                   review_snapshot_id: snap.review_snapshot_id,
                   revision: "candidate",
                   query: ""
                 },
                 fixture.context
               )

      assert {:error, :query_too_long} =
               ReviewTree.Search.run(
                 %{
                   review_snapshot_id: snap.review_snapshot_id,
                   revision: "candidate",
                   query: String.duplicate("a", ReviewTree.max_query_bytes() + 1)
                 },
                 fixture.context
               )

      assert {:error, :invalid_limit} =
               ReviewTree.Search.run(
                 %{
                   review_snapshot_id: snap.review_snapshot_id,
                   revision: "candidate",
                   query: "RELATED",
                   limit: 0
                 },
                 fixture.context
               )

      assert {:error, :invalid_limit} =
               ReviewTree.Search.run(
                 %{
                   review_snapshot_id: snap.review_snapshot_id,
                   revision: "candidate",
                   query: "RELATED",
                   limit: ReviewTree.max_search_limit() + 1
                 },
                 fixture.context
               )
    end

    test "authority isolation: opaque id alone and cross-task/principal are denied", %{
      tmp_dir: tmp_dir
    } do
      # Acquire + open in a foreign owner process so this test process is not the owner.
      parent = self()
      task_id = "task_auth_#{System.unique_integer([:positive])}"
      principal_id = "agent_auth_#{System.unique_integer([:positive])}"
      server = start_review_registry()
      context = %{task_id: task_id, agent_id: principal_id, server: server}
      repo = create_git_repo(Path.join(tmp_dir, "auth_repo"))

      File.mkdir_p!(Path.join(repo, "lib"))
      File.write!(Path.join(repo, "lib/related.ex"), "RELATED_TOKEN_AUTH\n")
      git!(repo, ["add", "lib/related.ex"])
      git!(repo, ["commit", "-m", "auth base"])
      base = git!(repo, ["rev-parse", "HEAD"])

      owner =
        spawn_link(fn ->
          {:ok, lease} =
            Workspace.Acquire.run(
              %{
                repo_path: repo,
                branch_name: "test/auth-#{System.unique_integer([:positive])}",
                worktree_base_dir: Path.join(tmp_dir, "auth_worktrees"),
                base_ref: base
              },
              context
            )

          send(parent, {:auth_workspace_ready, self()})

          File.write!(Path.join(lease.worktree_path, "lib/changed.ex"), "CHANGED\n")
          git!(lease.worktree_path, ["add", "lib/changed.ex"])
          git!(lease.worktree_path, ["commit", "-m", "candidate"])
          candidate = git!(lease.worktree_path, ["rev-parse", "HEAD"])

          {:ok, snap} =
            WorkspaceLeaseRegistry.open_review_snapshot(
              lease.workspace_id,
              candidate,
              context
            )

          send(parent, {:auth_snap, self(), snap.review_snapshot_id})

          receive do
            :hold -> :ok
          after
            @owner_hold_timeout -> :ok
          end
        end)

      assert_receive {:auth_workspace_ready, ^owner}, @owner_operation_timeout
      assert_receive {:auth_snap, ^owner, snap_id}, @owner_operation_timeout

      # Opaque snapshot id alone is never authority (this process is not owner).
      assert {:error, :not_authorized} =
               WorkspaceLeaseRegistry.resolve_review_snapshot(snap_id, %{server: server})

      assert {:error, :not_authorized} =
               ReviewTree.Read.run(
                 %{
                   review_snapshot_id: snap_id,
                   revision: "candidate",
                   path: "lib/related.ex"
                 },
                 %{server: server}
               )

      assert {:error, :not_authorized} =
               ReviewTree.Search.run(
                 %{
                   review_snapshot_id: snap_id,
                   revision: "candidate",
                   query: "RELATED"
                 },
                 %{server: server}
               )

      # Cross-task denied.
      assert {:error, :not_authorized} =
               WorkspaceLeaseRegistry.resolve_review_snapshot(snap_id, %{
                 task_id: "other_task",
                 principal_id: principal_id,
                 server: server
               })

      # Cross-principal denied.
      assert {:error, :not_authorized} =
               WorkspaceLeaseRegistry.resolve_review_snapshot(snap_id, %{
                 task_id: task_id,
                 principal_id: "agent_other",
                 server: server
               })

      # Task without principal denied.
      assert {:error, :not_authorized} =
               WorkspaceLeaseRegistry.resolve_review_snapshot(snap_id, %{
                 task_id: task_id,
                 server: server
               })

      # Matching task+principal authorizes resume from this process.
      assert {:ok, _} =
               WorkspaceLeaseRegistry.resolve_review_snapshot(snap_id, %{
                 task_id: task_id,
                 principal_id: principal_id,
                 server: server
               })

      send(owner, :hold)
    end

    test "close is idempotent; release and owner-death clean snapshots", %{tmp_dir: tmp_dir} do
      fixture = build_review_fixture(tmp_dir)

      assert {:ok, snap} =
               WorkspaceLeaseRegistry.open_review_snapshot(
                 fixture.lease.workspace_id,
                 fixture.candidate_commit,
                 fixture.context
               )

      assert {:ok, closed} =
               WorkspaceLeaseRegistry.close_review_snapshot(
                 snap.review_snapshot_id,
                 fixture.context
               )

      assert closed.status == "closed"
      assert closed.active == false

      assert {:ok, again} =
               WorkspaceLeaseRegistry.close_review_snapshot(
                 snap.review_snapshot_id,
                 fixture.context
               )

      assert again.status == "already_closed"
      assert again.active == false

      # Closed snapshot is not resolvable.
      assert {:error, :not_found} =
               WorkspaceLeaseRegistry.resolve_review_snapshot(
                 snap.review_snapshot_id,
                 fixture.context
               )

      # Re-open and prove workspace release cleans snapshots.
      assert {:ok, snap2} =
               WorkspaceLeaseRegistry.open_review_snapshot(
                 fixture.lease.workspace_id,
                 fixture.candidate_commit,
                 fixture.context
               )

      assert {:ok, _} =
               WorkspaceLeaseRegistry.release(
                 fixture.lease.workspace_id,
                 :retain,
                 fixture.context
               )

      assert {:error, :not_found} =
               WorkspaceLeaseRegistry.resolve_review_snapshot(
                 snap2.review_snapshot_id,
                 fixture.context
               )

      # Owner-death cleanup removes snapshots with the lease.
      parent = self()
      task_id = "task_owner_death_#{System.unique_integer([:positive])}"
      principal_id = "agent_owner_death_#{System.unique_integer([:positive])}"
      server = start_review_registry()
      context = %{task_id: task_id, agent_id: principal_id, server: server}
      repo = create_git_repo(Path.join(tmp_dir, "owner_death_repo"))
      base = git!(repo, ["rev-parse", "HEAD"])

      owner =
        spawn(fn ->
          {:ok, lease} =
            Workspace.Acquire.run(
              %{
                repo_path: repo,
                branch_name: "test/owner-death-#{System.unique_integer([:positive])}",
                worktree_base_dir: Path.join(tmp_dir, "owner_death_worktrees"),
                base_ref: base
              },
              context
            )

          File.write!(Path.join(lease.worktree_path, "note.txt"), "owned\n")
          git!(lease.worktree_path, ["add", "note.txt"])
          git!(lease.worktree_path, ["commit", "-m", "candidate"])
          candidate = git!(lease.worktree_path, ["rev-parse", "HEAD"])

          {:ok, s} =
            WorkspaceLeaseRegistry.open_review_snapshot(
              lease.workspace_id,
              candidate,
              context
            )

          send(parent, {:owner_snap, s.review_snapshot_id})

          receive do
            :hold -> :ok
          after
            @owner_hold_timeout -> :ok
          end
        end)

      assert_receive {:owner_snap, owner_snap_id}, @owner_operation_timeout

      Process.exit(owner, :kill)

      assert_eventually(fn ->
        assert {:error, :not_found} =
                 WorkspaceLeaseRegistry.resolve_review_snapshot(owner_snap_id, context)
      end)
    end

    test "hot-load legacy registry state without review_snapshot keys upgrades and cleans up", %{
      tmp_dir: tmp_dir
    } do
      # Simulate a long-lived GenServer that still holds pre-review-snapshot state
      # after new code is loaded: the two snapshot indexes are absent until touched.
      # Use a private named registry so concurrent async tests are not disturbed.
      server = :"hot_load_review_snap_#{System.unique_integer([:positive])}"

      start_supervised!(
        {WorkspaceLeaseRegistry,
         name: server,
         linux_dependency_baseline_materializer: Arbor.Actions.TestLinuxBaselineMaterializer}
      )

      repo =
        create_git_repo(Path.join(tmp_dir, "hot_load_repo_#{System.unique_integer([:positive])}"))

      File.mkdir_p!(Path.join(repo, "lib"))
      File.write!(Path.join(repo, "lib/changed.ex"), "defmodule Changed do\nend\n")
      git!(repo, ["add", "lib/changed.ex"])
      git!(repo, ["commit", "-m", "base"])
      base_commit = git!(repo, ["rev-parse", "HEAD"])

      task_id = "task_hot_load_#{System.unique_integer([:positive])}"
      principal_id = "agent_hot_load_#{System.unique_integer([:positive])}"

      assert {:ok, lease} =
               WorkspaceLeaseRegistry.acquire(
                 %{
                   repo_path: repo,
                   branch: "test/hot-load-#{System.unique_integer([:positive])}",
                   base_ref: base_commit,
                   worktree_base_dir: Path.join(tmp_dir, "hot_load_worktrees"),
                   task_id: task_id,
                   principal_id: principal_id
                 },
                 server: server
               )

      File.write!(
        Path.join(lease.worktree_path, "lib/changed.ex"),
        "defmodule Changed do\n  def v, do: :cand\nend\n"
      )

      git!(lease.worktree_path, ["add", "lib/changed.ex"])
      git!(lease.worktree_path, ["commit", "-m", "candidate"])
      candidate_commit = git!(lease.worktree_path, ["rev-parse", "HEAD"])

      caller = %{
        server: server,
        task_id: task_id,
        principal_id: principal_id
      }

      _ =
        :sys.replace_state(server, fn state ->
          state
          |> Map.delete(:review_snapshots)
          |> Map.delete(:review_snapshots_by_workspace)
        end)

      legacy = :sys.get_state(server)
      refute Map.has_key?(legacy, :review_snapshots)
      refute Map.has_key?(legacy, :review_snapshots_by_workspace)

      assert {:ok, snap} =
               WorkspaceLeaseRegistry.open_review_snapshot(
                 lease.workspace_id,
                 candidate_commit,
                 caller
               )

      assert is_binary(snap.review_snapshot_id)
      assert snap.active == true
      assert snap.candidate_commit == candidate_commit

      upgraded = :sys.get_state(server)
      assert Map.has_key?(upgraded, :review_snapshots)
      assert Map.has_key?(upgraded, :review_snapshots_by_workspace)
      assert Map.has_key?(upgraded.review_snapshots, snap.review_snapshot_id)

      assert {:ok, resolved} =
               WorkspaceLeaseRegistry.resolve_review_snapshot(snap.review_snapshot_id, caller)

      assert resolved.review_snapshot_id == snap.review_snapshot_id
      assert resolved.candidate_commit == candidate_commit
      assert resolved.base_commit == base_commit

      assert {:ok, closed} =
               WorkspaceLeaseRegistry.close_review_snapshot(snap.review_snapshot_id, caller)

      assert closed.status == "closed"

      assert {:error, :not_found} =
               WorkspaceLeaseRegistry.resolve_review_snapshot(snap.review_snapshot_id, caller)

      # Strip keys again, re-open, then prove workspace release cleans snapshots.
      _ =
        :sys.replace_state(server, fn state ->
          state
          |> Map.delete(:review_snapshots)
          |> Map.delete(:review_snapshots_by_workspace)
        end)

      assert {:ok, snap2} =
               WorkspaceLeaseRegistry.open_review_snapshot(
                 lease.workspace_id,
                 candidate_commit,
                 caller
               )

      assert {:ok, _} =
               WorkspaceLeaseRegistry.release(lease.workspace_id, :retain, caller)

      assert {:error, :not_found} =
               WorkspaceLeaseRegistry.resolve_review_snapshot(snap2.review_snapshot_id, caller)
    end

    test "open rejects dirty worktree, HEAD mismatch, and short/non-hash commits", %{
      tmp_dir: tmp_dir
    } do
      fixture = build_review_fixture(tmp_dir)

      File.write!(Path.join(fixture.lease.worktree_path, "dirty.txt"), "x\n")

      assert {:error, :dirty_workspace} =
               WorkspaceLeaseRegistry.open_review_snapshot(
                 fixture.lease.workspace_id,
                 fixture.candidate_commit,
                 fixture.context
               )

      File.rm!(Path.join(fixture.lease.worktree_path, "dirty.txt"))

      assert {:error, :invalid_candidate_commit} =
               WorkspaceLeaseRegistry.open_review_snapshot(
                 fixture.lease.workspace_id,
                 "HEAD",
                 fixture.context
               )

      assert {:error, :invalid_candidate_commit} =
               WorkspaceLeaseRegistry.open_review_snapshot(
                 fixture.lease.workspace_id,
                 String.slice(fixture.candidate_commit, 0, 7),
                 fixture.context
               )

      other = String.duplicate("a", 40)

      assert {:error, :head_commit_mismatch} =
               WorkspaceLeaseRegistry.open_review_snapshot(
                 fixture.lease.workspace_id,
                 other,
                 fixture.context
               )
    end

    test "search result limit bounds and truncates", %{tmp_dir: tmp_dir} do
      fixture = build_review_fixture(tmp_dir)

      # Add multiple matching lines in the candidate tree.
      content =
        Enum.map_join(1..30, "\n", fn i -> "MATCH_TOKEN line #{i}" end) <> "\n"

      File.write!(Path.join(fixture.lease.worktree_path, "lib/many.ex"), content)
      git!(fixture.lease.worktree_path, ["add", "lib/many.ex"])
      git!(fixture.lease.worktree_path, ["commit", "-m", "many matches"])
      candidate = git!(fixture.lease.worktree_path, ["rev-parse", "HEAD"])

      assert {:ok, snap} =
               WorkspaceLeaseRegistry.open_review_snapshot(
                 fixture.lease.workspace_id,
                 candidate,
                 fixture.context
               )

      assert {:ok, search} =
               ReviewTree.Search.run(
                 %{
                   review_snapshot_id: snap.review_snapshot_id,
                   revision: "candidate",
                   query: "MATCH_TOKEN",
                   limit: 5
                 },
                 fixture.context
               )

      assert search.match_count == 5
      assert search.truncated == true
      assert length(search.matches) == 5
    end
  end

  describe "immutable_object review snapshots" do
    @tag :security_regression
    test "security regression: public immutable open succeeds at base with pre-pinned evidence",
         %{
           tmp_dir: tmp_dir
         } do
      fixture = build_immutable_review_fixture(tmp_dir)
      before = worktree_identity(fixture.lease.worktree_path)

      assert {:ok, snap} =
               WorkspaceLeaseRegistry.open_review_snapshot(
                 fixture.lease.workspace_id,
                 fixture.candidate_commit,
                 Map.put(fixture.context, :candidate_source, "immutable_object")
               )

      assert Workspace.json_clean?(snap)
      refute Map.has_key?(snap, :candidate_source)
      refute Map.has_key?(snap, "candidate_source")
      refute Map.has_key?(snap, :repo_path)
      refute Map.has_key?(snap, :resource_id)
      assert snap.candidate_commit == fixture.candidate_commit
      assert snap.base_commit == fixture.base_commit
      assert snap.candidate_tree_oid == fixture.candidate_tree_oid
      assert snap.base_tree_oid == fixture.base_tree_oid

      assert {:ok, candidate_read} =
               ReviewTree.Read.run(
                 %{
                   review_snapshot_id: snap.review_snapshot_id,
                   revision: "candidate",
                   path: "lib/changed.ex"
                 },
                 fixture.context
               )

      assert candidate_read.content == "defmodule Changed do\n  def v, do: :candidate\nend\n"

      assert {:ok, base_read} =
               ReviewTree.Read.run(
                 %{
                   review_snapshot_id: snap.review_snapshot_id,
                   revision: "base",
                   path: "lib/changed.ex"
                 },
                 fixture.context
               )

      assert base_read.content == "defmodule Changed do\n  def v, do: :base\nend\n"
      assert worktree_identity(fixture.lease.worktree_path) == before
      assert git!(fixture.lease.worktree_path, ["rev-parse", "HEAD"]) == fixture.base_commit

      assert git!(fixture.repo, ["rev-parse", "refs/heads/#{fixture.lease.branch}"]) ==
               fixture.base_commit
    end

    test "later opposite-mode open does not reuse an existing snapshot", %{tmp_dir: tmp_dir} do
      fixture = build_immutable_review_fixture(tmp_dir)

      assert {:ok, snap} =
               WorkspaceLeaseRegistry.open_review_snapshot(
                 fixture.lease.workspace_id,
                 fixture.candidate_commit,
                 Map.put(fixture.context, :candidate_source, "immutable_object")
               )

      assert {:error, :head_commit_mismatch} =
               WorkspaceLeaseRegistry.open_review_snapshot(
                 fixture.lease.workspace_id,
                 fixture.candidate_commit,
                 fixture.context
               )

      assert {:error, :head_commit_mismatch} =
               WorkspaceLeaseRegistry.open_review_snapshot(
                 fixture.lease.workspace_id,
                 fixture.candidate_commit,
                 Map.put(fixture.context, :candidate_source, "workspace_branch")
               )

      assert {:ok, resolved} =
               WorkspaceLeaseRegistry.resolve_review_snapshot(
                 snap.review_snapshot_id,
                 fixture.context
               )

      assert resolved.review_snapshot_id == snap.review_snapshot_id

      branch_fixture = build_review_fixture(tmp_dir, prefix: "opp_branch")

      assert {:ok, branch_snap} =
               WorkspaceLeaseRegistry.open_review_snapshot(
                 branch_fixture.lease.workspace_id,
                 branch_fixture.candidate_commit,
                 branch_fixture.context
               )

      assert {:error, :head_commit_mismatch} =
               WorkspaceLeaseRegistry.open_review_snapshot(
                 branch_fixture.lease.workspace_id,
                 branch_fixture.candidate_commit,
                 Map.put(branch_fixture.context, :candidate_source, "immutable_object")
               )

      assert {:ok, still} =
               WorkspaceLeaseRegistry.resolve_review_snapshot(
                 branch_snap.review_snapshot_id,
                 branch_fixture.context
               )

      assert still.review_snapshot_id == branch_snap.review_snapshot_id
    end

    @tag timeout: 120_000
    test "security regression: immutable open requires a matching evidence ref", %{
      tmp_dir: tmp_dir
    } do
      unpinned = build_immutable_review_fixture(tmp_dir, prefix: "absent_ev", pin?: false)

      assert {:error, :evidence_ref_lost_after_create} =
               WorkspaceLeaseRegistry.open_review_snapshot(
                 unpinned.lease.workspace_id,
                 unpinned.candidate_commit,
                 Map.put(unpinned.context, :candidate_source, "immutable_object")
               )

      other = build_immutable_review_fixture(tmp_dir, prefix: "mismatch_ev", pin?: false)

      assert {:ok, %{hidden_ref: _}} =
               Git.pin_task_workspace_commit(
                 other.repo,
                 other.task_id,
                 other.lease.workspace_id,
                 other.base_commit
               )

      assert {:error, :evidence_ref_oid_mismatch} =
               WorkspaceLeaseRegistry.open_review_snapshot(
                 other.lease.workspace_id,
                 other.candidate_commit,
                 Map.put(other.context, :candidate_source, "immutable_object")
               )
    end

    @tag timeout: 120_000
    test "security regression: immutable open rejects worktree changes and invalid selectors without mutation",
         %{
           tmp_dir: tmp_dir
         } do
      fixture = build_immutable_review_fixture(tmp_dir)
      opts = Map.put(fixture.context, :candidate_source, "immutable_object")
      worktree = fixture.lease.worktree_path
      before = worktree_identity(worktree)
      evidence_before = git!(fixture.repo, ["rev-parse", fixture.evidence_ref])

      File.write!(Path.join(worktree, "dirty.txt"), "x\n")

      assert {:error, :dirty_workspace} =
               WorkspaceLeaseRegistry.open_review_snapshot(
                 fixture.lease.workspace_id,
                 fixture.candidate_commit,
                 opts
               )

      File.rm!(Path.join(worktree, "dirty.txt"))
      assert worktree_identity(worktree) == before

      indexed = build_immutable_review_fixture(tmp_dir, prefix: "index_mod")
      File.write!(Path.join(indexed.lease.worktree_path, "lib/changed.ex"), "staged\n")
      git!(indexed.lease.worktree_path, ["add", "lib/changed.ex"])

      assert {:error, :dirty_workspace} =
               WorkspaceLeaseRegistry.open_review_snapshot(
                 indexed.lease.workspace_id,
                 indexed.candidate_commit,
                 Map.put(indexed.context, :candidate_source, "immutable_object")
               )

      moved = build_immutable_review_fixture(tmp_dir, prefix: "moved_head")
      git!(moved.lease.worktree_path, ["commit", "--allow-empty", "-m", "move head"])

      assert {:error, :head_commit_mismatch} =
               WorkspaceLeaseRegistry.open_review_snapshot(
                 moved.lease.workspace_id,
                 moved.candidate_commit,
                 Map.put(moved.context, :candidate_source, "immutable_object")
               )

      assert {:error, :not_found} =
               WorkspaceLeaseRegistry.open_review_snapshot(
                 "ws_missing_immutable_review",
                 fixture.candidate_commit,
                 opts
               )

      missing = String.duplicate("b", 40)

      assert {:error, _} =
               WorkspaceLeaseRegistry.open_review_snapshot(
                 fixture.lease.workspace_id,
                 missing,
                 opts
               )

      assert {:error, :invalid_candidate_source} =
               WorkspaceLeaseRegistry.open_review_snapshot(
                 fixture.lease.workspace_id,
                 fixture.candidate_commit,
                 Map.put(fixture.context, :candidate_source, "immutable")
               )

      mixed =
        fixture.context
        |> Map.put(:candidate_source, "immutable_object")
        |> Map.put("candidate_source", "immutable_object")

      assert {:error, :ambiguous_candidate_source} =
               WorkspaceLeaseRegistry.open_review_snapshot(
                 fixture.lease.workspace_id,
                 fixture.candidate_commit,
                 mixed
               )

      assert git!(fixture.repo, ["rev-parse", fixture.evidence_ref]) == evidence_before
      assert worktree_identity(worktree) == before
    end

    @tag timeout: 120_000
    test "security regression: review source must match the workspace head", %{tmp_dir: tmp_dir} do
      branch_fixture = build_review_fixture(tmp_dir, prefix: "imm_at_candidate")

      assert {:error, :head_commit_mismatch} =
               WorkspaceLeaseRegistry.open_review_snapshot(
                 branch_fixture.lease.workspace_id,
                 branch_fixture.candidate_commit,
                 Map.put(branch_fixture.context, :candidate_source, "immutable_object")
               )

      base_only = build_immutable_review_fixture(tmp_dir, prefix: "branch_at_base")

      assert {:error, :head_commit_mismatch} =
               WorkspaceLeaseRegistry.open_review_snapshot(
                 base_only.lease.workspace_id,
                 base_only.candidate_commit,
                 base_only.context
               )
    end

    @tag timeout: 120_000
    test "security regression: retained immutable workspace reopens only for its owner", %{
      tmp_dir: tmp_dir
    } do
      retained = build_immutable_review_fixture(tmp_dir, prefix: "retained")

      assert {:ok, _} =
               Workspace.Release.run(
                 %{workspace_id: retained.lease.workspace_id, mode: "retain"},
                 retained.context
               )

      retained_opts = Map.put(retained.context, :candidate_source, "immutable_object")

      assert {:error, :not_authorized} =
               WorkspaceLeaseRegistry.open_review_snapshot(
                 retained.lease.workspace_id,
                 retained.candidate_commit,
                 Map.put(retained_opts, :agent_id, retained.principal_id <> "_wrong")
               )

      assert {:ok, retained_snapshot} =
               WorkspaceLeaseRegistry.open_review_snapshot(
                 retained.lease.workspace_id,
                 retained.candidate_commit,
                 retained_opts
               )

      assert retained_snapshot.workspace_id == retained.lease.workspace_id
      assert retained_snapshot.candidate_commit == retained.candidate_commit
    end

    @tag :security_regression
    test "security regression: immutable review tree OIDs ignore refs/replace", %{
      tmp_dir: tmp_dir
    } do
      fixture = build_immutable_review_fixture(tmp_dir, prefix: "imm_replace")
      opts = Map.put(fixture.context, :candidate_source, "immutable_object")
      real_candidate_tree = fixture.candidate_tree_oid
      real_base_tree = fixture.base_tree_oid

      {decoy_candidate, decoy_candidate_tree} =
        object_commit(
          fixture.repo,
          fixture.base_commit,
          "lib/replaced-candidate.ex",
          "replaced-candidate\n",
          tmp_dir
        )

      {decoy_base, decoy_base_tree} =
        object_commit(
          fixture.repo,
          fixture.base_commit,
          "lib/replaced-base.ex",
          "replaced-base\n",
          tmp_dir
        )

      refute decoy_candidate_tree == real_candidate_tree
      refute decoy_base_tree == real_base_tree
      refute decoy_candidate == fixture.candidate_commit
      refute decoy_base == fixture.base_commit

      {_, 0} =
        System.cmd(
          "git",
          ["-C", fixture.repo, "replace", fixture.candidate_commit, decoy_candidate],
          stderr_to_stdout: true
        )

      {_, 0} =
        System.cmd(
          "git",
          ["-C", fixture.repo, "replace", fixture.base_commit, decoy_base],
          stderr_to_stdout: true
        )

      assert replace_aware_tree_oid(fixture.repo, fixture.candidate_commit) ==
               decoy_candidate_tree

      assert replace_aware_tree_oid(fixture.repo, fixture.base_commit) == decoy_base_tree

      before = worktree_identity(fixture.lease.worktree_path)

      assert {:ok, snap} =
               WorkspaceLeaseRegistry.open_review_snapshot(
                 fixture.lease.workspace_id,
                 fixture.candidate_commit,
                 opts
               )

      assert snap.candidate_tree_oid == real_candidate_tree
      assert snap.base_tree_oid == real_base_tree
      refute snap.candidate_tree_oid == decoy_candidate_tree
      refute snap.base_tree_oid == decoy_base_tree

      inspection =
        Workspace.inspect_worktree(fixture.lease.worktree_path, fixture.base_commit)

      assert inspection.dirty == false
      assert inspection.head_commit == fixture.base_commit

      assert {:ok, candidate_read} =
               ReviewTree.Read.run(
                 %{
                   review_snapshot_id: snap.review_snapshot_id,
                   revision: "candidate",
                   path: "lib/changed.ex"
                 },
                 fixture.context
               )

      assert candidate_read.content == "defmodule Changed do\n  def v, do: :candidate\nend\n"

      assert {:ok, base_read} =
               ReviewTree.Read.run(
                 %{
                   review_snapshot_id: snap.review_snapshot_id,
                   revision: "base",
                   path: "lib/changed.ex"
                 },
                 fixture.context
               )

      assert base_read.content == "defmodule Changed do\n  def v, do: :base\nend\n"
      assert worktree_identity(fixture.lease.worktree_path) == before
    end

    @tag :security_regression
    test "security regression: public open_review_snapshot/3 denies wrong-task without mutation",
         %{
           tmp_dir: tmp_dir
         } do
      fixture = build_immutable_review_fixture(tmp_dir, prefix: "imm_wrong_task")
      opts = Map.put(fixture.context, :candidate_source, "immutable_object")
      before = worktree_identity(fixture.lease.worktree_path)
      evidence_before = git!(fixture.repo, ["rev-parse", fixture.evidence_ref])

      assert {:ok, snap} =
               WorkspaceLeaseRegistry.open_review_snapshot(
                 fixture.lease.workspace_id,
                 fixture.candidate_commit,
                 opts
               )

      wrong_task =
        Task.async(fn ->
          WorkspaceLeaseRegistry.open_review_snapshot(
            fixture.lease.workspace_id,
            fixture.candidate_commit,
            opts
            |> Map.put(:task_id, "task_wrong_#{System.unique_integer([:positive])}")
          )
        end)

      assert {:error, :not_authorized} = Task.await(wrong_task, @owner_operation_timeout)

      assert {:ok, resolved} =
               WorkspaceLeaseRegistry.resolve_review_snapshot(
                 snap.review_snapshot_id,
                 fixture.context
               )

      assert resolved.review_snapshot_id == snap.review_snapshot_id
      assert worktree_identity(fixture.lease.worktree_path) == before
      assert git!(fixture.repo, ["rev-parse", fixture.evidence_ref]) == evidence_before

      assert {:ok, later} =
               WorkspaceLeaseRegistry.open_review_snapshot(
                 fixture.lease.workspace_id,
                 fixture.candidate_commit,
                 opts
               )

      assert later.review_snapshot_id != snap.review_snapshot_id
      assert worktree_identity(fixture.lease.worktree_path) == before
    end

    @tag :security_regression
    @tag timeout: 120_000
    test "security regression: public open_review_snapshot/3 denies cross-workspace without mutation",
         %{
           tmp_dir: tmp_dir
         } do
      server = start_review_registry()
      fixture_a = build_immutable_review_fixture(tmp_dir, prefix: "imm_xw_a", server: server)
      fixture_b = build_immutable_review_fixture(tmp_dir, prefix: "imm_xw_b", server: server)
      opts_a = Map.put(fixture_a.context, :candidate_source, "immutable_object")
      opts_b = Map.put(fixture_b.context, :candidate_source, "immutable_object")
      before_a = worktree_identity(fixture_a.lease.worktree_path)
      before_b = worktree_identity(fixture_b.lease.worktree_path)
      evidence_a = git!(fixture_a.repo, ["rev-parse", fixture_a.evidence_ref])
      evidence_b = git!(fixture_b.repo, ["rev-parse", fixture_b.evidence_ref])

      assert {:ok, snap_a} =
               WorkspaceLeaseRegistry.open_review_snapshot(
                 fixture_a.lease.workspace_id,
                 fixture_a.candidate_commit,
                 opts_a
               )

      cross_a =
        Task.async(fn ->
          WorkspaceLeaseRegistry.open_review_snapshot(
            fixture_a.lease.workspace_id,
            fixture_a.candidate_commit,
            opts_b
          )
        end)

      cross_b =
        Task.async(fn ->
          WorkspaceLeaseRegistry.open_review_snapshot(
            fixture_b.lease.workspace_id,
            fixture_b.candidate_commit,
            opts_a
          )
        end)

      assert {:error, :not_authorized} = Task.await(cross_a, @owner_operation_timeout)
      assert {:error, :not_authorized} = Task.await(cross_b, @owner_operation_timeout)

      assert {:ok, resolved} =
               WorkspaceLeaseRegistry.resolve_review_snapshot(
                 snap_a.review_snapshot_id,
                 fixture_a.context
               )

      assert resolved.review_snapshot_id == snap_a.review_snapshot_id
      assert worktree_identity(fixture_a.lease.worktree_path) == before_a
      assert worktree_identity(fixture_b.lease.worktree_path) == before_b
      assert git!(fixture_a.repo, ["rev-parse", fixture_a.evidence_ref]) == evidence_a
      assert git!(fixture_b.repo, ["rev-parse", fixture_b.evidence_ref]) == evidence_b

      assert {:ok, later_a} =
               WorkspaceLeaseRegistry.open_review_snapshot(
                 fixture_a.lease.workspace_id,
                 fixture_a.candidate_commit,
                 opts_a
               )

      assert {:ok, snap_b} =
               WorkspaceLeaseRegistry.open_review_snapshot(
                 fixture_b.lease.workspace_id,
                 fixture_b.candidate_commit,
                 opts_b
               )

      assert later_a.review_snapshot_id != snap_a.review_snapshot_id
      assert is_binary(snap_b.review_snapshot_id)
      assert worktree_identity(fixture_a.lease.worktree_path) == before_a
      assert worktree_identity(fixture_b.lease.worktree_path) == before_b
    end
  end

  # -- fixtures -------------------------------------------------------

  defp build_review_fixture(tmp_dir, opts \\ []) do
    prefix = Keyword.get(opts, :prefix, "review")

    repo =
      create_git_repo(Path.join(tmp_dir, "#{prefix}_repo_#{System.unique_integer([:positive])}"))

    File.mkdir_p!(Path.join(repo, "lib"))

    File.write!(Path.join(repo, "lib/related.ex"), """
    defmodule Related do
      def token, do: :RELATED_TOKEN_ALPHA
    end
    """)

    File.write!(Path.join(repo, "lib/changed.ex"), """
    defmodule Changed do
      def v, do: :base
    end
    """)

    git!(repo, ["add", "lib/related.ex", "lib/changed.ex"])
    git!(repo, ["commit", "-m", "base tree"])
    base_commit = git!(repo, ["rev-parse", "HEAD"])
    base_tree_oid = git!(repo, ["rev-parse", "#{base_commit}^{tree}"])

    task_id = "task_#{prefix}_#{System.unique_integer([:positive])}"
    principal_id = "agent_#{prefix}_#{System.unique_integer([:positive])}"
    server = Keyword.get_lazy(opts, :server, &start_review_registry/0)
    context = %{task_id: task_id, agent_id: principal_id, server: server}

    assert {:ok, lease} =
             Workspace.Acquire.run(
               %{
                 repo_path: repo,
                 branch_name: "test/#{prefix}-#{System.unique_integer([:positive])}",
                 worktree_base_dir: Path.join(tmp_dir, "#{prefix}_worktrees"),
                 base_ref: base_commit
               },
               context
             )

    File.write!(Path.join(lease.worktree_path, "lib/changed.ex"), """
    defmodule Changed do
      def v, do: :candidate
    end
    """)

    git!(lease.worktree_path, ["add", "lib/changed.ex"])
    git!(lease.worktree_path, ["commit", "-m", "candidate change"])
    candidate_commit = git!(lease.worktree_path, ["rev-parse", "HEAD"])
    candidate_tree_oid = git!(lease.worktree_path, ["rev-parse", "#{candidate_commit}^{tree}"])

    %{
      repo: repo,
      lease: lease,
      context: context,
      task_id: task_id,
      principal_id: principal_id,
      base_commit: base_commit,
      base_tree_oid: base_tree_oid,
      candidate_commit: candidate_commit,
      candidate_tree_oid: candidate_tree_oid
    }
  end

  defp refute_pid_like(map) when is_map(map) do
    Enum.each(map, fn {_k, v} ->
      refute is_pid(v)
      refute is_reference(v)
      refute is_function(v)
      refute is_struct(v)
    end)
  end

  defp read_candidate(snapshot, context, path) do
    ReviewTree.Read.run(
      %{
        review_snapshot_id: snapshot.review_snapshot_id,
        revision: "candidate",
        path: path
      },
      context
    )
  end

  defp assert_eventually(fun, attempts \\ 50)

  defp assert_eventually(fun, attempts) when attempts > 0 do
    fun.()
  rescue
    error in [ExUnit.AssertionError] ->
      if attempts == 1 do
        reraise error, __STACKTRACE__
      else
        Process.sleep(20)
        assert_eventually(fun, attempts - 1)
      end
  end

  defp git!(path, args) do
    {output, 0} = System.cmd("git", ["-C", path | args], stderr_to_stdout: true)
    String.trim(output)
  end

  defp start_review_registry do
    server = :"review_tree_#{System.unique_integer([:positive])}"

    start_supervised!(
      {WorkspaceLeaseRegistry,
       [
         name: server,
         retention_journal: :disabled,
         linux_dependency_baseline_materializer: Arbor.Actions.TestLinuxBaselineMaterializer
       ]},
      id: server
    )

    server
  end

  defp build_immutable_review_fixture(tmp_dir, opts \\ []) do
    prefix = Keyword.get(opts, :prefix, "imm_review")
    pin? = Keyword.get(opts, :pin?, true)

    repo =
      create_git_repo(Path.join(tmp_dir, "#{prefix}_repo_#{System.unique_integer([:positive])}"))

    File.mkdir_p!(Path.join(repo, "lib"))

    File.write!(Path.join(repo, "lib/related.ex"), """
    defmodule Related do
      def token, do: :RELATED_TOKEN_ALPHA
    end
    """)

    File.write!(Path.join(repo, "lib/changed.ex"), """
    defmodule Changed do
      def v, do: :base
    end
    """)

    git!(repo, ["add", "lib/related.ex", "lib/changed.ex"])
    git!(repo, ["commit", "-m", "base tree"])
    base_commit = git!(repo, ["rev-parse", "HEAD"])
    base_tree_oid = git!(repo, ["rev-parse", "#{base_commit}^{tree}"])

    task_id = "task_#{prefix}_#{System.unique_integer([:positive])}"
    principal_id = "agent_#{prefix}_#{System.unique_integer([:positive])}"
    server = Keyword.get_lazy(opts, :server, &start_review_registry/0)
    context = %{task_id: task_id, agent_id: principal_id, server: server}

    assert {:ok, lease} =
             Workspace.Acquire.run(
               %{
                 repo_path: repo,
                 branch_name: "test/#{prefix}-#{System.unique_integer([:positive])}",
                 worktree_base_dir: Path.join(tmp_dir, "#{prefix}_worktrees"),
                 base_ref: base_commit
               },
               context
             )

    {candidate_commit, candidate_tree_oid} =
      object_commit(
        repo,
        base_commit,
        "lib/changed.ex",
        "defmodule Changed do\n  def v, do: :candidate\nend\n",
        tmp_dir
      )

    evidence_ref =
      if pin? do
        assert {:ok, %{hidden_ref: hidden_ref}} =
                 Git.pin_task_workspace_commit(
                   repo,
                   task_id,
                   lease.workspace_id,
                   candidate_commit
                 )

        hidden_ref
      else
        nil
      end

    %{
      repo: repo,
      lease: lease,
      context: context,
      task_id: task_id,
      principal_id: principal_id,
      base_commit: base_commit,
      base_tree_oid: base_tree_oid,
      candidate_commit: candidate_commit,
      candidate_tree_oid: candidate_tree_oid,
      evidence_ref: evidence_ref
    }
  end

  defp object_commit(repo, parent, path, content, tmp_dir) do
    blob_file = Path.join(tmp_dir, "blob-#{System.unique_integer([:positive])}")
    File.write!(blob_file, content)
    blob = git!(repo, ["hash-object", "-w", blob_file])
    index = Path.join(tmp_dir, "index-#{System.unique_integer([:positive])}")
    git_index!(repo, index, ["read-tree", parent])

    git_index!(repo, index, [
      "update-index",
      "--add",
      "--cacheinfo",
      "100644,#{blob},#{path}"
    ])

    tree = git_index!(repo, index, ["write-tree"])
    File.rm(index)
    commit = git!(repo, ["commit-tree", tree, "-p", parent, "-m", "object candidate"])
    {commit, tree}
  end

  defp git_index!(repo, index, args) do
    {output, 0} =
      System.cmd("git", ["-C", repo | args],
        stderr_to_stdout: true,
        env: [{"GIT_INDEX_FILE", index}]
      )

    String.trim(output)
  end

  defp worktree_identity(worktree) do
    %{
      head: git!(worktree, ["rev-parse", "HEAD"]),
      branch: git!(worktree, ["rev-parse", "--abbrev-ref", "HEAD"]),
      status: git!(worktree, ["status", "--porcelain", "-z"]),
      index: git!(worktree, ["write-tree"])
    }
  end

  defp replace_aware_tree_oid(repo, commit) do
    {output, 0} =
      System.cmd(
        "git",
        ["-C", repo, "rev-parse", "--verify", "#{commit}^{tree}"],
        stderr_to_stdout: true,
        env: [{"GIT_NO_REPLACE_OBJECTS", nil}]
      )

    String.trim(output)
  end
end
