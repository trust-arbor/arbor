defmodule Arbor.Actions.RuntimeCompositionTest do
  use ExUnit.Case, async: false

  @moduletag :fast
  @probe Path.expand("../../support/runtime_composition_probe.exs", __DIR__)
  @config Path.expand("../../../lib/arbor/actions/runtime/config.ex", __DIR__)

  for mode <- ["unbound", "bound"] do
    test "isolated #{mode} composition preserves the approved runtime contract" do
      mode = unquote(mode)
      elixir = System.find_executable("elixir") || raise "pinned Elixir executable unavailable"

      paths =
        Enum.filter(:code.get_path(), fn path ->
          app = path |> List.to_string() |> Path.dirname() |> Path.basename()

          not String.starts_with?(app, "arbor_") or
            app in ["arbor_action_runtime", "arbor_kernel", "arbor_support"]
        end)

      args = Enum.flat_map(paths, &["-pa", List.to_string(&1)])

      {output, status} =
        System.cmd(elixir, args ++ [@probe, mode, @config],
          stderr_to_stdout: true,
          env: [{"ERL_FLAGS", "+S 2:2"}]
        )

      assert status == 0, output
      assert output =~ "RUNTIME_COMPOSITION_PROBE_OK:" <> mode
    end
  end
end
