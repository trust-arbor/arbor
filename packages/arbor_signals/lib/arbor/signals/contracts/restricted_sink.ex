defmodule Arbor.Signals.Contracts.RestrictedSink do
  @moduledoc """
  Consumer-owned port for storing events of restricted categories.

  Library-specific to `arbor_signals`. Implementations live above this library and are
  injected via `Arbor.Signals.Config.restricted_sink_module/0`.

  The provider gets the content in plain form and must protect it before it is stored
  or logged anywhere. It may not hand it to an ordinary `DurableSink`.

  Admitted callback results:

  - `:ok` — the event is stored and can be read after a restart.
  - `{:error, :persist_failed}` — it is not known to be stored.

  `opts` holds only `:correlation_id`, `:cause_id`, `:agent_id`, `:metadata` and
  `:required`. With `required: true` the caller refuses its own operation if the event is
  not stored, so the provider should wait for a busy store instead of giving up early.
  """

  # A boundary of its own: a host names this port in its dependencies, and a new name
  # there makes Boundary renew its cached view. A new export of `Arbor.Signals` would
  # not, and every existing build would report the reference as forbidden.
  use Boundary, top_level?: true, deps: [], exports: []

  @callback persist_restricted_event(
              category :: atom(),
              type :: atom(),
              data :: map(),
              opts :: keyword()
            ) :: :ok | {:error, :persist_failed}
end
