defmodule Arbor.Historian.Contracts.AuditCipher do
  @moduledoc """
  Seals the content of a security event before it is stored, and opens it again.

  The host supplies the implementation and owns the key. Historian never sees one.

  - `seal/2` returns a map that JSON can hold. It must not contain the content in
    readable form.
  - `open/2` returns the content only for the `context` it was sealed with. The
    context names the stream, the event ID and the time, so a copied record does not
    open in another place.
  - The key must still be there after a restart. A provider that has none returns an
    error. It must not make up a new one, because nothing older could be opened with it.

  Without a configured provider Historian stores no security events.
  """

  # A boundary of its own: a host names this port in its dependencies, and a new name
  # there makes Boundary renew its cached view. A new export of `Arbor.Historian` would
  # not, and every existing build would report the reference as forbidden.
  use Boundary, top_level?: true, deps: [], exports: []

  @type context :: [String.t(), ...]

  @callback seal(content :: binary(), context()) :: {:ok, map()} | {:error, term()}
  @callback open(sealed :: map(), context()) :: {:ok, binary()} | {:error, term()}
end
