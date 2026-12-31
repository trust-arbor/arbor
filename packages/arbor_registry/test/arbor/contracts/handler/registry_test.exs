defmodule Arbor.Contracts.Handler.RegistryTest do
  use ExUnit.Case, async: true

  describe "Registry behaviour contract" do
    test "contract module compiles and defines callbacks" do
      assert Code.ensure_loaded?(Arbor.Contracts.Handler.Registry)

      callbacks = Arbor.Contracts.Handler.Registry.behaviour_info(:callbacks)
      callback_names = Enum.map(callbacks, fn {name, _arity} -> name end)

      assert :register in callback_names
      assert :deregister in callback_names
      assert :resolve in callback_names
      assert :resolve_entry in callback_names
      assert :list_all in callback_names
      assert :list_available in callback_names
      assert :lock_core in callback_names
      assert :core_locked? in callback_names
      assert :snapshot in callback_names
      assert :restore in callback_names
    end
  end
end
