defmodule Arbor.RepoGuards.MemoryRelationshipHostPortTest do
  use ExUnit.Case, async: true

  @moduletag :fast
  @root Path.expand("../../../../..", __DIR__)
  @relationship_callbacks [
    put_relationship: 2,
    fetch_relationship: 2,
    fetch_relationship_by_name: 2,
    list_relationships: 2,
    update_relationship: 3,
    delete_relationship: 2,
    touch_relationship: 2,
    count_relationships: 1,
    fetch_primary_relationship: 1,
    delete_all_relationships: 1,
    relationships_absent?: 1
  ]

  test "RelationshipStore source has no literal Persistence host reference" do
    path = Path.join(@root, "packages/arbor_memory/lib/arbor/memory/relationship_store.ex")
    ast = path |> File.read!() |> Code.string_to_quoted!()

    {_ast, references} =
      Macro.prewalk(ast, [], fn
        {:__aliases__, _, [:Arbor, :Persistence]} = node, acc -> {node, [node | acc]}
        node, acc -> {node, acc}
      end)

    assert references == []
  end

  test "compiled Memory imports no relationship callback from Persistence host" do
    ebin = Application.app_dir(:arbor_memory, "ebin")
    paths = Path.wildcard(Path.join(ebin, "Elixir.*.beam"))
    assert paths != []

    imports =
      Enum.flat_map(paths, fn path ->
        {:ok, {module, [imports: module_imports]}} =
          :beam_lib.chunks(String.to_charlist(path), [:imports])

        for {Arbor.Persistence, function, arity} <- module_imports,
            {function, arity} in @relationship_callbacks,
            do: {module, function, arity}
      end)

    assert imports == []
  end
end
