defmodule Arbor.RepoGuards.ActionCapabilityURIOwnerTest do
  use ExUnit.Case, async: true

  @moduletag :fast
  @port Arbor.Common.CapabilityProviders.ActionCapabilityURI

  test "the shared action URI port has one passive Kernel source and BEAM owner" do
    apps = Path.wildcard(Path.join(Mix.Project.build_path(), "lib/*/ebin/*.app"))
    assert length(apps) > 30

    owners =
      for path <- apps,
          {:ok, [{:application, app, properties}]} = :file.consult(String.to_charlist(path)),
          @port in Keyword.fetch!(properties, :modules),
          do: app

    assert owners == [:arbor_kernel]
    beams = Path.wildcard(Path.join(Mix.Project.build_path(), "lib/*/ebin/#{@port}.beam"))
    assert length(beams) == 1
    assert Code.ensure_loaded?(@port)
    source = @port.module_info(:compile) |> Keyword.fetch!(:source) |> List.to_string()
    assert String.contains?(source, "/packages/arbor_kernel/lib/arbor/contracts/")
  end

  test "the shared port preserves its sole callback and imports no first-party host" do
    assert Code.ensure_loaded?(@port)
    assert @port.behaviour_info(:callbacks) == [canonical_uri_for: 2]
    assert @port.behaviour_info(:optional_callbacks) == []

    {:ok, {@port, [imports: imports]}} =
      @port |> :code.which() |> :beam_lib.chunks([:imports])

    refute Enum.any?(imports, fn {module, _, _} ->
             String.starts_with?(Atom.to_string(module), "Elixir.Arbor.")
           end)
  end
end
