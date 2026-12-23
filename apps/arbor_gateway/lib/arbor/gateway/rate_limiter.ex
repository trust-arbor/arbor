defmodule Arbor.Gateway.RateLimiter do
  @moduledoc """
  Simple ETS-based rate limiter plug for the Gateway API.

  Tracks request counts per client IP in fixed time windows: one counter per
  IP per window, and a new window starts a new count (so a client can send up
  to twice the limit across a window boundary). Returns 429 Too Many Requests
  when the limit is exceeded.

  ## Table ownership

  The counters live in a named ETS table owned by
  `Arbor.Gateway.RateLimiter.Owner`, a child of the Gateway application
  supervisor. This plug never creates the table: one created here would
  belong to the calling request process and be deleted, with every count,
  when that request ends.

  If the table is missing (the owner is down or restarting), the limiter
  fails closed. The request is refused with 503 Service Unavailable and an
  error is logged; it is not let through uncounted.

  ## Configuration

      config :arbor_gateway, :rate_limit,
        max_requests: 600,        # requests per window
        window_seconds: 60,       # window size
        cleanup_interval: 60_000  # stale bucket cleanup (ms)

  `max_requests` and `window_seconds` are read on every request, so a change
  takes effect at once. The owner reads `cleanup_interval` each time it
  schedules a cleanup.

  ## Environment Variables

  - `GATEWAY_RATE_LIMIT` — max requests per window (overrides config). It is
    read once, when the table owner starts. A value that is not an integer is
    ignored, with a warning, and the configured limit (or the default)
    applies. An empty value counts as unset.
  """

  import Plug.Conn

  require Logger

  @behaviour Plug

  # Everything behind one address shares this budget. One MCP agent calls
  # several times a second while it works.
  @default_max_requests 600
  @default_window_seconds 60
  @table __MODULE__
  @env_var "GATEWAY_RATE_LIMIT"
  @env_limit_key {__MODULE__, :env_max_requests}

  @impl true
  def init(opts), do: opts

  @impl true
  def call(conn, _opts) do
    ip = format_ip(conn.remote_ip)
    now = System.system_time(:second)
    {max_requests, window} = get_limits()
    window_key = div(now, window)
    bucket = {ip, window_key}

    case count_request(bucket) do
      {:ok, count} when count > max_requests ->
        conn
        |> put_resp_header("retry-after", to_string(window))
        |> put_resp_content_type("application/json")
        |> send_resp(429, Jason.encode!(%{error: "rate_limit_exceeded", retry_after: window}))
        |> halt()

      {:ok, count} ->
        conn
        |> put_resp_header("x-ratelimit-limit", to_string(max_requests))
        |> put_resp_header("x-ratelimit-remaining", to_string(max(0, max_requests - count)))

      :unavailable ->
        Logger.error(
          "[Gateway.RateLimiter] rate limit table unavailable; refusing the request with 503 " <>
            "(the table is owned by Arbor.Gateway.RateLimiter.Owner)"
        )

        conn
        |> put_resp_content_type("application/json")
        |> send_resp(503, Jason.encode!(%{error: "rate_limiter_unavailable"}))
        |> halt()
    end
  end

  @doc """
  Clean up expired rate limit buckets.

  `Arbor.Gateway.RateLimiter.Owner` calls this on a timer. It does nothing
  when the table does not exist.
  """
  @spec cleanup :: :ok
  def cleanup do
    if :ets.whereis(@table) != :undefined do
      now = System.system_time(:second)
      {_max, window} = get_limits()
      current_window = div(now, window)

      # Delete buckets from 2+ windows ago
      :ets.select_delete(@table, [
        {{{:_, :"$1"}, :_}, [{:<, :"$1", current_window - 1}], [true]}
      ])
    end

    :ok
  end

  @doc false
  # Called by Arbor.Gateway.RateLimiter.Owner when it starts, so that the
  # variable is read and parsed once instead of on every request.
  @spec load_env_limit :: :ok
  def load_env_limit do
    :persistent_term.put(@env_limit_key, parse_env_limit(System.get_env(@env_var)))
  end

  # Only Arbor.Gateway.RateLimiter.Owner creates the table. When it is missing
  # update_counter/4 raises ArgumentError and the caller refuses the request.
  # Creating the table here instead would tie it to this request process.
  defp count_request(bucket) do
    {:ok, :ets.update_counter(@table, bucket, {2, 1}, {bucket, 0})}
  rescue
    ArgumentError -> :unavailable
  end

  defp get_limits do
    env_limit = :persistent_term.get(@env_limit_key, nil)
    config = Application.get_env(:arbor_gateway, :rate_limit, [])

    max_requests = env_limit || Keyword.get(config, :max_requests, @default_max_requests)
    window = Keyword.get(config, :window_seconds, @default_window_seconds)

    {max_requests, window}
  end

  defp parse_env_limit(nil), do: nil

  defp parse_env_limit(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> parse_integer_limit(trimmed)
    end
  end

  defp parse_integer_limit(trimmed) do
    case Integer.parse(trimmed) do
      {limit, ""} ->
        limit

      _not_an_integer ->
        # The value is not echoed: it is operator input of unknown content.
        Logger.warning(
          "[Gateway.RateLimiter] #{@env_var} is not an integer; " <>
            "ignoring it and using the configured limit"
        )

        nil
    end
  end

  defp format_ip({a, b, c, d}), do: "#{a}.#{b}.#{c}.#{d}"
  defp format_ip({a, b, c, d, e, f, g, h}), do: "#{a}:#{b}:#{c}:#{d}:#{e}:#{f}:#{g}:#{h}"
  defp format_ip(other), do: inspect(other)
end
