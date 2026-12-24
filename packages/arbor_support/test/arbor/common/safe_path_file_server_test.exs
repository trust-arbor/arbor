defmodule Arbor.Common.SafePathFileServerTest do
  # Stops the file server that the whole node shares, so nothing may run beside it.
  use ExUnit.Case, async: false

  alias Arbor.Common.SafePath

  @moduletag :fast

  test "following a path does not wait for the file server of the node" do
    {:ok, path} = SafePath.resolve_real(System.tmp_dir!())
    on_exit(fn -> :sys.resume(:file_server_2) end)
    :sys.suspend(:file_server_2)

    task = Task.async(fn -> SafePath.resolve_real(path) end)
    answer = Task.yield(task, 2_000) || Task.shutdown(task, :brutal_kill)
    :sys.resume(:file_server_2)

    assert answer == {:ok, {:ok, path}}
  end
end
