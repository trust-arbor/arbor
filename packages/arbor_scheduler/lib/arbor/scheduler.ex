defmodule Arbor.Scheduler do
  @moduledoc """
  Durable owner-bound scheduling through an explicit host execution contract.

  One-shot pipeline jobs require reviewed file attestations. Owner-bound
  routines bind signed requests to a compiled literal catalogue, live authority
  and the current attempt. An unprovisioned identity remains dormant; this
  library never grants itself capabilities.

  Use this facade for identity status/activation, routine requests and scheduled
  job operations. `Arbor.Scheduler.Attestations` owns public manifest/file
  validation; `Arbor.Scheduler.Contracts.Execution` describes the host's two
  callbacks. The two exported Oban workers retain their persisted names.

  Configure a complete `:host_spec` before compiling and an explicit runtime
  `:orchestrator_module` implementing both callbacks before either startup
  profile runs. The host also supplies the Repo, Oban settings, file roots,
  routine paths and log directory. Runtime writes do not replace compiled data.
  See the package README for the public exports and startup/lifecycle contract.
  """

  use Boundary,
    top_level?: true,
    deps: [
      Arbor.Custody,
      Arbor.Common.SafePath,
      Arbor.Contracts.Security,
      Arbor.Security,
      Arbor.Trust,
      Ecto,
      Ecto.Adapters.SQL,
      Oban,
      Jason,
      Logger,
      {Mix, :compile}
    ],
    exports: [
      Attestations,
      CapsFile.Attestation,
      Workers.PipelineRunner,
      Workers.OwnedRoutineRunner,
      Contracts.Execution
    ]

  alias Arbor.Scheduler.{Config, Identity, Runtime}
  alias Arbor.Scheduler.Cores.RoutineCore
  alias Arbor.Scheduler.Workers.PipelineRunner

  @activation_poll_ms 50

  @doc """
  Checks sampled code, compiled policy and startup-profile compatibility.

  The returned live journal PID identifies that application instance for a
  paired host-startup check. It confers no authority and does not promise
  continuous compatibility or prevent an operator stopping the application.
  """
  @spec validate_running() ::
          {:ok, pid()}
          | {:error,
             :scheduler_runtime_contract_mismatch | :scheduler_runtime_contract_unavailable}
  defdelegate validate_running(), to: Arbor.Scheduler.Startup

  @doc """
  Scheduler identity and execution status: `state` (`:ready`, `:dormant`,
  `:pending` or `:unavailable`), the scheduler `principal_id`, the
  operator-provisioned capabilities it still lacks, and whether Oban is
  `:active` or in `:standby`.
  """
  @spec identity_status() :: map()
  def identity_status do
    Identity.status() |> Map.put(:oban, Runtime.oban_mode())
  end

  @doc """
  Re-checks a dormant scheduler identity after an operator granted its
  capabilities and waits for Oban to leave standby. Opens no authority and
  starts no work unless every required capability is held.
  """
  @spec activate(timeout()) :: {:ok, map()} | {:error, term()}
  def activate(timeout \\ 10_000) do
    deadline = System.monotonic_time(:millisecond) + timeout

    case Identity.retry_bootstrap() do
      :ok -> await_oban_active(deadline)
      {:error, reason} -> {:error, reason}
    end
  end

  defp await_oban_active(deadline) do
    cond do
      Runtime.oban_mode() == :active ->
        {:ok, identity_status()}

      System.monotonic_time(:millisecond) >= deadline ->
        {:error, {:oban_not_active, Runtime.oban_mode()}}

      true ->
        Process.sleep(@activation_poll_ms)
        await_oban_active(deadline)
    end
  end

  @doc "Canonical bytes for a closed owner-bound enqueue/list/cancel request. No authorization is conferred."
  def routine_request_payload(:enqueue, value),
    do: RoutineCore.payload(:enqueue, value, Config.routine_ids())

  def routine_request_payload(operation, value), do: RoutineCore.payload(operation, value)

  @doc "Prepare an exact routine intent from the current catalog and held caps; the result still requires the owner's signature."
  defdelegate prepare_routine_intent(principal, routine, scheduled_at, request_id),
    to: Arbor.Scheduler.OwnedRoutines,
    as: :prepare

  @doc "Enqueue one exact owner-signed routine. Caller-supplied ownership fields are not accepted."
  defdelegate enqueue_routine(intent, proof), to: Arbor.Scheduler.OwnedRoutines, as: :enqueue

  @doc "List bounded, signature-verified projections belonging to the freshly authenticated caller."
  defdelegate list_owned_routines(filters, proof), to: Arbor.Scheduler.OwnedRoutines, as: :list

  @doc "Cancel the authenticated owner's exact stored job. Previously admitted effects are not rolled back."
  defdelegate cancel_owned_routine(id, proof), to: Arbor.Scheduler.OwnedRoutines, as: :cancel

  @doc false
  defdelegate authorize_routine_effect(token, effect), to: Arbor.Scheduler.RunLease

  @doc false
  defdelegate routine_effect_requirement(principal),
    to: Arbor.Scheduler.RunLease,
    as: :routine_requirement

  @doc """
  Build the Oban changeset for a pipeline job WITHOUT inserting it.

  Useful in tests (no Repo needed to verify shape) and for callers that
  want to inspect or batch-insert. Most application code should call
  `enqueue_pipeline/3` instead.
  """
  @spec build_pipeline_job(String.t(), map(), keyword()) :: Ecto.Changeset.t()
  def build_pipeline_job(pipeline_path, args \\ %{}, opts \\ []) do
    PipelineRunner.new(
      %{"pipeline_path" => pipeline_path, "args" => args},
      opts
    )
  end

  @doc """
  Enqueue a pipeline to run on the next available worker (no delay).

  ## Parameters

    * `pipeline_path` — path to a DOT file under the configured
      pipelines root (or absolute). Resolution happens in the worker.
    * `args` — JSON-clean map that must exactly match the signed version 2
      attestation. The worker executes the attested copy, never this job copy.
    * `opts` — passed to `Oban.insert/1`:
      * `:queue` — default `:default`
      * `:max_attempts` — default `3` per the worker definition
      * `:unique` — Oban uniqueness keys (see Oban docs)
      * `:schedule_in` / `:scheduled_at` — defer execution
  """
  @spec enqueue_pipeline(String.t(), map(), keyword()) ::
          {:ok, Oban.Job.t()} | {:error, term()}
  def enqueue_pipeline(pipeline_path, args \\ %{}, opts \\ []) do
    pipeline_path
    |> build_pipeline_job(args, opts)
    |> Oban.insert()
  end

  @doc """
  Schedule a pipeline to run after a delay (in seconds).
  """
  @spec schedule_pipeline_in(String.t(), pos_integer(), map(), keyword()) ::
          {:ok, Oban.Job.t()} | {:error, term()}
  def schedule_pipeline_in(pipeline_path, delay_seconds, args \\ %{}, opts \\ [])
      when is_integer(delay_seconds) and delay_seconds > 0 do
    enqueue_pipeline(pipeline_path, args, Keyword.put(opts, :schedule_in, delay_seconds))
  end

  @doc """
  Schedule a pipeline to run at an absolute UTC time.
  """
  @spec schedule_pipeline_at(String.t(), DateTime.t(), map(), keyword()) ::
          {:ok, Oban.Job.t()} | {:error, term()}
  def schedule_pipeline_at(pipeline_path, %DateTime{} = at, args \\ %{}, opts \\ []) do
    enqueue_pipeline(pipeline_path, args, Keyword.put(opts, :scheduled_at, at))
  end
end
