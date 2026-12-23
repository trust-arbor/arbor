defmodule Arbor.Dashboard.ProjectConfig do
  @moduledoc """
  The project's configuration as a node boots with it, for tests of a setting
  that the test environment does not share.
  """

  @project_root Path.expand("../../../..", __DIR__)

  @doc """
  Read config.exs and runtime.exs for `config_env` with these environment
  variables set; one given as nil is unset.

  Changes the environment and working directory while it reads: `async: false`
  only.
  """
  def read(config_env, variables) do
    previous = Map.new(variables, fn {name, _} -> {name, System.get_env(name)} end)

    # runtime.exs loads a .env from the working directory, so give it an empty one.
    directory =
      Path.join(System.tmp_dir!(), "arbor-project-config-#{System.unique_integer([:positive])}")

    File.mkdir_p!(directory)
    System.put_env(variables)

    try do
      File.cd!(directory, fn ->
        static = read_file("config.exs", config_env)
        Config.Reader.merge(static, read_file("runtime.exs", config_env))
      end)
    after
      System.put_env(previous)
      File.rm_rf!(directory)
    end
  end

  defp read_file(name, config_env) do
    [@project_root, "config", name]
    |> Path.join()
    |> Config.Reader.read!(env: config_env, target: :host)
  end
end
