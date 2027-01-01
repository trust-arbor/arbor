defmodule Arbor.Trust.CompileOnlyDependencyGuardTest do
  @moduledoc """
  A dependency declared `runtime: false` may be matched on but never called.

  Trust is a layer on Capabilities and declares it as an ordinary runtime
  dependency (2026-11-21; it used to be compile-only while making 79 live
  calls). Persistence stays compile-only so that a Trust peer does not load
  it. Trust writes to a configured event log through a port.

  The check reads compiled import tables, so aliases and `defdelegate` cannot
  hide a call.
  """
  use ExUnit.Case, async: true

  @moduletag :fast

  @compile_only [:arbor_persistence]
  test "Trust calls no compile-only dependency" do
    {:ok, trust_modules} = :application.get_key(:arbor_trust, :modules)

    forbidden =
      for app <- @compile_only,
          _ = Application.load(app),
          {:ok, modules} <- [:application.get_key(app, :modules)],
          module <- modules,
          into: MapSet.new(),
          do: module

    assert MapSet.size(forbidden) > 10

    calls =
      for module <- trust_modules,
          not exempt?(module),
          {target, function, arity} <- imports(module),
          MapSet.member?(forbidden, target),
          function != :__struct__,
          do: {module, target, function, arity}

    assert calls == [],
           "Trust calls a compile-only dependency at runtime: #{inspect(calls)}"
  end

  test "live-call dependencies are declared for runtime and PubSub stays optional" do
    assert :arbor_capabilities in Application.spec(:arbor_trust, :applications)
    assert :phoenix_pubsub in Application.spec(:arbor_trust, :applications)
    assert :phoenix_pubsub in Application.spec(:arbor_trust, :optional_applications)
    refute :arbor_persistence in Application.spec(:arbor_trust, :applications)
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
