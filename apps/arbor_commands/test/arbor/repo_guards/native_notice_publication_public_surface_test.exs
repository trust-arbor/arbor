defmodule Arbor.RepoGuards.NativeNoticePublicationPublicSurfaceTest do
  use ExUnit.Case, async: true

  @moduletag :fast

  @consumer_apps [:arbor_comms, :arbor_persistence_host]
  @root_imports [
    {Arbor.Security, :validate_notice_publication_scope, 1},
    {Arbor.Security, :validate_notice_publication_value, 2},
    {Arbor.Security, :notice_publication_facts_digest, 2}
  ]

  test "compiled consumers use the Notices facade for publication facts" do
    root_callers =
      Enum.flat_map(@consumer_apps, fn app ->
        beam_paths = Path.wildcard(Path.join(Application.app_dir(app, "ebin"), "Elixir.*.beam"))
        assert beam_paths != [], "missing compiled modules for #{app}"

        Enum.flat_map(beam_paths, fn path ->
          {:ok, {module, [imports: imports]}} =
            :beam_lib.chunks(String.to_charlist(path), [:imports])

          for import <- imports, import in @root_imports, do: {module, import}
        end)
      end)

    assert root_callers == [],
           "modules call root notice publication methods: #{inspect(root_callers)}"
  end
end
