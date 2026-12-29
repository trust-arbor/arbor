defmodule Arbor.RepoGuards.MemoryIndexClosedSurfaceTest do
  use ExUnit.Case, async: true

  @moduletag :fast
  @root Path.expand("../../../../..", __DIR__)
  @public [index: 2, index: 3, index: 4, recall: 2, recall: 3, index_stats: 1, index_running?: 1]
  @retired_root [
    store_embedding: 3,
    store_embedding: 4,
    store_embedding: 5,
    search_embeddings: 2,
    search_embeddings: 3,
    embedding_stats: 1,
    warm_index_cache: 1,
    warm_index_cache: 2
  ]

  test "IndexOps exposes exactly the index, recall, statistics and liveness surface" do
    Code.ensure_loaded!(Arbor.Memory.IndexOps)
    assert Arbor.Memory.IndexOps.__info__(:functions) == Enum.sort(@public)
  end

  test "Root retires the unconsumed embedding and cache aliases" do
    Code.ensure_loaded!(Arbor.Memory)

    for {function, arity} <- @retired_root do
      refute function_exported?(Arbor.Memory, function, arity)
    end
  end

  test "the public facade delegates to the single internal owner" do
    imports = imports_of(Arbor.Memory.IndexOps)

    for {function, arity} <- [index: 4, recall: 3, index_stats: 1, index_running?: 1] do
      assert {Arbor.Memory.IndexOps.Core, function, arity} in imports
    end
  end

  test "no foreign compiled production caller reaches the private implementation" do
    production = production_imports()
    assert map_size(production) > 0
    assert Map.has_key?(production, Arbor.Memory.Retrieval)
    assert Map.has_key?(production, Arbor.Memory.PrivateConversations)
    path = Application.app_dir(:arbor_memory, "ebin/arbor_memory.app")
    {:ok, [{:application, :arbor_memory, options}]} = :file.consult(String.to_charlist(path))
    owned = options |> Keyword.fetch!(:modules) |> MapSet.new()
    assert MapSet.member?(owned, Arbor.Memory.IndexOps)

    bypasses =
      for {caller, imports} <- production,
          not MapSet.member?(owned, caller) or caller == Arbor.Memory.Host.AIProvider,
          {Arbor.Memory.IndexOps.Core, function, arity} <- imports,
          do: {caller, function, arity}

    assert bypasses == []
  end

  defp imports_of(module) do
    Code.ensure_loaded!(module)
    {:ok, {^module, [imports: imports]}} = module |> :code.which() |> :beam_lib.chunks([:imports])
    imports
  end

  defp production_imports do
    ebin = Application.app_dir(:arbor_memory, "ebin")
    paths = Path.wildcard(Path.join(Path.dirname(Path.dirname(ebin)), "*/ebin/Elixir.*.beam"))
    assert paths != []

    Enum.flat_map(paths, fn path ->
      {:ok, {module, [imports: imports, compile_info: info]}} =
        :beam_lib.chunks(String.to_charlist(path), [:imports, :compile_info])

      source = info |> Keyword.fetch!(:source) |> List.to_string() |> Path.expand()

      if String.match?(Path.relative_to(source, @root), ~r{\A(?:apps|packages)/[^/]+/lib/}),
        do: [{module, imports}],
        else: []
    end)
    |> Map.new()
  end
end
