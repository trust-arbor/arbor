defmodule Arbor.RepoGuards.CapabilitiesMemoryAccessSurfaceTest do
  use ExUnit.Case, async: true

  @moduletag :fast

  alias Arbor.Memory.Ports.PrivateAuthority
  @root Path.expand("../../../../..", __DIR__)
  @retired ~w(exchange_private_memory_receipt activate_private_memory_admission
              check_private_memory_engagement authorize_private_memory_turn
              close_private_memory_admission private_memory_owner_binding
              attest_private_memory_record verify_private_memory_record
              attest_private_memory_source verify_private_memory_source
              attest_private_memory_record_from_source attest_private_goal_snapshot
              verify_private_goal_snapshot attest_private_relationship_snapshot
              verify_private_relationship_snapshot)a

  test "compiled consumers use MemoryAccess without retaining root imports" do
    imports = production_imports()

    for {consumer, functions} <- [
          {Arbor.Orchestrator.Session.PrivateMemory,
           [
             activate_private_memory_admission: 2,
             authorize_private_memory_turn: 2,
             close_private_memory_admission: 1,
             exchange_private_memory_receipt: 4,
             private_memory_owner_binding: 1
           ]},
          {Arbor.Orchestrator.Session,
           [
             activate_private_memory_admission: 2,
             authorize_private_memory_turn: 2,
             check_private_memory_engagement: 2,
             close_private_memory_admission: 1
           ]}
        ] do
      assert {^consumer, calls} = Enum.find(imports, &(elem(&1, 0) == consumer))

      for {name, arity} <- functions do
        assert {Arbor.Security.MemoryAccess, name, arity} in calls
      end
    end

    survivors =
      for {caller, calls} <- imports,
          {Arbor.Security, name, arity} <- calls,
          name in @retired,
          do: {caller, name, arity}

    assert survivors == []
  end

  test "product binding supplies the unchanged ten-callback Memory authority port" do
    targets =
      nodes(source("config/config.exs"), fn
        {:config, _, [:arbor_memory, options]} when is_list(options) ->
          Keyword.get(options, :private_memory_security)

        _ ->
          nil
      end)

    assert [{:__aliases__, _, [:Arbor, :Security, :MemoryAccess]}] = targets
    assert Code.ensure_loaded?(Arbor.Security.MemoryAccess)

    callbacks = PrivateAuthority.behaviour_info(:callbacks)
    assert length(callbacks) == 10

    for {name, arity} <- callbacks do
      assert function_exported?(Arbor.Security.MemoryAccess, name, arity)
    end
  end

  test "literal calls captures reflection and MFA targets do not retain the retired root" do
    {tracked, 0} = System.cmd("git", ["ls-files", "-z", "--", "apps", "packages"], cd: @root)

    survivors =
      tracked
      |> String.split(<<0>>, trim: true)
      |> Enum.filter(&String.ends_with?(&1, [".ex", ".exs"]))
      |> Enum.flat_map(fn path ->
        ast = source(path)

        aliases =
          nodes(ast, fn
            {:alias, _, [{:__aliases__, _, [:Arbor, :Security]}]} ->
              :Security

            {:alias, _, [{:__aliases__, _, [:Arbor, :Security]}, [as: {:__aliases__, _, [name]}]]} ->
              name

            _ ->
              nil
          end)

        nodes(ast, fn
          {{:., _, [target, name]}, meta, _args} when name in @retired ->
            if root_target?(target, aliases), do: {path, meta[:line], :call_or_capture, name}

          {kind, meta, [target, name, _args]}
          when kind in [:apply, :function_exported?] and name in @retired ->
            if root_target?(target, aliases), do: {path, meta[:line], kind, name}

          {{:., _, [_, kind]}, meta, [target, name, _args]}
          when kind in [:apply, :function_exported?, :capture] and name in @retired ->
            if root_target?(target, aliases), do: {path, meta[:line], kind, name}

          {:{}, meta, [target, name, _args]} when name in @retired ->
            if root_target?(target, aliases), do: {path, meta[:line], :mfa, name}

          _ ->
            nil
        end)
      end)

    assert survivors == [], "retired private-memory root references: #{inspect(survivors)}"
  end

  defp source(path), do: @root |> Path.join(path) |> File.read!() |> Code.string_to_quoted!()

  defp root_target?({:__aliases__, _, [:Arbor, :Security]}, _aliases), do: true
  defp root_target?({:__aliases__, _, [name]}, aliases), do: name in aliases
  defp root_target?(_, _aliases), do: false

  defp nodes(ast, project) do
    {_, found} =
      Macro.prewalk(ast, [], fn node, acc ->
        case project.(node) do
          nil -> {node, acc}
          value -> {node, [value | acc]}
        end
      end)

    Enum.reverse(found)
  end

  defp production_imports do
    ebin = Application.app_dir(:arbor_orchestrator, "ebin")
    paths = Path.wildcard(Path.join(Path.dirname(Path.dirname(ebin)), "*/ebin/Elixir.*.beam"))
    assert paths != []

    Enum.flat_map(paths, fn path ->
      {:ok, {module, [imports: imports, compile_info: info]}} =
        :beam_lib.chunks(String.to_charlist(path), [:imports, :compile_info])

      relative = info |> Keyword.fetch!(:source) |> to_string() |> Path.relative_to(@root)

      if String.match?(relative, ~r{\A(?:apps|packages)/[^/]+/lib/}) do
        [{module, imports}]
      else
        []
      end
    end)
  end
end
