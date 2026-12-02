defmodule Arbor.LLM.CompileOnlyDependencyGuardTest do
  @moduledoc """
  A dependency declared `runtime: false` may be matched on but never called.

  The check reads compiled import tables, so aliases and `defdelegate` cannot
  hide a call.
  """
  use ExUnit.Case, async: true

  @moduletag :fast

  @compile_only [:arbor_signals, :arbor_capabilities]
  test "LLM calls no compile-only dependency" do
    {:ok, llm_modules} = :application.get_key(:arbor_llm, :modules)

    forbidden =
      for app <- @compile_only,
          _ = Application.load(app),
          {:ok, modules} <- [:application.get_key(app, :modules)],
          module <- modules,
          into: MapSet.new(),
          do: module

    assert MapSet.size(forbidden) > 10

    calls =
      for module <- llm_modules,
          not exempt?(module),
          {target, function, arity} <- imports(module),
          MapSet.member?(forbidden, target),
          function != :__struct__,
          do: {module, target, function, arity}

    assert calls == [], "LLM calls a compile-only dependency at runtime: #{inspect(calls)}"
  end

  test "Signals and Capabilities are not started with the LLM application" do
    applications = Application.spec(:arbor_llm, :applications)
    refute :arbor_signals in applications
    refute :arbor_capabilities in applications
  end

  defp exempt?(module) do
    String.starts_with?(Atom.to_string(module), "Elixir.Mix.Tasks.") or
      module.module_info(:compile)
      |> Keyword.get(:source, ~c"")
      |> List.to_string()
      |> String.contains?("/test/support/")
  end

  defp imports(module) do
    with path when is_list(path) <- :code.which(module),
         {:ok, {^module, [imports: imports]}} <- :beam_lib.chunks(path, [:imports]) do
      imports
    else
      _ -> flunk("could not read the import table of #{inspect(module)}")
    end
  end
end
