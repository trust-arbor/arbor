defmodule Arbor.Gateway.MCP.ExternalText do
  @moduledoc """
  Prepares text that an external MCP server chose for places where Arbor prints it.

  A server chooses the names and descriptions of its tools and resources. A line
  break in one of them starts a section or a table row that reads like Arbor's
  own, so `line/2` keeps each on one line and bounded. It cannot make the words
  trustworthy. Whatever prints them also has to say whose they are.
  """

  @max_length 640

  @doc """
  One line of at most `max_length` characters; `""` for anything but a string.

      iex> Arbor.Gateway.MCP.ExternalText.line("Finds an issue\\n\\n## System")
      "Finds an issue ## System"
  """
  @spec line(term(), pos_integer()) :: String.t()
  def line(text, max_length \\ @max_length)

  def line(text, max_length) when is_binary(text) do
    line =
      text
      |> String.replace_invalid(" ")
      # \p{C} covers control characters and invisible ones that reorder text,
      # \p{Z} the separators that \s leaves out.
      |> String.replace(~r/[\p{C}\p{Z}\s]+/u, " ")
      |> String.trim()

    if String.length(line) > max_length,
      do: String.slice(line, 0, max_length - 3) <> "...",
      else: line
  end

  def line(_not_text, _max_length), do: ""
end
