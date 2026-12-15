defmodule Arbor.LLM.OpenCodeZen.ProbeAuthorization do
  @moduledoc """
  Host-authorized, owner-bound access to temporary OpenCode Zen probe models.

  The host decides whether the calling process may open a session and supplies
  its lifetime. Handles are opaque and are valid only for that process. Neither
  authorization evidence nor probe handles are durable credentials. The host
  rechecks its pinned identity and grant before each model dispatch. A failed
  check drops the session before another provider request is sent.
  """

  alias Arbor.LLM.OpenCodeZen.ProbeSessions

  @spec open([String.t()], term()) :: {:ok, String.t()} | {:error, term()}
  def open(candidate_ids, evidence), do: ProbeSessions.open(candidate_ids, evidence)

  @spec bind_heartbeat(String.t(), String.t(), pid()) :: :ok | {:error, term()}
  def bind_heartbeat(handle, agent_id, service_pid),
    do: ProbeSessions.bind_heartbeat(handle, agent_id, service_pid)

  @spec unbind_heartbeat(String.t(), String.t()) :: :ok | {:error, term()}
  def unbind_heartbeat(handle, agent_id), do: ProbeSessions.unbind_heartbeat(handle, agent_id)

  @doc "Mark a bound heartbeat service ready only after its host setup succeeds."
  @spec activate_heartbeat(String.t(), String.t()) :: :ok | {:error, term()}
  def activate_heartbeat(handle, agent_id),
    do: ProbeSessions.activate_heartbeat(handle, agent_id)

  @doc "Service-only readiness check; a mailbox notification alone grants nothing."
  @spec heartbeat_ready?(String.t()) :: :ready | :pending | {:error, term()}
  def heartbeat_ready?(agent_id), do: ProbeSessions.heartbeat_ready?(agent_id)

  @spec delegate_worker(String.t(), pid()) :: :ok | {:error, term()}
  def delegate_worker(agent_id, worker_pid),
    do: ProbeSessions.delegate_worker(agent_id, worker_pid)

  @doc "Run an authorized probe heartbeat with ordinary model admission disabled."
  @spec with_required_scope((-> term())) :: term()
  def with_required_scope(fun), do: ProbeSessions.with_required_scope(fun)

  @spec close(String.t()) :: :ok | {:error, term()}
  def close(handle), do: ProbeSessions.close(handle)

  @doc "Check that this caller still owns a live session, without exposing its contents."
  @spec validate(String.t()) :: :ok | {:error, term()}
  def validate(handle), do: ProbeSessions.validate(handle)
end
