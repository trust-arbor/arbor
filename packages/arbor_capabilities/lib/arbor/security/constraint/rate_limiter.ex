defmodule Arbor.Security.Constraint.RateLimiter do
  @moduledoc """
  Token bucket rate limiter for capability constraint enforcement.

  Tracks per-`{principal_id, resource_uri}` token buckets. Each bucket holds
  up to `max_tokens` tokens and refills at a steady rate over the configured
  refill period. A use of a delegated capability takes a token from several
  buckets at once, see `consume_all/2`.

  Uses `System.monotonic_time(:millisecond)` internally to avoid clock-jump
  sensitivity.
  """

  use GenServer

  alias Arbor.Security.Config
  alias Arbor.Security.SupervisedOwner

  @type bucket_key :: {String.t(), String.t()}
  @type bucket :: %{
          tokens: float(),
          max_tokens: pos_integer(),
          last_refill: integer(),
          last_activity: integer()
        }

  # ===========================================================================
  # Client API
  # ===========================================================================

  @doc """
  Start the rate limiter.
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc """
  Consume one token from the bucket for `{principal_id, resource_uri}`.

  If the bucket doesn't exist, it is lazily created with `max_tokens` capacity.
  Returns `:ok` if a token was available, `{:error, :rate_limited}` otherwise.
  """
  @spec consume(String.t(), String.t(), pos_integer()) ::
          :ok | {:error, :rate_limited | :rate_limiter_unavailable}
  def consume(principal_id, resource_uri, max_tokens),
    do: consume_all([{principal_id, max_tokens}], resource_uri)

  @doc """
  Consume one token from the bucket of every `{principal_id, max_tokens}` pair.

  Takes a token from all of them or, if one has none left, from none: a refused
  use must not spend what others share. A principal may be named only once.
  """
  @spec consume_all([{String.t(), pos_integer()}], String.t()) ::
          :ok | {:error, :rate_limited | :rate_limiter_unavailable}
  def consume_all(limits, resource_uri) do
    limits = Enum.map(limits, fn {principal_id, max} -> {{principal_id, resource_uri}, max} end)
    owner_call({:consume, limits}, {:error, :rate_limiter_unavailable})
  end

  @doc """
  Check remaining tokens without consuming.
  """
  @spec remaining(String.t(), String.t(), pos_integer()) :: non_neg_integer()
  def remaining(principal_id, resource_uri, max_tokens) do
    owner_call({:remaining, {principal_id, resource_uri}, max_tokens}, 0)
  end

  if Mix.env() == :test do
    @doc false
    @spec reset_fixture(String.t(), String.t()) :: :ok
    def reset_fixture(principal_id, resource_uri) do
      owner_call(
        {:test_reset_fixture, {principal_id, resource_uri}},
        {:error, :rate_limiter_unavailable}
      )
    end
  end

  @doc """
  Return rate limiter statistics.
  """
  @spec stats() :: map()
  def stats do
    owner_call(:stats, %{bucket_count: 0, buckets: %{}})
  end

  # ===========================================================================
  # GenServer callbacks
  # ===========================================================================

  @impl true
  def init(_opts) do
    schedule_cleanup()
    {:ok, %{buckets: %{}}}
  end

  @impl true
  def handle_call({:consume, limits}, _from, state) do
    now = System.monotonic_time(:millisecond)

    buckets =
      Map.new(limits, fn {key, max_tokens} ->
        {bucket, _state} = get_or_create_bucket(state, key, max_tokens, now)
        {key, %{refill(bucket, now) | last_activity: now}}
      end)

    {reply, price} =
      if Enum.all?(buckets, fn {_key, bucket} -> bucket.tokens >= 1.0 end),
        do: {:ok, 1.0},
        else: {{:error, :rate_limited}, 0.0}

    spent = Map.new(buckets, fn {key, b} -> {key, %{b | tokens: b.tokens - price}} end)
    {:reply, reply, %{state | buckets: Map.merge(state.buckets, spent)}}
  end

  def handle_call({:remaining, key, max_tokens}, _from, state) do
    now = System.monotonic_time(:millisecond)
    {bucket, state} = get_or_create_bucket(state, key, max_tokens, now)
    bucket = refill(bucket, now)
    # Update last_refill but NOT last_activity (read-only check)
    state = put_bucket(state, key, bucket)
    {:reply, trunc(bucket.tokens), state}
  end

  if Mix.env() == :test do
    def handle_call({:test_reset_fixture, key}, _from, state) do
      {:reply, :ok, %{state | buckets: Map.delete(state.buckets, key)}}
    end
  end

  def handle_call({operation, _key}, _from, state)
      when operation in [:reset, :test_reset_fixture] do
    {:reply, {:error, :rate_limit_reset_unauthorized}, state}
  end

  def handle_call(:stats, _from, state) do
    stats = %{
      bucket_count: map_size(state.buckets),
      buckets:
        Map.new(state.buckets, fn {key, bucket} ->
          {key, %{tokens: trunc(bucket.tokens), max_tokens: bucket.max_tokens}}
        end)
    }

    {:reply, stats, state}
  end

  @impl true
  def handle_info(:cleanup, state) do
    now = System.monotonic_time(:millisecond)
    ttl_ms = Config.rate_limit_bucket_ttl_seconds() * 1_000

    buckets =
      Map.filter(state.buckets, fn {_key, bucket} ->
        now - bucket.last_activity < ttl_ms
      end)

    schedule_cleanup()
    {:noreply, %{state | buckets: buckets}}
  end

  # ===========================================================================
  # Private helpers
  # ===========================================================================

  defp get_or_create_bucket(state, key, max_tokens, now) do
    case Map.fetch(state.buckets, key) do
      {:ok, bucket} ->
        {bucket, state}

      :error ->
        bucket = %{
          tokens: max_tokens * 1.0,
          max_tokens: max_tokens,
          last_refill: now,
          last_activity: now
        }

        {bucket, put_bucket(state, key, bucket)}
    end
  end

  defp refill(bucket, now) do
    elapsed_ms = now - bucket.last_refill

    if elapsed_ms <= 0 do
      bucket
    else
      refill_period_ms = Config.rate_limit_refill_period_seconds() * 1_000
      refill_rate = bucket.max_tokens / refill_period_ms
      added = elapsed_ms * refill_rate
      new_tokens = min(bucket.tokens + added, bucket.max_tokens * 1.0)
      %{bucket | tokens: new_tokens, last_refill: now}
    end
  end

  defp put_bucket(state, key, bucket) do
    %{state | buckets: Map.put(state.buckets, key, bucket)}
  end

  defp schedule_cleanup do
    Process.send_after(self(), :cleanup, Config.rate_limit_cleanup_interval_ms())
  end

  defp owner_call(request, unavailable) do
    case SupervisedOwner.registered_child(__MODULE__, :arbor_capabilities, [__MODULE__]) do
      pid when is_pid(pid) -> GenServer.call(pid, request)
      nil -> unavailable
    end
  rescue
    _ -> unavailable
  catch
    :exit, _ -> unavailable
  end
end
