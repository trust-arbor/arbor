defmodule Arbor.Common.LoadedModuleIdentityTest do
  use ExUnit.Case, async: false

  alias Arbor.Common.LoadedModuleIdentity

  @moduletag :fast
  @probe __MODULE__.Probe

  setup do
    dir =
      Path.join(
        System.tmp_dir!(),
        "support-code-identity-#{System.pid()}-#{System.unique_integer([:positive, :monotonic])}"
      )

    File.mkdir!(dir)
    true = Code.prepend_path(dir)

    on_exit(fn ->
      Code.delete_path(dir)
      :code.purge(@probe)
      :code.delete(@probe)
      :code.purge(@probe)
      File.rm_rf!(dir)
    end)

    {:ok, dir: dir}
  end

  test "unavailable modules and invalid input retain the unavailable error" do
    for input <- [__MODULE__.UnavailableFixture, nil, false, 1, "module", %{}] do
      assert LoadedModuleIdentity.sha256(input) == {:error, :module_object_code_unavailable}
    end
  end

  test "security regression: loaded and retrievable BEAM bytes must agree", %{dir: dir} do
    [{@probe, original}] = compile_probe(1, dir)
    :code.purge(@probe)
    :code.delete(@probe)
    :code.purge(@probe)
    [{@probe, replacement}] = compile_probe(2, dir)
    assert LoadedModuleIdentity.sha256(@probe) == {:error, :module_object_code_unavailable}

    beam_path = Path.join(dir, "#{@probe}.beam")
    File.write!(beam_path, original)
    assert {:module, @probe} = :code.load_binary(@probe, String.to_charlist(beam_path), original)
    assert apply(@probe, :version, []) == 1
    assert LoadedModuleIdentity.sha256(@probe) == {:ok, digest(original)}

    :code.purge(@probe)

    assert {:module, @probe} =
             :code.load_binary(@probe, String.to_charlist(beam_path), replacement)

    assert apply(@probe, :version, []) == 2
    assert {@probe, ^original, _path} = :code.get_object_code(@probe)
    assert LoadedModuleIdentity.sha256(@probe) == {:error, :loaded_object_code_mismatch}

    File.write!(beam_path, replacement)
    assert LoadedModuleIdentity.sha256(@probe) == {:ok, digest(replacement)}
    refute digest(original) == digest(replacement)
  end

  defp compile_probe(version, dir) do
    quoted =
      quote do
        defmodule unquote(@probe) do
          def version, do: unquote(version)
        end
      end

    Code.compile_quoted(quoted, Path.join(dir, "probe.ex"))
  end

  defp digest(binary), do: :crypto.hash(:sha256, binary) |> Base.encode16(case: :lower)
end
