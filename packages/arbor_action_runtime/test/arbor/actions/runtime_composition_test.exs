defmodule Arbor.Actions.RuntimeCompositionTest do
  use ExUnit.Case, async: false

  @moduletag :fast
  @probe Path.expand("../../support/runtime_composition_probe.exs", __DIR__)
  @config Path.expand("../../../lib/arbor/actions/runtime/config.ex", __DIR__)

  for {mode, description} <- [
        {"catalogue_unavailable",
         "unconfigured catalogue values raise instead of hiding availability"},
        {"approved_principal", "invalid approved principals refuse before receipt issuance"},
        {"unbound", "isolated unbound composition fails execution closed without starting hosts"},
        {"bound", "compiled selection and exact policy snapshots preserve the bound contract"},
        {"approval_unconfigured",
         "security regression: missing runtime bindings refuse approval before receipt issuance"},
        {"configured_precedence",
         "configured memory admission and audit precede principal rejection"},
        {"special", "special admission preserves source and receipt scopes and custody cleanup"}
      ] do
    test description do
      mode = unquote(mode)

      paths =
        Enum.filter(:code.get_path(), fn path ->
          app = path |> List.to_string() |> Path.dirname() |> Path.basename()

          not String.starts_with?(app, "arbor_") or
            app in ["arbor_action_runtime", "arbor_kernel", "arbor_support"]
        end)

      args = Enum.flat_map(paths, &["-pa", List.to_string(&1)])

      {output, status} =
        System.cmd("elixir", args ++ [@probe, mode, @config],
          stderr_to_stdout: true,
          env: [{"ERL_FLAGS", "+S 2:2"}]
        )

      assert status == 0, output
      assert output =~ "RUNTIME_COMPOSITION_PROBE_OK:" <> mode
    end
  end
end
