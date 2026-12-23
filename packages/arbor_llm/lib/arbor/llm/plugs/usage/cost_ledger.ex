defmodule Arbor.LLM.Plugs.Usage.CostLedger do
  @moduledoc """
  What paid model calls have cost since the application started.

  One process owns the amounts for as long as the application runs. Only that
  process writes them, one change after the other; every process can read them.
  They are kept in memory and start at zero again after a restart.

  An account is an agent, an API key (known by its fingerprint, never by its
  value) or the one account of all calls that name neither.
  `Arbor.LLM.Plugs.Usage.Budget` decides which accounts a call has.
  """

  use GenServer

  @type account :: {:agent, String.t()} | {:key, String.t()} | :unidentified

  @spec start_link(term()) :: GenServer.on_start()
  def start_link(_opts), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @doc "US dollars spent on an account, or `:error` while the ledger is not running."
  @spec spent(account()) :: {:ok, number()} | :error
  def spent(account) do
    case :ets.lookup(__MODULE__, account) do
      [{^account, usd}] -> {:ok, usd}
      [] -> {:ok, 0}
    end
  rescue
    ArgumentError -> :error
  end

  @doc "Adds an amount to each of the accounts."
  @spec add([account()], number()) :: :ok | :error
  def add(accounts, usd) when is_list(accounts) and is_number(usd) and usd > 0,
    do: request({:add, accounts, usd})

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
  def handle_call({:add, accounts, usd}, _from, table) do
    Enum.each(accounts, fn account ->
      {:ok, spent} = spent(account)
      :ets.insert(table, {account, spent + usd})
    end)

    {:reply, :ok, table}
  end

  def handle_call({:first?, name}, _from, table),
    do: {:reply, :ets.insert_new(table, {{:named, name}, true}), table}

  defp request(message) do
    GenServer.call(__MODULE__, message)
  catch
    :exit, _reason -> :error
  end
end
