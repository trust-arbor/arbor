defmodule Arbor.Memory.Host.EgressAuthority do
  @moduledoc """
  Arbor's composition of Memory's local hybrid routes and Trust authorization.

  This adapter belongs to `arbor_memory_host`; the Memory package does not
  depend on Trust's host.
  """

  @behaviour Arbor.Memory.Ports.EgressAuthority

  alias Arbor.Trust

  @impl true
  def authorize_egress(caller, route, taint) do
    Trust.authorize_egress(caller, :on_host,
      egress_taint: taint,
      egress_destination: route.base_url,
      egress_provider: route.provider,
      egress_model: route.model,
      egress_runtime: "arbor"
    )
  end
end
