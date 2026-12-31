defmodule Arbor.Memory.ModelCatalogueTest do
  use ExUnit.Case, async: false

  alias Arbor.Memory.TokenBudget

  defmodule Recording do
    def context_size(id) do
      Process.put(:catalogue_calls, Process.get(:catalogue_calls, []) ++ [{:context_size, id}])
      4096
    end

    def known_models do
      Process.put(:catalogue_calls, Process.get(:catalogue_calls, []) ++ [:known_models])
      [{"z", %{context_size: 4096}}, {"a", %{context_size: 9000, other: true}}]
    end
  end

  defmodule ContextOnly do
    def context_size(_id), do: 512
  end

  defmodule ModelsOnly do
    def known_models, do: [{"only", %{context_size: 321}}]
  end

  defmodule Faults do
    def context_size(_id), do: fail()
    def known_models, do: fail()

    defp fail do
      case Process.get(:catalogue_fault) do
        :raise -> raise "catalogue fixture"
        :exit -> exit(:catalogue_fixture)
        :throw -> throw(:catalogue_fixture)
      end
    end
  end

  setup do
    prior = Application.fetch_env(:arbor_memory, :model_catalogue_provider)
    Process.delete(:catalogue_calls)

    on_exit(fn ->
      case prior do
        {:ok, module} -> Application.put_env(:arbor_memory, :model_catalogue_provider, module)
        :error -> Application.delete_env(:arbor_memory, :model_catalogue_provider)
      end
    end)

    :ok
  end

  test "unbound queries raise while explicit-size operations retain their numeric defaults" do
    Application.delete_env(:arbor_memory, :model_catalogue_provider)
    assert TokenBudget.default_context_size() == 100_000
    assert TokenBudget.resolve({:percentage, 0.5}, 1000) == 500
    assert TokenBudget.allocate(%{one: {:fixed, 17}}, 1000) == %{one: 17}

    assert_raise ArgumentError, ~r/model_catalogue_provider/, fn ->
      TokenBudget.model_context_size("unknown")
    end

    assert_raise ArgumentError, ~r/model_catalogue_provider/, fn -> TokenBudget.known_models() end
  end

  test "the provider owns unknown sizes, fixed-budget lookup order and model projection" do
    Application.put_env(:arbor_memory, :model_catalogue_provider, Recording)
    assert TokenBudget.model_context_size("unknown") == 4096
    assert TokenBudget.resolve_for_model({:percentage, 0.5}, "unknown") == 2048
    assert TokenBudget.resolve_for_model({:fixed, 7}, "unknown") == 7
    refute TokenBudget.fits?(String.duplicate("x", 24_000), {:percentage, 1}, "unknown")
    assert TokenBudget.known_models() == [{"z", 4096}, {"a", 9000}]

    assert Process.get(:catalogue_calls) ==
             List.duplicate({:context_size, "unknown"}, 4) ++ [:known_models]
  end

  test "validation is per query and rejects invalid or unloaded providers" do
    Application.put_env(:arbor_memory, :model_catalogue_provider, ContextOnly)
    assert TokenBudget.model_context_size("unknown") == 512
    assert_raise ArgumentError, fn -> TokenBudget.known_models() end
    Application.put_env(:arbor_memory, :model_catalogue_provider, ModelsOnly)
    assert TokenBudget.known_models() == [{"only", 321}]
    assert_raise ArgumentError, fn -> TokenBudget.model_context_size("unknown") end

    for invalid <- [
          nil,
          true,
          false,
          "module",
          42,
          {},
          fn -> :not_a_module end,
          __MODULE__.Unloaded
        ] do
      Application.put_env(:arbor_memory, :model_catalogue_provider, invalid)
      assert_raise ArgumentError, fn -> TokenBudget.model_context_size("unknown") end
      assert_raise ArgumentError, fn -> TokenBudget.known_models() end
    end
  end

  test "each query resolves the current trusted binding" do
    Application.put_env(:arbor_memory, :model_catalogue_provider, Recording)
    assert TokenBudget.model_context_size("unknown") == 4096
    Application.put_env(:arbor_memory, :model_catalogue_provider, ContextOnly)
    assert TokenBudget.model_context_size("unknown") == 512
    Application.delete_env(:arbor_memory, :model_catalogue_provider)
    assert_raise ArgumentError, fn -> TokenBudget.model_context_size("unknown") end
  end

  test "configured callback raises, exits and throws retain their original behavior" do
    Application.put_env(:arbor_memory, :model_catalogue_provider, Faults)

    for operation <- [
          fn -> TokenBudget.model_context_size("unknown") end,
          fn -> TokenBudget.known_models() end
        ] do
      Process.put(:catalogue_fault, :raise)
      assert_raise RuntimeError, "catalogue fixture", operation
      Process.put(:catalogue_fault, :exit)
      assert catch_exit(operation.()) == :catalogue_fixture
      Process.put(:catalogue_fault, :throw)
      assert catch_throw(operation.()) == :catalogue_fixture
    end
  end

  test "existing argument guards precede provider lookup" do
    Application.delete_env(:arbor_memory, :model_catalogue_provider)
    assert_raise FunctionClauseError, fn -> TokenBudget.model_context_size(42) end
    assert_raise FunctionClauseError, fn -> TokenBudget.resolve_for_model({:fixed, 1}, 42) end
    assert_raise FunctionClauseError, fn -> TokenBudget.fits?(42, {:fixed, 1}, "unknown") end
    assert Process.get(:catalogue_calls, []) == []
  end

  test "a loaded implicit product facade is never selected without a binding" do
    source = """
    defmodule Arbor.Common.ModelProfile do
      def context_size(_), do: throw(:implicit_catalogue_selected)
      def known_models, do: throw(:implicit_catalogue_selected)
    end
    true = Code.ensure_loaded?(Arbor.Common.ModelProfile)
    Application.delete_env(:arbor_memory, :model_catalogue_provider)
    for query <- [fn -> Arbor.Memory.TokenBudget.model_context_size("unknown") end,
                  fn -> Arbor.Memory.TokenBudget.known_models() end] do
      rejected = try do
        query.()
        false
      rescue
        ArgumentError -> true
      end
      unless rejected, do: raise("implicit catalogue was used")
    end
    [] = for {app, _, _} <- Application.started_applications(),
             String.starts_with?(Atom.to_string(app), "arbor_"), do: app
    IO.puts("implicit-catalogue-not-selected")
    """

    allowed = ~w(PATH HOME USER LOGNAME LANG LC_ALL TZ)
    env = for {key, _} <- System.get_env(), key not in allowed, do: {key, nil}
    paths = Enum.flat_map(:code.get_path(), &["-pa", List.to_string(&1)])

    {output, status} =
      System.cmd(System.find_executable("elixir"), paths ++ ["-e", source],
        env: env ++ [{"ERL_FLAGS", "+S 2:2"}],
        stderr_to_stdout: true
      )

    assert status == 0, output
    assert output =~ "implicit-catalogue-not-selected"
  end
end
