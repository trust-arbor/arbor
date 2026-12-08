defmodule Arbor.Security.Channel do
  @moduledoc """
  Caller-bound authority for channel messages and direct-message crypto.

  `issue/2` exchanges a live signing authority for a `:send` or `:read`
  channel authority. The calling process must own the signing authority, and
  the signing purpose must be a session, heartbeat, or action cycle. The
  returned authority is bound to that process and operation; copying it to
  another process does not transfer permission. `close/1` retires it.

  A send authority can sign an exact channel message or seal plaintext for a
  peer. A read authority can unseal a peer's message. These operations recheck
  the live source and keep private keys inside Capabilities. The separate
  `verify/4` operation needs no channel authority; it checks a domain-bound
  signature against the sender's registered public key.

  Common refusals include `:invalid_channel_operation`,
  `:channel_authority_unauthorized`, and `:channel_authority_unavailable`.
  Peer-key and cryptographic failures are also returned as error tuples.
  """

  alias Arbor.Security.ChannelAuthorityBroker, as: Broker

  @typedoc "An opaque authority returned by `issue/2`, valid only for its owner process."
  @opaque authority :: struct()

  @type operation :: :send | :read
  @type failure :: {:error, term()}

  @doc "Issues an operation-specific authority from the caller's live signing authority."
  @spec issue(term(), operation()) :: {:ok, authority()} | failure()
  defdelegate issue(signing_authority, operation), to: Broker

  @doc "Closes an authority held by the calling process."
  @spec close(authority()) :: :ok | failure()
  defdelegate close(authority), to: Broker

  @doc "Returns the authenticated principal for a live authority and operation."
  @spec principal(authority(), operation()) :: {:ok, String.t()} | failure()
  defdelegate principal(authority, operation), to: Broker

  @doc "Signs the exact channel ID and content with the send authority."
  @spec sign(authority(), String.t(), binary()) :: {:ok, binary()} | failure()
  defdelegate sign(authority, channel_id, content), to: Broker

  @doc "Seals plaintext for a peer without exposing either private key."
  @spec seal(authority(), String.t(), binary()) :: {:ok, map()} | failure()
  defdelegate seal(authority, peer_id, plaintext), to: Broker

  @doc "Unseals a peer's message with the read authority."
  @spec unseal(authority(), String.t(), map()) :: {:ok, binary()} | failure()
  defdelegate unseal(authority, sender_id, sealed), to: Broker

  @doc """
  Verifies a domain-bound channel signature. Returns `true` for a match,
  `false` for a mismatch or invalid input types, and `nil` when the sender's
  public key or a valid bounded payload is unavailable.
  """
  @spec verify(String.t(), String.t(), binary(), binary()) :: boolean() | nil
  defdelegate verify(sender_id, channel_id, content, signature), to: Broker
end
