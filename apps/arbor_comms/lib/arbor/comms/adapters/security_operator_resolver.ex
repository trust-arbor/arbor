defmodule Arbor.Comms.Adapters.SecurityOperatorResolver do
  @moduledoc """
  Bridge Security's operator-resolution port to the public Comms facade.

  The host injects this adapter into Security. Missing or invalid Comms
  operator configuration is returned as an error without an identity fallback.
  """

  @behaviour Arbor.Security.Contracts.OperatorResolver

  require Logger

  @impl true
  def resolve_operator(principal_id) do
    with {:error, reason} = error <- Arbor.Comms.resolve_operator_for_agent(principal_id) do
      # The agent only reads that it is not authorized.
      Logger.warning(
        "[Comms] #{inspect(principal_id)} needs approval, but nobody can be asked (#{reason}), " <>
          "so it is refused. Set ARBOR_USER_ID to the person who answers."
      )

      error
    end
  end
end
