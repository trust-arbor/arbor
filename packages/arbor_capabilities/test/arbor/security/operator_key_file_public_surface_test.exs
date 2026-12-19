defmodule Arbor.Security.OperatorKeyFilePublicSurfaceTest do
  use ExUnit.Case, async: true

  @moduletag :fast

  import Bitwise

  alias Arbor.Security
  alias Arbor.Security.OperatorKeyFile

  test "operator key-file parsing and writing belong only to their focused facade" do
    assert Code.ensure_loaded?(Security)
    assert Code.ensure_loaded?(OperatorKeyFile)

    assert function_exported?(OperatorKeyFile, :parse, 1)
    assert function_exported?(OperatorKeyFile, :write, 2)
    refute function_exported?(Security, :parse_operator_key_file_contents, 1)
    refute function_exported?(Security, :write_key_file, 2)
  end

  test "public facade preserves bounded parsing and private no-clobber writing" do
    path =
      System.tmp_dir!()
      |> Path.join("operator_key_file_surface_#{System.unique_integer([:positive])}.arbor.key")

    on_exit(fn -> File.rm(path) end)

    material = %{
      agent_id: "human_0123456789abcdef0123456789abcdef01234567",
      private_key: :binary.copy(<<42>>, 32)
    }

    assert {:error, :invalid_key_file_size} =
             OperatorKeyFile.parse(:binary.copy(<<"x">>, 4_097))

    assert {:ok, ^path} = OperatorKeyFile.write(path, material)
    assert band(File.stat!(path).mode, 0o777) == 0o600

    contents = File.read!(path)
    assert {:ok, ^material} = OperatorKeyFile.parse(contents)
    assert {:error, :already_exists} = OperatorKeyFile.write(path, material)
    assert File.read!(path) == contents
  end
end
