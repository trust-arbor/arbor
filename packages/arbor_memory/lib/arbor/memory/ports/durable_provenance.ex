defmodule Arbor.Memory.Ports.DurableProvenance do
  @moduledoc """
  Host producer for payload-bound durable provenance.

  The trusted host supplies `:durable_provenance_provider`. Both callbacks are
  required at startup; no callback runs during configuration validation. The
  provider binds the exact payload and verifies stored provenance against that
  payload. Missing, malformed or invalid evidence must retain the existing
  conservative result, never become evidence of a trusted value.
  """

  alias Arbor.Contracts.Security.Taint

  @callback bind_durable_provenance(term(), Taint.t()) :: {:ok, map()} | {:error, atom()}
  @callback resolve_durable_provenance(:missing | term(), term()) ::
              {:ok, Taint.t(), :verified | :legacy_unlabeled | :invalid_durable_provenance}
              | {:error, term()}
end
