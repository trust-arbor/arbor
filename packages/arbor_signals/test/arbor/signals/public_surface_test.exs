defmodule Arbor.Signals.PublicSurfaceTest do
  use ExUnit.Case, async: true

  @moduletag :fast
  @root_file Path.expand("../../../lib/arbor/signals.ex", __DIR__)

  test "telemetry attachment belongs to the Signals facade" do
    assert Code.ensure_loaded?(Arbor.Signals)

    for {name, arity} <- [
          attach_logger: 1,
          attach_logger: 2,
          attach_bridge: 1,
          attach_bridge: 2,
          detach: 1
        ] do
      assert function_exported?(Arbor.Signals, name, arity)
    end

    refute "Telemetry" in production_boundary_exports()
  end

  defp production_boundary_exports do
    ast = @root_file |> File.read!() |> Code.string_to_quoted!()

    {_ast, exports} =
      Macro.prewalk(ast, nil, fn
        {:use, _, [{:__aliases__, _, [:Boundary]}, opts]} = form, _acc
        when is_list(opts) ->
          {form, Keyword.fetch!(opts, :exports)}

        form, acc ->
          {form, acc}
      end)

    assert is_list(exports)
    Enum.map(exports, &Macro.to_string/1)
  end
end
