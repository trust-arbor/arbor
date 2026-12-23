defmodule Arbor.AI.AcpSession.ToolProfileCoreTest do
  use ExUnit.Case, async: true
  @moduletag :fast

  alias Arbor.AI.AcpSession.ToolProfileCore, as: Core

  defp modes(map), do: fn uri -> Map.get(map, uri, :deny) end

  test "security regression: shell tools stay askable even when their ACP policy is auto" do
    profile = Core.derive(["arbor://acp/tool/Bash", "arbor://acp/tool/Read"], fn _ -> :auto end)
    assert profile.allowed_tools == ["Read"]
    assert profile.gated_tools == ["Bash"]
    refute "Bash" in Core.adapter_opts(profile)[:allowed_tools]
  end

  test "no tool capabilities → nothing allowed, everything unlisted denied" do
    profile =
      Core.derive(["arbor://memory/write", "arbor://orchestrator/execute"], fn _ -> :auto end)

    assert profile == %{
             allowed_tools: [],
             gated_tools: [],
             wildcard?: false,
             deny_unlisted?: true
           }

    assert Core.adapter_opts(profile) == [
             tools: [],
             allowed_tools: [],
             askable_tools: [],
             deny_unlisted_tools: true
           ]
  end

  test "exact tool capabilities split by trust mode" do
    uris = [
      "arbor://acp/tool/Read",
      "arbor://acp/tool/Bash",
      "arbor://acp/tool/Edit",
      "arbor://acp/tool/Read"
    ]

    profile =
      Core.derive(
        uris,
        modes(%{
          "arbor://acp/tool/Read" => :auto,
          "arbor://acp/tool/Bash" => :gated,
          "arbor://acp/tool/Edit" => :deny
        })
      )

    assert profile.allowed_tools == ["Read"]
    assert profile.gated_tools == ["Bash"]
    refute profile.wildcard?
    assert profile.deny_unlisted?

    assert Core.adapter_opts(profile) == [
             tools: ["Bash", "Read"],
             allowed_tools: ["Read"],
             askable_tools: ["Bash"],
             deny_unlisted_tools: true
           ]
  end

  test "a wildcard capability leaves the launch unrestricted" do
    for wildcard <- ["arbor://acp/tool/**", "arbor://acp/tool/*"] do
      profile = Core.derive([wildcard, "arbor://acp/tool/Read"], fn _ -> :auto end)
      assert profile.wildcard?
      refute profile.deny_unlisted?
      assert profile.allowed_tools == ["Read"]
      assert Core.adapter_opts(profile) == []
    end
  end

  # The bare address belongs to the actions that start and use a session.
  test "security regression: only a wildcard offers every tool" do
    for {uri, tools} <- [
          {"arbor://acp/tool", ["Read"]},
          {"arbor://acp/tool/", ["Read"]},
          {"arbor://acp/tool/Glob/**", ["Glob", "Read"]},
          {"arbor://acp/tool/Glob/*", ["Read"]},
          {"arbor://acp/tool/Glob/x", ["Read"]}
        ] do
      profile = Core.derive([uri, "arbor://acp/tool/Read"], fn _ -> :auto end)
      refute profile.wildcard?, "#{uri} offered every tool"
      assert profile.deny_unlisted?
      assert Core.adapter_opts(profile)[:tools] == tools
    end
  end

  test "security regression: a tool is not approved in advance when Arbor can answer its request" do
    uris = Enum.map(~w(Edit Grep Read WebFetch edit read), &"arbor://acp/tool/#{&1}")
    profile = Core.derive(uris, fn _ -> :auto end)

    # Claude Code asks for Edit as `edit` and for Read as `read`. Nothing here
    # would answer `search` or `fetch`, so those two stay approved.
    assert profile.gated_tools == ["Edit", "Read"]
    assert profile.allowed_tools == ["Grep", "WebFetch"]
  end

  test "names that no launch list knows are left out of it" do
    uris =
      Enum.map(
        ~w(edit grep list_dir read read_file search search_replace),
        &"arbor://acp/tool/#{&1}"
      )

    assert Core.adapter_opts(Core.derive(uris, fn _ -> :auto end))[:tools] == []
  end

  test "malformed tool names and a raising mode function fail closed" do
    profile =
      Core.derive(
        ["arbor://acp/tool/", "arbor://acp/tool/bad name", "arbor://acp/tool/Ok"],
        fn _ -> raise "boom" end
      )

    assert profile.allowed_tools == []
    assert profile.gated_tools == []
  end

  test "non-list input yields the closed profile" do
    assert Core.derive(nil, fn _ -> :auto end).deny_unlisted?
  end
end
