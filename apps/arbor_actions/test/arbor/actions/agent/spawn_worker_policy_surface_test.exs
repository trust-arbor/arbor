defmodule Arbor.Actions.Agent.SpawnWorkerPolicySurfaceTest do
  use ExUnit.Case, async: true

  test "policy queries use Policy while profile lookup and combined provider overrides retain their contract" do
    script = ~S"""
    ExUnit.start(autorun: false)
    import ExUnit.Assertions
    Code.compiler_options(ignore_module_conflict: true)

    defmodule Arbor.Trust do
      def get_trust_profile(_id), do: Process.get(:profile_result, {:ok, %{}})
    end

    defmodule Arbor.Trust.Policy do
      def effective_mode(_id, uri) do
        case Process.get(:policy_behavior, :normal) do
          :normal -> if uri == "arbor://fs/read", do: :allow, else: :block
          :raise -> raise "policy unavailable"
          :exit -> exit(:policy_unavailable)
          :throw -> throw(:policy_unavailable)
          :malformed -> :not_a_mode
        end
      end
    end

    defmodule PolicySurfaceResolver do
      def search(uri, _opts), do: [%{descriptor: %{metadata: %{capability_uri: uri}}}]
    end

    defmodule CombinedTrustOverride do
      def get_trust_profile(_id), do: {:ok, %{}}
      def effective_mode(_id, "arbor://shell/exec"), do: :ask
      def effective_mode(_id, _uri), do: :block
    end

    alias Arbor.Actions.Agent.SpawnWorker
    Application.put_env(:arbor_actions, :spawn_worker_resolver_mod, PolicySurfaceResolver)
    requested = ["arbor://fs/read", "arbor://shell/exec"]
    refute function_exported?(Arbor.Trust, :effective_mode, 2)

    for configured <- [:default, Arbor.Trust] do
      if configured == :default do
        Application.delete_env(:arbor_actions, :spawn_worker_trust_mod)
      else
        Application.put_env(:arbor_actions, :spawn_worker_trust_mod, configured)
      end

      assert {:ok, %{"arbor://fs/read" => :allow}} =
               SpawnWorker.resolve_and_intersect("agent_policy_surface", requested)
    end

    Application.put_env(:arbor_actions, :spawn_worker_fail_open, true)

    for behavior <- [:raise, :exit, :throw, :malformed] do
      Process.put(:policy_behavior, behavior)
      assert {:error, {:no_capabilities_allowed, ^requested}} =
               SpawnWorker.resolve_and_intersect("agent_policy_surface", requested)
    end

    Application.put_env(:arbor_actions, :spawn_worker_trust_mod, CombinedTrustOverride)
    assert {:ok, %{"arbor://shell/exec" => :ask}} =
             SpawnWorker.resolve_and_intersect("agent_policy_surface", requested)

    Application.put_env(:arbor_actions, :spawn_worker_trust_mod, Arbor.Trust)
    Process.put(:profile_result, {:error, :not_found})
    Application.put_env(:arbor_actions, :spawn_worker_fail_open, false)
    assert {:error, {:no_parent_trust_profile, :not_found}} =
             SpawnWorker.resolve_and_intersect("agent_policy_surface", requested)
    Application.put_env(:arbor_actions, :spawn_worker_fail_open, true)
    assert {:ok, %{"arbor://fs/read" => :auto, "arbor://shell/exec" => :auto}} =
             SpawnWorker.resolve_and_intersect("agent_policy_surface", requested)

    Process.delete(:profile_result)
    Code.compile_string("defmodule Arbor.Trust.Policy do; def unavailable, do: :ok; end")
    assert {:error, {:no_capabilities_allowed, ^requested}} =
             SpawnWorker.resolve_and_intersect("agent_policy_surface", requested)
    assert Enum.all?(Application.started_applications(), fn {app, _, _} ->
             not String.starts_with?(Atom.to_string(app), "arbor_")
           end)
    IO.puts("spawn_worker_policy_surface_ok")
    """

    paths = Enum.flat_map(:code.get_path(), &["-pa", List.to_string(&1)])
    elixir = System.find_executable("elixir") || flunk("pinned Elixir unavailable")

    {output, exit_code} =
      System.cmd(elixir, ["--erl", "+S 1"] ++ paths ++ ["-e", script], stderr_to_stdout: true)

    assert exit_code == 0, output
    assert output =~ "spawn_worker_policy_surface_ok"
  end
end
