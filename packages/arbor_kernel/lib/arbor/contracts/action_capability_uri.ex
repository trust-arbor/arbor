defmodule Arbor.Common.CapabilityProviders.ActionCapabilityURI do
  @moduledoc """
  Shared passive port for canonical action capability URI resolution.

  Common consumes a configured provider and the action runtime implements this
  callback. Kernel owns the shared contract so neither library depends on the
  other's host. The existing module name and callback remain unchanged.
  """

  use Boundary, top_level?: true, deps: [], exports: []

  @type provider :: module()

  @callback canonical_uri_for(module(), map()) :: String.t()
end
