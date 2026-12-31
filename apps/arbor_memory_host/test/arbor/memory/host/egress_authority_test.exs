defmodule Arbor.Memory.Host.EgressAuthorityTest do
  use ExUnit.Case, async: true

  @moduletag :fast
  @moduletag :egress_port_regression

  test "fixed Trust facade receives exact arguments and its results and failures pass through" do
    host = Arbor.Memory.Host.EgressAuthority
    beam = :code.which(host)
    assert is_list(beam), "the product egress adapter must be compiled"

    script = """
    import ExUnit.Assertions

    defmodule Arbor.Trust do
      def authorize_egress(caller, tier, opts) do
        send(self(), {:fixed_trust_call, caller, tier, opts})

        case Process.get(:fixture_result) do
          :raise -> raise "fixed facade failure"
          :exit -> exit(:fixed_facade_failure)
          :throw -> throw(:fixed_facade_failure)
          result -> result
        end
      end
    end

    assert {:module, #{inspect(host)}} =
      :code.load_binary(#{inspect(host)}, #{inspect(beam)}, File.read!(#{inspect(List.to_string(beam))}))

    caller = "delegated-caller"
    taint = %{fixture: "exact-distinct-taint"}
    route = %{base_url: "http://127.0.0.1:8123/v1", provider: "fixture-provider", model: "fixture-model"}
    expected = [egress_taint: taint, egress_destination: route.base_url,
      egress_provider: route.provider, egress_model: route.model, egress_runtime: "arbor"]

    for result <- [:allow, {:requires_approval, :egress}, {:error, {:egress_blocked, :restricted, :on_host}}, :ok] do
      Process.put(:fixture_result, result)
      assert #{inspect(host)}.authorize_egress(caller, route, taint) == result
      assert_receive {:fixed_trust_call, ^caller, :on_host, ^expected}, 0
      refute_receive {:fixed_trust_call, _, _, _}, 0
    end

    for {mode, expected_failure} <- [raise: {:raise, "fixed facade failure"},
      exit: {:exit, :fixed_facade_failure}, throw: {:throw, :fixed_facade_failure}] do
      Process.put(:fixture_result, mode)
      failure = try do
        #{inspect(host)}.authorize_egress(caller, route, taint)
      rescue
        error -> {:raise, Exception.message(error)}
      catch
        kind, value -> {kind, value}
      end
      assert failure == expected_failure
      assert_receive {:fixed_trust_call, ^caller, :on_host, ^expected}, 0
    end

    refute Enum.any?(Application.started_applications(), fn {app, _, _} ->
      String.starts_with?(Atom.to_string(app), "arbor_")
    end)
    IO.puts("COLD_EGRESS_ADAPTER_OK")
    """

    {output, status} =
      System.cmd("elixir", ["--erl", "+S 1", "-e", script], stderr_to_stdout: true)

    assert status == 0, output
    assert output =~ "COLD_EGRESS_ADAPTER_OK"
  end
end
