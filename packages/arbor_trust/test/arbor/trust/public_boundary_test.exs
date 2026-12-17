defmodule Arbor.Trust.PublicBoundaryTest do
  use ExUnit.Case, async: true

  @root_file Path.expand("../../../lib/arbor/trust.ex", __DIR__)

  test "Config remains available to tests but is private in production" do
    {:defmodule, _, [_module, [do: body]]} =
      @root_file |> File.read!() |> Code.string_to_quoted!()

    expressions =
      case body do
        {:__block__, _, nodes} -> nodes
        node -> [node]
      end

    branches =
      for {:if, _, [condition, branches]} <- expressions,
          Macro.to_string(condition) == "Mix.env() == :test",
          do: branches

    assert [branches] = branches

    test_opts = branches |> Keyword.fetch!(:do) |> boundary_opts()
    production_opts = branches |> Keyword.fetch!(:else) |> boundary_opts()

    assert Keyword.fetch!(test_opts, :top_level?) == true
    assert Keyword.fetch!(production_opts, :top_level?) == true

    assert Macro.to_string(Keyword.fetch!(test_opts, :deps)) ==
             Macro.to_string(Keyword.fetch!(production_opts, :deps))

    test_exports = test_opts |> Keyword.fetch!(:exports) |> Enum.map(&Macro.to_string/1)

    production_exports =
      production_opts |> Keyword.fetch!(:exports) |> Enum.map(&Macro.to_string/1)

    assert "Config" in test_exports
    refute "Config" in production_exports
    assert test_exports -- ["Config"] == production_exports

    view = Boundary.Mix.View.build()

    assert %{name: Arbor.Trust, exports: exports} =
             Boundary.for_module(view, Arbor.Trust.Config)

    assert Arbor.Trust.Config in exports
  end

  defp boundary_opts({:use, _, [{:__aliases__, _, [:Boundary]}, opts]}), do: opts
end
