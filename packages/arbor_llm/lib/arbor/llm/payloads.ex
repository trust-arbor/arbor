defmodule Arbor.LLM.Payloads do
  @moduledoc """
  Bounded decoding and validation of complete external model payloads.

  Use `validate/2` for decoded terms and `decode_json/2` for complete JSON,
  including JSON inside tool-call arguments. `decode_json_numbers/3` also
  retains selected original number lexemes for exact range checks.
  `decode_embeddings/2` verifies batch input associations before returning vectors.

  Limit options are positive integers in a keyword list. Each option may narrow
  its existing ceiling; larger values are capped at that ceiling:

  | Option | Default and ceiling |
  | --- | ---: |
  | `:max_bytes` | 16,777,216 |
  | `:max_nodes` | 100,000 |
  | `:max_depth` | 32 |
  | `:max_map_keys` | 10,000 |
  | `:max_list_items` | 100,000 |
  | `:max_string_bytes` | 16,777,216 |
  | `:max_number_bytes` | 128 |

  These pure operations retain the caller's limits and return validation errors
  as `{:error, reason}`. They perform no inference, network requests or file I/O.

      iex> Arbor.LLM.Payloads.decode_json(~s({"answer":"ok"}), max_bytes: 64)
      {:ok, %{"answer" => "ok"}}
  """

  alias Arbor.LLM.{Boundary, ResponseBudget}

  @doc "Validate a decoded term against the supplied structural and size limits."
  @spec validate(term(), keyword()) :: :ok | {:error, term()}
  defdelegate validate(term, limits), to: ResponseBudget

  @doc "Decode complete JSON after bounding its source, decoded value and nested tool arguments."
  @spec decode_json(term(), keyword()) :: {:ok, term()} | {:error, term()}
  defdelegate decode_json(body, limits), to: ResponseBudget

  @doc """
  Decode complete JSON and retain original numeric lexemes for the requested keys.

  Returns `{:ok, decoded, lexemes}`. Every requested key must have a numeric
  lexeme. The list may contain at most 64 keys, each at most 256 bytes.
  """
  @spec decode_json_numbers(term(), keyword(), [String.t()]) ::
          {:ok, term(), %{String.t() => String.t()}} | {:error, term()}
  defdelegate decode_json_numbers(body, limits, keys), to: ResponseBudget

  @doc """
  Check whether a retained decimal lexeme satisfies the exact unit-interval rule.

  Use a lexeme from `decode_json_numbers/3`. Values above one are rejected even
  when float conversion would round them to one. Negative tokens, including
  negative zero, are rejected.
  """
  @spec unit_number?(term()) :: boolean()
  defdelegate unit_number?(lexeme), to: ResponseBudget, as: :exact_unit_number?

  @doc "Accept signed 64-bit integers and finite floats."
  @spec finite_number?(term()) :: boolean()
  defdelegate finite_number?(value), to: ResponseBudget

  @doc """
  Validate an OpenAI-compatible embedding response for the expected input count.

  Returns `{:ok, vectors, usage}`. Entries must carry consecutive input indices
  in submitted order; duplicates, reordering and incomplete associations fail.
  Existing vector, usage and payload limits apply before vectors are returned.
  """
  @spec decode_embeddings(term(), pos_integer()) ::
          {:ok, [[number()]], map()} | {:error, term()}
  defdelegate decode_embeddings(body, expected_count), to: Boundary, as: :embedding_response
end
