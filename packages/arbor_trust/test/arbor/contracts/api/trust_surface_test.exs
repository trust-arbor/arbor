defmodule Arbor.Contracts.API.TrustSurfaceTest do
  use ExUnit.Case, async: true

  alias Arbor.Contracts.API.Trust, as: TrustAPI

  @short_callbacks [
    create_trust_profile: 1,
    get_trust_profile: 1,
    record_trust_event: 3,
    freeze_trust: 2,
    unfreeze_trust: 1
  ]

  @retired_callbacks [
    create_trust_profile_for_principal: 1,
    get_trust_profile_for_principal: 1,
    record_trust_event_for_principal_with_metadata: 3,
    freeze_trust_progression_for_principal_with_reason: 2,
    unfreeze_trust_progression_for_principal: 1
  ]

  @unimplemented_optional_callbacks [
    check_if_trust_frozen_for_principal: 1,
    subscribe_to_trust_events_for_principal: 2
  ]

  test "Trust behavior and facade use one name for each core operation" do
    Code.ensure_loaded!(Arbor.Trust)
    callbacks = TrustAPI.behaviour_info(:callbacks)

    for {name, arity} = callback <- @short_callbacks do
      assert callback in callbacks
      assert function_exported?(Arbor.Trust, name, arity)
    end

    for {name, arity} = callback <- @retired_callbacks do
      refute callback in callbacks
      refute function_exported?(Arbor.Trust, name, arity)
    end
  end

  test "Trust behavior does not advertise unimplemented optional operations" do
    Code.ensure_loaded!(Arbor.Trust)
    callbacks = TrustAPI.behaviour_info(:callbacks)
    optional = TrustAPI.behaviour_info(:optional_callbacks)

    assert optional == []

    for {name, arity} = callback <- @unimplemented_optional_callbacks do
      refute callback in callbacks
      refute function_exported?(Arbor.Trust, name, arity)
    end
  end
end
