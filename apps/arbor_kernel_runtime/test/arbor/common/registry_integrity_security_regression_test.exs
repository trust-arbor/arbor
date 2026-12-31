defmodule Arbor.Common.RegistryIntegritySecurityRegressionTest do
  use ExUnit.Case, async: false
  @moduletag spec: "KSEC-007"

  @moduletag :fast

  defmodule HandlerContract do
    @callback execute(term(), term(), term(), keyword()) :: term()
  end

  defmodule DeclaredHandler do
    @behaviour HandlerContract
    @impl true
    def execute(_node, _context, _graph, _opts), do: :ok
  end

  defmodule UndeclaredHandler do
    def execute(_node, _context, _graph, _opts), do: :ok
  end

  @tag :security_regression
  test "security regression: HandlerRegistry requires a declared execute/4 behaviour" do
    if Process.whereis(Arbor.Common.HandlerRegistry) == nil do
      start_supervised!(Arbor.Common.HandlerRegistry)
    end

    suffix = System.unique_integer([:positive])

    assert {:error, {:missing_handler_behaviour, {:execute, 4}}} =
             Arbor.Common.HandlerRegistry.register(
               "security_regression.undeclared_#{suffix}",
               UndeclaredHandler
             )

    assert :ok =
             Arbor.Common.HandlerRegistry.register(
               "security_regression.declared_#{suffix}",
               DeclaredHandler
             )
  end
end
