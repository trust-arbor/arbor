defmodule Arbor.Security.SignalsTelemetryBridgeConfigTest do
  use ExUnit.Case, async: false

  # Pin the product bridge independently of the host configuration under test.
  @expected_events [
    [:arbor, :security, :authorization_granted],
    [:arbor, :security, :authorization_denied],
    [:arbor, :security, :authorization_pending],
    [:arbor, :security, :capability_granted],
    [:arbor, :security, :capability_revoked],
    [:arbor, :security, :invocation_receipt],
    [:arbor, :security, :identity_registered],
    [:arbor, :security, :identity_verification_succeeded],
    [:arbor, :security, :identity_verification_failed],
    [:arbor, :security, :identity_suspended],
    [:arbor, :security, :identity_resumed],
    [:arbor, :security, :identity_revoked],
    [:arbor, :security, :reflex_triggered],
    [:arbor, :security, :reflex_warning],
    [:arbor, :security, :reflex_registered],
    [:arbor, :security, :reflex_unregistered],
    [:arbor, :security, :reflex_logged],
    [:arbor, :security, :delegation_created],
    [:arbor, :security, :cascade_revocation],
    [:arbor, :security, :egress_observed]
  ]

  test "product host preserves all twenty security telemetry bridge events and options" do
    assert Application.fetch_env!(:arbor_signals, :telemetry_bridge) == %{
             events: @expected_events,
             id: "arbor-signals-security-telemetry-bridge",
             category: :security,
             durable: false,
             sample: 1.0
           }
  end
end
