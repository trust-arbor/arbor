defmodule Arbor.RepoGuards.NativeNoticeMailboxPublicSurfaceTest do
  use ExUnit.Case, async: true

  @moduletag :fast

  @consumer_apps [:arbor_agent, :arbor_capabilities]

  test "compiled callers use the Notices mailbox validator" do
    root_callers =
      Enum.flat_map(@consumer_apps, fn app ->
        beam_paths = Path.wildcard(Path.join(Application.app_dir(app, "ebin"), "Elixir.*.beam"))
        assert beam_paths != [], "missing compiled modules for #{app}"

        Enum.flat_map(beam_paths, fn path ->
          {:ok, {module, [imports: imports]}} =
            :beam_lib.chunks(String.to_charlist(path), [:imports])

          if {Arbor.Security, :validate_native_notice_mailbox, 2} in imports,
            do: [module],
            else: []
        end)
      end)

    assert root_callers == [],
           "modules call root Arbor.Security.validate_native_notice_mailbox/2: #{inspect(root_callers)}"
  end
end
