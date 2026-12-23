defmodule Arbor.LLM.Plugs.Usage.Price do
  @moduledoc """
  What the tokens in a usage report cost, in US dollars.

  The rates come from the model catalog. The provider library calculates a cost
  for some answers, but for no stream and not for every model, so the list price
  of the tokens is calculated here as well. The higher figure counts.

  A provider's own statement never makes a call cheaper, since it could say that
  the call was free. OpenRouter's can make it dearer: it knows which model its
  routers chose, and the catalog does not.

  A list price does not know what token counts do not show: priority and
  regional rates, higher rates for a long context, and tools that run at the
  provider.
  """

  @bytes_per_token 4
  @tokens_per_attachment 1_600
  @attachments [:image, :image_url, :audio, :video_url, :document, :file]

  @doc """
  About how many tokens are in what goes to a model or comes from it, while no
  provider has counted them: one for four bytes of text, and 1,600 for a picture or
  another file, whatever its size.
  """
  @spec estimate(term()) :: number()
  def estimate(text) when is_binary(text), do: byte_size(text) / @bytes_per_token
  def estimate(%{type: type}) when type in @attachments, do: @tokens_per_attachment
  def estimate(%{kind: kind}) when kind in @attachments, do: @tokens_per_attachment

  def estimate(%ReqLLM.Tool{} = tool),
    do: estimate([tool.name, tool.description, tool.parameter_schema])

  def estimate(%_{} = struct), do: struct |> Map.from_struct() |> estimate()
  def estimate(%{} = map), do: map |> Map.to_list() |> estimate()
  def estimate([head | tail]), do: estimate(head) + estimate(tail)
  def estimate(tuple) when is_tuple(tuple), do: tuple |> Tuple.to_list() |> estimate()
  def estimate(_no_text), do: 0

  @doc "The cost of a report, or `:unknown` without a report or a rate."
  @spec of(term(), term()) :: {:ok, number()} | :unknown
  def of(usage, model) when is_map(usage) do
    case Enum.max([calculated(usage), list_price(usage, model), stated(usage, model)]) do
      usd when usd > 0 -> {:ok, usd}
      _ -> :unknown
    end
  rescue
    _ -> :unknown
  end

  def of(_usage, _model), do: :unknown

  @doc """
  Puts a later report about the same answer together with the earlier ones.

  A provider reports a running total, or the input at the start and the output at
  the end. The highest number of each kind is right for both.
  """
  @spec merge(map(), term()) :: map()
  def merge(earlier, %{} = later) do
    ReqLLM.Usage.merge(
      earlier,
      later |> ReqLLM.Usage.normalize() |> Map.merge(Map.take(later, ["cost"]))
    )
  rescue
    _ -> earlier
  end

  def merge(earlier, _later), do: earlier

  # Only the library writes these atom keys. What a provider sends has strings.
  defp calculated(%{pricing: %{status: :priced, currency: "USD", total: usd}})
       when is_number(usd),
       do: usd

  defp calculated(_usage), do: 0

  defp stated(%{"cost" => usd}, %LLMDB.Model{provider: :openrouter}) when is_number(usd), do: usd
  defp stated(_usage, _model), do: 0

  defp list_price(usage, %LLMDB.Model{cost: %{} = rates}) do
    usage = ReqLLM.Usage.normalize(usage)
    read = tokens(usage.cache_read_tokens)
    written = tokens(usage.cache_write_tokens)
    input = tokens(usage.input_tokens)

    # Some providers count cached tokens as input, others beside it.
    fresh = if usage.input_includes_cached, do: max(input - read - written, 0), else: input
    apart = if usage.add_reasoning_to_cost, do: tokens(usage.reasoning_tokens), else: 0

    parts = [
      {fresh, rate(rates, :input)},
      {read, rate(rates, :cache_read) || rate(rates, :input)},
      {written, rate(rates, :cache_write) || rate(rates, :input)},
      {tokens(usage.output_tokens) + apart, rate(rates, :output)}
    ]

    # Half a price would look like a whole one.
    if Enum.any?(parts, fn {count, rate} -> count > 0 and is_nil(rate) end),
      do: 0,
      else: Enum.sum_by(parts, fn {count, rate} -> count * (rate || 0) end) / 1_000_000
  end

  defp list_price(_usage, _model), do: 0

  # US dollars for a million tokens. The catalog has a negative rate where the
  # price depends on the model that a router chooses. It lists some embedding
  # models (openai:text-embedding-3-small) by the thousand tokens; no model costs
  # less than a tenth of a cent for a million.
  defp rate(rates, name) do
    case Map.get(rates, name) do
      rate when is_number(rate) and rate > 0 and rate < 0.001 -> rate * 1_000
      rate when is_number(rate) and rate >= 0 -> rate
      _ -> nil
    end
  end

  defp tokens(count) when is_number(count) and count > 0, do: count
  defp tokens(_count), do: 0
end
