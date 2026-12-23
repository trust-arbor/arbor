defmodule Arbor.LLM.Plugs.Usage.Budget do
  @moduledoc """
  Paid model calls wait for a budget.

  `Arbor.LLM.Plugs.Dispatch` asks `admit/1` before a request leaves and hands
  the result to `charge/2`. It does so itself, so a configured pipeline cannot
  drop the check, and a retry is checked again.

  ## What is free

  These calls cost nothing extra. They are not limited and not counted:

    * a local provider (`Arbor.LLM.ProviderRegistry.local?/1`) whose address is
      this machine or a private network: loopback, private and link-local IP
      addresses, the carrier range 100.64.0.0/10 that Tailscale uses, `*.local`,
      `*.internal`, `*.lan`, `*.home.arpa` and names without a dot;
    * the keyless free tier, because its request carries no credential;
    * subscription logins and recordings. They do not come through here.

  Every other call is paid. Neither the name of a model nor a provider's answer
  makes a call free. Names are not looked up: a private host with a public name,
  such as `*.ts.net`, counts as public. A proxy on a private address that passes
  calls on to a paid provider cannot be seen and counts as local.

  A plan with a flat fee is known only by its login. `zai_coding_plan` has none and
  counts as paid: `zai_coder` uses the same address, so a request does not show
  that the plan covers it.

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

  A call counts from the moment it is let through, first with an estimate: its
  input as `Arbor.LLM.Plugs.Usage.Price` estimates it, and 1,000 tokens of output,
  at the list price. When the provider reports the tokens, their cost replaces the
  estimate.

    * A call is let through while its accounts are below their limits, whatever it
      costs itself. The check and the booking are one step, so calls at the same
      time see each other.
    * The estimate is given back if the call was certainly not billed: the answer
      was an HTTP error status, there was no connection (refused, unknown name,
      TLS), or Arbor refused the call itself before it left.
    * Otherwise the estimate stays: the time ran out, here or at a gateway (HTTP
      408, 504 and 524), the caller was killed or never read its stream, or the
      answer was unusable or came without a token count.
    * For a stream that is given up or breaks off, what was received or reported
      by then counts if that is more. Received text counts in steps of 1,000 tokens.
    * The client library sends a request again when the connection broke. Each one
      counts.
    * A model without a price in the catalog needs a budget but is not counted,
      unless OpenRouter reports what the call cost. A warning says so once per
      model.
    * The amounts are in memory. They start at zero after a restart.

  An estimate can be too low: a call that is cut off may have cost more output.
  """

  require Logger

  alias Arbor.LLM.{Call, ProviderRegistry}
  alias Arbor.LLM.Adapter.ReqLLM.BoundedStream
  alias Arbor.LLM.Plugs.Usage
  alias Arbor.LLM.Plugs.Usage.{CostLedger, Price}

  @default "ARBOR_LLM_USAGE_BUDGET_USD"
  @unidentified "ARBOR_LLM_UNIDENTIFIED_USAGE_BUDGET_USD"

  # The output that a call is taken to have until the provider reports it.
  @output_tokens 1_000

  # A gateway stopped waiting. The provider may have worked on.
  @timeout_statuses [408, 504, 524]

  @no_connection [
    :econnrefused,
    :nxdomain,
    :ehostunreach,
    :ehostdown,
    :enetunreach,
    :enetdown,
    :eaddrnotavail
  ]

  @typedoc """
  A paid call that was let through, or `:free`.

  `usd` is the estimate that is booked for the `expected` tokens. `used` holds 1
  once a request was sent on it, and 0 again when that was certainly not billed.
  """
  @type admission ::
          :free
          | %{
              accounts: [CostLedger.account(), ...],
              name: String.t(),
              model: LLMDB.Model.t() | nil,
              expected: map(),
              usd: number(),
              used: :atomics.atomics_ref()
            }

  @spec admit(Call.t()) :: {:ok, admission()} | {:error, term()}
  def admit(%Call{request: {model, _content, opts}, metadata: metadata} = call) do
    %{provider: provider, model: name} = metadata.sensitivity_input
    agent_id = Map.get(metadata, :principal_id)
    admit(provider, name, opts, agent_id, fn -> {catalog_model(model), expected(call)} end)
  end

  @doc """
  The same for an adapter that sends its own request to a model without a known
  price. Nothing is booked for it.

  `opts` are the request's own `:base_url`, `:api_key` and
  `:arbor_anonymous_auth`; `agent_id` is the agent that the call is for, if any.
  """
  @spec admit(atom() | String.t(), term(), keyword(), term()) ::
          {:ok, admission()} | {:error, term()}
  def admit(provider, name, opts, agent_id),
    do: admit(provider, name, opts, agent_id, fn -> {nil, %{}} end)

  defp admit(provider, name, opts, agent_id, estimate) do
    if free?(provider, opts) do
      {:ok, :free}
    else
      {model, expected} = estimate.()

      admission = %{
        accounts: accounts(provider, opts, agent_id),
        name: "#{provider}:#{name}",
        model: model,
        expected: expected,
        usd: price(expected, model),
        used: :atomics.new(1, [])
      }

      with :ok <- book(admission), do: {:ok, admission}
    end
  end

  # Embeddings have no output.
  defp expected(%Call{operation: operation, metadata: metadata}) do
    output = if operation in [:embed_cloud, :embed_local], do: 0, else: @output_tokens
    input = metadata.sensitivity_input.content |> Price.estimate() |> ceil()
    %{input_tokens: input, output_tokens: output}
  end

  @doc """
  Makes the request of an admitted call count each time it leaves.

  The client library sends it again when the connection broke. The provider may
  have worked on the one before, so the next one is a paid call of its own: it is
  booked too, or it does not leave.
  """
  @spec attach(Req.Request.t(), admission()) :: Req.Request.t()
  def attach(%Req.Request{} = request, :free), do: request

  def attach(%Req.Request{} = request, admission) do
    request
    |> Req.Request.append_request_steps(arbor_budget: &leave(&1, admission))
    |> Req.Request.prepend_response_steps(
      arbor_budget: fn {_request, response} = answer ->
        if unbilled_status?(response.status), do: release(admission)
        answer
      end
    )
    |> Req.Request.prepend_error_steps(
      arbor_budget: fn {_request, error} = failure ->
        if no_connection?(error), do: release(admission)
        failure
      end
    )
  end

  @doc """
  Replaces the estimate for an admitted call by what it cost and gives its result
  back. For a stream this happens while it is read.
  """
  @spec charge(result, admission()) :: result when result: term()
  def charge(result, :free), do: result

  def charge({:ok, %BoundedStream{stream: stream} = answer}, admission) do
    counted =
      Stream.transform(
        stream,
        fn -> open(admission) end,
        fn item, call -> {[item], read(item, call)} end,
        &close/1
      )

    {:ok, %{answer | stream: counted}}
  end

  def charge({:ok, %{usage: usage}} = result, admission) do
    settle(admission, admission.usd, usage)
    result
  end

  def charge({:ok, _embeddings, usage} = result, admission) do
    settle(admission, admission.usd, usage)
    result
  end

  def charge(result, admission) do
    if first_use?(admission), do: adjust(admission, -admission.usd)
    result
  end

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
  defp private_ip?({100, second, _, _}), do: second in 64..127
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
    String.ends_with?(host, [".localhost", ".local", ".internal", ".lan", ".home.arpa"]) or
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

  defp book(%{accounts: accounts, usd: usd, name: name}) do
    limits = Enum.map(accounts, &{&1, limit(&1)})
    amounts = Enum.map(limits, fn {account, {amount, _setting}} -> {account, amount} end)

    with nil <- Enum.find(limits, fn {_account, {amount, _setting}} -> amount <= 0 end),
         :ok <- CostLedger.reserve(amounts, usd) do
      :ok
    else
      {_account, {_amount, setting}} -> not_configured(setting, name)
      {:exceeded, account, spent} -> exceeded(account, spent, limit(account))
      :error -> {:error, {:budget_unavailable, unavailable()}}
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
  defp not_configured(setting, name) do
    [provider | _model] = String.split(name, ":", parts: 2)

    message =
      "Paid model calls need a budget, and #{provider} is paid. Set #{setting} to an amount " <>
        "in US dollars above 0 and restart Arbor. Local models need none."

    # Some callers do without the answer and do not say why. The log says it once.
    if CostLedger.first?(message), do: Logger.warning(message)
    {:error, {:budget_not_configured, message}}
  end

  defp unavailable,
    do: "The cost of earlier model calls is not available, so paid calls are refused."

  defp exceeded(account, spent, {limit, setting}) do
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

  # ── The booking of one call ─────────────────────────────────────────

  defp leave(request, admission) do
    with false <- first_use?(admission),
         {:error, refusal} <- book(admission) do
      Req.Request.halt(request, %Req.Response{
        status: 403,
        private: %{arbor_budget_refusal: refusal}
      })
    else
      _ -> request
    end
  end

  # An estimate is used for one request, and settled or given back once.
  defp first_use?(%{used: used}), do: :atomics.exchange(used, 1, 1) == 0
  defp release(%{used: used}), do: :atomics.put(used, 1, 0)

  defp unbilled_status?(status), do: status in 300..599 and status not in @timeout_statuses

  # A stream reports the error as a plain map.
  defp no_connection?(%{reason: {:tls_alert, _alert}}), do: true
  defp no_connection?(%{reason: reason}), do: reason in @no_connection
  defp no_connection?(_error), do: false

  # Without a usable report what is booked stays.
  defp settle(admission, booked, usage) do
    case Price.of(usage, admission.model) do
      {:ok, usd} -> adjust(admission, usd - booked)
      :unknown -> if booked == 0, do: warn_unknown_price(admission.name)
    end
  end

  defp adjust(_admission, usd) when usd == 0, do: :ok

  defp adjust(admission, usd) do
    if CostLedger.adjust(admission.accounts, usd) == :error,
      do: Logger.error("The cost of a call to #{admission.name} could not be counted.")

    :ok
  end

  defp price(usage, model) do
    case Price.of(usage, model) do
      {:ok, usd} -> usd
      :unknown -> 0
    end
  end

  defp catalog_model(%LLMDB.Model{} = model), do: model

  defp catalog_model(name) do
    case ReqLLM.model(name) do
      {:ok, model} -> model
      _ -> nil
    end
  end

  defp warn_unknown_price(name) do
    if CostLedger.first?(name) do
      Logger.warning(
        "The cost of a call to #{name} is not known, because the catalog has no price for " <>
          "it. It does not count against the budget. This is said once per model."
      )
    end
  end

  # ── Reading a stream ────────────────────────────────────────────────

  # Only the first reader counts.
  defp open(admission) do
    if first_use?(admission) do
      %{
        admission: admission,
        booked: admission.usd,
        expected: admission.expected,
        received: 0,
        reported: %{},
        finished?: false,
        unbilled?: false
      }
    end
  end

  defp read(_item, nil), do: nil

  defp read({:arbor_stream_error, reason}, call), do: %{call | unbilled?: unbilled?(reason)}

  defp read(%ReqLLM.StreamChunk{} = chunk, call) do
    metadata = chunk.metadata || %{}
    received = call.received + received(chunk)
    finished? = Map.get(metadata, :finish_reason) not in [nil, :error]
    call = %{call | received: received, finished?: call.finished? or finished?}

    cond do
      Map.has_key?(metadata, :usage) ->
        book_more(%{call | reported: Price.merge(call.reported, metadata.usage)})

      # In steps, not for every piece of text.
      received > call.expected.output_tokens ->
        output = ceil(received / @output_tokens) * @output_tokens
        book_more(%{call | expected: %{call.expected | output_tokens: output}})

      true ->
        call
    end
  end

  defp read(_item, call), do: call

  defp unbilled?({:stream_http_error, status}), do: unbilled_status?(status)
  defp unbilled?({:stream_transport_error, error}), do: no_connection?(error)
  defp unbilled?({:sensitivity_blocked, _reason}), do: true
  defp unbilled?(_reason), do: false

  defp received(%{metadata: %{tool_call_args: %{fragment: text}}}), do: Price.estimate(text)

  defp received(chunk),
    do: Price.estimate([chunk.text, chunk.name, chunk.arguments, chunk.content_part])

  # While the stream is read, because its reader can be killed at any time.
  defp book_more(%{admission: %{model: model}, expected: expected} = call) do
    reported = expected |> Map.take([:output_tokens]) |> Price.merge(call.reported)
    usd = max(price(expected, model), price(reported, model))

    if usd > call.booked do
      adjust(call.admission, usd - call.booked)
      %{call | booked: usd}
    else
      call
    end
  end

  defp close(nil), do: :ok
  defp close(%{unbilled?: true} = call), do: adjust(call.admission, -call.booked)
  defp close(%{finished?: true} = call), do: settle(call.admission, call.booked, call.reported)

  # A report from before the end is not the whole cost.
  defp close(call), do: settle(call.admission, call.booked, nil)
end
