defmodule Arbor.LLM.PayloadsTest do
  use ExUnit.Case, async: true

  alias Arbor.LLM.Payloads

  @moduletag :fast
  doctest Arbor.LLM.Payloads

  test "decoded values retain structural validation and option errors" do
    assert :ok = Payloads.validate(%{"answer" => [1, 2]}, max_list_items: 2)

    assert {:error, {:decoded_term_limit_exceeded, :list_items, 2}} =
             Payloads.validate([1, 2, 3], max_list_items: 2)

    assert {:error, {:decoded_term_invalid, :proper_list_required}} =
             Payloads.validate([1 | :improper], [])

    assert {:error, {:invalid_budget, :positive_limits_required}} =
             Payloads.validate(%{}, max_bytes: 0)
  end

  test "complete JSON and nested tool arguments retain the supplied depth limit" do
    assert {:ok, %{"answer" => "ok"}} =
             Payloads.decode_json(~s({"answer":"ok"}), max_bytes: 64)

    assert {:error, {:decoded_term_limit_exceeded, :depth, 2}} =
             Payloads.decode_json("[[[0]]]", max_depth: 2)

    arguments = String.duplicate("[", 10) <> "0" <> String.duplicate("]", 10)

    body =
      Jason.encode!(%{
        "tool_calls" => [%{"function" => %{"name" => "bounded", "arguments" => arguments}}]
      })

    assert {:error, {:decoded_term_limit_exceeded, :depth, 8}} =
             Payloads.decode_json(body, max_depth: 8)

    assert {:error, {:invalid_json, :binary_body_required}} = Payloads.decode_json(%{}, [])
  end

  test "tracked numbers preserve their source lexemes and require each requested key" do
    assert {:ok, %{"score" => 0.75}, %{"score" => "0.7500e0"}} =
             Payloads.decode_json_numbers(~s({"score":0.7500e0}), [], ["score"])

    assert {:error, {:invalid_json, :tracked_number_required}} =
             Payloads.decode_json_numbers(~s({"other":1}), [], ["score"])
  end

  test "unit-interval decisions use exact lexemes rather than rounded floats" do
    assert Payloads.unit_number?("0")
    assert Payloads.unit_number?("1.0000e0")
    assert Payloads.unit_number?("0.75")
    refute Payloads.unit_number?("1.0000000000000000000000000000000001")
    refute Payloads.unit_number?("-0")
    refute Payloads.unit_number?(0.75)
  end

  test "finite numbers retain signed-64 integer bounds and finite float support" do
    assert Payloads.finite_number?(-9_223_372_036_854_775_808)
    assert Payloads.finite_number?(9_223_372_036_854_775_807)
    assert Payloads.finite_number?(1.797_693_134_862_315_7e308)
    refute Payloads.finite_number?(-9_223_372_036_854_775_809)
    refute Payloads.finite_number?(9_223_372_036_854_775_808)
    refute Payloads.finite_number?(:infinity)
  end

  test "batch vectors remain bound to consecutive submitted input positions" do
    first = %{"index" => 0, "embedding" => [1.0, 0.0]}
    second = %{"index" => 1, "embedding" => [0.0, 1.0]}

    assert {:ok, [[1.0, 0.0], [0.0, 1.0]], %{"total_tokens" => 2}} =
             Payloads.decode_embeddings(
               %{"data" => [first, second], "usage" => %{"total_tokens" => 2}},
               2
             )

    assert {:error, {:embedding_index_reordered, 0, 1}} =
             Payloads.decode_embeddings(%{"data" => [second, first]}, 2)

    assert {:error, {:duplicate_embedding_index, 0}} =
             Payloads.decode_embeddings(%{"data" => [first, first]}, 2)

    assert {:error, {:invalid_expected_embedding_count, _maximum}} =
             Payloads.decode_embeddings(%{"data" => []}, 0)
  end
end
