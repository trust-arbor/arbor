defmodule Arbor.AI.SensitivityRouterPolicySurfaceTest do
  use ExUnit.Case, async: true

  test "routing resolves the canonical Policy query without requiring Root policy forwards" do
    script = ~S"""
    ExUnit.start(autorun: false)
    import ExUnit.Assertions
    Code.compiler_options(ignore_module_conflict: true)

    defmodule Arbor.Trust do
      def profile_only, do: :ok
    end

    defmodule Arbor.Trust.Policy do
      def effective_mode(id, uri) do
        send(self(), {:policy_query, id, uri})
        case Process.get(:policy_mode) do
          :raise -> raise "policy unavailable"
          :exit -> exit(:policy_unavailable)
          mode -> mode
        end
      end
    end

    alias Arbor.AI.SensitivityRouter
    Application.put_env(:arbor_ai, :sensitivity_routing_overrides, %{})
    refute function_exported?(Arbor.Trust, :effective_mode, 2)

    for {policy_mode, routing_mode} <- [block: :block, ask: :gated, allow: :warn, auto: :auto, invalid: :gated] do
      Process.put(:policy_mode, policy_mode)
      assert SensitivityRouter.resolve_mode("agent_policy_surface") == routing_mode
      assert_received {:policy_query, "agent_policy_surface", "arbor://ai/sensitivity"}
    end

    for failure <- [:raise, :exit] do
      Process.put(:policy_mode, failure)
      assert SensitivityRouter.resolve_mode("agent_policy_surface") == :gated
    end

    Application.put_env(:arbor_ai, :sensitivity_routing_overrides, %{"agent_policy_surface" => :auto})
    assert SensitivityRouter.resolve_mode("agent_policy_surface") == :auto
    assert SensitivityRouter.resolve_mode(nil) == :warn
    assert SensitivityRouter.resolve_mode(:invalid) == :warn

    Application.put_env(:arbor_ai, :sensitivity_routing_overrides, %{})
    Code.compile_string("defmodule Arbor.Trust.Policy do; def unavailable, do: :ok; end")
    assert SensitivityRouter.resolve_mode("agent_policy_surface") == :gated
    assert Enum.all?(Application.started_applications(), fn {app, _, _} ->
             not String.starts_with?(Atom.to_string(app), "arbor_")
           end)
    IO.puts("sensitivity_policy_surface_ok")
    """

    paths = Enum.flat_map(:code.get_path(), &["-pa", List.to_string(&1)])
    elixir = System.find_executable("elixir") || flunk("pinned Elixir unavailable")

    {output, exit_code} =
      System.cmd(elixir, ["--erl", "+S 1"] ++ paths ++ ["-e", script], stderr_to_stdout: true)

    assert exit_code == 0, output
    assert output =~ "sensitivity_policy_surface_ok"
  end
end
