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

  test "configuration getters stay on the facade and Config is test-only" do
    assert Code.ensure_loaded?(Arbor.Signals)

    for name <- [:start_children?, :durable_sink_module, :authorizer, :relay_enabled?] do
      assert function_exported?(Arbor.Signals, name, 0)
      assert apply(Arbor.Signals, name, []) == apply(Arbor.Signals.Config, name, [])
    end

    assert "Config" in test_boundary_exports()
    refute "Config" in production_boundary_exports()
  end

  defp test_boundary_exports, do: boundary_exports() |> hd()
  defp production_boundary_exports, do: boundary_exports() |> List.last()

  defp boundary_exports do
    ast = @root_file |> File.read!() |> Code.string_to_quoted!()

    {_ast, exports} =
      Macro.prewalk(ast, [], fn
        {:use, _, [{:__aliases__, _, [:Boundary]}, opts]} = form, acc
        when is_list(opts) ->
          names = opts |> Keyword.fetch!(:exports) |> Enum.map(&Macro.to_string/1)
          {form, [names | acc]}

        form, acc ->
          {form, acc}
      end)

    Enum.reverse(exports)
  end
end
