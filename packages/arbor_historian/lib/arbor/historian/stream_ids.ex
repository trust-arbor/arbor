defmodule Arbor.Historian.StreamIds do
  @moduledoc """
  Helper functions for building stream IDs.

  Streams are named using a prefix:id pattern for consistent querying.
  """

  @doc "Build a stream ID for an agent."
  @spec for_agent(String.t()) :: String.t()
  def for_agent(agent_id), do: "agent:#{agent_id}"

  @doc "Build a stream ID for a category."
  @spec for_category(atom()) :: String.t()
  def for_category(category), do: "category:#{category}"

  @doc "Build a stream ID for a session."
  @spec for_session(String.t()) :: String.t()
  def for_session(session_id), do: "session:#{session_id}"

  @doc "Build a stream ID for a correlation chain."
  @spec for_correlation(String.t()) :: String.t()
  def for_correlation(correlation_id), do: "correlation:#{correlation_id}"

  @doc """
  Whether a stream belongs to one of the reserved security audit families.

  `SecurityInvocationSink` and `AuthorityAuditPuller` are the only writers of
  these streams. The generic append and delete paths both refuse them, and both
  ask here, so the two cannot come to protect different streams.
  """
  @spec audit_stream?(term()) :: boolean()
  def audit_stream?("security:authority_mutation:" <> _), do: true
  def audit_stream?("security:invocation:" <> _), do: true
  def audit_stream?(_stream_id), do: false
end
