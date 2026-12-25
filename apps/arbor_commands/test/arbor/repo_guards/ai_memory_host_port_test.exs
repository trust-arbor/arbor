defmodule Arbor.RepoGuards.AIMemoryHostPortTest do
  use ExUnit.Case, async: true

  @moduletag :fast
  @root Path.expand("../../../../..", __DIR__)

  test "AI production source has no literal Memory owner reference" do
    paths = Path.wildcard(Path.join(@root, "apps/arbor_ai/lib/**/*.ex"))
    assert paths != []

    references =
      for path <- paths,
          alias_ast <- memory_aliases(Code.string_to_quoted!(File.read!(path))),
          do: {Path.relative_to(path, @root), Macro.to_string(alias_ast)}

    assert references == []
  end

  test "compiled AI modules import no Memory owner function" do
    ebin = Application.app_dir(:arbor_ai, "ebin")
    paths = Path.wildcard(Path.join(ebin, "Elixir.*.beam"))
    assert paths != []

    imports =
      Enum.flat_map(paths, fn path ->
        {:ok, {module, [imports: module_imports]}} =
          :beam_lib.chunks(String.to_charlist(path), [:imports])

        for {owner, function, arity} <- module_imports,
            memory_owner?(owner),
            do: {module, owner, function, arity}
      end)

    assert imports == []
  end

  defp memory_aliases(ast) do
    {_ast, aliases} =
      Macro.prewalk(ast, [], fn
        {:__aliases__, _, [:Arbor, :Memory | _]} = node, acc -> {node, [node | acc]}
        node, acc -> {node, acc}
      end)

    aliases
  end

  defp memory_owner?(Arbor.Memory), do: true

  defp memory_owner?(module) do
    String.starts_with?(Atom.to_string(module), "Elixir.Arbor.Memory.")
  end
end
