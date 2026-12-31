defmodule Arbor.Memory.Host.SkillManifestTest do
  use ExUnit.Case, async: true

  @moduletag :fast

  test "a cold host retains fixed dispatch, absence, refusal and fault handling" do
    source = """
    defmodule Arbor.Memory.WorkingMemoryOps do
      def fetch_working_memory(id) do
        send(self(), {:read, id})
        case Process.get(:read_result) do
          {:raise, message} -> raise message
          {:exit, reason} -> exit(reason)
          {:throw, reason} -> throw(reason)
          result -> result
        end
      end
    end
    defmodule Arbor.Common.SkillLibrary do
      def version_manifest(id, skills) do
        send(self(), {:manifest, id, skills})
        case Process.get(:manifest_result) do
          {:raise, message} -> raise message
          {:exit, reason} -> exit(reason)
          {:throw, reason} -> throw(reason)
          result -> result
        end
      end
    end
    defmodule Check do
      def run do
        host = Arbor.Memory.Host.SkillManifest
        true = Code.ensure_loaded?(host)
        Process.put(:manifest_result, {:ok, %{exact: [1, 2, 3]}})
        for {read, expected_skills} <- [
              {{:ok, %{active_skills: [%{name: "stored"}]}}, [%{name: "stored"}]},
              {{:error, :not_found}, []}
            ] do
          Process.put(:read_result, read)
          {:ok, %{exact: [1, 2, 3]}} = host.get("agent_fixture")
          receive do {:read, "agent_fixture"} -> :ok after 0 -> raise "read missing" end
          receive do
            {:manifest, "agent_fixture", ^expected_skills} -> :ok
          after 0 -> raise "fixed manifest call missing" end
        end
        for read <- [{:error, :store_unavailable}, {:ok, %{}}, :malformed,
                     {:raise, "fixture"}, {:exit, :fixture}, {:throw, :fixture}] do
          Process.put(:read_result, read)
          {:error, :skill_manifest_unavailable} = host.get("agent_fixture")
          receive do {:read, "agent_fixture"} -> :ok after 0 -> raise "read missing" end
          receive do {:manifest, _, _} -> raise "manifest called after failed read" after 0 -> :ok end
        end
        Process.put(:read_result, {:ok, %{active_skills: []}})
        for result <- [{:error, :producer_refused}, :unchanged_result,
                       {:raise, "fixture"}, {:exit, :fixture}, {:throw, :fixture}] do
          Process.put(:manifest_result, result)
          expected = if is_tuple(result) and elem(result, 0) in [:raise, :exit, :throw],
            do: {:error, :skill_manifest_unavailable}, else: result
          ^expected = host.get("agent_fixture")
          receive do {:read, "agent_fixture"} -> :ok after 0 -> raise "read missing" end
          receive do {:manifest, "agent_fixture", []} -> :ok after 0 -> raise "manifest missing" end
        end
        rejected = try do
          host.get(42)
          false
        rescue
          FunctionClauseError -> true
        end
        true = rejected
        receive do {:read, _} -> raise "invalid ID reached storage" after 0 -> :ok end
        [] = for {app, _, _} <- Application.started_applications(),
                 String.starts_with?(Atom.to_string(app), "arbor_"), do: app
        IO.puts("fixed-skill-manifest-cold-cases-passed")
      end
    end
    Check.run()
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
    assert output =~ "fixed-skill-manifest-cold-cases-passed"
  end
end
