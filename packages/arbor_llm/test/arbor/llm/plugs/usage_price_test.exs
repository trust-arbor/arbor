defmodule Arbor.LLM.Plugs.UsagePriceTest do
  use ExUnit.Case, async: true

  alias Arbor.LLM.Plugs.Usage.Price

  @moduletag :fast

  @rates %{input: 3.0, output: 15.0, cache_read: 0.3, cache_write: 3.75}

  test "cached tokens are taken out of the input only where they are part of it" do
    within = %{"prompt_tokens" => 1000, "prompt_tokens_details" => %{"cached_tokens" => 200}}
    assert_price(800 * 3.0 + 200 * 0.3, within, model(@rates))

    beside = %{
      input_tokens: 1000,
      output_tokens: 10,
      cache_read_input_tokens: 200,
      cache_creation_input_tokens: 100
    }

    assert_price(1000 * 3.0 + 10 * 15.0 + 200 * 0.3 + 100 * 3.75, beside, model(@rates))
  end

  test "cached tokens without a rate of their own cost as much as input" do
    usage = %{input_tokens: 1000, output_tokens: 0, cached_tokens: 200}
    assert_price(1000 * 3.0, usage, model(Map.take(@rates, [:input, :output])))
  end

  test "reasoning that a provider reports apart from the output is added" do
    usage = %{input_tokens: 0, output_tokens: 10, reasoning_tokens: 90}
    assert_price(10 * 15.0, usage, model(@rates))
    assert_price(100 * 15.0, Map.put(usage, :add_reasoning_to_cost, true), model(@rates))
  end

  test "what a provider says about its price cannot make a call cheaper" do
    usage = %{:input_tokens => 1000, :output_tokens => 0, "cost" => 0, "total_cost" => 0}
    assert_price(1000 * 3.0, usage, model(@rates))
    assert_price(1000 * 3.0, usage, %{model(@rates) | provider: :openrouter})

    assert_price(1000 * 3.0, Map.put(usage, "pricing", %{"total" => 0}), model(@rates))
  end

  test "the higher of the library's figure and the list price counts" do
    usage = %{input_tokens: 1000, output_tokens: 0}
    priced = &Map.put(usage, :pricing, %{status: :priced, currency: "USD", total: &1})

    assert Price.of(priced.(0.5), model(@rates)) == {:ok, 0.5}
    assert_price(1000 * 3.0, priced.(0.0), model(@rates))
  end

  test "a router's price comes from OpenRouter, since the catalog has a negative one" do
    router = %{model(%{input: -1_000_000.0, output: -1_000_000.0}) | provider: :openrouter}
    usage = %{input_tokens: 1000, output_tokens: 10}

    assert Price.of(usage, router) == :unknown
    assert Price.of(Map.put(usage, "cost", 0.07), router) == {:ok, 0.07}
    assert Price.of(Map.put(usage, "cost", -1), router) == :unknown
  end

  test "OpenAI's embedding models cost what they cost elsewhere" do
    usage = %{"prompt_tokens" => 1_000_000, "total_tokens" => 1_000_000}
    {:ok, direct} = ReqLLM.model("openai:text-embedding-3-small")
    {:ok, resold} = ReqLLM.model("openrouter:openai/text-embedding-3-small")

    assert {:ok, price} = Price.of(usage, resold)
    assert_in_delta elem(Price.of(usage, direct), 1), price, 1.0e-9
  end

  test "the reports of one stream are put together" do
    start = %{input_tokens: 1000, output_tokens: 1, cache_read_input_tokens: 200}
    finish = %{input_tokens: 0, output_tokens: 500, cache_read_input_tokens: 0}

    usage = %{} |> Price.merge(start) |> Price.merge(finish)
    assert_price(1000 * 3.0 + 200 * 0.3 + 500 * 15.0, usage, model(@rates))
    assert Price.merge(usage, "not a report") == usage

    routed = %{"prompt_tokens" => 10, "completion_tokens" => 1, "cost" => 0.07}
    router = %{model(%{input: -1.0, output: -1.0}) | provider: :openrouter}
    assert %{} |> Price.merge(routed) |> Price.of(router) == {:ok, 0.07}
  end

  test "four bytes of text are taken for a token, wherever the text is" do
    tool = %ReqLLM.Tool{
      name: "look",
      description: "Look at.",
      parameter_schema: %{"type" => "text"},
      callback: & &1
    }

    call = ReqLLM.Context.assistant("four", tool_calls: [{"look", %{"path" => "a/b/c.ex"}, []}])

    assert Price.estimate("12345") == 1.25
    assert Price.estimate(["four", ["four"], %{"four" => "four"}]) == 4
    assert Price.estimate(tool) == 5
    assert Price.estimate([ReqLLM.Context.user("four"), tool]) == 6
    # The call has an id and its arguments as JSON besides.
    assert Price.estimate(call) >= 1 + 1 + 3
    assert Price.estimate([nil, :user, 5, & &1, []]) == 0
  end

  test "a picture or a file is taken for a fixed number of tokens, whatever its size" do
    alias ReqLLM.Message.ContentPart
    data = String.duplicate("x", 1_000_000)

    for part <- [
          ContentPart.image(data),
          ContentPart.image_url("data:image/png;base64," <> data),
          ContentPart.file(data, "a.pdf"),
          %{kind: :image, data: data},
          %{kind: :document, data: data}
        ] do
      assert Price.estimate(part) == 1_600
    end

    message = ReqLLM.Context.user([ContentPart.text("four"), ContentPart.image(data)])
    assert Price.estimate(message) == 1_601
  end

  test "without a rate, without tokens or without a report the price is unknown" do
    usage = %{input_tokens: 1000, output_tokens: 10}

    assert Price.of(usage, model(nil)) == :unknown
    assert Price.of(usage, model(%{input: 3.0})) == :unknown
    assert Price.of(usage, model(%{input: 0.0, output: 0.0})) == :unknown
    assert Price.of(usage, nil) == :unknown
    assert Price.of(%{}, model(@rates)) == :unknown
    assert Price.of(nil, model(@rates)) == :unknown
    assert Price.of(%{input_tokens: -5, output_tokens: "x"}, model(@rates)) == :unknown
  end

  defp model(cost), do: %LLMDB.Model{id: "m", model: "m", provider: :openai, cost: cost}

  defp assert_price(dollars_per_million, usage, model) do
    assert {:ok, price} = Price.of(usage, model)
    assert_in_delta price, dollars_per_million / 1_000_000, 1.0e-12
  end
end
