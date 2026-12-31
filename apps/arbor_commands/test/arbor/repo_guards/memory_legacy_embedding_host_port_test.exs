defmodule Arbor.RepoGuards.MemoryLegacyEmbeddingHostPortTest do
  use ExUnit.Case, async: true

  @moduletag :fast
  @root Path.expand("../../../../..", __DIR__)
  @legacy_callbacks [
    validate_legacy_embedding: 4,
    store_legacy_embedding: 4,
    search_legacy_embeddings: 3,
    delete_legacy_embedding: 2,
    count_legacy_embeddings: 1,
    legacy_embedding_stats: 1,
    store_legacy_embedding_batch: 2,
    store_legacy_embedding_batch_with_ids: 2,
    fetch_legacy_embedding: 2,
    delete_all_legacy_embeddings: 1
  ]

  test "Embedding source has no literal Persistence host reference" do
    path = Path.join(@root, "packages/arbor_memory/lib/arbor/memory/embedding.ex")
    ast = path |> File.read!() |> Code.string_to_quoted!()

    {_ast, references} =
      Macro.prewalk(ast, [], fn
        {:__aliases__, _, [:Arbor, :Persistence]} = node, acc -> {node, [node | acc]}
        node, acc -> {node, acc}
      end)

    assert references == []
  end

  test "compiled Memory imports no ordinary legacy embedding callback from Persistence host" do
    ebin = Application.app_dir(:arbor_memory, "ebin")
    paths = Path.wildcard(Path.join(ebin, "Elixir.*.beam"))
    assert paths != []

    imports =
      Enum.flat_map(paths, fn path ->
        {:ok, {module, [imports: module_imports]}} =
          :beam_lib.chunks(String.to_charlist(path), [:imports])

        for {Arbor.Persistence, function, arity} <- module_imports,
            {function, arity} in @legacy_callbacks,
            do: {module, function, arity}
      end)

    assert imports == []
  end
end
