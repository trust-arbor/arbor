defmodule Arbor.Orchestrator.ObservationPortTest do
  use ExUnit.Case, async: true

  alias Arbor.Orchestrator.{Events, Observation}

  @moduletag :fast
  @fixture Path.expand("../../support/observation_port_fixture.exs", __DIR__)

  test "unbound observation returns before naming, coercion or actor lookup" do
    assert {output, 0} = run_fixture("unbound")
    assert output =~ "UNBOUND_OK"
  end

  test "configured observation preserves stream/coercion/read order and raw failure behavior" do
    assert {output, 0} = run_fixture("configured")
    assert output =~ "CONFIGURED_OK"
  end

  test "malformed configured observation refuses validation and dispatch" do
    assert {output, 0} = run_fixture("invalid")
    assert output =~ "INVALID_OK"
  end

  test "Arbor preserves pipeline names, sink arguments and both taint payload shapes" do
    assert {output, 0} = run_fixture("host")
    assert output =~ "HOST_OK"
  end

  test "compiled Core observation imports its port rather than concrete host sinks" do
    forbidden = [Arbor.Orchestrator.Host.Observation, Arbor.Signals, Arbor.Historian]

    for module <- [Events, Observation] do
      assert {:ok, {^module, [imports: imports]}} =
               :beam_lib.chunks(:code.which(module), [:imports])

      assert Enum.filter(imports, fn {target, _, _} -> target in forbidden end) == []
    end
  end

  defp run_fixture(scenario) when scenario in ~w(unbound configured invalid host) do
    System.cmd("elixir", [@fixture, scenario],
      stderr_to_stdout: true,
      env: [{"ERL_FLAGS", "+S 1:1"}]
    )
  end
end
