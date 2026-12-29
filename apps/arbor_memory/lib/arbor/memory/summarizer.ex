defmodule Arbor.Memory.Summarizer do
  @moduledoc """
  Summarize supplied text using explicit options and the configured AI provider.

  Analysis and model-routing helpers remain internal.
  """

  @type complexity :: :simple | :moderate | :complex | :highly_complex

  @type summarize_result :: %{
          summary: String.t(),
          complexity: complexity(),
          model_used: String.t()
        }

  @type summarize_opts :: [
          max_length: pos_integer(),
          focus: :facts | :narrative | :technical,
          model_preference: String.t(),
          algorithm: :prose | :incremental_bullets,
          content_owner: String.t()
        ]

  # Complexity thresholds

  @doc """
  Summarize text using LLM-based summarization.

  Uses the configured host AI provider when available. Provider errors and
  unavailability return the existing extractive summary with `model_used:
  "fallback"`.

  Normal returns are `{:ok, %{summary: text, complexity: level, model_used: model}}`.
  A returned provider error, unsupported response or unavailable provider uses
  the extractive fallback. Exceptions raised by the provider still propagate.

  ## Options

  - `:max_length` - Target summary length in tokens (default: 200)
  - `:focus` - What to prioritize (:facts, :narrative, :technical)
  - `:model_preference` - Specific model to use (overrides auto-selection)
  - `:algorithm` - Summarization algorithm (`:prose` or `:incremental_bullets`, default: `:prose`)
  - `:content_owner` - Agent whose text it is. A refused model call is recorded under this
    name; it gives the model none of the agent's rights

  ## Examples

      {:ok, result} = Summarizer.summarize(text, [])
      {:ok, result} = Summarizer.summarize(text, algorithm: :incremental_bullets)
  """
  @spec summarize(String.t(), summarize_opts()) ::
          {:ok, summarize_result()}
  defdelegate summarize(text, opts), to: Arbor.Memory.Summarizer.Core
end
