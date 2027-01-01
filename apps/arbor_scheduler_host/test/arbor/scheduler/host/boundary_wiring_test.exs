defmodule Arbor.Scheduler.Host.BoundaryWiringTest do
  use ExUnit.Case, async: true

  @moduletag :fast

  test "the Host project installs strict Boundary and alias checks" do
    project = Mix.Project.config()
    assert project[:app] == :arbor_scheduler_host
    assert :boundary in Keyword.get(project, :compilers, [])

    defaults = project |> Keyword.fetch!(:boundary) |> Keyword.fetch!(:default)
    assert defaults[:type] == :strict
    assert Keyword.fetch!(defaults, :check)[:aliases] == true
  end

  test "the Host compilation actually produces its own Boundary tracer manifests" do
    manifest_dir = Application.app_dir(:arbor_scheduler_host, ".mix")

    for name <- ~w(compile.boundary_modules compile.boundary_references compile.boundary_view_v2) do
      path = Path.join(manifest_dir, name)
      assert File.regular?(path), "Host compiler did not produce #{name}"
      assert File.stat!(path).size > 0
    end
  end
end
