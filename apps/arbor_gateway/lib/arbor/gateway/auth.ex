defmodule Arbor.Gateway.Auth do
  @moduledoc """
  API key authentication plug for the Gateway HTTP API.

  Checks for a valid API key in the `Authorization` header (as `Bearer <key>`)
  or the `x-api-key` header. The expected key is configured via the
  `ARBOR_GATEWAY_API_KEY` environment variable. When that is unset, the
  `:arbor_gateway, :api_key` application env applies, which `config/dev.exs`
  sets to a committed development key.

  If no API key is configured, all requests are rejected with a clear error
  message instructing the operator to set the environment variable.

  If the configured key is the committed development key and this is not a
  development node bound to loopback (see `Arbor.Gateway.CommittedDevKey`),
  all requests are rejected with 503 and the reason is logged.

  An accepted request gets the `:api_key_principal` assign, `"apikey:"` and the
  SHA-256 of the key in hex. It names the caller where the Gateway needs a
  principal and there is no agent identity (`Router.mcp_principal_id/3`).
  """

  import Plug.Conn
  @behaviour Plug

  alias Arbor.Gateway.CommittedDevKey

  require Logger

  @impl true
  def init(opts), do: opts

  @impl true
  def call(conn, _opts) do
    case CommittedDevKey.configured_key() do
      nil ->
        conn
        |> put_resp_content_type("application/json")
        |> send_resp(
          503,
          Jason.encode!(%{
            error: "Gateway API key not configured",
            detail: "Set ARBOR_GATEWAY_API_KEY environment variable"
          })
        )
        |> halt()

      expected_key ->
        case CommittedDevKey.admit(api_key: expected_key) do
          :ok -> check_presented_key(conn, expected_key)
          {:error, message} -> refuse_committed_dev_key(conn, message)
        end
    end
  end

  defp check_presented_key(conn, expected_key) do
    case extract_key(conn) do
      {:ok, presented_key} ->
        # M4: pattern-match on ^expected_key is NOT constant-time and
        # leaks the key character-by-character through timing analysis.
        # Plug.Crypto.secure_compare/2 is constant-time (XOR-based).
        if Plug.Crypto.secure_compare(presented_key, expected_key) do
          assign(conn, :api_key_principal, fingerprint(presented_key))
        else
          reject(conn, "Invalid API key")
        end

      :error ->
        reject(conn, no_key_message(conn))
    end
  end

  defp fingerprint(key),
    do: "apikey:" <> Base.encode16(:crypto.hash(:sha256, key), case: :lower)

  # The message names the Mix env or the bind address, so it goes to the log.
  # The client learns only what the operator has to change.
  defp refuse_committed_dev_key(conn, message) do
    Logger.error("[Gateway.Auth] refusing the request with 503: #{message}")

    conn
    |> put_resp_content_type("application/json")
    |> send_resp(
      503,
      Jason.encode!(%{
        error: "Committed development API key refused",
        detail: "Set a unique ARBOR_GATEWAY_API_KEY"
      })
    )
    |> halt()
  end

  defp extract_key(conn) do
    case get_req_header(conn, "authorization") do
      ["Bearer " <> key] ->
        {:ok, String.trim(key)}

      _ ->
        case get_req_header(conn, "x-api-key") do
          [key] ->
            {:ok, String.trim(key)}

          _ ->
            # M4: the previous fallback accepted `?token=<key>` query parameters
            # so the secret would land in:
            #   * Plug.Logger access logs
            #   * any reverse-proxy access log
            #   * the browser history of anyone who pasted a URL
            #   * the Referer header on outbound requests from rendered pages
            # The MCP-clients-can't-send-headers concern is now handled at the
            # MCP client level (the spec requires header support); the
            # query-param escape hatch is removed.
            :error
        end
    end
  end

  # A request that presented a signature and failed verification is NOT a
  # request that forgot its credentials. Saying "Missing API key" there is
  # actively misleading — it hides a real, actionable server-side reason
  # behind advice to add a header the caller does not need.
  defp no_key_message(conn) do
    case conn.assigns[:signed_request_auth_error] do
      nil ->
        "Missing API key. Provide via Authorization: Bearer <key> or x-api-key header"

      reason ->
        "Signed request verification failed: #{describe_signature_failure(reason)}"
    end
  end

  # Only reasons that are properties of THIS NODE's state are spelled out.
  # Per-principal outcomes (unknown agent, bad signature, replayed nonce) stay
  # generic so this cannot be used to enumerate or probe identities.
  defp describe_signature_failure(:cluster_replay_protection_unavailable) do
    "cluster_replay_protection_unavailable — this node is connected to a peer " <>
      "running :arbor_capabilities, so a captured request could be replayed there. " <>
      "Disconnect the peer (mix arbor.cluster disconnect <node>) or run single-node."
  end

  defp describe_signature_failure(_reason), do: "signature rejected"

  defp reject(conn, message) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(401, Jason.encode!(%{error: "Unauthorized", detail: message}))
    |> halt()
  end
end
