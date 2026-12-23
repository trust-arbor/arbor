defmodule Arbor.LLM.Plugs.Usage.CostLedger do
  @moduledoc """
  What paid model calls have cost since the application started, with an estimate
  for those that are still open.

  One process owns the amounts for as long as the application runs. Only that
  process writes them, one change after the other; every process can read them.
  They are kept in memory and start at zero again after a restart. None is ever
  below zero.

  An account is an agent, an API key (known by its fingerprint, never by its
  value) or the one account of all calls that name neither.
  `Arbor.LLM.Plugs.Usage.Budget` decides which accounts a call has.
  """

  use GenServer

  @type account :: {:agent, String.t()} | {:key, String.t()} | :unidentified

  @spec start_link(term()) :: GenServer.on_start()
  def start_link(_opts), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @doc """
  US dollars spent on an account, open calls included, or `:error` while the
  ledger is not running.
  """
  @spec spent(account()) :: {:ok, number()} | :error
  def spent(account) do
    case :ets.lookup(__MODULE__, account) do
      [{^account, usd}] -> {:ok, usd}
      [] -> {:ok, 0}
    end
  rescue
    ArgumentError -> :error
  end

  @doc """
  Adds an amount to each account, if all of them are below their limits.

  This is one step, so of calls that run at the same time none misses what the
  others have added.
  """
  @spec reserve([{account(), number()}], number()) ::
          :ok | {:exceeded, account(), number()} | :error
  def reserve(limits, usd) when is_list(limits) and is_number(usd) and usd >= 0,
    do: request({:reserve, limits, usd})

  @doc "Changes each of the accounts by an amount, up or down."
  @spec adjust([account()], number()) :: :ok | :error
  def adjust(accounts, usd) when is_list(accounts) and is_number(usd),
    do: request({:adjust, accounts, usd})

  @doc """
  True the first time it is asked about a name, so that a warning is given once.
  Without a running ledger it is false.
  """
  @spec first?(String.t()) :: boolean()
  def first?(name) when is_binary(name), do: request({:first?, name}) == true

  @impl GenServer
  def init(nil) do
    {:ok, :ets.new(__MODULE__, [:named_table, :protected, read_concurrency: true])}
  end

  @impl GenServer
  def handle_call({:reserve, limits, usd}, _from, table) do
    full =
      Enum.find_value(limits, fn {account, limit} ->
        {:ok, spent} = spent(account)
        if spent >= limit, do: {:exceeded, account, spent}
      end)

    if is_nil(full) and usd > 0,
      do: Enum.each(limits, fn {account, _limit} -> change(table, account, usd) end)

    {:reply, full || :ok, table}
  end

  def handle_call({:adjust, accounts, usd}, _from, table) do
    Enum.each(accounts, &change(table, &1, usd))
    {:reply, :ok, table}
  end

  def handle_call({:first?, name}, _from, table),
    do: {:reply, :ets.insert_new(table, {{:named, name}, true}), table}

  defp change(table, account, usd) do
    {:ok, spent} = spent(account)
    :ets.insert(table, {account, max(spent + usd, 0)})
  end

  defp request(message) do
    GenServer.call(__MODULE__, message)
  catch
    :exit, _reason -> :error
  end
end
