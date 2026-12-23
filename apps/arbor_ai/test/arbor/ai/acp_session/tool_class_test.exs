defmodule Arbor.AI.AcpSession.ToolClassTest do
  use ExUnit.Case, async: true
  @moduletag :fast

  alias Arbor.AI.AcpSession.ToolClass

  @read ~w(Glob Grep Read grep list_dir read read_file search)
  @edit ~w(Edit MultiEdit NotebookEdit Write edit search_replace)

  test "the file tools, under every name a provider has for them" do
    assert Arbor.AI.acp_tool_uris(:read) == Enum.map(@read, &"arbor://acp/tool/#{&1}")
    assert Arbor.AI.acp_tool_uris(:edit) == Enum.map(@edit, &"arbor://acp/tool/#{&1}")
  end

  test "no tool that runs commands is a file tool" do
    for name <- @read ++ @edit, do: refute(ToolClass.shell?(name))
    for name <- ~w(Bash execute task), do: assert(ToolClass.file_operation(name, %{}) == nil)
    for name <- ~w(Bash execute task permissions), do: assert(ToolClass.shell?(name))
  end

  test "a request that also names an edit counts as one" do
    assert ToolClass.file_operation("Read", %{"kind" => "read"}) == :read
    assert ToolClass.file_operation("Read", %{"kind" => "edit"}) == :write
    assert ToolClass.file_operation("search_replace", %{}) == :write
  end
end
