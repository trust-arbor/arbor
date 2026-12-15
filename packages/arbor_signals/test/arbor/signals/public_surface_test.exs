defmodule Arbor.Signals.PublicSurfaceTest do
  use ExUnit.Case, async: false

  @moduletag :fast
  @root_file Path.expand("../../../lib/arbor/signals.ex", __DIR__)

  alias Arbor.Signals.Config.Testing

  setup do
    Testing.isolate_namespace()
    :ok
  end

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

    refute "Telemetry" in boundary_exports().production
  end

  test "configuration getters stay on the facade and Config is test-only" do
    assert Code.ensure_loaded?(Arbor.Signals)

    for {name, key, values} <- [
          {:start_children?, :start_children, [true, false, nil]},
          {:durable_sink_module, :durable_sink_module, [nil, __MODULE__.Sink, "invalid"]},
          {:authorizer, :authorizer,
           [__MODULE__.Authorizer, Arbor.Signals.Adapters.CapabilityAuthorizer]},
          {:relay_enabled?, :relay_enabled, [true, false, nil]}
        ] do
      assert function_exported?(Arbor.Signals, name, 0)

      for value <- values do
        Testing.put(key, value)
        assert apply(Arbor.Signals, name, []) == value
        assert apply(Arbor.Signals, name, []) == apply(Arbor.Signals.Config, name, [])
      end
    end

    %{test: test_exports, production: production_exports} = boundary_exports()
    assert "Config" in test_exports
    refute "Config" in production_exports

    assert Enum.sort(test_exports) ==
             Enum.sort(["Config", "Relay", "Store", "TopicKeys" | production_exports])
  end

  test "raw topic keys stay test-only at the Boundary" do
    %{test: test_exports, production: production_exports} = boundary_exports()

    assert "TopicKeys" in test_exports
    refute "TopicKeys" in production_exports
  end

  test "relay stays test-only at the Boundary" do
    %{test: test_exports, production: production_exports} = boundary_exports()

    assert "Relay" in test_exports
    refute "Relay" in production_exports
  end

  test "raw store stays test-only at the Boundary" do
    %{test: test_exports, production: production_exports} = boundary_exports()

    assert "Store" in test_exports
    refute "Store" in production_exports
  end

  defp boundary_exports do
    ast = @root_file |> File.read!() |> Code.string_to_quoted!()

    {_ast, clauses} =
      Macro.prewalk(ast, nil, fn
        {:if, _,
         [
           condition,
           [
             do: {:use, _, [{:__aliases__, _, [:Boundary]}, test_opts]},
             else: {:use, _, [{:__aliases__, _, [:Boundary]}, production_opts]}
           ]
         ]} =
            form,
        _acc ->
          {form, {condition, test_opts, production_opts}}

        form, acc ->
          {form, acc}
      end)

    assert {condition, test_opts, production_opts} = clauses
    assert Macro.to_string(condition) == "Mix.env() == :test"

    test_deps = test_opts |> Keyword.fetch!(:deps) |> Enum.map(&Macro.to_string/1)
    production_deps = production_opts |> Keyword.fetch!(:deps) |> Enum.map(&Macro.to_string/1)
    assert test_deps == production_deps
    assert "{Mix, :compile}" in production_deps

    %{
      test: test_opts |> Keyword.fetch!(:exports) |> Enum.map(&Macro.to_string/1),
      production: production_opts |> Keyword.fetch!(:exports) |> Enum.map(&Macro.to_string/1)
    }
  end
end
