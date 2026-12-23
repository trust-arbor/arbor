defmodule Arbor.Web.LoopbackHost do
  @moduledoc """
  Host check for a web surface that trusts whoever reaches it.

  A surface without a login relies on listening on loopback. That keeps other
  machines out, but not web pages. A page can point its own host name at
  127.0.0.1 (DNS rebinding); the browser then treats the local surface as part
  of that page's site and lets the page read it and open its sockets. Such a
  request still names the page's host, and this check refuses it with a 403.

  `localhost` and IP addresses are allowed: DNS has no say in where they lead,
  so no page can point one here. The operator of a development node can add to
  that:

    * `config :arbor_web, dev_allowed_hosts: ["devbox.lan"]` allows these names
      as well (`ARBOR_DEV_ALLOWED_HOSTS`)
    * `config :arbor_web, dev_allow_any_host: true` allows every name
      (`ARBOR_DEV_ALLOW_ANY_HOST=1`)

  `Arbor.Web.Endpoint` runs the check for an endpoint that sets `:check_host`.
  """

  import Plug.Conn

  @behaviour Plug

  # The refused name is the sender's text, so it is not repeated here.
  @refusal """
  This Arbor server does not require a login, so it answers only to localhost
  and to IP addresses. To reach it by another host name, add that name to
  ARBOR_DEV_ALLOWED_HOSTS and restart Arbor.
  """

  @impl true
  def init(opts), do: opts

  @impl true
  def call(conn, _opts) do
    if allowed_host?(conn.host) do
      conn
    else
      conn
      |> put_resp_content_type("text/plain")
      |> send_resp(403, @refusal)
      |> halt()
    end
  end

  @doc "Whether a request that names `host` (without a port) is allowed."
  @spec allowed_host?(String.t()) :: boolean()
  def allowed_host?(host) when is_binary(host) do
    host = String.downcase(host)

    host == "localhost" or ip_address?(host) or operator_allows?(host)
  end

  # An IPv6 address keeps its brackets in a Host header.
  defp ip_address?("[" <> rest), do: rest |> String.replace_suffix("]", "") |> ip_address?()

  defp ip_address?(host),
    do: match?({:ok, _}, :inet.parse_strict_address(:binary.bin_to_list(host)))

  defp operator_allows?(host) do
    Application.get_env(:arbor_web, :dev_allow_any_host, false) == true or
      :arbor_web
      |> Application.get_env(:dev_allowed_hosts, [])
      |> Enum.any?(&(String.downcase(&1) == host))
  end
end
