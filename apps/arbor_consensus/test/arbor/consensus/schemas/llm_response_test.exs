defmodule Arbor.Consensus.Schemas.LLMResponseTest do
  use ExUnit.Case, async: true

  alias Arbor.Consensus.Schemas.LLMResponse

  @moduletag :fast

  describe "texts/1" do
    test "takes what a model may write for a list of texts" do
      assert LLMResponse.texts(["a", "b"]) == ["a", "b"]
      assert LLMResponse.texts("None") == ["None"]
      assert LLMResponse.texts(nil) == []
      assert LLMResponse.texts(%{"a" => 1}) == [~s({"a":1})]
      assert LLMResponse.texts(["a", ["b"], 1.5, nil]) == ["a", ~s(["b"]), "1.5", ""]
    end
  end

  describe "extract_json/1" do
    test "finds the object, also if a text in it has braces or stands around it" do
      json = ~s({"vote": "reject", "reasoning": "gets {:error, 1}", "concerns": [{"a": 1}]})
      object = {:ok, Jason.decode!(json)}

      assert LLMResponse.extract_json(json) == object
      assert LLMResponse.extract_json("Here:\n```json\n#{json}\n```\nDone.") == object
      assert LLMResponse.extract_json(String.slice(json, 0, 60)) == :error
      assert LLMResponse.extract_json("no object") == :error
      assert LLMResponse.extract_json("It says #{json}, so I give no vote.") == :error
    end
  end

  describe "vote_in_text/1" do
    test "counts only a field that names one vote" do
      for {text, vote} <- [
            {~s({"vote": "approve", "reasoning": "cut), :approve},
            {~s({"Vote" : "Reject", "reasoning": "cut), :reject},
            {~s(```json\n{"vote": "approve", "reasoning": "cut), :approve},
            {~s({"vote": "reject"}\nIt returns {:error, 1}.), :reject},
            {~s({"vote": "abstain", "reasoning": "I cannot approve), :abstain},
            {~s({"vote": "approve"} No, I mean {"vote": "reject"}), :abstain},
            {~s({"vote": "approve|reject|abstain"}), :abstain},
            {~s({"vote": "approve" or "reject", "reasoning": ...}), :abstain},
            {~s(I could say {"vote": "approve", "reasoning": "Safe"}, but), :abstain},
            {"I can't approve this.", :abstain},
            {"I approve.", :abstain}
          ] do
        assert {text, LLMResponse.vote_in_text(text)} == {text, vote}
      end
    end
  end

  describe "vote_response schema" do
    test "validates minimal valid response" do
      schema = LLMResponse.vote_response()

      json = ~s({"vote": "approve", "reasoning": "Looks good"})

      assert {:ok, validated} = LLMResponse.validate(schema, json)
      assert validated["vote"] == "approve"
      assert validated["reasoning"] == "Looks good"
    end

    test "validates full response with all fields" do
      schema = LLMResponse.vote_response()

      json = ~s({
        "vote": "reject",
        "reasoning": "Security concerns",
        "concerns": ["SQL injection", "XSS"],
        "suggestions": ["Use parameterized queries"],
        "confidence": 0.9
      })

      assert {:ok, validated} = LLMResponse.validate(schema, json)
      assert validated["vote"] == "reject"
      assert validated["concerns"] == ["SQL injection", "XSS"]
      assert validated["confidence"] == 0.9
    end

    test "rejects invalid vote values" do
      schema = LLMResponse.vote_response()

      json = ~s({"vote": "maybe", "reasoning": "unsure"})

      assert {:error, {:invalid_schema, _errors}} = LLMResponse.validate(schema, json)
    end

    test "rejects missing required fields" do
      schema = LLMResponse.vote_response()

      json = ~s({"vote": "approve"})

      assert {:error, {:invalid_schema, _errors}} = LLMResponse.validate(schema, json)
    end

    test "validates confidence bounds" do
      schema = LLMResponse.vote_response()

      # Above max
      json = ~s({"vote": "approve", "reasoning": "ok", "confidence": 1.5})
      assert {:error, {:invalid_schema, _}} = LLMResponse.validate(schema, json)

      # Below min
      json = ~s({"vote": "approve", "reasoning": "ok", "confidence": -0.1})
      assert {:error, {:invalid_schema, _}} = LLMResponse.validate(schema, json)
    end

    test "handles map input directly" do
      schema = LLMResponse.vote_response()

      map = %{"vote" => "approve", "reasoning" => "good"}

      assert {:ok, validated} = LLMResponse.validate(schema, map)
      assert validated["vote"] == "approve"
    end
  end

  describe "advisory_response schema" do
    test "validates minimal valid response" do
      schema = LLMResponse.advisory_response()

      json = ~s({"analysis": "This approach works well"})

      assert {:ok, validated} = LLMResponse.validate(schema, json)
      assert validated["analysis"] == "This approach works well"
    end

    test "validates full response" do
      schema = LLMResponse.advisory_response()

      json = ~s({
        "analysis": "Detailed analysis here",
        "considerations": ["point 1", "point 2"],
        "alternatives": ["option A", "option B"],
        "recommendation": "Go with option A"
      })

      assert {:ok, validated} = LLMResponse.validate(schema, json)
      assert validated["considerations"] == ["point 1", "point 2"]
      assert validated["recommendation"] == "Go with option A"
    end

    test "rejects missing analysis field" do
      schema = LLMResponse.advisory_response()

      json = ~s({"considerations": ["point 1"]})

      assert {:error, {:invalid_schema, _}} = LLMResponse.validate(schema, json)
    end
  end

  describe "topic_classification schema" do
    test "validates valid response" do
      schema = LLMResponse.topic_classification()

      json = ~s({"topic": "security", "confidence": 0.85})

      assert {:ok, validated} = LLMResponse.validate(schema, json)
      assert validated["topic"] == "security"
      assert validated["confidence"] == 0.85
    end

    test "validates without confidence" do
      schema = LLMResponse.topic_classification()

      json = ~s({"topic": "architecture"})

      assert {:ok, validated} = LLMResponse.validate(schema, json)
      assert validated["topic"] == "architecture"
    end

    test "rejects empty topic" do
      schema = LLMResponse.topic_classification()

      json = ~s({"topic": ""})

      assert {:error, {:invalid_schema, _}} = LLMResponse.validate(schema, json)
    end
  end

  describe "JSON extraction" do
    test "extracts JSON from text with surrounding content" do
      schema = LLMResponse.vote_response()

      text = """
      Here's my analysis:

      {"vote": "approve", "reasoning": "All good"}

      Thanks for asking!
      """

      assert {:ok, validated} = LLMResponse.validate(schema, text)
      assert validated["vote"] == "approve"
    end

    test "returns error for invalid JSON" do
      schema = LLMResponse.vote_response()

      assert {:error, :invalid_json} = LLMResponse.validate(schema, "not json at all")
    end

    test "returns error for malformed JSON" do
      schema = LLMResponse.vote_response()

      assert {:error, :invalid_json} = LLMResponse.validate(schema, "{invalid json}")
    end
  end
end
