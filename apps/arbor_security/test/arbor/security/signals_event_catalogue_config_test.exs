defmodule Arbor.Security.SignalsEventCatalogueConfigTest do
  use ExUnit.Case, async: false

  test "product host binds the existing security event classifications" do
    assert {:ok,
            %{
              authority_reducing: [
                :capability_revoked,
                :capabilities_revoked_all,
                :capabilities_cascade_revoked,
                :capabilities_scope_revoked,
                :identity_deregistered,
                :identity_suspended,
                :identity_revoked
              ],
              authority_adding: [
                :capability_granted,
                :identity_registered,
                :identity_resumed
              ],
              portable_nonmutation: [:nonce_seen]
            }} = Arbor.Signals.Config.security_event_catalogue()
  end
end
