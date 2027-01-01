defmodule Arbor.Agent.ReleaseNoMixDependencyPlanTest do
  use ExUnit.Case, async: false

  @moduletag :fast
  @fixture Path.expand("../../release_no_mix", __DIR__)
  @root Path.expand("../../../..", @fixture)

  test "the real release fixture resolves direct libraries to their canonical source owners" do
    previous_project = Mix.Project.get()
    previous_config = Mix.Project.config()
    previous_directory = File.cwd!()

    {dependencies, release_applications} =
      Mix.Project.in_project(:arbor_agent_release_gate, @fixture, fn _project ->
        config = Mix.Project.config()

        {Keyword.fetch!(config, :deps),
         config
         |> Keyword.fetch!(:releases)
         |> Keyword.fetch!(:arbor_agent_release_gate)
         |> Keyword.fetch!(:applications)}
      end)

    assert Mix.Project.get() == previous_project
    assert Mix.Project.config() == previous_config
    assert File.cwd!() == previous_directory

    library_dependencies =
      Enum.filter(dependencies, fn
        {application, options} when is_atom(application) and is_list(options) ->
          application |> Atom.to_string() |> String.starts_with?("arbor_")

        _other ->
          false
      end)

    assert library_dependencies != []
    assert [kernel_options] = Keyword.get_values(library_dependencies, :arbor_kernel)
    kernel_source = Path.join(@root, "packages/arbor_kernel")
    assert Keyword.fetch!(kernel_options, :path) == kernel_source
    assert File.regular?(Path.join(kernel_source, "mix.exs"))

    assert [memory_options] = Keyword.get_values(library_dependencies, :arbor_memory)
    assert Keyword.fetch!(memory_options, :path) == Path.join(@root, "packages/arbor_memory")

    assert [memory_host_options] = Keyword.get_values(library_dependencies, :arbor_memory_host)

    assert Keyword.fetch!(memory_host_options, :path) ==
             Path.join(@root, "apps/arbor_memory_host")

    assert [scheduler_options] = Keyword.get_values(library_dependencies, :arbor_scheduler)

    assert Keyword.fetch!(scheduler_options, :path) ==
             Path.join(@root, "packages/arbor_scheduler")

    assert [scheduler_host_options] =
             Keyword.get_values(library_dependencies, :arbor_scheduler_host)

    assert Keyword.fetch!(scheduler_host_options, :path) ==
             Path.join(@root, "apps/arbor_scheduler_host")

    # This fixture observes a Mixless, load-only release; it does not boot hosts.
    assert Keyword.fetch!(release_applications, :arbor_scheduler) == :load
    assert Keyword.fetch!(release_applications, :arbor_scheduler_host) == :load

    Enum.each(library_dependencies, fn {application, options} ->
      owners =
        for scope <- ["apps", "packages"],
            source = Path.join([@root, scope, Atom.to_string(application)]),
            File.regular?(Path.join(source, "mix.exs")),
            do: source

      assert [owner] = owners,
             "#{application} must have exactly one canonical source owner, got: #{inspect(owners)}"

      assert Keyword.fetch!(options, :path) == owner,
             "#{application} release dependency does not resolve to its existing source owner"
    end)
  end
end
