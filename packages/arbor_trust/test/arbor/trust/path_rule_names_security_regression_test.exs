defmodule Arbor.Trust.PathRuleNamesSecurityRegressionTest do
  @moduledoc """
  Security regression: a rule about a path was matched by spelling only.

  With `arbor://fs/read/srv/app/secrets` at `:block`, a link to the file, another
  path to the directory, or `SECRETS` on a volume that ignores letter case reached
  the same file under the mode of the directory above it.
  """
  use ExUnit.Case, async: false

  alias Arbor.Trust.Policy
  alias Arbor.Trust
  alias Arbor.Trust.{Manager, Store}

  @moduletag :fast
  @moduletag :security_regression

  @ignores_case File.dir?(String.upcase(__DIR__))

  setup do
    start_supervised!({Store, []})
    start_supervised!({Manager, [circuit_breaker: false, decay: false, event_store: false]})

    {:ok, tmp} = Arbor.Common.SafePath.resolve_real(System.tmp_dir!())
    root = Path.join(tmp, "path_rule_names_#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf!(root) end)

    work = Path.join(root, "work")
    File.mkdir_p!(Path.join(work, "secrets"))
    File.write!(Path.join(work, "secrets/key.txt"), "key")
    File.write!(Path.join(work, "plain.txt"), "plain")
    File.ln_s!("secrets/key.txt", Path.join(work, "note.txt"))
    File.ln_s!("secrets", Path.join(work, "folder"))
    File.ln_s!("secrets/new.txt", Path.join(work, "draft.txt"))
    File.ln_s!(work, Path.join(root, "alias"))

    {:ok, root: root, work: work}
  end

  for mode <- [:block, :ask] do
    test "security regression: a #{mode} rule holds for every name of the file", ctx do
      agent_id = agent(%{read("") => :auto, read(ctx.work <> "/secrets") => unquote(mode)})

      for name <- [
            "work/secrets/key.txt",
            "work/note.txt",
            "work/folder/key.txt",
            "work/folder",
            "work/draft.txt",
            "alias/secrets/key.txt",
            "alias/note.txt",
            "alias/secrets/not_there_yet.txt"
          ] do
        assert {name, mode(agent_id, ctx, name)} == {name, unquote(mode)}
      end

      for name <- ["work/plain.txt", "alias/plain.txt", "work"],
          do: assert({name, mode(agent_id, ctx, name)} == {name, :auto})
    end
  end

  test "security regression: a rule written with a link holds for the real path", ctx do
    for name <- ["/alias/secrets", "/work/folder"] do
      agent_id = agent(%{read("") => :auto, read(ctx.root <> name) => :block})

      assert mode(agent_id, ctx, "work/secrets/key.txt") == :block
      assert mode(agent_id, ctx, "work/note.txt") == :block
      assert mode(agent_id, ctx, "work/plain.txt") == :auto
    end
  end

  # Such a rule can no longer be written, but older profiles have them.
  test "security regression: a trailing wildcard in a stored rule changes nothing", ctx do
    agent_id = agent(%{})
    rules = %{read("") => :auto, read(ctx.work <> "/secrets/**") => :block}
    {:ok, _profile} = Store.update_profile(agent_id, &%{&1 | rules: rules})

    assert mode(agent_id, ctx, "work/note.txt") == :block
  end

  test "security regression: a link does not lead out of the directory that a rule opens", ctx do
    File.mkdir_p!(Path.join(ctx.work, "public"))
    File.ln_s!("../plain.txt", Path.join(ctx.work, "public/link.txt"))
    agent_id = agent(%{read(ctx.work <> "/public") => :auto})

    assert mode(agent_id, ctx, "work/public/own.txt") == :auto
    assert mode(agent_id, ctx, "work/public/link.txt") == :ask
  end

  test "security regression: the explanation names the rule about the file", ctx do
    agent_id = agent(%{read("") => :auto, read(ctx.work <> "/secrets") => :ask})
    rule = {read(ctx.work <> "/secrets"), :ask}
    note = read(ctx.work <> "/note.txt")

    assert %{resource_uri: ^note, effective_mode: :ask, user_match: ^rule} =
             Policy.explain(agent_id, note)
  end

  test "security regression: letter case does not hide a file that is still to be created", ctx do
    agent_id = agent(%{read("") => :auto, read(ctx.work <> "/.env") => :block})
    assert mode(agent_id, ctx, "work/.ENV") == :block
  end

  unless @ignores_case, do: @tag(skip: "this volume keeps upper and lower case apart")

  test "security regression: another letter case names the same file", ctx do
    agent_id = agent(%{read("") => :auto, read(ctx.work <> "/secrets") => :block})

    for name <- ["work/SECRETS/key.txt", "WORK/secrets/KEY.TXT", "work/Folder/key.txt"],
        do: assert({name, mode(agent_id, ctx, name)} == {name, :block})
  end

  test "a rule that opens a directory does not open it under another name", ctx do
    agent_id = agent(%{read(ctx.work) => :auto})

    assert mode(agent_id, ctx, "work/plain.txt") == :auto
    assert mode(agent_id, ctx, "alias/plain.txt") == :ask
  end

  test "rules about other operations and other directories stay out of it", ctx do
    File.mkdir_p!(Path.join(ctx.work, "other/secrets"))
    write_rule = "arbor://fs/write#{ctx.work}/secrets"
    agent_id = agent(%{read("") => :auto, write_rule => :block})

    for name <- ["work/note.txt", "work/secrets/key.txt", "work/other/secrets/key.txt"],
        do: assert({name, mode(agent_id, ctx, name)} == {name, :auto})

    assert mode(agent(%{}), ctx, "work/note.txt") == :ask
  end

  defp read(path), do: "arbor://fs/read" <> path

  defp mode(agent_id, ctx, name),
    do: Policy.effective_mode(agent_id, read(Path.join(ctx.root, name)))

  defp agent(rules) do
    agent_id = "agent_path_names_#{System.unique_integer([:positive])}"
    {:ok, _profile} = Trust.ensure_trust_profile(agent_id, baseline: :ask, rules: rules)
    agent_id
  end
end
