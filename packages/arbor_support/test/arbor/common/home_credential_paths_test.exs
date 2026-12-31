defmodule Arbor.Common.HomeCredentialPathsTest do
  use ExUnit.Case, async: true

  @moduletag :fast

  alias Arbor.Common.HomeCredentialPaths

  test "every entry is a plain path below the home directory with a unique id" do
    entries = HomeCredentialPaths.entries()
    ids = Enum.map(entries, & &1.id)

    assert [_ | _] = entries
    assert ids == Enum.uniq(ids)

    for entry <- entries do
      assert %{id: id, path: "~/" <> relative, kind: kind} = entry
      assert id =~ ~r/\A[a-z_]+\z/
      assert kind in [:file, :directory]

      # A guard compares paths or appends its own pattern to a directory, so a
      # wildcard, a trailing slash or a dot segment would change what it covers.
      refute relative =~ ~r/[*?]/
      assert Path.expand(relative, "/home") == "/home/" <> relative
    end
  end
end
