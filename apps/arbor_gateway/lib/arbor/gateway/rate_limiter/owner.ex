defmodule Arbor.Gateway.RateLimiter.Owner do
  @moduledoc """
  Supervised owner of the Gateway rate limiter's ETS table.

  ETS deletes a table when the process that created it exits. The limiter's
  counts have to outlive the request processes that update them, so this
  process, a child of the Gateway application supervisor, is the only place
  the table is created. `Arbor.Gateway.RateLimiter` never creates it: while
  this process is down there is no table, and the plug refuses requests with
  503 instead of letting them through uncounted.

  When it starts, the owner has `Arbor.Gateway.RateLimiter` read
  `GATEWAY_RATE_LIMIT` (once), creates the table, and then removes expired
  buckets every `cleanup_interval` milliseconds (see the limiter's
  configuration).

  The table is public so that request processes can count in it, which also
  lets other code in the VM delete it. If a cleanup tick finds the table gone,
  the owner stops and its supervisor starts a new owner with a new table.

  A restart of this process starts every count again from zero.
  """

  use GenServer

  alias Arbor.Gateway.RateLimiter

  require Logger

  @table RateLimiter
  @default_cleanup_interval_ms 60_000

  @doc """
  Start the owner. There is one per node: it registers under its module name
  and creates the limiter's named table.
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(_opts) do
    # Read the override before the table exists, so that no request can be
    # counted in a new table under a limit that is about to change.
    :ok = RateLimiter.load_env_limit()
    :ets.new(@table, [:public, :set, :named_table, write_concurrency: true])
    schedule_cleanup()
    {:ok, nil}
  end

  @impl true
  def handle_info(:cleanup, state) do
    if :ets.whereis(@table) == :undefined do
      Logger.error(
        "[Gateway.RateLimiter] rate limit table is gone; stopping its owner so that the supervisor starts a new one"
      )

      {:stop, {:shutdown, :rate_limit_table_missing}, state}
    else
      :ok = RateLimiter.cleanup()
      schedule_cleanup()
      {:noreply, state}
    end
  end

  # Nothing else is expected here. A stray message must not take the owner,
  # and with it every count, down.
  def handle_info(_message, state), do: {:noreply, state}

  @impl true
  def handle_call(_request, _from, state), do: {:reply, {:error, :unsupported}, state}

  @impl true
  def handle_cast(_request, state), do: {:noreply, state}

  defp schedule_cleanup do
    Process.send_after(self(), :cleanup, cleanup_interval())
  end

  defp cleanup_interval do
    with config when is_list(config) <- Application.get_env(:arbor_gateway, :rate_limit, []),
         interval when is_integer(interval) and interval > 0 <-
           Keyword.get(config, :cleanup_interval, @default_cleanup_interval_ms) do
      interval
    else
      _invalid -> @default_cleanup_interval_ms
    end
  end
end
