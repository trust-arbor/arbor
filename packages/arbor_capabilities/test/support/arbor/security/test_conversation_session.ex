defmodule Arbor.Security.TestConversationSession do
  @moduledoc """
  Test-only fixture for an exact-target conversation session proof.

  This module compiles and is Boundary-exported only in test builds.
  """

  alias Arbor.Security.SessionToken

  @spec issue(String.t(), String.t()) :: {:ok, binary()} | {:error, term()}
  def issue(principal, target), do: SessionToken.generate_conversation_fixture(principal, target)
end
