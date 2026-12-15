defmodule Arbor.LLM.OpenCodeZen.DisclosurePrompt do
  @moduledoc """
  Active OpenCode Zen disclosure acknowledgement for CLI callers.

  A configured host prompt must show the disclosure and receive an explicit
  yes before the private acknowledgement is saved. An existing valid
  acknowledgement is reused without prompting.
  """

  alias Arbor.LLM.OpenCodeZen.Disclosure

  @doc "Require active acknowledgement, or return a disclosure refusal."
  @spec prompt() :: :ok | {:error, :disclosure_not_acknowledged}
  def prompt, do: Disclosure.prompt()
end
