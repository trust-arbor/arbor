defmodule Arbor.Security.TestSecuritySync do
  @moduledoc """
  Test-only subscriber descriptor for distributed identity synchronization.

  This module is compiled and exported only in test builds.
  """

  alias Arbor.Security.Identity.Registry

  @spec identity_registry_subscriber() :: map()
  def identity_registry_subscriber do
    %{
      owner: Registry,
      supervisor: {:application, :arbor_capabilities},
      child_id: Registry,
      events: [
        :identity_registered,
        :identity_deregistered,
        :identity_suspended,
        :identity_resumed,
        :identity_revoked
      ]
    }
  end
end
