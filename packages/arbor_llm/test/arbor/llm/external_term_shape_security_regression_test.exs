defmodule Arbor.LLM.ExternalTermShapeSecurityRegressionTest do
  @moduledoc """
  `ExternalTerm.shape/1` is what ToolLoop, BoundedStream and OAuth.Responses
  write to the log at `:info` and above in place of a failure reason, an
  exception or an exit term. Those terms can hold model output, a tool result
  or the request, so the description must never reproduce what a term carries.

  Roadmap item: llm-tool-loop-and-stream-logs-leak-model-output-and-tool-results.
  """
  use ExUnit.Case, async: true

  alias Arbor.Contracts.Tool.CallFailure
  alias Arbor.LLM.ExternalTerm

  @moduletag :fast
  @moduletag :security_regression

  @marker "SHAPE-MARKER-5c1d"
  @secret "sk-live-SECRET-0123456789abcdef"

  test "security regression: shape/1 never reproduces the content a term carries" do
    content = "#{@marker} #{@secret}"

    terms = [
      content,
      {:error, content},
      {:http_error, 502, content},
      {:exit, {:timeout, {GenServer, :call, [self(), {:request, content}, 5_000]}}},
      [content],
      [content | content],
      String.to_charlist(content),
      %{content => content},
      %{reason: content},
      {content, content, content, content, content, content, content, content, content},
      {{{{{{content}}}}}},
      <<content::binary, 1::size(3)>>,
      %RuntimeError{message: content},
      %ArgumentError{message: content},
      %MatchError{term: {:error, content}},
      %KeyError{key: content, term: %{content => 1}},
      %Protocol.UndefinedError{protocol: Jason.Encoder, value: {content}, description: content},
      %{__struct__: content, field: content},
      %{:__struct__ => RuntimeError, content => content},
      fn -> content end,
      :binary.decode_unsigned(content),
      {:account_locked, 4_111_111_111_111_111},
      {:invalid_otp, 271_828, 3.14159}
    ]

    for term <- terms do
      shape = ExternalTerm.shape(term)

      assert is_binary(shape)
      refute shape =~ @marker
      refute shape =~ @secret
      refute shape =~ "SECRET"
      refute shape =~ "4111111111111111"
      refute shape =~ "271828"
      refute shape =~ "3.14"
      assert byte_size(shape) < 1_024
    end
  end

  test "security regression: shape/1 output stays bounded for wide and deep terms" do
    wide = List.to_tuple(List.duplicate({:tag, @secret, {:nested, @secret}}, 8))
    deep = Enum.reduce(1..200, {@secret}, fn _level, acc -> {:wrap, acc, {acc, acc}} end)
    long_atom = Module.concat(List.duplicate("Segment", 25))

    for term <- [wide, {wide, wide, wide}, deep, long_atom, {long_atom, long_atom}] do
      shape = ExternalTerm.shape(term)

      refute shape =~ @secret
      assert byte_size(shape) < 4_096
    end

    assert ExternalTerm.shape(long_atom) == "atom(#{byte_size(inspect(long_atom))})"
  end

  test "shape/1 keeps the code-defined vocabulary that makes a failure attributable" do
    assert ExternalTerm.shape(:timeout) == ":timeout"
    assert ExternalTerm.shape(nil) == "nil"
    assert ExternalTerm.shape(404) == "integer"
    assert ExternalTerm.shape(1.5) == "float"
    assert ExternalTerm.shape("abc") == "binary(3)"
    assert ExternalTerm.shape(%{"a" => 1, "b" => 2}) == "map(2)"
    assert ExternalTerm.shape([1, 2, 3]) == "list(3)"
    assert ExternalTerm.shape(~c"abc") == "list(3)"
    assert ExternalTerm.shape(self()) == "pid"
    assert ExternalTerm.shape(make_ref()) == "reference"
    assert ExternalTerm.shape({:invalid_json, :malformed}) == "{:invalid_json, :malformed}"

    assert ExternalTerm.shape({:stream_limit_exceeded, :decoded_nodes, 1_048_576}) ==
             "{:stream_limit_exceeded, :decoded_nodes, integer}"

    assert ExternalTerm.shape(
             {:invalid_responses_event,
              {:invalid_tool_arguments, {:decoded_term_limit_exceeded, :bytes, 4_096}}}
           ) ==
             "{:invalid_responses_event, " <>
               "{:invalid_tool_arguments, {:decoded_term_limit_exceeded, :bytes, integer}}}"

    assert ExternalTerm.shape({:exit, {:timeout, {GenServer, :call, [self(), :ping, 5_000]}}}) ==
             "{:exit, {:timeout, {GenServer, :call, list(3)}}}"

    assert ExternalTerm.shape(%RuntimeError{message: "boom"}) ==
             "%RuntimeError{message: binary(4)}"

    assert ExternalTerm.shape(%Mint.TransportError{reason: :closed}) ==
             "%Mint.TransportError{reason: :closed}"

    failure = CallFailure.new!(outcome: :unknown, message: "boom", tool: "t")
    assert "%Arbor.Contracts.Tool.CallFailure{" <> fields = ExternalTerm.shape(failure)

    # Field order is the VM's own.
    assert fields |> String.trim_trailing("}") |> String.split(", ") |> Enum.sort() ==
             ["idempotency: nil", "message: binary(4)", "outcome: :unknown", "tool: binary(1)"]

    assert ExternalTerm.shape({{{{{{{:too, :deep}}}}}}}) == "{{{{{{tuple(2)}}}}}}"
    assert ExternalTerm.shape([1 | 2]) == "improper_list(1)"
    assert ExternalTerm.shape(<<1::size(3)>>) == "bitstring(3)"
  end
end
