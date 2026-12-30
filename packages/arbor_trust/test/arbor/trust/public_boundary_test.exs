defmodule Arbor.Trust.PublicBoundaryTest do
  use ExUnit.Case, async: true

  @root_file Path.expand("../../../lib/arbor/trust.ex", __DIR__)

  test "policy queries have one canonical public module" do
    Code.ensure_loaded!(Arbor.Trust)
    Code.ensure_loaded!(Arbor.Trust.Policy)

    queries = [
      {:preset_rules, :preset_rules, 1},
      {:effective_mode, :effective_mode, 2},
      {:effective_mode, :effective_mode, 3},
      {:explain, :explain, 2},
      {:explain, :explain, 3},
      {:policy_allowed?, :allowed?, 2},
      {:confirmation_mode, :confirmation_mode, 2},
      {:confirmation_mode, :confirmation_mode, 3},
      {:egress_mode, :egress_mode, 2}
    ]

    for {old_name, canonical_name, arity} <- queries do
      assert function_exported?(Arbor.Trust.Policy, canonical_name, arity)
      refute function_exported?(Arbor.Trust, old_name, arity)
    end

    assert function_exported?(Arbor.Trust, :frozen?, 2)
  end

  test "implementation owners remain available to fixtures but are private in production" do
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

    test_only_exports = ~w(CapabilityGrantOwner Config Manager Supervisor)

    for name <- test_only_exports do
      assert name in test_exports
      refute name in production_exports
    end

    assert test_exports -- test_only_exports == production_exports

    view = Boundary.Mix.View.build()

    for name <- test_only_exports do
      module = Module.concat(Arbor.Trust, name)
      assert %{name: Arbor.Trust, exports: exports} = Boundary.for_module(view, module)
      assert module in exports
    end
  end

  defp boundary_opts({:use, _, [{:__aliases__, _, [:Boundary]}, opts]}), do: opts
end
