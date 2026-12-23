defmodule Arbor.LLM.Plugs.Usage.Budget do
  @moduledoc """
  Paid model calls wait for a budget.

  `Arbor.LLM.Plugs.Dispatch` asks `admit/1` before a request leaves and hands
  the result to `charge/3`. It does so itself, so a configured pipeline cannot
  drop the check, and a retry is checked again.

  ## What is free

  These calls cost nothing extra. They are not limited and not counted:

    * a local provider (`Arbor.LLM.ProviderRegistry.local?/1`) whose address is
      this machine or a private network: loopback, private and link-local IP
      addresses, `*.local`, `*.internal` and names without a dot;
    * the keyless free tier, because its request carries no credential;
    * subscription logins and recordings. They do not come through here.

  Every other call is paid. Neither the name of a model nor a provider's answer
  makes a call free. Names are not looked up: a private host with a public name
  counts as public. A proxy on a private address that passes calls on to a paid
  provider cannot be seen and counts as local.

  ## Limits

      config :arbor_llm, Arbor.LLM.Plugs.Usage,
        default_max_cost_usd: 20.0,
        unidentified_max_cost_usd: 5.0,
        agent_max_cost_usd: %{"agent_..." => 2.0},
        key_max_cost_usd: %{"<SHA-256 of the key, lower-case hex>" => 50.0}

  `ARBOR_LLM_USAGE_BUDGET_USD` replaces the first value and
  `ARBOR_LLM_UNIDENTIFIED_USAGE_BUDGET_USD` the second. The first applies to
  each agent and to each API key that somebody brings along with a call, each with
  its own count. The second applies to all calls together that name neither;
  without it the first applies to them. The key that the operator configured for a
  provider is only counted if it has an entry of its own.

  Without a limit above zero a paid call is refused with
  `{:error, {:budget_not_configured, message}}`, once the limit is reached with
  `{:error, :budget_exceeded}`, and if `Arbor.LLM.Plugs.Usage.CostLedger` is not
  running with `{:error, {:budget_unavailable, message}}`.

  ## What is counted

  The cost by `Arbor.LLM.Plugs.Usage.Price`, as soon as the provider reports
  tokens. A stream is counted while it is read, also when it is given up later.

    * The cost of a call is known only after it. The call that passes the limit
      still runs, and so do calls that run at the same time.
    * What a provider does not report is not counted: most report a stream only
      at its end, so one that is cut off before is paid but not counted.
    * A model without a known price needs a budget and is never counted. A
      warning says so once per model.
    * The amounts are in memory. They start at zero after a restart.
  """

  require Logger

  alias Arbor.LLM.{Call, ProviderRegistry}
  alias Arbor.LLM.Adapter.ReqLLM.BoundedStream
  alias Arbor.LLM.Plugs.Usage
  alias Arbor.LLM.Plugs.Usage.{CostLedger, Price}

  @default "ARBOR_LLM_USAGE_BUDGET_USD"
  @unidentified "ARBOR_LLM_UNIDENTIFIED_USAGE_BUDGET_USD"

  @typedoc "The accounts a paid call is charged to and the name of its model, or `:free`."
  @type admission :: :free | %{accounts: [CostLedger.account(), ...], model: String.t()}

  @spec admit(Call.t()) :: {:ok, admission()} | {:error, term()}
  def admit(%Call{request: {_model, _content, opts}, metadata: metadata}) do
    %{provider: provider, model: model} = metadata.sensitivity_input
    admit(provider, model, opts, Map.get(metadata, :principal_id))
  end

  @doc """
  The same for an adapter that sends its own request.

  `opts` are the request's own `:base_url`, `:api_key` and
  `:arbor_anonymous_auth`; `agent_id` is the agent that the call is for, if any.
  """
  @spec admit(atom() | String.t(), term(), keyword(), term()) ::
          {:ok, admission()} | {:error, term()}
  def admit(provider, model, opts, agent_id) do
    if free?(provider, opts) do
      {:ok, :free}
    else
      accounts = accounts(provider, opts, agent_id)

      with :ok <- within_limits(accounts),
           do: {:ok, %{accounts: accounts, model: "#{provider}:#{model}"}}
    end
  end

  @doc "Counts what an admitted call cost and gives its result back."
  @spec charge(result, admission(), term()) :: result when result: term()
  def charge(result, :free, _model), do: result

  def charge({:ok, %BoundedStream{stream: stream, model: model} = answer}, admission, _model) do
    counted =
      Stream.transform(
        stream,
        fn -> %{usage: %{}, usd: 0, answered?: false} end,
        fn item, so_far -> {[item], count_item(item, so_far, admission, model)} end,
        fn so_far -> if so_far.answered?, do: warn_unless_counted(so_far.usd, admission) end
      )

    {:ok, %{answer | stream: counted}}
  end

  def charge({:ok, %{usage: usage}} = result, admission, model),
    do: charge_usage(result, usage, admission, model)

  def charge({:ok, _embeddings, usage} = result, admission, model),
    do: charge_usage(result, usage, admission, model)

  def charge(result, _admission, _model), do: result

  # ── What is free ────────────────────────────────────────────────────

  # These are facts of our own request.
  defp free?(provider, opts) do
    cond do
      ProviderRegistry.local?(provider) -> private_address?(Keyword.get(opts, :base_url))
      ProviderRegistry.keyless?(provider) -> Keyword.get(opts, :arbor_anonymous_auth) == true
      true -> false
    end
  end

  defp private_address?(url) when is_binary(url) do
    case URI.parse(url) do
      %URI{host: host} when is_binary(host) and host != "" -> private_host?(String.downcase(host))
      _ -> false
    end
  end

  defp private_address?(_url), do: false

  defp private_host?(host) do
    case :inet.parse_strict_address(String.to_charlist(host)) do
      {:ok, address} -> private_ip?(address)
      {:error, _} -> private_name?(host)
    end
  end

  defp private_ip?({0, 0, 0, 0}), do: true
  defp private_ip?({127, _, _, _}), do: true
  defp private_ip?({10, _, _, _}), do: true
  defp private_ip?({172, second, _, _}), do: second in 16..31
  defp private_ip?({192, 168, _, _}), do: true
  defp private_ip?({169, 254, _, _}), do: true
  defp private_ip?({_, _, _, _}), do: false
  defp private_ip?({0, 0, 0, 0, 0, 0, 0, 1}), do: true

  # An IPv4 address in IPv6 form is the IPv4 address.
  defp private_ip?({0, 0, 0, 0, 0, 0xFFFF, high, low}),
    do: private_ip?({div(high, 256), rem(high, 256), div(low, 256), rem(low, 256)})

  # fc00::/7 and fe80::/10
  defp private_ip?({first, _, _, _, _, _, _, _}),
    do: first in 0xFC00..0xFDFF or first in 0xFE80..0xFEBF

  # Without a dot a name is known only to this machine or its network.
  defp private_name?(host) do
    String.ends_with?(host, [".localhost", ".local", ".internal"]) or
      Regex.match?(~r/\A[a-z][a-z0-9-]*\z/, host)
  end

  # ── Accounts ────────────────────────────────────────────────────────

  defp accounts(provider, opts, agent_id) do
    agent = if is_binary(agent_id) and agent_id != "", do: [{:agent, agent_id}], else: []

    case agent ++ passed_key(provider, opts) do
      [] -> [:unidentified | listed_key(provider, opts)]
      named -> Enum.uniq(named ++ listed_key(provider, opts))
    end
  end

  # A key that somebody brings along. The operator's own key is not one, whoever
  # passes it, nor is the key that the adapter sets for a local provider.
  defp passed_key(provider, opts) do
    key = Keyword.get(opts, :api_key)

    if is_nil(key) or ProviderRegistry.local?(provider) or key == operator_key(provider),
      do: [],
      else: key_account(key)
  end

  defp listed_key(provider, opts) do
    listed = overrides(:key_max_cost_usd)

    if listed == %{} do
      []
    else
      key = Keyword.get(opts, :api_key) || operator_key(provider)
      key |> key_account() |> Enum.filter(&listed?(&1, listed))
    end
  end

  defp listed?({:key, fingerprint}, listed), do: Map.has_key?(listed, fingerprint)

  defp operator_key(provider) do
    with variable when is_binary(variable) <- ProviderRegistry.default_env_key(provider),
         {:ok, key, _source} <- ReqLLM.Keys.get(ProviderRegistry.req_llm_atom(provider), []) do
      key
    else
      _ -> nil
    end
  end

  defp key_account(key) when is_binary(key) and key != "",
    do: [{:key, Base.encode16(:crypto.hash(:sha256, key), case: :lower)}]

  defp key_account(_key), do: []

  # ── Limits ──────────────────────────────────────────────────────────

  defp within_limits(accounts) do
    Enum.reduce_while(accounts, :ok, fn account, :ok ->
      case within_limit(account) do
        :ok -> {:cont, :ok}
        refusal -> {:halt, refusal}
      end
    end)
  end

  defp within_limit(account) do
    {limit, setting} = limit(account)

    case CostLedger.spent(account) do
      _ when limit <= 0 -> not_configured(setting)
      :error -> {:error, {:budget_unavailable, unavailable()}}
      {:ok, spent} when spent < limit -> :ok
      {:ok, spent} -> exceeded(account, spent, limit, setting)
    end
  end

  defp limit({:agent, id}), do: override(:agent_max_cost_usd, id) || default_limit()

  defp limit({:key, fingerprint}),
    do: override(:key_max_cost_usd, fingerprint) || default_limit()

  defp limit(:unidentified),
    do: configured(@unidentified, :unidentified_max_cost_usd) || default_limit()

  defp default_limit, do: configured(@default, :default_max_cost_usd) || {0, @default}

  defp configured(variable, key) do
    case variable |> System.get_env("") |> String.trim() do
      "" -> with value when not is_nil(value) <- setting(key), do: {amount(value), variable}
      value -> {amount(value), variable}
    end
  end

  defp override(key, name) do
    case Map.fetch(overrides(key), name) do
      {:ok, value} -> {amount(value), "#{key} for this #{subject(key)}"}
      :error -> nil
    end
  end

  defp subject(:agent_max_cost_usd), do: "agent"
  defp subject(:key_max_cost_usd), do: "API key"

  # Fingerprints are compared in lower case.
  defp overrides(key) do
    Map.new(setting(key) || %{}, fn {name, value} ->
      name = to_string(name)
      {if(key == :key_max_cost_usd, do: String.downcase(name), else: name), value}
    end)
  end

  defp setting(key), do: :arbor_llm |> Application.get_env(Usage, []) |> Keyword.get(key)

  # Whatever is not an amount is no budget.
  defp amount(value) when is_number(value), do: value

  defp amount(value) when is_binary(value) do
    case Float.parse(value) do
      {amount, ""} -> amount
      _ -> 0
    end
  end

  defp amount(_value), do: 0

  # `Arbor.AI.LLMError` cuts a message after 200 characters.
  defp not_configured(setting) do
    message =
      "Paid model calls need a budget. Set #{setting} to an amount in US dollars above 0 " <>
        "and restart Arbor. Local models need none."

    # Some callers do without the answer and do not say why. The log says it once.
    if CostLedger.first?(message), do: Logger.warning(message)
    {:error, {:budget_not_configured, message}}
  end

  defp unavailable,
    do: "The cost of earlier model calls is not available, so paid calls are refused."

  defp exceeded(account, spent, limit, setting) do
    Logger.warning(
      "The budget for paid model calls is used up: #{owner(account)} spent " <>
        "#{dollars(spent)} of #{dollars(limit)} (#{setting})."
    )

    {:error, :budget_exceeded}
  end

  defp dollars(amount), do: "$" <> :erlang.float_to_binary(amount * 1.0, decimals: 4)

  defp owner({:agent, id}), do: id
  defp owner({:key, fingerprint}), do: "the API key #{binary_part(fingerprint, 0, 8)}..."
  defp owner(:unidentified), do: "the calls without an agent"

  # ── Counting ────────────────────────────────────────────────────────

  defp charge_usage(result, usage, admission, model) do
    model = if is_binary(model), do: catalog_model(model), else: model
    usage |> count(0, admission, model) |> warn_unless_counted(admission)
    result
  end

  defp catalog_model(name) do
    case ReqLLM.model(name) do
      {:ok, model} -> model
      _ -> nil
    end
  end

  defp count_item({:arbor_stream_error, _reason}, so_far, _admission, _model), do: so_far

  defp count_item(%ReqLLM.StreamChunk{metadata: %{usage: report}}, so_far, admission, model) do
    usage = Price.merge(so_far.usage, report)
    %{usage: usage, usd: count(usage, so_far.usd, admission, model), answered?: true}
  end

  defp count_item(_chunk, so_far, _admission, _model), do: %{so_far | answered?: true}

  defp count(usage, counted, admission, model) do
    case Price.of(usage, model) do
      {:ok, usd} when usd > counted ->
        if CostLedger.add(admission.accounts, usd - counted) == :error,
          do: Logger.error("The cost of a call to #{admission.model} could not be counted.")

        usd

      _ ->
        counted
    end
  end

  defp warn_unless_counted(usd, admission) do
    if usd == 0 and CostLedger.first?(admission.model) do
      Logger.warning(
        "The cost of a call to #{admission.model} is not known: the catalog has no price " <>
          "or the provider reported no tokens. It does not count against the budget. " <>
          "This is said once per model."
      )
    end
  end
end
