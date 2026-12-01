defmodule Arbor.KernelRuntime.ProviderGateSDKPathFixtureCWDRegressionTest do
  use ExUnit.Case, async: true

  @fixture_files ~w(
    provider_gate_sdk_path_security_regression_test.exs
    provider_gate_sdk_path_validation_security_regression_test.exs
  )

  test "SDK path fixtures never change the BEAM-wide working directory" do
    for fixture <- @fixture_files do
      path = Path.join(__DIR__, fixture)
      quoted = path |> File.read!() |> Code.string_to_quoted!()

      {_quoted, cwd_calls} =
        Macro.prewalk(quoted, [], fn
          {{:., metadata, [{:__aliases__, _, [:File]}, function]}, _, _args} = node, calls
          when function in [:cd, :cd!] ->
            {node, [{function, metadata[:line]} | calls]}

          node, calls ->
            {node, calls}
        end)

      assert cwd_calls == [],
             "#{fixture} changes the global working directory: #{inspect(cwd_calls)}"
    end
  end
end
