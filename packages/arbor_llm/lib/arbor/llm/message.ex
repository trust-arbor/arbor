defmodule Arbor.LLM.Message do
  @moduledoc """
  A role, content, and metadata value in an LLM conversation.

  `new/2,3` stores the supplied values without validating them. The documented
  roles are `:system`, `:developer`, `:user`, `:assistant`, and `:tool`.
  Content is a string or a list of `Arbor.LLM.ContentPart` maps. The struct
  defaults to a user message with empty text and empty metadata.

  `text/1` joins only text parts. It normalizes the content first, which can
  read local attachment paths as described by `Arbor.LLM.ContentPart`.
  """

  alias Arbor.LLM.ContentPart

  @type role :: :system | :developer | :user | :assistant | :tool

  @type t :: %__MODULE__{
          role: role(),
          content: String.t() | [ContentPart.part()],
          metadata: map()
        }

  defstruct role: :user, content: "", metadata: %{}

  @doc "Creates a message by storing the given role, content, and metadata."
  @spec new(role(), String.t() | [ContentPart.part()], map()) :: t()
  def new(role, content, metadata \\ %{}) do
    %__MODULE__{role: role, content: content, metadata: metadata}
  end

  @doc "Returns the concatenated text parts of a message's content."
  @spec text(t()) :: String.t()
  def text(%__MODULE__{content: content}) do
    ContentPart.text_content(content)
  end
end
