defmodule Arbor.Actions.Security.UriInventoryTest do
  use ExUnit.Case, async: true

  @moduletag :fast

  alias Arbor.Actions.Security.UriInventory

  setup do
    dir = Path.join(System.tmp_dir!(), "uriinv_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(dir) end)
    {:ok, dir: dir}
  end

  defp row_for(rows, ns), do: Enum.find(rows, &(&1.namespace == ns))

  test "security regression: a cold catalogue remains part of the public URI inventory", %{
    dir: dir
  } do
    File.write!(
      Path.join(dir, "cold.ex"),
      "defmodule UriColdFixture do\n def resource, do: \"arbor://fs/cold/fixture\"\nend\n"
    )

    probe = Path.expand("../../../support/uri_inventory_cold_probe.exs", __DIR__)

    config =
      Path.expand(
        "../../../../../../packages/arbor_action_runtime/lib/arbor/actions/runtime/config.ex",
        __DIR__
      )

    args = Enum.flat_map(:code.get_path(), &["-pa", List.to_string(&1)])

    {output, status} =
      System.cmd("elixir", args ++ [probe, dir, config],
        stderr_to_stdout: true,
        env: [{"ERL_FLAGS", "+S 2:2"}]
      )

    assert status == 0, output
    assert output =~ "URI_INVENTORY_COLD_PROBE_OK"
  end

  test "reports an unregistered namespace as a triage gap", %{dir: dir} do
    File.write!(Path.join(dir, "a.ex"), """
    defmodule A do
      @grant %{resource_uri: "arbor://zzznotreal/do/thing"}
      def g, do: @grant
    end
    """)

    row = row_for(UriInventory.build(dir), "zzznotreal")
    assert row.in_registry == false
    assert row.uncovered == ["arbor://zzznotreal/do/thing"]
    assert row.recommendation =~ "TRIAGE"
    assert "a.ex" in Enum.map(row.files, &Path.basename/1)
  end

  test "flags a grant-only URI authorized at a call-site as REGISTER", %{dir: dir} do
    File.write!(Path.join(dir, "auth.ex"), """
    defmodule Auth do
      def go(id), do: Arbor.Security.authorize("a", "arbor://zzzauth/do/\#{id}", :execute)
    end
    """)

    row = row_for(UriInventory.build(dir), "zzzauth")
    assert row.authorized_at_callsite == true
    assert row.recommendation =~ "authorized at call-site"
  end

  test "names exactly the authorized URIs that are not registered", %{dir: dir} do
    File.write!(Path.join(dir, "mixed.ex"), """
    defmodule Mixed do
      @manage "arbor://zzzattr/manage"
      @payload "arbor://zzzattr/only/signed"
      def manage(id), do: Arbor.Security.authorize(id, @manage, :execute)
      def read(id), do: Arbor.Security.authorize(id, "arbor://fs/read/docs", :read)
      def payload, do: @payload
    end
    """)

    # A package's fetched dependencies and its example host are not its source.
    for folder <- ["pkg/deps/dep", "pkg/_build/x", "pkg/examples/host"] do
      File.mkdir_p!(Path.join(dir, folder))

      File.write!(Path.join([dir, folder, "other.ex"]), """
      defmodule Other do
        def go(id), do: Arbor.Security.authorize(id, "arbor://zzzother/x", :execute)
      end
      """)
    end

    rows = UriInventory.build([dir])
    assert row_for(rows, "zzzattr").denied_at_callsite == ["arbor://zzzattr/manage"]
    assert row_for(rows, "fs").denied_at_callsite == []
    refute row_for(rows, "zzzother")
  end

  test "classifies a grant-only URI with no call-site as likely-stale", %{dir: dir} do
    File.write!(Path.join(dir, "grant.ex"), """
    defmodule Grant do
      @grant %{resource_uri: "arbor://zzzstale/write/self/*"}
      def g, do: @grant
    end
    """)

    row = row_for(UriInventory.build(dir), "zzzstale")
    assert row.authorized_at_callsite == false
    assert row.recommendation =~ "likely stale"
  end

  test "a registered namespace has no gap", %{dir: dir} do
    File.write!(Path.join(dir, "b.ex"), """
    defmodule B do
      def g, do: "arbor://fs/read/docs"
    end
    """)

    row = row_for(UriInventory.build(dir), "fs")
    assert row.in_registry == true
    assert row.uncovered == []
    assert row.recommendation == "ok"
  end

  test "reports registered prefixes with no code literal usage", %{dir: dir} do
    File.write!(Path.join(dir, "live.ex"), """
    defmodule Live do
      def uri, do: "arbor://live/read/item"
    end
    """)

    dead =
      UriInventory.dead_registry_prefixes(
        dir,
        ["arbor://live/read", "arbor://dead/write"],
        generated_prefixes: []
      )

    assert [%{prefix: "arbor://dead/write", recommendation: recommendation}] = dead
    assert recommendation =~ "TRIAGE"
  end

  test "does not report generated action prefixes as dead", %{dir: dir} do
    assert [] =
             UriInventory.dead_registry_prefixes(
               dir,
               ["arbor://action/generated/tool"],
               generated_prefixes: ["arbor://action/generated/tool"]
             )
  end
end

defmodule Arbor.Actions.Security.UriInventoryDriftTest do
  use ExUnit.Case, async: true

  @moduletag :integration

  alias Arbor.Actions.Security.UriInventory

  # Tests run inside the app's folder, so the roots have to be absolute.
  @repo_root Path.expand("../../../../../..", __DIR__)

  # SystemAuthority decides these itself and does not ask the registry.
  @kernel_rights ["arbor://security/identity/endorse/"]

  # An unregistered URI is refused wherever the registry is enforced, which is
  # dev and prod but not the tests. Until 2026-12-23 this guard looked for "apps"
  # below the app's own folder, found no file and passed.
  test "security regression: every URI that reaches an authorization call is registered" do
    rows = UriInventory.build(Enum.map(["apps", "packages"], &Path.join(@repo_root, &1)))

    for {namespace, library} <- [{"consensus", "arbor_consensus"}, {"security", "arbor_trust"}] do
      row = Enum.find(rows, &(&1.namespace == namespace))
      assert row.authorized_at_callsite, "#{namespace} is used in #{library}: was it scanned?"
    end

    assert Enum.flat_map(rows, & &1.denied_at_callsite) -- @kernel_rights == []
  end
end
