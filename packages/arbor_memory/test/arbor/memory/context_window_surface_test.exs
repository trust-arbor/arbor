defmodule Arbor.Memory.ContextWindowSurfaceTest do
  @moduledoc """
  Context-window operations have one public name, owned by ContextWindow.

  Keep the old verbose Memory and SessionOps aliases retired so the package
  boundary can export the value owner without duplicate facade names.
  """

  use ExUnit.Case, async: true

  @moduletag :fast

  @old_aliases [
    new_context_window: [1, 2],
    add_context_entry: [3],
    serialize_context_window: [1],
    deserialize_context_window: [1],
    context_should_summarize?: [1],
    context_entry_count: [1],
    context_to_prompt_text: [1]
  ]

  @owner_operations [
    new: [1, 2],
    add_entry: [3],
    serialize: [1],
    deserialize: [1],
    should_summarize?: [1],
    entry_count: [1],
    to_prompt_text: [1]
  ]

  test "only ContextWindow exports the context-window operations" do
    for module <- [Arbor.Memory, Arbor.Memory.SessionOps] do
      Code.ensure_loaded!(module)

      for {name, arities} <- @old_aliases, arity <- arities do
        refute function_exported?(module, name, arity),
               "#{inspect(module)} still exports #{name}/#{arity}"
      end
    end

    Code.ensure_loaded!(Arbor.Memory.ContextWindow)

    for {name, arities} <- @owner_operations, arity <- arities do
      assert function_exported?(Arbor.Memory.ContextWindow, name, arity),
             "ContextWindow does not export #{name}/#{arity}"
    end
  end
end
