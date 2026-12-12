defmodule Arbor.LLM.RequestTimeoutError do
  @moduledoc """
  Typed failure for a request or stream that exceeds its deadline.

  `exception/1` stores the caller's `:timeout_ms`, which defaults to `nil`.
  Its message defaults to `"Request timed out"`; an integer timeout is
  appended as `(timeout_ms=N)`, including when the caller supplies a message.
  Constructing the exception does not run a request or enforce a deadline.
  """

  defexception [:message, :timeout_ms]

  @type t :: %__MODULE__{
          message: String.t(),
          timeout_ms: integer() | nil
        }

  @doc "Builds the typed deadline error from an optional message and timeout."
  @spec exception(keyword()) :: t()
  def exception(opts) do
    timeout_ms = Keyword.get(opts, :timeout_ms)

    message =
      Keyword.get(opts, :message, "Request timed out")
      |> maybe_append_timeout(timeout_ms)

    %__MODULE__{message: message, timeout_ms: timeout_ms}
  end

  defp maybe_append_timeout(message, timeout_ms) when is_integer(timeout_ms),
    do: "#{message} (timeout_ms=#{timeout_ms})"

  defp maybe_append_timeout(message, _), do: message
end
