defmodule Arbor.Orchestrator.CodingChangePipelineTest do
  alias Arbor.Actions.Catalog, as: ActionCatalog

  alias Arbor.Actions.Host.Review, as: HostReview

  @moduledoc """
  Structural + deterministic execution tests for coding-change-v1.dot.

  Execution uses a fake ActionsExecutor; no real shell, network, ACP, or LLM.
  """
  use ExUnit.Case, async: false

  alias Arbor.Contracts.Persistence.Record, as: PersistenceRecord
  alias Arbor.Contracts.Coding.{Plan, WorkPacket}
  alias Arbor.Orchestrator.{Engine, PipelineStatus, RunJournal}
  alias Arbor.Orchestrator.CodingPlan.{BudgetPolicy, Compiler}
  alias Arbor.Orchestrator.Engine.Checkpoint
  alias Arbor.Orchestrator.RunLifecycle.Record

  @moduletag :fast
  @moduletag :coding_change_pipeline

  @pipeline_path "apps/arbor_orchestrator/priv/pipelines/coding-change-v1.dot"
  @fixture_run_deadline_unix_ms 4_102_444_800_000

  defmodule CrashHoldStore do
    @moduledoc false
    use GenServer

    def child_spec(opts) do
      %{id: Keyword.fetch!(opts, :name), start: {__MODULE__, :start_link, [opts]}}
    end

    def durability_class(_opts), do: :process_lifetime

    def start_link(opts) do
      name = Keyword.fetch!(opts, :name)

      GenServer.start_link(
        __MODULE__,
        %{
          hold_on: Keyword.fetch!(opts, :hold_on),
          hold_node: Keyword.fetch!(opts, :hold_node),
          parent: Keyword.fetch!(opts, :parent),
          held_from: nil,
          hold_fired?: false,
          data: %{}
        },
        name: name
      )
    end

    def put(key, value, opts) do
      GenServer.call(Keyword.fetch!(opts, :name), {:put, key, value}, :infinity)
    end

    def get(key, opts), do: GenServer.call(Keyword.fetch!(opts, :name), {:get, key})
    def list(opts), do: GenServer.call(Keyword.fetch!(opts, :name), :list)
    def delete(key, opts), do: GenServer.call(Keyword.fetch!(opts, :name), {:delete, key})
    def release(name), do: GenServer.call(name, :release, 5_000)

    @impl true
    def init(state), do: {:ok, state}

    @impl true
    def handle_call({:put, key, value}, from, state) do
      data = Map.put(state.data, key, value)

      if not state.hold_fired? and transition?(state.hold_on, state.hold_node, value) do
        lifecycle = lifecycle_data(value)

        send(
          state.parent,
          {:coding_change_store_held, state.hold_on,
           %{
             completed_nodes: List.wrap(lifecycle["completed_nodes"]),
             effect: lifecycle["current_effect"]
           }}
        )

        {:noreply, %{state | data: data, hold_fired?: true, held_from: from}}
      else
        {:reply, :ok, %{state | data: data}}
      end
    end

    def handle_call({:get, key}, _from, state) do
      case Map.fetch(state.data, key) do
        {:ok, value} -> {:reply, {:ok, value}, state}
        :error -> {:reply, {:error, :not_found}, state}
      end
    end

    def handle_call(:list, _from, state), do: {:reply, {:ok, Map.keys(state.data)}, state}

    def handle_call({:delete, key}, _from, state) do
      {:reply, :ok, %{state | data: Map.delete(state.data, key)}}
    end

    def handle_call(:release, _from, %{held_from: nil} = state), do: {:reply, :ok, state}

    def handle_call(:release, _from, %{held_from: from} = state) do
      GenServer.reply(from, :ok)
      {:reply, :ok, %{state | held_from: nil}}
    end

    defp transition?(:checkpointed_node, hold_node, value) do
      hold_node in List.wrap(lifecycle_data(value)["completed_nodes"])
    end

    defp transition?(:completed_progress, hold_node, value) do
      lifecycle = lifecycle_data(value)
      effect = lifecycle["current_effect"]
      completed = List.wrap(lifecycle["completed_nodes"])

      is_map(effect) and effect["status"] == "completed" and
        effect["node_id"] == hold_node and hold_node in completed
    end

    defp transition?(_hold_on, _hold_node, _value), do: false

    defp lifecycle_data(%PersistenceRecord{data: data}) when is_map(data), do: data
    defp lifecycle_data(%{data: data}) when is_map(data), do: data
    defp lifecycle_data(data) when is_map(data), do: data
    defp lifecycle_data(_value), do: %{}
  end

  @exec_actions ~w(
    coding_workspace_acquire
    coding_candidate_materialize
    coding_dependency_baseline_check
    coding_workspace_ensure_active
    coding_workspace_inspect
    coding_workspace_release
    coding_workspace_committed_change
    coding_workspace_recovery_summary
    coding_design_envelope_parse
    coding_design_artifact_capture
    coding_design_checkpoint_open
    coding_design_checkpoint_await
    coding_design_artifact_load
    coding_design_council_review
    acp_start_session
    acp_send_message
    acp_session_status
    acp_close_session
    coding_reviewed_validation
    coding_worker_terminal_parse
    coding_reviewed_commit
    git_pr
    council_review_change
  )

  # ---------------------------------------------------------------------------
  # Fake ActionsExecutor: scripted terminal-path fixtures
  # ---------------------------------------------------------------------------

  defmodule FakeActionsExecutor do
    alias Arbor.Actions.Host.CrossApp, as: HostCrossApp
    alias Arbor.Actions.Host.Review, as: HostReview

    @moduledoc false

    def execute(name, args, _workdir, _opts) do
      state = Process.get(:coding_change_fake_state)

      if is_nil(state) do
        {:error, "fake executor state missing for #{name}"}
      else
        Agent.update(state, fn s ->
          %{s | calls: s.calls ++ [{name, stringify_keys(args)}]}
        end)

        scenario = Agent.get(state, & &1.scenario)
        counters = Agent.get(state, & &1.counters)

        case dispatch(name, args, scenario, counters, state) do
          {:ok, result} when is_map(result) ->
            {:ok, Jason.encode!(result)}

          other ->
            other
        end
      end
    end

    defp dispatch(name, args, scenario, counters, state) do
      case name do
        "coding_workspace_acquire" ->
          case scenario do
            :acquire_failed ->
              {:error, "acquire rejected"}

            _ ->
              {:ok,
               %{
                 workspace_id: "ws_fixture_1",
                 repo_path:
                   Map.get(args, "repo_path") || Map.get(args, :repo_path) || "/tmp/repo",
                 worktree_path: "/tmp/ws_fixture_1",
                 branch:
                   Map.get(args, "branch_name") || Map.get(args, :branch_name) ||
                     "arbor/coding-agent/fixture",
                 base_commit: "basecommit0001",
                 ownership: "owned",
                 active: true
               }}
          end

        "coding_dependency_baseline_check" ->
          case scenario do
            :dependency_baseline_mismatch ->
              {:error, "dependency baseline mismatch"}

            _ ->
              {:ok, %{matched: true}}
          end

        "acp_start_session" ->
          n = Map.get(counters, :start, 0)
          Agent.update(state, fn s -> %{s | counters: Map.put(s.counters, :start, n + 1)} end)

          case scenario do
            :worker_open_failed ->
              {:error, "worker open failed"}

            :recovery_reopen_failed when n == 1 ->
              {:error, "recovery reopen failed"}

            # Initial explicit resume: fake the StartSession FS_NOT_FOUND envelope
            # at the action boundary. With fallback, return the post-retry success
            # shape (continuity=fresh_recovery + replacement provider id). Without
            # fallback, surface the wire error so open_worker terminalizes.
            scenario
            when scenario in [
                   :initial_resume_fs_not_found_recovery,
                   :initial_resume_fs_not_found_no_fallback
                 ] and n == 0 ->
              initial_resume_start_response(scenario, args)

            _ ->
              replacement? = n > 0

              worker_id =
                if replacement?, do: "acp_worker_fixture_2", else: "acp_worker_fixture_1"

              session_id =
                cond do
                  scenario in [:recovery_status_failed_without_id, :recovery_status_empty_no_id] and
                      not replacement? ->
                    ""

                  replacement? ->
                    "sess_2"

                  true ->
                    "sess_1"
                end

              continuity =
                cond do
                  not replacement? -> "new"
                  scenario == :recovery_fresh_success -> "fresh_recovery"
                  scenario == :recovery_continuity_new -> "new"
                  scenario == :recovery_continuity_unknown -> "unknown"
                  true -> "resumed"
                end

              {:ok,
               %{
                 worker_session_id: worker_id,
                 session_id: session_id,
                 provider: Map.get(args, "provider") || Map.get(args, :provider) || "codex",
                 model: "default",
                 status: "ready",
                 continuity: continuity,
                 pooled:
                   (Map.get(args, "use_pool") || Map.get(args, :use_pool) || false) in [
                     true,
                     "true"
                   ]
               }}
          end

        "acp_send_message" ->
          worker_response(scenario, counters, state, args)

        "coding_design_envelope_parse" ->
          Arbor.Actions.Coding.DesignCheckpoint.Parse.run(args, %{})

        "coding_design_artifact_capture" ->
          design_artifact_capture_response(args, state)

        "coding_design_checkpoint_open" ->
          design_checkpoint_open_response(args)

        "coding_design_checkpoint_await" ->
          design_checkpoint_await_response(scenario, args)

        "coding_design_artifact_load" ->
          design_artifact_load_response(args, state)

        "coding_design_council_review" ->
          design_council_review_response(scenario, args)

        "acp_session_status" ->
          n = Map.get(counters, :status, 0)
          Agent.update(state, fn s -> %{s | counters: Map.put(s.counters, :status, n + 1)} end)

          case scenario do
            scenario
            when scenario in [
                   :recovery_status_failure_with_id,
                   :recovery_status_failed_without_id
                 ] ->
              {:error, "session status unavailable"}

            scenario
            when scenario in [:recovery_status_empty_preserves_id, :recovery_status_empty_no_id] ->
              {:ok, %{session_id: ""}}

            _ ->
              {:ok, %{session_id: "status_sess_1"}}
          end

        "coding_workspace_recovery_summary" ->
          n = Map.get(counters, :recovery_summary, 0)

          Agent.update(state, fn s ->
            %{s | counters: Map.put(s.counters, :recovery_summary, n + 1)}
          end)

          pending = Map.get(args, "pending_prompt") || Map.get(args, :pending_prompt) || ""
          {:ok, %{workspace_id: "ws_fixture_1", recovery_prompt: "RECOVERY SUMMARY\n" <> pending}}

        "coding_workspace_inspect" ->
          inspect_response(scenario, counters, state, args)

        "coding_workspace_ensure_active" ->
          inspect_response(scenario, counters, state, args)

        "mix_compile" ->
          validate_response(scenario, counters, state)

        "coding_reviewed_validation" ->
          reviewed_validation_response(scenario, counters, state, args)

        "coding_worker_terminal_parse" ->
          worker_terminal_parse_response(scenario, counters, state, args)

        "coding_reviewed_commit" ->
          commit_response(scenario, counters, state, args)

        "coding_candidate_materialize" ->
          materialize_response(args, state)

        "coding_workspace_committed_change" ->
          committed_change_response(scenario, args)

        "council_review_change" ->
          review_response(scenario, counters, state, args)

        "git_pr" ->
          pr_response(scenario)

        "acp_close_session" ->
          case scenario do
            :close_failed ->
              {:error, "close session failed"}

            :descriptor_close_in_progress ->
              {:ok, %{worker_session_id: "acp_worker_fixture_1", status: "closing"}}

            :recovery_close_failed ->
              return_to_pool =
                (Map.get(args, "return_to_pool") || Map.get(args, :return_to_pool) || false) in [
                  true,
                  "true"
                ]

              if return_to_pool do
                {:ok, %{worker_session_id: "acp_worker_fixture_1", status: "closed"}}
              else
                {:error, "stale close failed"}
              end

            _ ->
              return_to_pool =
                (Map.get(args, "return_to_pool") || Map.get(args, :return_to_pool) || false) in [
                  true,
                  "true"
                ]

              {:ok,
               %{
                 worker_session_id: "acp_worker_fixture_1",
                 status: if(return_to_pool, do: "returned_to_pool", else: "closed")
               }}
          end

        "coding_workspace_release" ->
          mode = Map.get(args, "mode") || Map.get(args, :mode) || "retain"

          result = %{
            workspace_id: "ws_fixture_1",
            status: if(mode == "retain", do: "retained", else: "removed"),
            mode: mode,
            active: false
          }

          result =
            if mode == "retain" do
              Map.put(result, :expires_at, "2026-07-12T12:00:00Z")
            else
              result
            end

          {:ok, result}

        other ->
          {:error, "unexpected action in fixture: #{other}"}
      end
    end

    # Resume-against-new-worktree error shape. Used only when the fixture
    # deliberately surfaces the failure without StartSession fallback.
    @fs_not_found_wire_error %{
      "code" => -32_603,
      "data" => %{
        "code" => "FS_NOT_FOUND",
        "detail" => "No such file or directory (os error 2)"
      },
      "message" => "Path not found."
    }

    @provider_account_exhausted_reason "ACP provider account credits exhausted or monthly spending limit reached (HTTP 403)"

    defp initial_resume_start_response(scenario, args) do
      session_id = Map.get(args, "session_id") || Map.get(args, :session_id)
      fallback = Map.get(args, "fallback_to_fresh_on_resume_unavailable")
      fallback = fallback || Map.get(args, :fallback_to_fresh_on_resume_unavailable)
      resume? = is_binary(session_id) and session_id != ""
      fallback? = fallback in [true, "true"]

      cond do
        # Mirrors StartSession after classify_resume_unavailability(FS_NOT_FOUND)
        # + one create_session retry: graph sees success, not the wire error.
        scenario == :initial_resume_fs_not_found_recovery and resume? and fallback? ->
          {:ok,
           %{
             worker_session_id: "acp_worker_fixture_fresh",
             session_id: "provider_sess_fresh_after_fs_not_found",
             provider: Map.get(args, "provider") || Map.get(args, :provider) || "codex",
             model: "default",
             status: "ready",
             continuity: "fresh_recovery",
             pooled:
               (Map.get(args, "use_pool") || Map.get(args, :use_pool) || false) in [
                 true,
                 "true"
               ]
           }}

        # Without the reviewed fallback flag the action fails closed at open_worker.
        resume? ->
          {:error, @fs_not_found_wire_error}

        true ->
          {:error, "initial resume fixture requires param.session_id"}
      end
    end

    defp worker_response(scenario, counters, state, args) do
      prompt = Map.get(args, "prompt") || Map.get(args, :prompt) || ""

      cond do
        String.contains?(prompt, "DESIGN PHASE ONLY") or
          String.contains?(prompt, "DESIGN REWORK PHASE ONLY") or
            String.contains?(prompt, "DESIGN ENVELOPE REPAIR ONLY") ->
          design_response(scenario, counters, state)

        String.contains?(prompt, "FORMAT REPAIR ONLY") ->
          format_repair_response(scenario, counters, state)

        true ->
          implement_response(scenario, counters, state)
      end
    end

    defp format_repair_response(scenario, counters, state) do
      n = Map.get(counters, :format_repair, 0)
      Agent.update(state, fn s -> %{s | counters: Map.put(s.counters, :format_repair, n + 1)} end)

      text =
        case scenario do
          :repeated_invalid_terminal ->
            "still not json"

          :invalid_terminal_then_valid_repair ->
            advisory_terminal("implemented", "format repaired")

          _ ->
            # Default format repair succeeds with advisory JSON only (no re-implement).
            advisory_terminal("implemented", "format repaired")
        end

      {:ok,
       %{
         text: text,
         stop_reason: "end_turn",
         session_id: "sess_1",
         delivery_status: "delivered"
       }}
    end

    defp advisory_terminal(status, summary)
         when status in ["implemented", "declined"] and is_binary(summary) do
      Jason.encode!(%{"status" => status, "summary" => summary})
    end

    defp design_response(scenario, counters, state) do
      n = Map.get(counters, :design, 0)
      Agent.update(state, fn s -> %{s | counters: Map.put(s.counters, :design, n + 1)} end)

      if scenario == :design_mutates_workspace or
           (scenario == :design_repair_mutates_workspace and n == 1) do
        Agent.update(state, fn s -> %{s | mutations: s.mutations + 1} end)
      end

      text =
        case {scenario, n} do
          {:malformed_design_output, _} ->
            "this is not a design checkpoint envelope"

          {:malformed_design_then_valid_repair, 0} ->
            "this is not a design checkpoint envelope"

          {:oversized_design_then_bounded_repair, 0} ->
            Jason.encode!(%{
              "design" => String.duplicate("x", HostReview.coding_design_max_bytes() + 1)
            })

          {:design_repair_mutates_workspace, 0} ->
            "this is not a design checkpoint envelope"

          {:protocol_repair_then_design_rework, n} when n in [0, 2] ->
            "this is not a design checkpoint envelope"

          _ ->
            attempt =
              case {scenario, n} do
                {:malformed_design_then_valid_repair, _} -> 1
                {:oversized_design_then_bounded_repair, _} -> 1
                {:design_repair_mutates_workspace, _} -> 1
                {:protocol_repair_then_design_rework, 1} -> 1
                {:protocol_repair_then_design_rework, 3} -> 2
                _ -> n + 1
              end

            design =
              "Fixture design attempt #{attempt}: update the owned module and run focused tests."

            # Worker supplies design only; Arbor owns and computes design_digest.
            envelope = Jason.encode!(%{"design" => design})

            if scenario == :design_streamed_duplicate_envelope do
              "I inspected the task and will now return the required payload." <>
                envelope <> envelope
            else
              envelope
            end
        end

      {:ok,
       %{
         delivery_status: "delivered",
         text: text,
         stop_reason: "end_turn",
         session_id: "sess_1",
         usage: %{}
       }}
    end

    defp design_checkpoint_open_response(args) do
      attempt = Map.get(args, "design_attempt") || Map.get(args, :design_attempt)
      run_deadline = Map.get(args, "run_deadline_unix_ms") || Map.get(args, :run_deadline_unix_ms)
      run_id = Map.get(args, "design_council_run_id") || Map.get(args, :design_council_run_id)

      {:ok,
       %{
         checkpoint_outcome: "pending",
         request_id: "irq_design_fixture_#{attempt}",
         operation_id: "op_design_fixture_#{attempt}",
         owner_deadline_unix_ms: run_deadline - 100,
         evidence: maybe_put_council_run_id(%{}, run_id),
         design_council_run_id: run_id
       }}
    end

    defp design_council_review_response(scenario, args) do
      if Map.has_key?(args, "design") or Map.has_key?(args, :design) do
        {:error, "worker-supplied design must not reach the council"}
      else
        attempt = Map.get(args, "design_attempt") || Map.get(args, :design_attempt)

        case {scenario, attempt} do
          {:design_council_failed, _} ->
            {:error, "design council unavailable"}

          {_scenario, attempt} ->
            {outcome, note} =
              case {scenario, attempt} do
                {:design_council_rework, 1} ->
                  {"rework", "Name the missing capability check."}

                _ ->
                  {"approve", ""}
              end

            {:ok,
             %{
               checkpoint_outcome: outcome,
               note: note,
               dispersion: %{
                 "approve" => if(outcome == "approve", do: 13, else: 10),
                 "reject" => if(outcome == "approve", do: 0, else: 3),
                 "abstain" => 0,
                 "error" => 0,
                 "responded" => 13
               },
               design_council_run_id: "council_run_fixture",
               evidence: %{"design_council_run_id" => "council_run_fixture"}
             }}
        end
      end
    end

    defp design_artifact_capture_response(args, state) do
      design = Map.get(args, "design") || Map.get(args, :design)
      design_digest = Map.get(args, "design_digest") || Map.get(args, :design_digest)
      task_id = Map.get(args, "task_id") || Map.get(args, :task_id)
      attempt = Map.get(args, "design_attempt") || Map.get(args, :design_attempt)

      descriptor = %{
        "path" => "/tmp/coding-design-attempt-#{attempt}.txt",
        "sha256" => String.replace_prefix(design_digest, "sha256:", ""),
        "byte_size" => byte_size(design),
        "schema_version" => 1,
        "task_id" => task_id,
        "design_attempt" => attempt
      }

      Agent.update(state, fn current ->
        %{
          current
          | design_artifacts: Map.put(current.design_artifacts, attempt, {descriptor, design})
        }
      end)

      {:ok,
       %{
         design_artifact: descriptor,
         design_digest: design_digest,
         byte_size: byte_size(design)
       }}
    end

    defp design_artifact_load_response(args, state) do
      attempt = Map.get(args, "design_attempt") || Map.get(args, :design_attempt)
      supplied = Map.get(args, "design_artifact") || Map.get(args, :design_artifact)

      case Agent.get(state, &Map.get(&1.design_artifacts, attempt)) do
        {^supplied, design} ->
          {:ok,
           %{
             design: design,
             design_digest: Map.get(args, "design_digest") || Map.get(args, :design_digest),
             design_artifact: supplied
           }}

        _other ->
          {:error, "design artifact unavailable"}
      end
    end

    defp design_checkpoint_await_response(scenario, args) do
      attempt = Map.get(args, "design_attempt") || Map.get(args, :design_attempt)
      request_id = Map.get(args, "request_id") || Map.get(args, :request_id)

      {outcome, note} =
        case {scenario, attempt} do
          {:design_rework_always, _attempt} ->
            {"rework", "Clarify the focused test coverage."}

          {:design_rework_twice_then_validation_rework, attempt} when attempt in [1, 2] ->
            {"rework", "Clarify the focused test coverage."}

          {scenario, 1}
          when scenario in [:design_rework_then_approved, :protocol_repair_then_design_rework] ->
            {"rework", "Clarify the focused test coverage."}

          {:design_denied, _} ->
            {"deny", "Do not proceed with this design."}

          {:design_timeout, _} ->
            {"timeout", ""}

          _ ->
            {"approve", ""}
        end

      run_id = Map.get(args, "design_council_run_id") || Map.get(args, :design_council_run_id)

      evidence =
        maybe_put_council_run_id(
          %{
            "approved" => outcome == "approve",
            "design_attempt" => attempt,
            "request_id" => request_id,
            "source" => "fixture-design-checkpoint"
          },
          run_id
        )

      {:ok,
       %{
         checkpoint_outcome: outcome,
         request_id: request_id,
         note: note,
         evidence: evidence,
         design_council_run_id: run_id
       }}
    end

    defp maybe_put_council_run_id(evidence, run_id)
         when is_binary(run_id) and run_id != "",
         do: Map.put(evidence, "design_council_run_id", run_id)

    defp maybe_put_council_run_id(evidence, _run_id), do: evidence

    defp implement_response(scenario, counters, state) do
      n = Map.get(counters, :implement, 0)
      Agent.update(state, fn s -> %{s | counters: Map.put(s.counters, :implement, n + 1)} end)

      case {scenario, n} do
        {:uncertain_send_recovery, 0} ->
          # Uncertain transport failure: the send may have executed on the
          # worker. The workspace mutated before the transport error surfaced,
          # so the owner-observed fingerprint changes even though implement
          # returns an error. Mutation timing is tracked explicitly in fake
          # state (not derived from send count) so a regression that overwrites
          # the logical-turn baseline would be observed as no_changes. The
          # recovered send (n=1) does not mutate further.
          Agent.update(state, fn s -> %{s | mutations: s.mutations + 1} end)
          {:error, "transport: send may have executed (uncertain)"}

        {scenario, 0}
        when scenario in [
               :recovery_resumed_success,
               :recovery_fresh_success,
               :recovery_status_failure_with_id,
               :recovery_status_failed_without_id,
               :recovery_status_empty_preserves_id,
               :recovery_status_empty_no_id,
               :recovery_close_failed,
               :recovery_reopen_failed,
               :recovery_provider_account_exhausted,
               :recovery_second_send_failed,
               :recovery_continuity_new,
               :recovery_continuity_unknown
             ] ->
          {:error, "initial send failed"}

        {:provider_account_exhausted, _} ->
          provider_account_exhausted_receipt()

        {:recovery_provider_account_exhausted, 1} ->
          provider_account_exhausted_receipt()

        {:recovery_second_send_failed, 1} ->
          {:error, "recovered send failed"}

        {:implement_hard_fail, _} ->
          {:error, "implement transport failed"}

        _ ->
          # Default implement turns emit exact advisory JSON so happy-path
          # fixtures do not burn the format-only protocol retry. Scenarios that
          # intentionally exercise invalid terminal text return raw prose.
          text =
            case {scenario, n} do
              {:narrative_changed, _} ->
                "I implemented the requested change across several files. Summary: done."

              {:repeated_invalid_terminal, _} ->
                "I implemented something but this is not protocol JSON."

              {:invalid_terminal_then_valid_repair, _} ->
                "not valid protocol json on first implement"

              {:narrative_no_changes, _} ->
                "I looked around and decided nothing needed changing."

              {:no_changes, _} ->
                advisory_terminal(
                  "declined",
                  "No workspace changes were necessary for this task."
                )

              {:validation_failed, 0} ->
                advisory_terminal(
                  "implemented",
                  "First pass attempted a fix; compile still broken."
                )

              {:validation_failed, _} ->
                advisory_terminal("implemented", "Second pass still leaves validation failing.")

              {:validation_hard_fail, _} ->
                advisory_terminal("implemented", "Implement complete; validation may crash.")

              {:review_requires_rework, _} ->
                advisory_terminal(
                  "implemented",
                  "Implemented a change that review will ask to rework."
                )

              {:rework_exhausted, 0} ->
                advisory_terminal("implemented", "Initial implementation.")

              {:rework_exhausted, _} ->
                advisory_terminal("implemented", "After rework attempt.")

              {:review_rejected, _} ->
                advisory_terminal("implemented", "Implemented path that review rejects.")

              {:review_failed, _} ->
                advisory_terminal("implemented", "Implemented path that review crashes.")

              {:committed_change_failed, _} ->
                advisory_terminal("implemented", "Implemented; materialization will fail.")

              {:commit_hard_fail, _} ->
                advisory_terminal("implemented", "Implemented; commit will fail.")

              {:commit_approval_denied, _} ->
                advisory_terminal("implemented", "Implemented; awaiting operator deny.")

              {:commit_approval_rework_success, 0} ->
                advisory_terminal("implemented", "First implement before operator rework.")

              {:commit_approval_rework_success, _} ->
                advisory_terminal("implemented", "After operator rework feedback applied.")

              {:commit_approval_rework_exhausted, 0} ->
                advisory_terminal(
                  "implemented",
                  "First implement before exhausted operator rework."
                )

              {:commit_approval_rework_exhausted, _} ->
                advisory_terminal(
                  "implemented",
                  "After operator rework attempt that exhausts budget."
                )

              {:validation_then_operator_rework_exhausted, 0} ->
                advisory_terminal(
                  "implemented",
                  "Broken first implement for validation then operator path."
                )

              {:validation_then_operator_rework_exhausted, _} ->
                advisory_terminal(
                  "implemented",
                  "After validation rework before operator exhaustion."
                )

              {:inspect_hard_fail, _} ->
                advisory_terminal("implemented", "Implement complete; inspect will fail.")

              {:narrative_validation_rework, 0} ->
                "Initial narrative implement before validation rework."

              {:narrative_validation_rework, _} ->
                "Narrative validation rework summary: fixed compile issues."

              {:narrative_review_rework, 0} ->
                "Initial narrative implement before review rework."

              {:narrative_review_rework, _} ->
                "Narrative review rework summary: addressed council feedback."

              {:rework_no_progress, 0} ->
                advisory_terminal("implemented", "First implement created a candidate.")

              {:rework_no_progress, _} ->
                advisory_terminal(
                  "implemented",
                  "Rework claimed progress but owner observes none."
                )

              {:rework_with_progress, 0} ->
                advisory_terminal("implemented", "First implement created a candidate.")

              {:rework_with_progress, _} ->
                advisory_terminal("implemented", "Rework actually changed the workspace.")

              {:max_tokens_stop, _} ->
                advisory_terminal("implemented", "Partial output truncated by token budget.")

              {:missing_stop_reason, _} ->
                advisory_terminal("implemented", "Provider omitted stop_reason.")

              {:missing_workspace, _} ->
                advisory_terminal(
                  "implemented",
                  "Implement claimed success but worktree is gone."
                )

              {:missing_workspace_before_send, _} ->
                advisory_terminal("implemented", "This send must never be reached.")

              {:close_failed, _} ->
                advisory_terminal("implemented", "Implement complete on close-failure path.")

              {:human_review_required, _} ->
                advisory_terminal("implemented", "Implement complete; human review required.")

              {:pr_failed, _} ->
                advisory_terminal("implemented", "Implement complete; PR will fail.")

              {:pr_created, _} ->
                advisory_terminal("implemented", "Implement complete; PR will succeed.")

              {:change_committed, _} ->
                advisory_terminal("implemented", "Implement complete; commit path.")

              {:self_commit_adopt, _} ->
                advisory_terminal("implemented", "Self-committed in the worktree.")

              {:validation_approval_rework, _} ->
                advisory_terminal("implemented", "Validation approval rework fixture.")

              {:validation_approval_denied, _} ->
                advisory_terminal("implemented", "Validation approval deny fixture.")

              {:validation_approval_unknown, _} ->
                advisory_terminal("implemented", "Validation approval unknown fixture.")

              _ ->
                advisory_terminal("implemented", "Default implement summary.")
            end

          response_session_id =
            cond do
              scenario == :initial_resume_fs_not_found_recovery ->
                # Keep the replacement provider conversation id from open_worker.
                "provider_sess_fresh_after_fs_not_found"

              scenario in [
                :recovery_resumed_success,
                :recovery_fresh_success,
                :recovery_status_failure_with_id,
                :recovery_status_failed_without_id,
                :recovery_status_empty_preserves_id,
                :recovery_status_empty_no_id,
                :recovery_close_failed,
                :recovery_reopen_failed,
                :recovery_second_send_failed,
                :recovery_continuity_new,
                :recovery_continuity_unknown,
                :uncertain_send_recovery
              ] and n > 0 ->
                "sess_2"

              true ->
                "sess_1"
            end

          stop_reason =
            case scenario do
              :max_tokens_stop -> "max_tokens"
              :missing_stop_reason -> ""
              _ -> "end_turn"
            end

          {:ok,
           %{
             delivery_status: "delivered",
             text: text,
             stop_reason: stop_reason,
             session_id: response_session_id,
             usage: %{}
           }}
      end
    end

    defp provider_account_exhausted_receipt do
      {:ok,
       %{
         delivery_status: "provider_account_exhausted",
         failure_reason: @provider_account_exhausted_reason,
         text: "",
         stop_reason: "",
         session_id: "",
         context_pressure: false,
         usage: %{}
       }}
    end

    defp inspect_response(scenario, _counters, state, args) do
      baseline =
        Map.get(args, "baseline_fingerprint") || Map.get(args, :baseline_fingerprint)

      post_turn? = is_binary(baseline) and baseline != ""

      include_committable_tree? =
        (Map.get(args, "include_committable_tree") ||
           Map.get(args, :include_committable_tree)) == true

      response =
        Agent.get_and_update(state, fn current ->
          inspect_index = Map.get(current.counters, :inspect, 0)
          sends = Map.get(current.counters, :implement, 0)

          if scenario == :inspect_hard_fail and post_turn? do
            {{:error, "inspect failed"},
             %{current | counters: Map.put(current.counters, :inspect, inspect_index + 1)}}
          else
            base = %{
              workspace_id: "ws_fixture_1",
              worktree_path: "/tmp/ws_fixture_1",
              branch: "arbor/coding-agent/fixture",
              base_commit: "basecommit0001",
              ownership: "owned",
              active: true,
              exists: true
            }

            fingerprint = fixture_fingerprint(scenario, sends, post_turn?, current.mutations)

            view =
              case scenario do
                scenario when scenario in [:no_changes, :narrative_no_changes] ->
                  Map.merge(base, %{
                    dirty: false,
                    head_commit: "basecommit0001",
                    changed_from_base: false,
                    fingerprint: fingerprint
                  })

                :missing_workspace when post_turn? ->
                  Map.merge(base, %{
                    exists: false,
                    dirty: false,
                    head_commit: nil,
                    changed_from_base: false,
                    fingerprint: fingerprint
                  })

                :missing_workspace_before_send when not post_turn? ->
                  Map.merge(base, %{
                    exists: false,
                    dirty: false,
                    head_commit: nil,
                    changed_from_base: false,
                    fingerprint: fingerprint
                  })

                :self_commit_adopt ->
                  Map.merge(base, %{
                    dirty: false,
                    head_commit: "selfcommit9999",
                    changed_from_base: true,
                    fingerprint: fingerprint
                  })

                :descriptor_workspace_moved_after_materialization ->
                  if Map.get(current.counters, :materialize, 0) > 0 do
                    Map.merge(base, %{
                      dirty: false,
                      head_commit: "movedcommit0001",
                      changed_from_base: true,
                      fingerprint: fingerprint
                    })
                  else
                    Map.merge(base, %{
                      dirty: false,
                      head_commit: "basecommit0001",
                      changed_from_base: false,
                      fingerprint: fingerprint
                    })
                  end

                _ ->
                  Map.merge(base, %{
                    dirty: fingerprint != "fp-clean",
                    head_commit: "basecommit0001",
                    changed_from_base: fingerprint != "fp-clean",
                    fingerprint: fingerprint
                  })
              end

            turn_progressed =
              if post_turn? do
                view.fingerprint != baseline
              else
                true
              end

            response =
              view
              |> Map.put(:turn_progressed, turn_progressed)
              |> maybe_add_committable_tree(
                include_committable_tree?,
                length(current.validation_captures) + 1
              )

            updated = %{
              current
              | counters: Map.put(current.counters, :inspect, inspect_index + 1),
                validation_captures:
                  if(include_committable_tree?,
                    do: current.validation_captures ++ [response],
                    else: current.validation_captures
                  )
            }

            {{:ok, response}, updated}
          end
        end)

      response
    end

    defp maybe_add_committable_tree(view, false, _attempt), do: view

    defp maybe_add_committable_tree(view, true, attempt) do
      Map.merge(view, %{
        committable_tree_oid: String.pad_leading(Integer.to_string(attempt, 16), 40, "a"),
        committable_tree_observed_at:
          "2026-07-25T12:00:#{String.pad_leading(Integer.to_string(attempt), 2, "0")}Z"
      })
    end

    # Fingerprints are relative to completed ACP sends so pre-turn capture and
    # post-turn inspect share a stable owner-observed identity for each turn.
    # The uncertain-send scenario derives its fingerprint from explicit
    # mutation timing (state.mutations) rather than send count, so a regression
    # that re-captures the baseline mid-recovery is observable as no_changes.
    defp fixture_fingerprint(scenario, sends, post_turn?, mutations) do
      case scenario do
        s
        when s in [
               :design_approved,
               :design_rework_always,
               :design_rework_then_approved,
               :design_rework_twice_then_validation_rework,
               :design_denied,
               :design_timeout,
               :malformed_design_output,
               :malformed_design_then_valid_repair,
               :oversized_design_then_bounded_repair,
               :protocol_repair_then_design_rework,
               :design_streamed_duplicate_envelope,
               :design_council_rework,
               :design_council_failed,
               :cross_app_capacity_then_complete,
               :descriptor_close_in_progress,
               :descriptor_workspace_moved_after_materialization,
               :cross_app_capacity_then_domain_rework,
               :cross_app_capacity_then_tampered_resume,
               :cross_app_completed_flags_in_progress_status,
               :cross_app_legacy_capacity_exceeded,
               :descriptor_validation_failed
             ] ->
          if sends == 0, do: "fp-clean", else: "fp-after-send-#{sends}"

        scenario when scenario in [:design_mutates_workspace, :design_repair_mutates_workspace] ->
          if mutations == 0, do: "fp-clean", else: "fp-design-mutated-#{mutations}"

        s when s in [:no_changes, :narrative_no_changes] ->
          "fp-clean"

        :missing_workspace when post_turn? ->
          "sha256:missing-worktree"

        :missing_workspace_before_send when not post_turn? ->
          "sha256:missing-worktree"

        :self_commit_adopt ->
          if post_turn? or sends > 0, do: "fp-self-commit", else: "fp-clean"

        :uncertain_send_recovery ->
          if mutations == 0, do: "fp-clean", else: "fp-uncertain-mutated-#{mutations}"

        :rework_no_progress ->
          cond do
            sends == 0 and not post_turn? -> "fp-clean"
            # After the first successful implement, rework leaves the same fingerprint.
            true -> "fp-dirty-1"
          end

        :rework_with_progress ->
          cond do
            sends == 0 and not post_turn? -> "fp-clean"
            not post_turn? -> "fp-after-send-#{sends}"
            true -> "fp-after-send-#{sends}"
          end

        _ ->
          cond do
            sends == 0 and not post_turn? -> "fp-clean"
            not post_turn? -> "fp-after-send-#{sends}"
            true -> "fp-after-send-#{sends}"
          end
      end
    end

    defp reviewed_validation_response(scenario, counters, state, args) do
      cond do
        scenario in [
          :cross_app_capacity_then_complete,
          :cross_app_capacity_then_domain_rework,
          :cross_app_capacity_then_tampered_resume,
          :cross_app_completed_flags_in_progress_status,
          :descriptor_validation_failed
        ] ->
          n = Map.get(counters, :validate, 0)

          Agent.update(state, fn s ->
            %{s | counters: Map.put(s.counters, :validate, n + 1)}
          end)

          cross_app_window_response(scenario, n, args)

        scenario == :validation_approval_rework and Map.get(counters, :validate, 0) == 0 ->
          Agent.update(state, fn s ->
            %{s | counters: Map.put(s.counters, :validate, Map.get(s.counters, :validate, 0) + 1)}
          end)

          {:ok,
           %{
             interaction_outcome: "rework",
             request_id: "irq_validation_rework_1",
             note: "fix the failing assertion"
           }}

        scenario == :validation_approval_denied ->
          {:ok,
           %{
             interaction_outcome: "denied",
             request_id: "irq_validation_deny_1",
             note: "too risky"
           }}

        scenario == :validation_approval_unknown ->
          {:ok,
           %{
             interaction_outcome: "maybe",
             request_id: "irq_validation_unknown_1",
             note: "???"
           }}

        true ->
          case validate_response(scenario, counters, state) do
            {:ok, result} when is_map(result) ->
              {:ok,
               result
               |> Map.put(:interaction_outcome, "")
               |> Map.put(:request_id, "")
               |> Map.put(:note, "")}

            other ->
              other
          end
      end
    end

    defp worker_terminal_parse_response(scenario, counters, state, args) do
      n = Map.get(counters, :terminal_parse, 0)

      Agent.update(state, fn s -> %{s | counters: Map.put(s.counters, :terminal_parse, n + 1)} end)

      text = to_string(Map.get(args, "text") || Map.get(args, :text) || "")

      case scenario do
        :invalid_terminal_then_valid_repair ->
          if n == 0 do
            {:ok, invalid_terminal_evidence(text, "invalid_json")}
          else
            {:ok, valid_terminal_evidence(text, "implemented", "repaired format")}
          end

        :repeated_invalid_terminal ->
          {:ok, invalid_terminal_evidence(text, "invalid_json")}

        _ ->
          case Jason.decode(String.trim(text)) do
            {:ok, %{"status" => status} = obj}
            when status in ["implemented", "declined"] and map_size(obj) <= 2 ->
              summary = Map.get(obj, "summary")

              if is_nil(summary) or is_binary(summary) do
                {:ok, valid_terminal_evidence(text, status, summary)}
              else
                {:ok, invalid_terminal_evidence(text, "summary_not_string")}
              end

            _ when text == "" ->
              {:ok, invalid_terminal_evidence(text, "text_required")}

            _ ->
              {:ok, invalid_terminal_evidence(text, "invalid_json")}
          end
      end
    end

    defp valid_terminal_evidence(text, status, summary) do
      %{
        valid: true,
        status: status,
        summary: summary,
        protocol_error: nil,
        text_byte_size: byte_size(text),
        text_sha256: "sha256:" <> String.duplicate("f", 64)
      }
    end

    defp invalid_terminal_evidence(text, code) do
      %{
        valid: false,
        status: nil,
        summary: nil,
        protocol_error: code,
        text_byte_size: byte_size(text),
        text_sha256: if(text == "", do: nil, else: "sha256:" <> String.duplicate("a", 64))
      }
    end

    @cross_app_generation_a String.duplicate("a", 64)
    @cross_app_generation_b String.duplicate("b", 64)

    defp cross_app_window_response(:cross_app_completed_flags_in_progress_status, 0, _args) do
      {:ok,
       %{
         interaction_outcome: "",
         request_id: "",
         note: "",
         disposition_type: "completed",
         progress_status: "in_progress",
         passed: true
       }}
    end

    defp cross_app_window_response(:cross_app_capacity_then_tampered_resume, 0, args) do
      if seed_args?(args) do
        {envelope, plan, bindings} =
          cross_app_window_response(:g3a_fixture, :build_capacity, :fixture)

        state = Process.get(:coding_change_fake_state)

        Agent.update(state, fn current ->
          Map.put(current, :cross_app_resume, {plan, bindings})
        end)

        {:ok, envelope}
      else
        {:error, "first window was not a seed"}
      end
    end

    defp cross_app_window_response(:cross_app_capacity_then_tampered_resume, _n, args) do
      progress = present_window_arg(args, "cross_app_progress", :cross_app_progress)

      binding =
        present_window_arg(args, "cross_app_progress_binding", :cross_app_progress_binding)

      state = Process.get(:coding_change_fake_state)
      {_plan, bindings} = Agent.get(state, &Map.fetch!(&1, :cross_app_resume))

      tampered =
        if is_map(progress) do
          Map.put(progress, "passed_receipts_digest", String.duplicate("0", 64))
        else
          %{"passed_receipts_digest" => String.duplicate("0", 64)}
        end

      binding_digest =
        cond do
          is_map(binding) ->
            binding["static_stage_receipt_digest"] || binding[:static_stage_receipt_digest]

          true ->
            nil
        end

      progress_digest =
        if is_map(tampered), do: tampered["static_stage_receipt_digest"]

      if is_binary(binding_digest) and is_binary(progress_digest) and
           binding_digest != progress_digest do
        {:error, "static_receipt_drift"}
      else
        case HostCrossApp.coding_cross_app_progress_admit(tampered, bindings) do
          {:ok, _admitted} ->
            {:error, "tampered progress was incorrectly admitted"}

          {:error, reason} ->
            {:error, inspect(reason)}
        end
      end
    end

    defp cross_app_window_response(:g3a_fixture, :build_capacity, :fixture) do
      inv1 = String.duplicate("a", 64)
      inv2 = String.duplicate("b", 64)

      plan = [
        %{
          "index" => 1,
          "total" => 2,
          "count" => 1,
          "label" => "batch-1-of-2-n1-#{inv1}",
          "inventory_sha256" => inv1
        },
        %{
          "index" => 2,
          "total" => 2,
          "count" => 1,
          "label" => "batch-2-of-2-n1-#{inv2}",
          "inventory_sha256" => inv2
        }
      ]

      {:ok, plan_digest} =
        Arbor.Contracts.Coding.ValidationCapacityHandoff.ordered_plan_digest(plan)

      digest = String.duplicate("d", 64)

      identities = %{
        "task_id" => "task_pipeline_g3a",
        "work_packet_digest" => "sha256:" <> String.duplicate("c", 64),
        "base_commit" => String.duplicate("1", 40),
        "base_tree_oid" => String.duplicate("2", 40),
        "candidate_head" => String.duplicate("1", 40),
        "candidate_tree_oid" => String.duplicate("4", 40),
        "validation_plan_digest" => plan_digest,
        "toolchain_digest" => String.duplicate("5", 64),
        "dependency_baseline_digest" => String.duplicate("6", 64),
        "wrapper_digest" => String.duplicate("7", 64),
        "validator_id" => "coding_cross_app_validate",
        "principal_id" => "agent_pipeline",
        "configuration_digest" => String.duplicate("8", 64)
      }

      bindings = %{
        "identities" => identities,
        "planned_batches" => plan,
        "static_stage_receipt_digest" => digest,
        "per_batch_budget_ms" => 1_000
      }

      {:ok, fresh} = HostCrossApp.coding_cross_app_progress_new(bindings)
      [first, second] = plan

      {:ok, remaining_digest} =
        Arbor.Contracts.Coding.ValidationCapacityHandoff.ordered_plan_digest([second])

      {:ok, descriptor} =
        Arbor.Contracts.Coding.ValidationCapacityHandoff.new(%{
          "schema_version" => Arbor.Contracts.Coding.ValidationCapacityHandoff.schema_version(),
          "phase" => "runtime",
          "available_budget_ms" => 0,
          "per_batch_budget_ms" => 1_000,
          "completed_batch_count" => 1,
          "completed_file_count" => 1,
          "unstarted_batch_count" => 1,
          "unstarted_file_count" => 1,
          "total_batch_count" => 2,
          "total_file_count" => 2,
          "ordered_plan_sha256" => remaining_digest,
          "interrupted_batch" => nil,
          "unstarted_batches" => [second]
        })

      handoff = Arbor.Contracts.Coding.ValidationCapacityHandoff.to_map(descriptor)

      {:ok, progress} =
        HostCrossApp.coding_cross_app_progress_advance(fresh, bindings, %{
          "schema_version" => 1,
          "new_receipts" => [Map.put(first, "outcome", "passed")],
          "disposition" => %{
            "type" => "capacity_handoff",
            "capacity_handoff" => handoff
          }
        })

      binding = %{
        "work_packet_digest" => identities["work_packet_digest"],
        "toolchain_digest" => identities["toolchain_digest"],
        "wrapper_digest" => identities["wrapper_digest"],
        "dependency_baseline_digest" => identities["dependency_baseline_digest"],
        "static_stage_receipt_digest" => digest
      }

      envelope = %{
        interaction_outcome: "",
        request_id: "",
        note: "",
        disposition_type: "capacity_handoff",
        progress_status: "in_progress",
        progress: progress,
        progress_binding: binding
      }

      {envelope, plan, bindings}
    end

    defp cross_app_window_response(:cross_app_capacity_then_complete, 0, args) do
      if seed_args?(args) do
        {:ok, cross_app_capacity_envelope(2, @cross_app_generation_a)}
      else
        {:error, "first window was not a seed"}
      end
    end

    defp cross_app_window_response(:cross_app_capacity_then_complete, _n, args) do
      if incoming_digest(args) == @cross_app_generation_a do
        {:ok, cross_app_completed_envelope(@cross_app_generation_a)}
      else
        {:error, "capacity window reused a different static receipt generation"}
      end
    end

    defp cross_app_window_response(:cross_app_capacity_then_domain_rework, 0, args) do
      if seed_args?(args) do
        {:ok, cross_app_capacity_envelope(2, @cross_app_generation_a)}
      else
        {:error, "first window was not a seed"}
      end
    end

    defp cross_app_window_response(:cross_app_capacity_then_domain_rework, 1, args) do
      if incoming_digest(args) == @cross_app_generation_a do
        {:ok,
         %{
           interaction_outcome: "",
           disposition_type: "failed",
           passed: false,
           reason: "tests_failed",
           request_id: "",
           note: ""
         }}
      else
        {:error, "in-candidate window drifted from the seeded static receipt digest"}
      end
    end

    defp cross_app_window_response(:cross_app_capacity_then_domain_rework, _n, args) do
      if seed_args?(args) do
        {:ok, cross_app_completed_envelope(@cross_app_generation_b)}
      else
        {:error, "stale progress or binding reused after rework"}
      end
    end

    defp cross_app_window_response(:descriptor_validation_failed, _n, _args) do
      {:ok,
       %{
         interaction_outcome: "",
         disposition_type: "failed",
         passed: false,
         reason: "tests_failed",
         request_id: "",
         note: "",
         resource_id: "validation_fixture_immutable_1"
       }}
    end

    defp seed_args?(args) do
      present_window_arg(args, "cross_app_progress", :cross_app_progress) in [nil, ""] and
        present_window_arg(args, "cross_app_progress_binding", :cross_app_progress_binding) in [
          nil,
          ""
        ]
    end

    defp incoming_digest(args) do
      binding =
        present_window_arg(args, "cross_app_progress_binding", :cross_app_progress_binding)

      cond do
        is_map(binding) ->
          binding["static_stage_receipt_digest"] || binding[:static_stage_receipt_digest]

        true ->
          nil
      end
    end

    defp present_window_arg(args, string_key, atom_key) do
      Map.get(args, string_key) || Map.get(args, atom_key)
    end

    defp cross_app_capacity_envelope(next_batch_index, digest) do
      %{
        interaction_outcome: "",
        request_id: "",
        note: "",
        disposition_type: "capacity_handoff",
        progress_status: "in_progress",
        resource_id: "validation_fixture_immutable_1",
        progress: %{
          "schema_version" => 1,
          "status" => "in_progress",
          "next_batch_index" => next_batch_index,
          "completed_batch_count" => next_batch_index - 1
        },
        progress_binding: cross_app_progress_binding(digest)
      }
    end

    defp cross_app_completed_envelope(digest) do
      %{
        interaction_outcome: "",
        request_id: "",
        note: "",
        disposition_type: "completed",
        progress_status: "completed",
        passed: true,
        resource_id: "validation_fixture_immutable_1",
        validated_tree_oid: String.duplicate("a", 40),
        progress: %{
          "schema_version" => 1,
          "status" => "completed",
          "next_batch_index" => 3,
          "completed_batch_count" => 2
        },
        progress_binding: cross_app_progress_binding(digest)
      }
    end

    defp cross_app_progress_binding(digest) do
      %{
        "work_packet_digest" => "sha256:" <> String.duplicate("c", 64),
        "toolchain_digest" => String.duplicate("2", 64),
        "wrapper_digest" => String.duplicate("4", 64),
        "dependency_baseline_digest" => String.duplicate("3", 64),
        "static_stage_receipt_digest" => digest
      }
    end

    defp validate_response(scenario, counters, state) do
      n = Map.get(counters, :validate, 0)
      Agent.update(state, fn s -> %{s | counters: Map.put(s.counters, :validate, n + 1)} end)

      case scenario do
        :validation_hard_fail ->
          {:error, "mix compile crashed"}

        scenario
        when scenario in [:validation_capacity_exceeded, :cross_app_legacy_capacity_exceeded] ->
          feedback = %{
            "exit_code" => 137,
            "passed" => false,
            "stdout_excerpt" => "bounded capacity stdout",
            "stderr_excerpt" => "bounded capacity stderr",
            "stdout_truncated" => false,
            "stderr_truncated" => false,
            "stdout_sha256" => String.duplicate("a", 64),
            "stderr_sha256" => String.duplicate("b", 64)
          }

          {:ok,
           %{
             path: "/tmp/ws_fixture_1",
             exit_code: 137,
             passed: false,
             reason: "validation_capacity_exceeded",
             stdout: "RAW_CAPACITY_STDOUT_SENTINEL",
             stderr: "RAW_CAPACITY_STDERR_SENTINEL",
             feedback: feedback,
             feedback_json: Jason.encode!(feedback),
             validated_tree_oid: String.duplicate("a", 40),
             validated_head: String.duplicate("b", 40),
             termination: %{
               "timed_out" => false,
               "killed" => true,
               "output_limit_exceeded" => false,
               "cancelled" => false
             }
           }}

        _ ->
          passed =
            case {scenario, n} do
              {:validation_failed, _} -> false
              {:rework_exhausted, 0} -> false
              {:rework_exhausted, _} -> true
              {:validation_then_review_rework_success, 0} -> false
              {:validation_then_review_rework_success, _} -> true
              {:validation_then_operator_rework_exhausted, 0} -> false
              {:validation_then_operator_rework_exhausted, _} -> true
              {:design_rework_twice_then_validation_rework, 0} -> false
              {:design_rework_twice_then_validation_rework, _} -> true
              {:narrative_validation_rework, 0} -> false
              {:narrative_validation_rework, _} -> true
              {:validation_approval_rework, 0} -> false
              {:validation_approval_rework, _} -> true
              # First implement progresses then fails validation so rework runs;
              # rework_no_progress never reaches a second validate.
              {:rework_no_progress, _} -> false
              {:rework_with_progress, 0} -> false
              {:rework_with_progress, _} -> true
              _ -> true
            end

          stdout = if(passed, do: "compile ok", else: "RAW_VALIDATION_STDOUT_SENTINEL")
          stderr = if(passed, do: "", else: "RAW_VALIDATION_STDERR_SENTINEL")

          feedback = %{
            "exit_code" => if(passed, do: 0, else: 1),
            "passed" => passed,
            "stdout_excerpt" => if(passed, do: "compile ok", else: "bounded stdout excerpt"),
            "stderr_excerpt" => if(passed, do: "", else: "bounded compile feedback"),
            "stdout_truncated" => not passed,
            "stderr_truncated" => not passed,
            "stdout_sha256" => String.duplicate("a", 64),
            "stderr_sha256" => String.duplicate("b", 64)
          }

          {:ok,
           %{
             path: "/tmp/ws_fixture_1",
             exit_code: if(passed, do: 0, else: 1),
             passed: passed,
             reason: nil,
             stdout: stdout,
             stderr: stderr,
             feedback: feedback,
             feedback_json: Jason.encode!(feedback),
             termination: nil
           }}
      end
    end

    defp commit_response(scenario, counters, state, args) do
      n = Map.get(counters, :commit, 0)
      Agent.update(state, fn s -> %{s | counters: Map.put(s.counters, :commit, n + 1)} end)

      dirty? =
        Map.get(args, "workspace_dirty") in [true, "true", "1", 1] or
          Map.get(args, :workspace_dirty) in [true, "true", "1", 1]

      case {scenario, n} do
        {:self_commit_adopt, _} ->
          # Clean worktree still requires the reviewed gate (fresh approval path).
          {:ok,
           %{
             interaction_outcome: "",
             request_id: "",
             note: "",
             path: "/tmp/ws_fixture_1",
             commit_hash: "selfcommit9999",
             adopted: true
           }}

        {:commit_hard_fail, _} ->
          {:error, "git commit failed"}

        {:commit_approval_denied, _} ->
          {:ok,
           %{
             interaction_outcome: "denied",
             request_id: "irq_commit_denied_1",
             note: "operator denied this commit",
             commit_hash: "",
             path: "",
             message: ""
           }}

        {:commit_approval_rework_success, 0} ->
          {:ok,
           %{
             interaction_outcome: "rework",
             request_id: "irq_commit_rework_1",
             note: "please fix the public API name",
             commit_hash: "",
             path: "",
             message: ""
           }}

        {:commit_approval_rework_success, _} ->
          {:ok,
           %{
             interaction_outcome: "",
             request_id: "irq_commit_rework_approved_2",
             note: "",
             path: "/tmp/ws_fixture_1",
             commit_hash: "commitrework456",
             message: "fixture commit after rework"
           }}

        {:commit_approval_rework_exhausted, _} ->
          {:ok,
           %{
             interaction_outcome: "rework",
             request_id: "irq_commit_rework_exhausted_#{n + 1}",
             note: "still not right",
             commit_hash: "",
             path: "",
             message: ""
           }}

        {:validation_then_operator_rework_exhausted, _} ->
          {:ok,
           %{
             interaction_outcome: "rework",
             request_id: "irq_commit_op_#{n + 1}",
             note: "operator rework after validation",
             commit_hash: "",
             path: "",
             message: ""
           }}

        _ ->
          commit_hash =
            if scenario in [
                 :review_requires_rework,
                 :rework_exhausted,
                 :validation_then_review_rework_success,
                 :narrative_review_rework,
                 :resolved_finding_accepted,
                 :in_delta_blocker_reworks,
                 :outside_delta_side_channel,
                 :two_review_reworks_exhaust
               ] do
              "commit-review-#{n + 1}"
            else
              if(dirty?, do: "commitabc123", else: "selfcommit9999")
            end

          {:ok,
           %{
             interaction_outcome: "",
             request_id: "",
             note: "",
             path: "/tmp/ws_fixture_1",
             commit_hash: commit_hash,
             message: "fixture commit"
           }}
      end
    end

    defp committed_change_response(:committed_change_failed, _args) do
      {:error, "dirty workspace or missing base"}
    end

    defp committed_change_response(_scenario, args) do
      commit_hash = Map.get(args, "commit") || Map.get(args, :commit) || "commitabc123"
      prior_commit = Map.get(args, "prior_commit") || Map.get(args, :prior_commit)

      result = %{
        workspace_id: "ws_fixture_1",
        commit_hash: commit_hash,
        diff: "diff --git a/file.ex b/file.ex\n+hello\n",
        files: ["file.ex"],
        base_ref: "basecommit0001",
        branch: "arbor/coding-agent/fixture",
        worktree_path: "/tmp/ws_fixture_1",
        resource_id: "validation_fixture_immutable_1"
      }

      result =
        if is_binary(prior_commit) and prior_commit != "" do
          Map.merge(result, %{
            prior_candidate_commit: prior_commit,
            delta_diff: "diff --git a/file.ex b/file.ex\n+cycle delta\n",
            delta_files: ["file.ex"],
            delta_ranges: %{"file.ex" => [[1, 3]]}
          })
        else
          result
        end

      {:ok, result}
    end

    defp materialize_response(args, state) do
      Agent.update(state, fn current ->
        count = Map.get(current.counters, :materialize, 0)
        %{current | counters: Map.put(current.counters, :materialize, count + 1)}
      end)

      source_commit = Map.fetch!(args, "source_commit_oid")
      expected_tree = Map.fetch!(args, "expected_tree_oid")
      descriptor_digest = Map.fetch!(args, "candidate_materialization_digest")
      acquired_base = Map.fetch!(args, "acquired_base_commit")
      workspace_id = Map.fetch!(args, "workspace_id")

      {:ok,
       %{
         resource_id: "validation_fixture_immutable_1",
         candidate_path: "/tmp/private-candidate-fixture",
         tree_oid: expected_tree,
         expected_tree_oid: expected_tree,
         source_commit_oid: source_commit,
         hidden_ref: "refs/arbor/evidence/task_fixture/#{workspace_id}",
         object_format: "sha1",
         descriptor_digest: descriptor_digest,
         base_commit: acquired_base,
         workspace_id: workspace_id,
         observed_at: "2026-07-22T12:00:00.000000Z"
       }}
    end

    defp review_response(scenario, counters, state, args) do
      case Arbor.Actions.Council.build_code_review_request(args) do
        {:ok, _request} -> do_review_response(scenario, counters, state, args)
        {:error, reason} -> {:error, "invalid real review request: #{inspect(reason)}"}
      end
    end

    defp do_review_response(scenario, counters, state, args) do
      n = Map.get(counters, :review, 0)
      Agent.update(state, fn s -> %{s | counters: Map.put(s.counters, :review, n + 1)} end)

      case scenario do
        :review_failed ->
          {:error, "council unavailable"}

        :review_rejected ->
          {:ok, review_payload("stop", args)}

        :human_review_required ->
          {:ok, review_payload("human_review", args)}

        :review_requires_rework ->
          {:ok, review_payload("rework", args)}

        :rework_exhausted ->
          # After validation rework, review keeps asking for rework until exhausted
          {:ok, review_payload("rework", args)}

        :validation_then_review_rework_success ->
          {:ok, review_payload(if(n == 0, do: "rework", else: "auto_proceed"), args)}

        :narrative_review_rework ->
          {:ok, review_payload(if(n == 0, do: "rework", else: "auto_proceed"), args)}

        :resolved_finding_accepted ->
          {:ok, review_payload(if(n == 0, do: "rework", else: "auto_proceed"), args)}

        :in_delta_blocker_reworks ->
          tier = if(n < 2, do: "rework", else: "auto_proceed")
          {:ok, review_payload(tier, args, :new_in_delta_on_cycle_two)}

        :outside_delta_side_channel ->
          tier = if(n == 0, do: "rework", else: "auto_proceed")
          {:ok, review_payload(tier, args, :outside_delta_on_cycle_two)}

        :two_review_reworks_exhaust ->
          {:ok, review_payload("rework", args)}

        :unknown_review_tier ->
          {:ok, review_payload("unexpected_tier", args)}

        :missing_review_tier ->
          {:ok, Map.delete(review_payload("auto_proceed", args), :tier_decision)}

        :malformed_review_cycle ->
          {:ok, Map.put(review_payload("auto_proceed", args), :review_cycle, "01")}

        _ ->
          {:ok, review_payload("auto_proceed", args)}
      end
    end

    defp review_payload(tier, args, mode \\ :normal) do
      recommendation = if(tier == "stop", do: "reject", else: "revise")
      decision = strict_review_decision(tier, args, mode)

      feedback = %{
        "recommendation" => recommendation,
        "tier" => %{
          "blast_radius" => "low",
          "decision" => tier,
          "reasons" => ["bounded_reason"]
        },
        "verdict" => %{
          "weaknesses" => ["bounded council feedback"],
          "scores" => %{"correctness" => 0.8},
          "counts" => %{"approve" => 1, "reject" => 0, "abstain" => 0}
        },
        "flags" => %{
          "security_veto" => false,
          "human_required" => tier == "human_review",
          "authority_widening" => false
        }
      }

      %{
        status: "reviewed",
        tier_decision: tier,
        verdict: %{
          overall_score: 0.8,
          dimension_scores: %{"correctness" => 0.8},
          strengths: ["focused change"],
          weaknesses: ["bounded council feedback"],
          recommendation: recommendation,
          mode: "binding",
          meta: %{
            "source" => "code_review_council",
            "decision" => "approved",
            "branch" => "arbor/coding-agent/fixture",
            "base_ref" => "basecommit0001",
            "files" => ["file.ex"],
            "agent_id" => "agent_fixture",
            "approve_count" => 1,
            "reject_count" => 0,
            "abstain_count" => 0,
            "quorum_met" => true
          }
        },
        recommendation: recommendation,
        decision: "approved",
        branch: "arbor/coding-agent/fixture",
        files: ["file.ex"],
        approve_count: 1,
        reject_count: 0,
        abstain_count: 0,
        quorum_met: true,
        human_required: tier == "human_review",
        security_veto: false,
        authority_widening: false,
        blast_radius: "low",
        tier_reasons: ["bounded_reason"],
        persistence: %{"status" => "recorded"},
        feedback: feedback,
        feedback_json: Jason.encode!(feedback),
        review_cycle: decision["review_cycle"],
        finding_ledger: decision["finding_ledger"],
        review_disposition: decision["review_disposition"]
      }
    end

    defp strict_review_decision(tier, args, mode) do
      cycle = parse_cycle(Map.get(args, "review_cycle") || Map.get(args, :review_cycle))
      ledger = Map.get(args, "finding_ledger") || Map.get(args, :finding_ledger) || %{}
      delta_ranges = Map.get(args, "delta_ranges") || Map.get(args, :delta_ranges) || %{}
      findings = Map.get(ledger, "findings", %{})

      updates =
        if tier == "auto_proceed" do
          findings
          |> Enum.filter(fn {_id, finding} -> finding["owner"] == "correctness" end)
          |> Enum.map(fn {id, _finding} -> %{"id" => id, "state" => "fixed"} end)
        else
          []
        end

      new_findings =
        cond do
          tier == "rework" and cycle == 1 ->
            [strict_finding("initial blocker", 1)]

          mode == :new_in_delta_on_cycle_two and cycle == 2 ->
            [strict_finding("new in-delta blocker", 2)]

          mode == :outside_delta_on_cycle_two and cycle == 2 ->
            [strict_finding("outside-delta side channel", 99)]

          true ->
            []
        end

      vote = if(tier == "rework", do: "reject", else: "approve")

      report = %{
        "vote" => vote,
        "finding_updates" => updates,
        "new_findings" => new_findings
      }

      branch = %{
        "id" => "correctness",
        "status" => "success",
        "context_updates" => %{"last_response" => Jason.encode!(report)}
      }

      {:ok, decision} =
        Arbor.Actions.Consensus.DecideReview.run(
          %{
            results: [branch],
            review_cycle: cycle,
            finding_ledger: ledger,
            delta_ranges: delta_ranges
          },
          %{}
        )

      decision
    end

    defp strict_finding(title, line) do
      %{
        "severity" => "blocking",
        "title" => title,
        "required_action" => "fix #{title}",
        "anchor" => %{"path" => "file.ex", "side" => "new", "line" => line},
        "evidence" => "fixture evidence"
      }
    end

    defp parse_cycle(cycle) when is_integer(cycle), do: cycle
    defp parse_cycle(cycle) when is_binary(cycle), do: String.to_integer(cycle)

    defp pr_response(:pr_failed), do: {:error, "scm rejected draft PR"}
    defp pr_response(_), do: {:ok, %{url: "https://example.test/pr/1", number: 1, draft: true}}

    defp stringify_keys(map) when is_map(map) do
      Map.new(map, fn
        {k, v} when is_atom(k) -> {Atom.to_string(k), v}
        {k, v} -> {k, v}
      end)
    end
  end

  # ---------------------------------------------------------------------------
  # Helpers
  # ---------------------------------------------------------------------------

  defp load_dot do
    path =
      [
        @pipeline_path,
        Path.expand("../../../priv/pipelines/coding-change-v1.dot", __DIR__),
        Application.app_dir(:arbor_orchestrator, "priv/pipelines/coding-change-v1.dot")
      ]
      |> Enum.find(@pipeline_path, &File.exists?/1)

    File.read!(path)
  end

  defp load_graph do
    assert {:ok, graph} = Arbor.Orchestrator.parse(load_dot())
    graph
  end

  defp run_fixture(
         scenario,
         initial_overrides \\ %{},
         dot_source \\ load_dot(),
         engine_opts \\ []
       ) do
    state = start_fake_state(scenario)
    initial = fixture_initial_values(scenario, initial_overrides)

    opts = [
      authorization: false,
      actions_executor: FakeActionsExecutor,
      initial_values: initial,
      # Valid multi-cycle review and format-repair fixtures now traverse more
      # reviewed nodes; retain a bounded guard with enough room for the graph.
      max_steps: Keyword.get(engine_opts, :max_steps, 400),
      sleep_fn: fn _ -> :ok end
    ]

    result = Arbor.Orchestrator.run(dot_source, opts)
    snapshot = Agent.get(state, & &1)
    Process.put(:coding_change_validation_captures, snapshot.validation_captures)
    calls = snapshot.calls
    {result, calls}
  end

  defp start_fake_state(scenario) do
    {:ok, state} =
      Agent.start(fn ->
        %{
          scenario: scenario,
          calls: [],
          counters: %{},
          mutations: 0,
          validation_captures: [],
          design_artifacts: %{}
        }
      end)

    on_exit(fn ->
      Process.delete(:coding_change_fake_state)
      Process.delete(:coding_change_validation_captures)
      stop_agent(state)
    end)

    Process.put(:coding_change_fake_state, state)

    state
  end

  defp stop_agent(pid) do
    Agent.stop(pid)
  catch
    :exit, {:noproc, _} -> :ok
    :exit, {:shutdown, _} -> :ok
  end

  defp fixture_initial_values(scenario, overrides) do
    # Concrete optional acquire keys silence ExecHandler missing-context warnings.
    %{
      "task" => "fixture task for #{scenario}",
      "repo_path" => "/tmp/repo",
      "base_ref" => "HEAD",
      "branch_name" => "arbor/coding-agent/fixture",
      "worktree_base_dir" => "/tmp/worktrees",
      "acp_agent" => "codex",
      "timeout" => 900_000,
      "inactivity_timeout_ms" => 300_000,
      "open_pr" => "false",
      "retain_workspace" => "true",
      "submit_review" => "true",
      "session.agent_id" => "agent_fixture",
      "session.task_id" => "task_fixture",
      "session.run_deadline_unix_ms" => @fixture_run_deadline_unix_ms
    }
    |> Map.merge(fixture_budget_values())
    |> Map.merge(overrides)
  end

  defp start_descriptor_crash_fixture(hold_on, hold_node, label) do
    scenario = :cross_app_capacity_then_complete
    descriptor = descriptor_fixture()

    plan =
      v2_plan!("design_required", %{
        "validation_profile" => "cross_app",
        "candidate_materialization" => descriptor
      })

    assert {:ok, compilation} = Compiler.compile(plan)
    assert {:ok, parsed} = Arbor.Orchestrator.parse(compilation.dot_source)
    assert {:ok, graph} = Arbor.Orchestrator.IR.Compiler.compile(parsed)

    initial =
      fixture_initial_values(
        scenario,
        Map.merge(compilation.initial_values, %{
          "session.agent_id" => "agent_fixture",
          "session.task_id" => "task_fixture",
          "session.run_deadline_unix_ms" => @fixture_run_deadline_unix_ms
        })
      )

    state = start_fake_state(scenario)
    journal = start_crash_hold_journal(label, hold_on, hold_node)
    identity = :crypto.strong_rand_bytes(32)
    logs_root = crash_logs_root(label)

    engine_opts = [
      actions_executor: FakeActionsExecutor,
      authorization: false,
      graph_hash: compilation.graph_hash,
      identity_private_key: identity,
      initial_values: initial,
      journal_opts: [server: journal.journal_name],
      logs_root: logs_root,
      max_steps: 400,
      resumable: true,
      run_id: journal.run_id,
      sleep_fn: fn _milliseconds -> :ok end
    ]

    Map.merge(journal, %{
      compilation: compilation,
      descriptor: descriptor,
      descriptor_digest:
        compilation.initial_values["coding_plan_candidate_materialization_digest"],
      engine_opts: engine_opts,
      graph: graph,
      identity: identity,
      logs_root: logs_root,
      state: state
    })
  end

  defp start_crash_hold_journal(label, hold_on, hold_node) do
    suffix = System.unique_integer([:positive, :monotonic])
    journal_name = :"#{label}_journal_#{suffix}"
    ets_table = :"#{label}_hot_#{suffix}"
    store_name = :"#{label}_store_#{suffix}"
    run_id = "#{label}_run_#{suffix}"

    start_supervised!(
      {CrashHoldStore, name: store_name, hold_on: hold_on, hold_node: hold_node, parent: self()}
    )

    journal =
      start_supervised!(
        {RunJournal,
         name: journal_name,
         ets_table: ets_table,
         backend: CrashHoldStore,
         store_name: store_name,
         start_store: false}
      )

    on_exit(fn ->
      try do
        CrashHoldStore.release(store_name)
      catch
        :exit, _reason -> :ok
      end

      try do
        PipelineStatus.delete(run_id, server: journal_name)
      catch
        :exit, _reason -> :ok
      end

      if Process.alive?(journal), do: GenServer.stop(journal, :normal, 1_000)
    end)

    %{
      journal_name: journal_name,
      run_id: run_id,
      store_name: store_name
    }
  end

  defp crash_logs_root(label) do
    path =
      Path.join(
        System.tmp_dir!(),
        "arbor_coding_change_#{label}_#{System.unique_integer([:positive, :monotonic])}"
      )

    File.mkdir_p!(path)
    on_exit(fn -> File.rm_rf(path) end)
    path
  end

  defp spawn_coding_engine(crash) do
    test = self()

    spawn_monitor(fn ->
      Process.put(:coding_change_fake_state, crash.state)

      result =
        try do
          Engine.run(crash.graph, crash.engine_opts)
        catch
          kind, reason -> {:engine_crash, kind, reason, __STACKTRACE__}
        end

      send(test, {:coding_change_engine_finished, self(), result})
    end)
  end

  defp kill_coding_engine!(pid, monitor) do
    assert Process.alive?(pid)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^pid, :killed}, 2_000

    receive do
      {:coding_change_engine_finished, ^pid, _result} -> :ok
    after
      0 -> :ok
    end
  end

  defp load_crash_checkpoint!(crash) do
    hmac = Engine.derive_checkpoint_hmac_secret(identity_private_key: crash.identity)
    assert is_binary(hmac)

    assert {:ok, checkpoint} =
             Checkpoint.load(
               Path.join(crash.logs_root, "checkpoint.json"),
               run_id: crash.run_id,
               hmac_secret: hmac
             )

    checkpoint
  end

  defp await_interrupted!(crash) do
    deadline = System.monotonic_time(:millisecond) + 2_000
    await_interrupted!(crash, deadline)
  end

  defp await_interrupted!(crash, deadline) do
    record = PipelineStatus.get_record(crash.run_id, server: crash.journal_name)

    cond do
      match?(%Record{status: :interrupted}, record) ->
        record

      System.monotonic_time(:millisecond) >= deadline ->
        flunk("timed out waiting for interrupted run: #{inspect(record)}")

      true ->
        Process.sleep(10)
        await_interrupted!(crash, deadline)
    end
  end

  defp resume_descriptor_crash!(crash) do
    assert {:ok, _record} =
             PipelineStatus.claim_for_recovery_record(
               crash.run_id,
               node(),
               server: crash.journal_name
             )

    Process.put(:coding_change_fake_state, crash.state)

    Engine.run(
      crash.graph,
      Keyword.merge(crash.engine_opts, resume: true, recovery: true)
    )
  end

  defp assert_descriptor_crash_result(crash, result) do
    snapshot = Agent.get(crash.state, & &1)
    calls = snapshot.calls

    assert result.context["status"] == "change_committed"
    assert result.context["validation_observed_at"] == "2026-07-22T12:00:00.000000Z"
    assert snapshot.mutations == 0

    for action <- ~w(
          coding_workspace_acquire
          acp_start_session
          acp_send_message
          acp_close_session
          coding_workspace_committed_change
          council_review_change
          coding_workspace_release
        ) do
      assert length(action_calls(calls, action)) == 1
    end

    assert length(action_calls(calls, "coding_candidate_materialize")) == 2
    assert length(action_calls(calls, "coding_reviewed_validation")) == 2
    refute called?(calls, "coding_reviewed_commit")
    assert [design_prompt] = action_prompts(calls)
    assert design_prompt =~ "DESIGN PHASE ONLY"

    for materialize <- action_calls(calls, "coding_candidate_materialize") do
      assert materialize["candidate_materialization"] == crash.descriptor
      assert materialize["pinned_descriptor_digest"] == crash.descriptor_digest
      assert materialize["candidate_materialization_digest"] == crash.descriptor_digest
      assert materialize["source_commit_oid"] == crash.descriptor["source_commit_oid"]
      assert materialize["expected_tree_oid"] == crash.descriptor["expected_tree_oid"]
      assert materialize["workspace_id"] == "ws_fixture_1"
      assert materialize["acquired_base_commit"] == "basecommit0001"
    end

    validations = action_calls(calls, "coding_reviewed_validation")
    [committed] = action_calls(calls, "coding_workspace_committed_change")
    [review] = action_calls(calls, "council_review_change")
    [publish] = action_calls(calls, "coding_workspace_release")

    for binding <- validations ++ [committed, review, publish] do
      assert binding["candidate_source"] == "immutable_object"
      assert binding["expected_tree_oid"] == crash.descriptor["expected_tree_oid"]
      assert binding["candidate_materialization_digest"] == crash.descriptor_digest
      assert binding["acquired_base_commit"] == "basecommit0001"
      assert binding["validation_resource_id"] == "validation_fixture_immutable_1"
    end

    for validation <- validations do
      assert validation["source_commit_oid"] == crash.descriptor["source_commit_oid"]

      assert validation["evidence_ref"] ==
               "refs/arbor/evidence/task_fixture/ws_fixture_1"
    end

    for binding <- [committed, review, publish] do
      assert binding["evidence_ref"] ==
               "refs/arbor/evidence/task_fixture/ws_fixture_1"
    end
  end

  defp fixture_budget_values do
    {:ok, allocation} = BudgetPolicy.allocate(900_000, 900_000)

    allocation
    |> Map.new(fn {key, value} ->
      {"coding_budget.#{key}", value}
    end)
    |> Map.put("coding_budget.interaction_wait_ms", 900_000)
  end

  defp run_compiled_v2_fixture(
         scenario,
         checkpoint_policy,
         plan_overrides \\ %{},
         engine_opts \\ []
       ) do
    plan = v2_plan!(checkpoint_policy, plan_overrides)
    assert {:ok, compilation} = Compiler.compile(plan)

    initial =
      compilation.initial_values
      |> Map.merge(%{
        "session.agent_id" => "agent_fixture",
        "session.task_id" => "task_fixture",
        "session.run_deadline_unix_ms" => @fixture_run_deadline_unix_ms
      })

    {result, calls} = run_fixture(scenario, initial, compilation.dot_source, engine_opts)
    {result, calls, plan, compilation}
  end

  defp run_compiled_v2_design_gate_fixture(scenario, design_gate, plan_overrides \\ %{}) do
    packet = %{
      "version" => 1,
      "success_criteria" => ["focused tests pass"],
      "non_goals" => ["unreviewed execution authority"],
      "constraints" => ["touch only owned files"],
      "architecture_refs" => ["apps/arbor_orchestrator/lib/arbor/orchestrator/coding_plan"],
      "required_evidence" => ["focused test output"],
      "checkpoint_policy" => "design_required",
      "design_gate" => design_gate
    }

    {:ok, digest} = WorkPacket.digest(packet)

    run_compiled_v2_fixture(
      scenario,
      "design_required",
      deep_merge(
        %{
          "work_packet" => packet,
          "work_packet_digest" => digest
        },
        plan_overrides
      )
    )
  end

  defp v2_plan!(checkpoint_policy, overrides) do
    packet = %{
      "version" => 1,
      "success_criteria" => ["focused tests pass"],
      "non_goals" => ["unreviewed execution authority"],
      "constraints" => ["touch only owned files"],
      "architecture_refs" => ["apps/arbor_orchestrator/lib/arbor/orchestrator/coding_plan"],
      "required_evidence" => ["focused test output"],
      "checkpoint_policy" => checkpoint_policy
    }

    {:ok, digest} = WorkPacket.digest(packet)

    attrs =
      %{
        "version" => 2,
        "task" => "Implement the compiled v2 fixture change",
        "repo_root" => "/tmp/arbor-coding-plan-fixture",
        "worker" => %{"provider" => "codex"},
        "budgets" => %{"inactivity_timeout_ms" => 123_456},
        "work_packet" => packet,
        "work_packet_digest" => digest
      }
      |> deep_merge(overrides)

    {:ok, plan} = Plan.new(attrs)
    plan
  end

  defp deep_merge(left, right) do
    Map.merge(left, right, fn _key, left_value, right_value ->
      if is_map(left_value) and is_map(right_value) do
        deep_merge(left_value, right_value)
      else
        right_value
      end
    end)
  end

  defp descriptor_fixture do
    %{
      "source_commit_oid" => String.duplicate("a", 40),
      "expected_tree_oid" => String.duplicate("b", 40),
      "entries" => [
        %{"path" => "lib/a.ex", "blob_oid" => String.duplicate("c", 40), "mode" => 100_644}
      ]
    }
  end

  defp call_index!(calls, action_name) do
    Enum.find_index(calls, fn {name, _args} -> name == action_name end) ||
      flunk("expected action #{action_name}")
  end

  defp seed_window_args?(args) when is_map(args) do
    progress = args["cross_app_progress"] || args[:cross_app_progress]
    binding = args["cross_app_progress_binding"] || args[:cross_app_progress_binding]
    progress in [nil, ""] and binding in [nil, ""]
  end

  defp assert_cross_app_progress_budget(context) when is_map(context) do
    checkpoint_values =
      [
        "cross_app_progress",
        "validation.progress",
        "cross_app_progress_binding",
        "validation.progress_binding"
      ]
      |> Enum.map(&Map.get(context, &1))
      |> Enum.filter(&is_map/1)

    encoded_snapshots =
      Enum.map(checkpoint_values, fn snapshot ->
        encoded = Jason.encode!(snapshot)
        assert byte_size(encoded) <= 163_840
        encoded
      end)

    combined = byte_size(Jason.encode!(encoded_snapshots))
    assert combined <= 327_680

    forbidden = ~w(authority authorization capability credential fence_token secret token)

    refute Enum.any?(checkpoint_values, fn value ->
             Enum.any?(Map.keys(value), fn key ->
               Enum.any?(forbidden, &String.contains?(to_string(key), &1))
             end)
           end)
  end

  defp assert_json_clean_context(context) when is_map(context) do
    Enum.each(context, fn {k, v} ->
      assert is_binary(k) or is_atom(k)
      assert json_clean_value?(v), "context key #{inspect(k)} is not JSON-clean: #{inspect(v)}"
    end)
  end

  defp json_clean_value?(value) do
    case value do
      %{} = map when not is_struct(map) ->
        Enum.all?(map, fn {k, v} -> (is_atom(k) or is_binary(k)) and json_clean_value?(v) end)

      list when is_list(list) ->
        Enum.all?(list, &json_clean_value?/1)

      v when is_binary(v) or is_number(v) or is_boolean(v) or is_nil(v) ->
        true

      _ ->
        false
    end
  end

  defp assert_opaque_handles(context) do
    ws = context["workspace_id"] || context[:workspace_id]
    worker = context["worker_session_id"] || context[:worker_session_id]

    if ws do
      assert is_binary(ws)
      refute String.contains?(ws, "#PID")
    end

    if worker do
      assert is_binary(worker)
      refute String.contains?(worker, "#PID")
    end
  end

  defp assert_closed_and_released(calls) do
    names = Enum.map(calls, fn {name, _} -> name end)
    assert "acp_close_session" in names
    assert "coding_workspace_release" in names

    release_args =
      calls
      |> Enum.filter(fn {name, _} -> name == "coding_workspace_release" end)
      |> Enum.map(fn {_, args} -> args end)

    assert length(release_args) == 1
  end

  defp assert_release_mode(calls, expected_mode) do
    assert {"coding_workspace_release", args} =
             Enum.find(calls, fn {name, _args} -> name == "coding_workspace_release" end)

    assert args["mode"] == expected_mode
  end

  defp assert_released(calls) do
    assert called?(calls, "coding_workspace_release")
  end

  defp assert_single_worker_session(calls, expected_send_count) do
    start_calls = Enum.filter(calls, fn {name, _args} -> name == "acp_start_session" end)
    send_calls = Enum.filter(calls, fn {name, _args} -> name == "acp_send_message" end)

    assert length(start_calls) == 1
    assert length(send_calls) == expected_send_count

    assert Enum.all?(send_calls, fn {_name, args} ->
             args["worker_session_id"] == "acp_worker_fixture_1"
           end)

    send_calls
  end

  defp assert_close_after_last_send_before_release(calls) do
    indexed_calls = Enum.with_index(calls)

    send_indices =
      for {{"acp_send_message", _args}, index} <- indexed_calls, do: index

    close_indices =
      for {{"acp_close_session", _args}, index} <- indexed_calls, do: index

    release_indices =
      for {{"coding_workspace_release", _args}, index} <- indexed_calls, do: index

    assert send_indices != []
    assert [close_index] = close_indices
    assert [release_index] = release_indices
    assert close_index > List.last(send_indices)
    assert release_index > close_index
  end

  defp assert_validation_inspections(calls, attempts) do
    inspect_calls =
      Enum.filter(calls, fn {name, _args} -> name == "coding_workspace_inspect" end)

    validation_captures =
      Enum.filter(inspect_calls, fn {_name, args} ->
        args["include_committable_tree"] == true
      end)

    assert length(inspect_calls) == attempts * 3
    assert length(validation_captures) == attempts
  end

  defp validation_captures do
    Process.get(:coding_change_validation_captures, [])
  end

  defp action_prompts(calls) do
    for {"acp_send_message", args} <- calls, do: args["prompt"]
  end

  defp action_calls(calls, action) do
    for {^action, args} <- calls, do: args
  end

  defp fixture_design(attempt) do
    "Fixture design attempt #{attempt}: update the owned module and run focused tests."
  end

  defp fixture_design_digest(attempt) do
    "sha256:" <> (:crypto.hash(:sha256, fixture_design(attempt)) |> Base.encode16(case: :lower))
  end

  defp fixture_design_artifact(attempt) do
    %{
      "path" => "/tmp/coding-design-attempt-#{attempt}.txt",
      "sha256" => String.replace_prefix(fixture_design_digest(attempt), "sha256:", ""),
      "byte_size" => byte_size(fixture_design(attempt)),
      "schema_version" => 1,
      "task_id" => "task_fixture",
      "design_attempt" => attempt
    }
  end

  defp assert_design_checkpoint_identity(open_args, await_args, plan, compilation, attempt) do
    identity_keys = ~w(
      work_packet
      packet_digest
      task_id
      task
      plan_fingerprint
      coding_plan_fingerprint
      workspace_id
      worker_session_id
      worker_provider_session_id
      design_attempt
      design_artifact
      design_digest
      run_deadline_unix_ms
    )

    assert Map.take(await_args, identity_keys) == Map.take(open_args, identity_keys)
    refute Map.has_key?(open_args, "design")
    refute Map.has_key?(await_args, "design")

    assert Map.take(open_args, identity_keys) == %{
             "work_packet" => plan.work_packet,
             "packet_digest" => plan.work_packet_digest,
             "task_id" => "task_fixture",
             "task" => plan.task,
             "plan_fingerprint" => compilation.plan_fingerprint,
             "coding_plan_fingerprint" => compilation.plan_fingerprint,
             "workspace_id" => "ws_fixture_1",
             "worker_session_id" => "acp_worker_fixture_1",
             "worker_provider_session_id" => "sess_1",
             "design_attempt" => attempt,
             "design_artifact" => fixture_design_artifact(attempt),
             "design_digest" => fixture_design_digest(attempt),
             "run_deadline_unix_ms" => @fixture_run_deadline_unix_ms
           }

    assert await_args["request_id"] == "irq_design_fixture_#{attempt}"

    assert open_args["timeout"] ===
             fixture_budget_values()["coding_budget.interaction_wait_ms"]

    refute Map.has_key?(await_args, "timeout")
    assert open_args["run_deadline_unix_ms"] == @fixture_run_deadline_unix_ms
    assert await_args["run_deadline_unix_ms"] == @fixture_run_deadline_unix_ms
    assert await_args["operation_id"] == "op_design_fixture_#{attempt}"
    assert await_args["owner_deadline_unix_ms"] == @fixture_run_deadline_unix_ms - 100

    expected_evidence =
      case open_args["design_council_run_id"] || await_args["design_council_run_id"] do
        run_id when is_binary(run_id) and run_id != "" ->
          %{"design_council_run_id" => run_id}

        _ ->
          %{}
      end

    assert await_args["evidence"] == expected_evidence
  end

  defp called?(calls, action_name), do: Enum.any?(calls, fn {n, _} -> n == action_name end)

  # Mirror CodingPlan.Compiler rewrite_worker_open for explicit resume plans:
  # static session_id plus optional fallback flag on open_worker only.
  defp explicit_resume_open_worker_dot(opts) do
    fallback? = Keyword.get(opts, :fallback, true)

    insert =
      if fallback? do
        ~s(param.use_pool="true",\n    param.session_id="provider-session-from-prior-task",\n    param.fallback_to_fresh_on_resume_unavailable=true,)
      else
        ~s(param.use_pool="true",\n    param.session_id="provider-session-from-prior-task",)
      end

    # Target only open_worker (not open_recovery_worker): the next attrs after
    # param.use_pool are unique to the initial open node in the packaged graph.
    original = load_dot()

    needle =
      ~s(param.use_pool="true",\n    output_prefix="worker",\n    max_retries="0"\n  ])

    replacement = insert <> ~s(\n    output_prefix="worker",\n    max_retries="0"\n  ])
    assert String.contains?(original, needle)
    String.replace(original, needle, replacement, global: false)
  end

  defp called_with_prompt?(calls, fragment) do
    Enum.any?(action_prompts(calls), fn prompt ->
      is_binary(prompt) and String.contains?(prompt, fragment)
    end)
  end

  # ---------------------------------------------------------------------------
  # Structural / compile
  # ---------------------------------------------------------------------------

  describe "coding-change-v1.dot structure" do
    test "parses strictly, compiles typed IR, and has no error diagnostics" do
      dot = load_dot()
      assert {:ok, graph} = Arbor.Orchestrator.parse(dot)

      structural = Arbor.Orchestrator.validate(graph)
      structural_errors = Enum.filter(structural, &(&1.severity == :error))
      assert structural_errors == [], "structural errors: #{inspect(structural_errors)}"

      assert {:ok, compiled} = Arbor.Orchestrator.compile(graph)
      assert compiled.compiled == true

      diagnostics = Arbor.Orchestrator.validate_typed(compiled, [])
      errors = Enum.filter(diagnostics, &(&1.severity == :error))
      assert errors == [], "unexpected error diagnostics: #{inspect(errors)}"
    end

    test "all exec actions resolve and never call coding_produce_reviewable_change" do
      graph = load_graph()

      exec_actions =
        graph.nodes
        |> Map.values()
        |> Enum.filter(
          &(Map.get(&1.attrs, "type") == "exec" and Map.get(&1.attrs, "target") == "action")
        )
        |> Enum.map(&Map.get(&1.attrs, "action"))
        |> Enum.reject(&is_nil/1)
        |> Enum.uniq()
        |> Enum.sort()

      assert Enum.sort(@exec_actions) == exec_actions
      refute "coding_produce_reviewable_change" in exec_actions
      refute "coding.produce_reviewable_change" in exec_actions

      # Resolve each name the same way ActionsExecutor does
      for action <- exec_actions do
        assert {:ok, mod} = ActionCatalog.name_to_module(action),
               "action #{action} does not resolve"

        assert is_atom(mod)
      end
    end

    test "acquire precedes mutation and cleanup branches through the reviewed retention policy" do
      graph = load_graph()
      assert graph.nodes["acquire_workspace"]
      assert graph.nodes["publish_workspace"]
      assert graph.nodes["release_workspace"]
      assert graph.nodes["close_worker"]

      publish = graph.nodes["publish_workspace"]
      assert publish.attrs["action"] == "coding_workspace_release"
      assert publish.attrs["context_keys"] == "workspace_id,mode,commit_hash,repo_path"

      release = graph.nodes["release_workspace"]
      assert release.attrs["action"] == "coding_workspace_release"
      assert release.attrs["context_keys"] == "workspace_id,mode"
      assert graph.nodes["route_release_mode"].attrs["fan_out"] == "false"
      assert graph.nodes["route_success_workspace_retention"].attrs["fan_out"] == "false"

      # Validation is the reviewed gate; underlying action is compiler-pinned.
      validate = graph.nodes["validate"]
      assert validate.attrs["action"] == "coding_reviewed_validation"
      assert validate.attrs["param.pinned_action"] == "mix_compile"

      capture = graph.nodes["capture_validation_workspace"]

      assert capture.attrs == %{
               "type" => "exec",
               "target" => "action",
               "action" => "coding_workspace_inspect",
               "context_keys" => "workspace_id",
               "param.include_committable_tree" => true,
               "output_prefix" => "validation_workspace",
               "max_retries" => "0"
             }

      assert graph.nodes["hoist_validation_candidate_tree_oid"].attrs["source_key"] ==
               "validation_workspace.committable_tree_oid"

      assert graph.nodes["hoist_validation_observed_at"].attrs["source_key"] ==
               "validation_workspace.committable_tree_observed_at"

      assert Enum.any?(
               graph.edges,
               &(&1.from == "prep_validation_path" and
                   &1.to == "capture_validation_workspace" and &1.attrs == %{})
             )

      assert Enum.any?(
               graph.edges,
               &(&1.from == "hoist_review_attestation_id" and
                   &1.to == "capture_validation_workspace" and &1.attrs == %{})
             )

      assert Enum.any?(
               graph.edges,
               &(&1.from == "hoist_validation_observed_at" and &1.to == "validate" and
                   &1.attrs["condition"] == "outcome=success")
             )

      # Commit path uses reviewed top-level action + operator interaction routing
      assert graph.nodes["commit_change"]
      refute Map.has_key?(graph.nodes["commit_change"].attrs, "project_interaction_control")
      assert graph.nodes["commit_change"].attrs["action"] == "coding_reviewed_commit"
      assert graph.nodes["prep_commit_message"].attrs["transform"] == "constant"
      assert graph.nodes["prep_commit_message"].attrs["expression"] == "Reviewed coding change"
      refute graph.nodes["prep_commit_message"].attrs["expression"] == "Coding agent change"

      assert graph.nodes["commit_change"].attrs["context_keys"] ==
               "path,message,workspace_dirty,head_commit,workspace_id,expected_workspace_fingerprint,expected_tree_oid,prior_commit"

      # No-change / declined terminals discard owned worktrees and retire
      # invocation-created branches when tip still equals the recorded base.
      assert graph.nodes["prep_release_mode_discard"]
      assert graph.nodes["prep_release_mode_discard"].attrs["expression"] == "discard"
      assert graph.nodes["prep_release_mode_discard"].attrs["output_key"] == "mode"

      refute Map.has_key?(graph.nodes, "adopt_head_commit")
      assert graph.nodes["route_commit_interaction"]
      assert graph.nodes["status_approval_denied"]
      assert graph.nodes["check_operator_rework_category_budget"]
      assert graph.nodes["check_operator_rework_total_budget"]

      # No production prefer_rework_exhausted switch
      refute Map.has_key?(graph.nodes, "status_review_requires_rework")
      assert graph.nodes["status_rework_exhausted"]
      assert graph.nodes["status_design_rework_exhausted"]
      assert graph.nodes["legacy_status_review_requires_rework"]
      refute Map.has_key?(graph.nodes, "legacy_status_operator_approval_rework")

      # Strict enum routers have explicit, single-path fallbacks. This keeps an
      # unconditional error edge from becoming a fan-out sibling.
      assert graph.nodes["route_review"].attrs["fan_out"] == "false"
      assert graph.nodes["route_commit_interaction"].attrs["fan_out"] == "false"
      assert graph.nodes["error_review_tier_invalid"]

      # Advisory terminal JSON is evidence-only; no worker-status outcome routers.
      refute Map.has_key?(graph.nodes, "extract_worker_status")
      refute Map.has_key?(graph.nodes, "route_worker_status")
      refute Map.has_key?(graph.nodes, "repair_worker_protocol")
      refute Map.has_key?(graph.nodes, "error_worker_protocol_invalid")
      refute Map.has_key?(graph.nodes, "reset_worker_turn_protocol_retry_count")
      refute Map.has_key?(graph.nodes, "status_declined")
      assert graph.nodes["parse_worker_terminal"]

      assert graph.nodes["parse_worker_terminal"].attrs["action"] ==
               "coding_worker_terminal_parse"

      assert graph.nodes["check_protocol_retry_budget"]
      assert graph.nodes["inc_protocol_retry_count"]
      assert graph.nodes["build_protocol_format_repair_prompt"]
      assert graph.nodes["mark_protocol_invalid_evidence"]
      refute Map.has_key?(graph.nodes, "reset_protocol_retry_count")
      assert graph.nodes["route_validation_interaction"]
      assert graph.nodes["inspect_workspace"]
      assert graph.nodes["capture_pre_turn_workspace"]
      assert graph.nodes["check_worker_stop_reason"]
      assert graph.nodes["check_workspace_exists"]
      assert graph.nodes["route_turn_progress"]
      assert graph.nodes["route_no_progress"]
      assert graph.nodes["error_worker_stop_reason_not_end_turn"]
      assert graph.nodes["error_workspace_missing"]
      assert graph.nodes["error_worker_turn_no_progress"]
      assert graph.nodes["init_protocol_retry_count"]

      for counter <-
            ~w(validation_rework_count review_rework_count operator_rework_count total_rework_count) do
        assert String.contains?(load_dot(), "output_key=\"#{counter}\"")
      end

      assert load_dot() =~ "output_key=\"protocol_retry_count\""
      refute load_dot() =~ "output_key=\"worker_turn_protocol_retry_count\""
      refute load_dot() =~ "worker_protocol_invalid_json_after_retry"
      assert load_dot() =~ "ONLY one valid JSON object and no prose or Markdown"
      assert load_dot() =~ "FORMAT REPAIR ONLY"
      refute load_dot() =~ "ONLY one JSON object"
      refute load_dot() =~ "ONLY a JSON object"
      refute load_dot() =~ "source_key=\"rework_count\""

      # Bind materialization to the exact commit produced by this run.
      load = graph.nodes["load_committed_change"]
      assert load.attrs["context_keys"] == "workspace_id,commit,prior_commit"

      assert graph.nodes["review_change"].attrs["context_keys"] ==
               "diff,files,branch,base_ref,intent,agent_id,workspace_id,commit_hash,review_cycle,finding_ledger,prior_candidate_commit,delta_diff,delta_files,delta_ranges,accepted_design,packet_constraints,packet_success_criteria"
    end
  end

  # ---------------------------------------------------------------------------
  # Compiled CodingPlan v2 design checkpoint behavior
  # ---------------------------------------------------------------------------

  describe "compiled CodingPlan v2 design checkpoint fixtures" do
    test "descriptor route resumes from immutable checkpoints before materialization" do
      crash =
        start_descriptor_crash_fixture(
          :checkpointed_node,
          "hoist_descriptor_commit_hash",
          "descriptor_before_materialize"
        )

      {engine_pid, monitor} = spawn_coding_engine(crash)

      assert_receive {:coding_change_store_held, :checkpointed_node, held}, 10_000
      assert "hoist_descriptor_commit_hash" in held.completed_nodes

      before_crash = Agent.get(crash.state, & &1)
      refute called?(before_crash.calls, "coding_candidate_materialize")
      assert length(action_calls(before_crash.calls, "acp_send_message")) == 1
      assert length(action_calls(before_crash.calls, "acp_close_session")) == 1
      assert before_crash.mutations == 0

      checkpoint = load_crash_checkpoint!(crash)
      assert checkpoint.current_node == "hoist_descriptor_commit_hash"

      for node <- ~w(
            checkpoint_candidate_materialization
            checkpoint_candidate_materialization_digest
            checkpoint_source_commit
            checkpoint_expected_tree
            checkpoint_workspace
            checkpoint_acquired_base
          ) do
        assert node in checkpoint.completed_nodes
      end

      values = checkpoint.context_values
      assert values["candidate_materialization"] == crash.descriptor
      assert values["candidate_materialization_digest"] == crash.descriptor_digest
      assert values["source_commit_oid"] == crash.descriptor["source_commit_oid"]
      assert values["expected_tree_oid"] == crash.descriptor["expected_tree_oid"]
      assert values["workspace_id"] == "ws_fixture_1"
      assert values["acquired_base_commit"] == "basecommit0001"
      assert values["candidate_source"] == "immutable_object"

      kill_coding_engine!(engine_pid, monitor)
      assert :ok = CrashHoldStore.release(crash.store_name)
      assert %Record{status: :interrupted} = await_interrupted!(crash)

      assert {:ok, result} = resume_descriptor_crash!(crash)
      assert result.context["status"] == "change_committed"
      assert_descriptor_crash_result(crash, result)
    end

    test "descriptor route resumes after checkpointed materialization without replay" do
      crash =
        start_descriptor_crash_fixture(
          :completed_progress,
          "materialize_candidate",
          "descriptor_after_materialize"
        )

      {engine_pid, monitor} = spawn_coding_engine(crash)

      assert_receive {:coding_change_store_held, :completed_progress, held}, 10_000
      assert held.effect["status"] == "completed"
      assert held.effect["node_id"] == "materialize_candidate"
      assert "materialize_candidate" in held.completed_nodes

      before_crash = Agent.get(crash.state, & &1)
      assert length(action_calls(before_crash.calls, "coding_candidate_materialize")) == 1
      assert before_crash.mutations == 0

      checkpoint = load_crash_checkpoint!(crash)
      assert checkpoint.current_node == "materialize_candidate"

      assert checkpoint.execution_digests["materialize_candidate"].execution_id ==
               held.effect["execution_id"]

      assert checkpoint.context_values["materialize.resource_id"] ==
               "validation_fixture_immutable_1"

      assert checkpoint.context_values["materialize.tree_oid"] ==
               crash.descriptor["expected_tree_oid"]

      assert checkpoint.context_values["materialize.observed_at"] ==
               "2026-07-22T12:00:00.000000Z"

      kill_coding_engine!(engine_pid, monitor)
      assert :ok = CrashHoldStore.release(crash.store_name)
      assert %Record{status: :interrupted} = await_interrupted!(crash)

      assert {:ok, result} = resume_descriptor_crash!(crash)
      assert result.context["status"] == "change_committed"
      assert_descriptor_crash_result(crash, result)
    end

    test "descriptor route closes design worker and preserves immutable identities end to end" do
      descriptor = descriptor_fixture()

      assert {{:ok, result}, calls, _plan, compilation} =
               run_compiled_v2_fixture(
                 :cross_app_capacity_then_complete,
                 "design_required",
                 %{
                   "validation_profile" => "cross_app",
                   "candidate_materialization" => descriptor
                 }
               )

      assert result.context["status"] == "change_committed",
             inspect(
               Map.take(result.context, ["status", "error", "current_node", "__completed_nodes__"]),
               pretty: true,
               limit: :infinity
             )

      assert result.context["validation_observed_at"] == "2026-07-22T12:00:00.000000Z"
      assert result.context["validation_candidate_tree_oid"] == descriptor["expected_tree_oid"]

      assert length(action_calls(calls, "coding_candidate_materialize")) == 2
      assert length(action_calls(calls, "acp_send_message")) == 1
      assert length(action_calls(calls, "acp_close_session")) == 1
      refute called?(calls, "coding_reviewed_commit")

      digest = compilation.initial_values["coding_plan_candidate_materialization_digest"]

      for materialize <- action_calls(calls, "coding_candidate_materialize") do
        assert materialize["candidate_materialization"] == descriptor
        assert materialize["pinned_descriptor_digest"] == digest
        assert materialize["candidate_materialization_digest"] == digest
        assert materialize["source_commit_oid"] == descriptor["source_commit_oid"]
        assert materialize["expected_tree_oid"] == descriptor["expected_tree_oid"]
        assert materialize["workspace_id"] == "ws_fixture_1"
        assert materialize["acquired_base_commit"] == "basecommit0001"
      end

      [first_validation | _] = action_calls(calls, "coding_reviewed_validation")
      [committed] = action_calls(calls, "coding_workspace_committed_change")
      [review] = action_calls(calls, "council_review_change")
      [publish] = action_calls(calls, "coding_workspace_release")

      for binding <- [first_validation, committed, review, publish] do
        assert binding["candidate_source"] == "immutable_object"
        assert binding["expected_tree_oid"] == descriptor["expected_tree_oid"]
        assert binding["candidate_materialization_digest"] == digest
        assert binding["acquired_base_commit"] == "basecommit0001"
        assert binding["validation_resource_id"] == "validation_fixture_immutable_1"
      end

      for binding <- [committed, review, publish] do
        assert binding["evidence_ref"] ==
                 "refs/arbor/evidence/task_fixture/ws_fixture_1"
      end

      close_index = call_index!(calls, "acp_close_session")
      materialize_index = call_index!(calls, "coding_candidate_materialize")
      assert close_index < materialize_index

      refute calls
             |> Enum.drop(close_index + 1)
             |> Enum.any?(fn {name, _args} -> name == "acp_send_message" end)
    end

    test "security regression: descriptor route cannot materialize while worker close is unsettled" do
      assert {{:ok, result}, calls, _plan, _compilation} =
               run_compiled_v2_fixture(
                 :descriptor_close_in_progress,
                 "design_required",
                 %{
                   "validation_profile" => "cross_app",
                   "candidate_materialization" => descriptor_fixture()
                 }
               )

      assert result.context["status"] == "pipeline_error"
      assert result.context["error"] == "descriptor_worker_close_failed"
      assert length(action_calls(calls, "acp_close_session")) == 1
      refute called?(calls, "coding_candidate_materialize")
      refute called?(calls, "coding_reviewed_validation")
    end

    test "descriptor validation failure keeps owner observation evidence and typed status" do
      descriptor = descriptor_fixture()

      assert {{:ok, result}, calls, _plan, _compilation} =
               run_compiled_v2_fixture(
                 :descriptor_validation_failed,
                 "design_required",
                 %{
                   "validation_profile" => "cross_app",
                   "candidate_materialization" => descriptor
                 }
               )

      assert result.context["status"] == "validation_failed"
      refute result.context["status"] == "task_runner_failed"
      assert result.context["validation_observed_at"] == "2026-07-22T12:00:00.000000Z"
      assert result.context["validation_candidate_tree_oid"] == descriptor["expected_tree_oid"]
      assert length(action_calls(calls, "coding_candidate_materialize")) == 1
      assert called?(calls, "coding_reviewed_validation")
      refute called?(calls, "coding_reviewed_commit")
    end

    test "descriptor route rejects a workspace that moves after immutable materialization" do
      assert {{:ok, result}, calls, _plan, _compilation} =
               run_compiled_v2_fixture(
                 :descriptor_workspace_moved_after_materialization,
                 "design_required",
                 %{
                   "validation_profile" => "cross_app",
                   "candidate_materialization" => descriptor_fixture()
                 }
               )

      assert result.context["status"] == "pipeline_error"
      assert result.context["error"] == "descriptor_workspace_moved"
      assert length(action_calls(calls, "coding_candidate_materialize")) == 1
      refute called?(calls, "coding_reviewed_validation")
      refute called?(calls, "coding_workspace_committed_change")
      refute called?(calls, "council_review_change")
    end

    test "approval freezes the WorkPacket and accepted evidence into implementation" do
      assert {{:ok, result}, calls, plan, compilation} =
               run_compiled_v2_fixture(:design_approved, "design_required")

      assert result.context["status"] == "change_committed"
      assert result.context["accepted_design"] == fixture_design(1)
      assert result.context["accepted_design_digest"] == fixture_design_digest(1)

      [open_args] = action_calls(calls, "coding_design_checkpoint_open")
      [await_args] = action_calls(calls, "coding_design_checkpoint_await")
      assert_design_checkpoint_identity(open_args, await_args, plan, compilation, 1)

      assert [{"council_review_change", review_args}] =
               Enum.filter(calls, fn {name, _args} -> name == "council_review_change" end)

      assert review_args["accepted_design"] == fixture_design(1)
      assert review_args["packet_constraints"] == ["touch only owned files"]
      assert review_args["packet_success_criteria"] == ["focused tests pass"]
      assert {:ok, request} = Arbor.Actions.Council.build_code_review_request(review_args)

      refute Arbor.Contracts.Consensus.CodeReviewRequest.prompt_text(request) =~
               "Approved design:"

      assert Arbor.Contracts.Consensus.CodeReviewRequest.prompt_conformance_text(request) =~
               "Approved design:\n#{fixture_design(1)}"

      [design_prompt, implementation_prompt] = action_prompts(calls)
      assert design_prompt =~ "DESIGN PHASE ONLY"

      assert {:ok, work_packet_json} = WorkPacket.canonical_bytes(plan.work_packet)
      assert implementation_prompt =~ "IMPLEMENTATION PHASE"
      assert implementation_prompt =~ work_packet_json
      assert implementation_prompt =~ fixture_design(1)
      assert implementation_prompt =~ fixture_design_digest(1)
      assert implementation_prompt =~ "fixture-design-checkpoint"
      assert implementation_prompt =~ "irq_design_fixture_1"
      assert_closed_and_released(calls)
    end

    test "ACP progress prose plus an identical duplicated terminal envelope reaches approval" do
      assert {{:ok, result}, calls, _plan, _compilation} =
               run_compiled_v2_fixture(:design_streamed_duplicate_envelope, "design_required")

      assert result.context["status"] == "change_committed"
      assert result.context["accepted_design"] == fixture_design(1)
      assert result.context["accepted_design_digest"] == fixture_design_digest(1)
      assert length(action_calls(calls, "coding_design_envelope_parse")) == 1
      assert length(action_calls(calls, "coding_design_checkpoint_open")) == 1
      assert length(action_calls(calls, "coding_design_checkpoint_await")) == 1
      assert_closed_and_released(calls)
    end

    test "malformed design envelope is repaired once in the same worker session" do
      assert {{:ok, result}, calls, plan, compilation} =
               run_compiled_v2_fixture(:malformed_design_then_valid_repair, "design_required")

      assert result.context["status"] == "change_committed"
      assert result.context["accepted_design"] == fixture_design(1)
      assert result.context["accepted_design_digest"] == fixture_design_digest(1)
      assert result.context["design_attempt"] == 1
      assert result.context["design_envelope_retry_count"] == 1

      [initial_prompt, repair_prompt, implementation_prompt] = action_prompts(calls)
      assert initial_prompt =~ "DESIGN PHASE ONLY"
      assert repair_prompt =~ "DESIGN ENVELOPE REPAIR ONLY"
      assert implementation_prompt =~ "IMPLEMENTATION PHASE"

      assert length(action_calls(calls, "coding_design_envelope_parse")) == 2
      [open_args] = action_calls(calls, "coding_design_checkpoint_open")
      [await_args] = action_calls(calls, "coding_design_checkpoint_await")
      assert_design_checkpoint_identity(open_args, await_args, plan, compilation, 1)
      assert length(action_calls(calls, "acp_close_session")) == 1
      assert_single_worker_session(calls, 3)
      assert_close_after_last_send_before_release(calls)
      assert_closed_and_released(calls)
    end

    test "oversized design is repaired with the admitted size contract in the same session" do
      assert {{:ok, result}, calls, _plan, _compilation} =
               run_compiled_v2_fixture(:oversized_design_then_bounded_repair, "design_required")

      assert result.context["status"] == "change_committed"
      assert result.context["accepted_design"] == fixture_design(1)
      assert result.context["design_attempt"] == 1
      assert result.context["design_envelope_retry_count"] == 1

      [initial_prompt, repair_prompt, implementation_prompt] = action_prompts(calls)
      refute initial_prompt =~ "12,000 UTF-8 bytes"

      assert initial_prompt =~
               "hard admission limit is #{HostReview.coding_design_max_bytes()} bytes"

      assert repair_prompt =~ "condense an oversized design"

      assert repair_prompt =~
               "hard admission limit is #{HostReview.coding_design_max_bytes()} bytes"

      assert implementation_prompt =~ "IMPLEMENTATION PHASE"

      assert length(action_calls(calls, "coding_design_envelope_parse")) == 2
      assert_single_worker_session(calls, 3)
      assert_close_after_last_send_before_release(calls)
      assert_closed_and_released(calls)
    end

    test "a mutating envelope-repair turn fails before its response is parsed" do
      assert {{:ok, result}, calls, _plan, _compilation} =
               run_compiled_v2_fixture(:design_repair_mutates_workspace, "design_required")

      assert result.context["status"] == "pipeline_error"
      assert result.context["error"] == "design_turn_modified_workspace"
      assert result.context["design_attempt"] == 1
      assert result.context["design_envelope_retry_count"] == 1

      [initial_prompt, repair_prompt] = action_prompts(calls)
      assert initial_prompt =~ "DESIGN PHASE ONLY"
      assert repair_prompt =~ "DESIGN ENVELOPE REPAIR ONLY"

      assert length(action_calls(calls, "coding_design_envelope_parse")) == 1
      assert action_calls(calls, "coding_design_checkpoint_open") == []
      assert action_calls(calls, "coding_design_checkpoint_await") == []
      assert_single_worker_session(calls, 2)
      assert_close_after_last_send_before_release(calls)
      refute called?(calls, "mix_compile")
      assert_closed_and_released(calls)
    end

    test "design rework reuses worker, provider session, and workspace while incrementing attempts" do
      assert {{:ok, result}, calls, plan, compilation} =
               run_compiled_v2_fixture(:design_rework_then_approved, "design_required")

      assert result.context["status"] == "change_committed"
      assert result.context["design_attempt"] == 2
      assert result.context["design_envelope_retry_count"] == 0
      assert result.context["design_rework_count"] == 1
      assert result.context["total_rework_count"] == "0"
      assert result.context["rework_kind"] == "design_checkpoint"

      assert [first_open, second_open] = action_calls(calls, "coding_design_checkpoint_open")
      assert [first_await, second_await] = action_calls(calls, "coding_design_checkpoint_await")
      assert_design_checkpoint_identity(first_open, first_await, plan, compilation, 1)
      assert_design_checkpoint_identity(second_open, second_await, plan, compilation, 2)

      for args <- [first_open, second_open] do
        assert args["workspace_id"] == "ws_fixture_1"
        assert args["worker_session_id"] == "acp_worker_fixture_1"
        assert args["worker_provider_session_id"] == "sess_1"
      end

      assert_single_worker_session(calls, 3)
      assert_closed_and_released(calls)
    end

    test "protocol repair and semantic rework keep independent counters and continuity" do
      assert {{:ok, result}, calls, plan, compilation} =
               run_compiled_v2_fixture(
                 :protocol_repair_then_design_rework,
                 "design_required"
               )

      assert result.context["status"] == "change_committed"
      assert result.context["design_attempt"] == 2
      assert result.context["design_envelope_retry_count"] == 1
      assert result.context["design_rework_count"] == 1
      assert result.context["total_rework_count"] == "0"
      assert result.context["rework_kind"] == "design_checkpoint"
      assert result.context["accepted_design"] == fixture_design(2)
      assert result.context["accepted_design_digest"] == fixture_design_digest(2)

      assert [
               initial_prompt,
               first_repair_prompt,
               semantic_rework_prompt,
               second_repair_prompt,
               implementation_prompt
             ] = action_prompts(calls)

      assert initial_prompt =~ "DESIGN PHASE ONLY"
      assert first_repair_prompt =~ "DESIGN ENVELOPE REPAIR ONLY"
      assert semantic_rework_prompt =~ "DESIGN REWORK PHASE ONLY"
      assert second_repair_prompt =~ "DESIGN ENVELOPE REPAIR ONLY"
      assert implementation_prompt =~ "IMPLEMENTATION PHASE"
      assert implementation_prompt =~ fixture_design(2)

      assert length(action_calls(calls, "coding_design_envelope_parse")) == 4
      assert [first_open, second_open] = action_calls(calls, "coding_design_checkpoint_open")
      assert [first_await, second_await] = action_calls(calls, "coding_design_checkpoint_await")
      assert_design_checkpoint_identity(first_open, first_await, plan, compilation, 1)
      assert_design_checkpoint_identity(second_open, second_await, plan, compilation, 2)

      for args <- [first_open, second_open] do
        assert args["workspace_id"] == "ws_fixture_1"
        assert args["worker_session_id"] == "acp_worker_fixture_1"
        assert args["worker_provider_session_id"] == "sess_1"
      end

      assert_single_worker_session(calls, 5)
      assert_close_after_last_send_before_release(calls)
      assert_closed_and_released(calls)
    end

    for max_cycles <- 0..2 do
      test "design rework exhausts deterministically at bound #{max_cycles}" do
        max_cycles = unquote(max_cycles)

        assert {{:ok, result}, calls, _plan, _compilation} =
                 run_compiled_v2_fixture(
                   :design_rework_always,
                   "design_required",
                   %{"rework" => %{"max_cycles" => max_cycles}},
                   max_steps: 300
                 )

        assert result.context["status"] == "design_rework_exhausted"
        assert result.context["error"] == "design_checkpoint_rework_exhausted"
        assert result.context["approval_note"] == "Clarify the focused test coverage."
        assert "hoist_design_decision_note" in result.completed_nodes
        assert result.context["design_attempt"] == max_cycles + 1
        assert to_string(result.context["design_rework_count"]) == Integer.to_string(max_cycles)
        assert result.context["total_rework_count"] == "0"
        assert result.context["rework_kind"] in [nil, "design_checkpoint"]
        assert length(action_calls(calls, "coding_design_checkpoint_open")) == max_cycles + 1
        assert length(action_calls(calls, "coding_design_checkpoint_await")) == max_cycles + 1
        assert length(action_prompts(calls)) == max_cycles + 1
        assert_single_worker_session(calls, max_cycles + 1)
        refute called?(calls, "mix_compile")
        refute called?(calls, "coding_reviewed_commit")
        assert_closed_and_released(calls)
      end
    end

    test "two design reworks preserve the first post-implementation repair" do
      assert {{:ok, result}, calls, _plan, _compilation} =
               run_compiled_v2_fixture(
                 :design_rework_twice_then_validation_rework,
                 "design_required",
                 %{"rework" => %{"max_cycles" => 2}},
                 max_steps: 300
               )

      assert result.context["status"] == "change_committed"
      assert result.context["design_attempt"] == 3
      assert result.context["design_rework_count"] == 2
      assert result.context["validation_rework_count"] == 1
      assert result.context["total_rework_count"] == 1
      assert result.context["rework_kind"] == "validation"
      assert result.context["rework_iteration"] == 1
      assert result.context["accepted_design"] == fixture_design(3)
      assert result.context["accepted_design_digest"] == fixture_design_digest(3)

      [
        initial_prompt,
        first_design_rework_prompt,
        second_design_rework_prompt,
        implementation_prompt,
        validation_rework_prompt
      ] =
        action_prompts(calls)

      assert initial_prompt =~ "DESIGN PHASE ONLY"
      assert first_design_rework_prompt =~ "DESIGN REWORK PHASE ONLY"
      assert second_design_rework_prompt =~ "DESIGN REWORK PHASE ONLY"
      assert implementation_prompt =~ "IMPLEMENTATION PHASE"
      assert validation_rework_prompt =~ "Structured validation feedback JSON"

      assert length(action_calls(calls, "coding_design_checkpoint_open")) == 3
      assert length(action_calls(calls, "coding_reviewed_validation")) == 2
      assert_single_worker_session(calls, 5)
      assert_closed_and_released(calls)
    end

    test "design denial uses the existing approval_denied terminal path" do
      assert {{:ok, result}, calls, _plan, _compilation} =
               run_compiled_v2_fixture(:design_denied, "design_required")

      assert result.context["status"] == "approval_denied"
      assert "status_approval_denied" in result.completed_nodes
      assert length(action_calls(calls, "coding_design_checkpoint_open")) == 1
      assert length(action_calls(calls, "coding_design_checkpoint_await")) == 1
      refute called?(calls, "mix_compile")
      refute called?(calls, "coding_reviewed_commit")
      assert length(action_prompts(calls)) == 1
      assert_closed_and_released(calls)
    end

    test "design checkpoint timeout is a pipeline error" do
      assert {{:ok, result}, calls, _plan, _compilation} =
               run_compiled_v2_fixture(:design_timeout, "design_required")

      assert result.context["status"] == "pipeline_error"
      assert result.context["error"] == "design_checkpoint_timeout"
      assert "error_design_checkpoint_timeout" in result.completed_nodes
      assert length(action_calls(calls, "coding_design_checkpoint_open")) == 1
      assert length(action_calls(calls, "coding_design_checkpoint_await")) == 1
      refute called?(calls, "mix_compile")
      assert_closed_and_released(calls)
    end

    test "two malformed design envelopes exhaust the repair budget and fail closed" do
      assert {{:ok, result}, calls, _plan, _compilation} =
               run_compiled_v2_fixture(:malformed_design_output, "design_required")

      assert result.context["status"] == "pipeline_error"
      assert result.context["error"] == "design_response_invalid"
      assert result.context["design_attempt"] == 1
      assert result.context["design_envelope_retry_count"] == 1
      assert length(action_calls(calls, "coding_design_envelope_parse")) == 2
      assert action_calls(calls, "coding_design_checkpoint_open") == []
      assert action_calls(calls, "coding_design_checkpoint_await") == []
      assert length(action_calls(calls, "acp_close_session")) == 1
      assert_single_worker_session(calls, 2)
      refute called?(calls, "mix_compile")
      assert_closed_and_released(calls)
    end

    test "design workspace mutation fails closed before envelope repair or checkpoint open" do
      assert {{:ok, result}, calls, _plan, _compilation} =
               run_compiled_v2_fixture(:design_mutates_workspace, "design_required")

      assert result.context["status"] == "pipeline_error"
      assert result.context["error"] == "design_turn_modified_workspace"
      assert action_calls(calls, "coding_design_envelope_parse") == []
      assert action_calls(calls, "coding_design_checkpoint_open") == []
      assert action_calls(calls, "coding_design_checkpoint_await") == []
      assert_single_worker_session(calls, 1)
      refute called?(calls, "mix_compile")
      assert_closed_and_released(calls)
    end

    test "version 2 direct policy keeps the existing implementation-only route" do
      assert {{:ok, result}, calls, _plan, _compilation} =
               run_compiled_v2_fixture(:change_committed, "direct")

      assert result.context["status"] == "change_committed"
      assert action_calls(calls, "coding_design_checkpoint_open") == []
      assert action_calls(calls, "coding_design_checkpoint_await") == []
      assert_single_worker_session(calls, 1)
      assert_closed_and_released(calls)

      assert [{"council_review_change", review_args}] =
               Enum.filter(calls, fn {name, _args} -> name == "council_review_change" end)

      assert review_args["accepted_design"] in [nil, ""] or
               not Map.has_key?(review_args, "accepted_design")

      assert review_args["packet_constraints"] == ["touch only owned files"]
      assert review_args["packet_success_criteria"] == ["focused tests pass"]
      assert {:ok, request} = Arbor.Actions.Council.build_code_review_request(review_args)
      shared = Arbor.Contracts.Consensus.CodeReviewRequest.prompt_text(request)
      conformance = Arbor.Contracts.Consensus.CodeReviewRequest.prompt_conformance_text(request)
      refute shared =~ "no approved design; constraints only"
      assert conformance =~ "no approved design; constraints only"
    end

    test "version 2 direct validation approval rework threads exact note and request id into ACP prompt" do
      assert {{:ok, result}, calls, _plan, _compilation} =
               run_compiled_v2_fixture(:validation_approval_rework, "direct")

      assert result.context["status"] == "change_committed"
      assert result.context["validation_rework_count"] in [1, "1"]
      assert result.context["approval_request_id"] == "irq_validation_rework_1"
      assert result.context["approval_note"] == "fix the failing assertion"

      assert [{"acp_send_message", _initial}, {"acp_send_message", rework}] =
               Enum.filter(calls, fn {name, _args} -> name == "acp_send_message" end)

      # Regression: context alone is insufficient — the same-session ACP prompt must
      # carry the exact operator rework note and request id after compiler rewrite.
      assert rework["prompt"] =~
               "Operator approval note (when present): fix the failing assertion"

      assert rework["prompt"] =~
               "Approval request id (when present): irq_validation_rework_1"

      assert rework["prompt"] =~ "Structured validation feedback JSON"
      assert_single_worker_session(calls, 2)
      assert_closed_and_released(calls)
    end
  end

  describe "compiled CodingPlan v2 design_gate routing" do
    test "design_gate=council approve loads the artifact without opening the operator checkpoint" do
      assert {{:ok, result}, calls, plan, compilation} =
               run_compiled_v2_design_gate_fixture(:design_approved, "council", %{
                 "budgets" => %{"wall_clock_ms" => 28_800_000}
               })

      assert result.context["status"] == "change_committed"
      assert result.context["accepted_design"] == fixture_design(1)
      assert result.context["accepted_design_council_run_id"] == "council_run_fixture"

      review_context_json =
        compilation.initial_values["coding_plan_design_review_context_json"]

      review_context = Jason.decode!(review_context_json)
      assert plan.budgets["wall_clock_ms"] == 28_800_000
      assert review_context["budgets"]["wall_clock_ms"] == 28_800_000
      assert review_context["plan_fingerprint"] == compilation.plan_fingerprint

      [design_prompt | _rest] = action_prompts(calls)
      assert design_prompt =~ review_context_json

      [council_args] = action_calls(calls, "coding_design_council_review")
      assert council_args["plan_review_context_json"] == review_context_json
      assert council_args["plan_fingerprint"] == compilation.plan_fingerprint

      assert result.context["accepted_design_evidence"]["design_council_run_id"] ==
               "council_run_fixture"

      assert length(action_calls(calls, "coding_design_council_review")) == 1
      assert action_calls(calls, "coding_design_checkpoint_open") == []
      assert action_calls(calls, "coding_design_checkpoint_await") == []
      assert length(action_calls(calls, "coding_design_artifact_load")) == 1
      assert "load_design_artifact" in result.completed_nodes
      assert "hoist_accepted_design_council_run_id" in result.completed_nodes
      refute "open_design_checkpoint" in result.completed_nodes
      assert_closed_and_released(calls)
    end

    test "design_gate=council rework spends the design budget with the council note" do
      assert {{:ok, result}, calls, _plan, _compilation} =
               run_compiled_v2_design_gate_fixture(:design_council_rework, "council")

      assert result.context["status"] == "change_committed"
      assert result.context["design_attempt"] == 2
      assert result.context["design_rework_count"] == 1
      assert result.context["approval_note"] == "Name the missing capability check."
      assert result.context["rework_kind"] == "design_checkpoint"

      assert [_first_prompt, rework_prompt, _implementation_prompt] = action_prompts(calls)
      assert rework_prompt =~ "Name the missing capability check."

      assert length(action_calls(calls, "coding_design_council_review")) == 2
      assert action_calls(calls, "coding_design_checkpoint_open") == []
      assert "hoist_design_decision_note" in result.completed_nodes
      assert_closed_and_released(calls)
    end

    test "design_gate=council_then_operator approve opens the operator checkpoint" do
      assert {{:ok, result}, calls, plan, compilation} =
               run_compiled_v2_design_gate_fixture(:design_approved, "council_then_operator")

      assert result.context["status"] == "change_committed"
      assert result.context["accepted_design"] == fixture_design(1)
      assert result.context["accepted_design_council_run_id"] == "council_run_fixture"

      assert length(action_calls(calls, "coding_design_council_review")) == 1
      [open_args] = action_calls(calls, "coding_design_checkpoint_open")
      [await_args] = action_calls(calls, "coding_design_checkpoint_await")
      assert_design_checkpoint_identity(open_args, await_args, plan, compilation, 1)
      assert open_args["design_council_run_id"] == "council_run_fixture"
      assert "open_design_checkpoint" in result.completed_nodes
      assert "council_review_design" in result.completed_nodes
      assert_closed_and_released(calls)
    end

    test "absent design_gate keeps today's operator-only checkpoint path" do
      assert {{:ok, result}, calls, _plan, _compilation} =
               run_compiled_v2_fixture(:design_approved, "design_required")

      assert result.context["status"] == "change_committed"
      assert action_calls(calls, "coding_design_council_review") == []
      assert length(action_calls(calls, "coding_design_checkpoint_open")) == 1
      assert length(action_calls(calls, "coding_design_checkpoint_await")) == 1
      refute "council_review_design" in result.completed_nodes
      refute Map.has_key?(result.context, "coding_plan_design_gate")
      assert_closed_and_released(calls)
    end

    test "design_gate=operator keeps today's operator-only checkpoint path" do
      assert {{:ok, result}, calls, _plan, _compilation} =
               run_compiled_v2_design_gate_fixture(:design_approved, "operator")

      assert result.context["status"] == "change_committed"
      assert action_calls(calls, "coding_design_council_review") == []
      assert length(action_calls(calls, "coding_design_checkpoint_open")) == 1
      refute "council_review_design" in result.completed_nodes
      refute Map.has_key?(result.context, "coding_plan_design_gate")
      assert_closed_and_released(calls)
    end

    test "council failure is an explicit error, not an approval" do
      assert {{:ok, result}, calls, _plan, _compilation} =
               run_compiled_v2_design_gate_fixture(:design_council_failed, "council")

      assert result.context["status"] == "pipeline_error"
      assert result.context["error"] == "design_council_failed"
      assert "error_design_council_failed" in result.completed_nodes
      assert action_calls(calls, "coding_design_checkpoint_open") == []
      assert action_calls(calls, "coding_design_artifact_load") == []
      refute called?(calls, "mix_compile")
      assert_closed_and_released(calls)
    end
  end

  # ---------------------------------------------------------------------------
  # Deterministic terminal-path fixtures
  # ---------------------------------------------------------------------------

  describe "terminal path fixtures" do
    for {scenario, status, overrides, retain_mode, remove_mode} <- [
          # no_changes / declined always discard (branch retirement when eligible);
          # retain_workspace only gates successful candidate outcomes.
          {:no_changes, "no_changes", %{}, "discard", "discard"},
          {:narrative_no_changes, "no_changes", %{}, "discard", "discard"},
          {:validation_failed, "validation_failed", %{}, "retain", "retain"},
          {:review_requires_rework, "rework_exhausted", %{}, "retain", "retain"},
          {:commit_approval_denied, "approval_denied", %{}, "retain", "retain"},
          {:review_rejected, "review_rejected", %{}, "retain", "retain"},
          {:review_failed, "review_failed", %{}, "retain", "retain"},
          {:pr_failed, "pr_failed", %{"open_pr" => "true"}, "retain", "retain"},
          {:implement_hard_fail, "pipeline_error", %{}, "retain", "retain"},
          {:worker_open_failed, "pipeline_error", %{}, "retain", "retain"},
          {:change_committed, "change_committed", %{}, "publish_retain", "publish"},
          {:narrative_changed, "change_committed", %{}, "publish_retain", "publish"},
          {:pr_created, "pr_created", %{"open_pr" => "true"}, "publish_retain", "publish"},
          {:human_review_required, "human_review_required", %{}, "publish_retain", "publish"}
        ] do
      test "#{scenario} release mode follows retain_workspace" do
        for {retain_workspace, expected_mode} <- [
              {"true", unquote(retain_mode)},
              {"false", unquote(remove_mode)}
            ] do
          initial =
            Map.put(unquote(Macro.escape(overrides)), "retain_workspace", retain_workspace)

          assert {{:ok, result}, calls} = run_fixture(unquote(scenario), initial)
          assert result.context["status"] == unquote(status)
          assert_release_mode(calls, expected_mode)
        end
      end
    end

    test "unknown terminal status retains instead of dead-ending before release" do
      unknown_status_dot =
        String.replace(
          load_dot(),
          ~s(expression="change_committed"),
          ~s(expression="unknown_terminal"),
          global: false
        )

      assert {{:ok, result}, calls} = run_fixture(:change_committed, %{}, unknown_status_dot)
      assert result.context["status"] == "unknown_terminal"
      assert "route_release_mode" in result.completed_nodes
      assert "prep_release_mode_retain" in result.completed_nodes
      assert_release_mode(calls, "retain")
    end

    test "malformed retain_workspace publishes and retains instead of dead-ending" do
      assert {{:ok, result}, calls} =
               run_fixture(:change_committed, %{"retain_workspace" => "malformed"})

      assert result.context["status"] == "change_committed"
      assert "route_success_workspace_retention" in result.completed_nodes
      assert "prep_release_mode_publish_retain" in result.completed_nodes
      assert "publish_workspace" in result.completed_nodes
      assert_release_mode(calls, "publish_retain")
    end

    test "narrative worker text with unchanged workspace returns no_changes" do
      assert {{:ok, result}, calls} = run_fixture(:narrative_no_changes)
      assert result.context["status"] == "no_changes"
      assert result.context["protocol_retry_count"] in [1, "1"]
      assert called?(calls, "coding_workspace_inspect")
      assert_single_worker_session(calls, 2)
      assert called_with_prompt?(calls, "FORMAT REPAIR ONLY")
      assert_closed_and_released(calls)
      assert_json_clean_context(result.context)
      assert_opaque_handles(result.context)
      refute called?(calls, "mix_compile")
      refute called?(calls, "coding_reviewed_commit")
      refute called_with_prompt?(calls, "ONLY one JSON object")
      refute called_with_prompt?(calls, "ONLY a JSON object")
    end

    test "no_changes when HEAD equals base and clean" do
      assert {{:ok, result}, calls} = run_fixture(:no_changes)
      assert result.context["status"] == "no_changes"
      assert result.context["protocol_retry_count"] == "0"
      assert called?(calls, "coding_workspace_inspect")
      assert_closed_and_released(calls)
      assert_json_clean_context(result.context)
      refute called?(calls, "mix_compile")
      refute called?(calls, "coding_reviewed_commit")
    end

    test "max_tokens stop_reason is pipeline_error with retain and worker close" do
      assert {{:ok, result}, calls} = run_fixture(:max_tokens_stop)
      assert result.context["status"] == "pipeline_error"
      assert result.context["error"] == "worker_stop_reason_not_end_turn"
      assert "error_worker_stop_reason_not_end_turn" in result.completed_nodes
      assert "close_worker" in result.completed_nodes
      assert_release_mode(calls, "retain")
      refute called?(calls, "mix_compile")
      refute called?(calls, "coding_reviewed_commit")
      assert_closed_and_released(calls)
    end

    test "missing stop_reason is pipeline_error with retain and worker close" do
      assert {{:ok, result}, calls} = run_fixture(:missing_stop_reason)
      assert result.context["status"] == "pipeline_error"
      assert result.context["error"] == "worker_stop_reason_not_end_turn"
      assert "close_worker" in result.completed_nodes
      assert_release_mode(calls, "retain")
      refute called?(calls, "mix_compile")
      assert_closed_and_released(calls)
    end

    test "missing workspace after end_turn is pipeline_error, not no_changes" do
      assert {{:ok, result}, calls} = run_fixture(:missing_workspace)
      assert result.context["status"] == "pipeline_error"
      assert result.context["error"] == "workspace_missing"
      assert "error_workspace_missing" in result.completed_nodes
      refute result.context["status"] == "no_changes"
      assert_release_mode(calls, "retain")
      refute called?(calls, "mix_compile")
      assert_closed_and_released(calls)
    end

    test "missing workspace before a worker send is pipeline_error and never dispatches the turn" do
      assert {{:ok, result}, calls} = run_fixture(:missing_workspace_before_send)
      assert result.context["status"] == "pipeline_error"
      assert result.context["error"] == "workspace_missing"
      assert "check_pre_turn_workspace_exists" in result.completed_nodes
      assert "error_workspace_missing" in result.completed_nodes
      refute called?(calls, "acp_send_message")
      refute called?(calls, "mix_compile")
      assert_release_mode(calls, "retain")
      assert_closed_and_released(calls)
    end

    test "rework no-op after candidate is pipeline_error and does not re-present prior work" do
      assert {{:ok, result}, calls} = run_fixture(:rework_no_progress)
      assert result.context["status"] == "pipeline_error"
      assert result.context["error"] == "worker_turn_no_progress"
      assert result.context["total_rework_count"] == 1
      assert "error_worker_turn_no_progress" in result.completed_nodes
      assert_release_mode(calls, "retain")
      # First turn validates once; rework no-op never re-validates or commits.
      assert Enum.count(calls, fn {name, _} -> name == "coding_reviewed_validation" end) == 1
      refute called?(calls, "coding_reviewed_commit")
      assert_single_worker_session(calls, 2)
      assert_closed_and_released(calls)
    end

    test "rework progress continues validation and does not use worker prose control" do
      assert {{:ok, result}, calls} = run_fixture(:rework_with_progress)
      assert result.context["status"] == "change_committed"
      assert result.context["total_rework_count"] == 1
      assert result.context["validation_rework_count"] == 1
      refute Map.has_key?(result.context, "error")
      assert Enum.count(calls, fn {name, _} -> name == "coding_reviewed_validation" end) == 2
      assert called?(calls, "coding_reviewed_commit")
      assert_single_worker_session(calls, 2)
      assert_closed_and_released(calls)
    end

    test "steering prompts request old-graph-compatible terminal JSON while remaining advisory" do
      assert {{:ok, result}, calls} = run_fixture(:change_committed)
      assert result.context["status"] == "change_committed"
      prompts = action_prompts(calls)
      assert Enum.at(prompts, 0) =~ "ONLY one valid JSON object and no prose or Markdown"
      assert Enum.at(prompts, 0) =~ ~s({\"status\":\"implemented\",\"summary\":\"what changed\"})

      assert Enum.at(prompts, 0) =~
               ~s({\"status\":\"declined\",\"summary\":\"why no change was made\"})

      assert Enum.at(prompts, 0) =~ "advisory only"
      refute Enum.at(prompts, 0) =~ "ONLY one JSON object"
      refute called_with_prompt?(calls, "ONLY a JSON object")
    end

    test "repeated validation failure exhausts only the validation retry" do
      assert {{:ok, result}, calls} = run_fixture(:validation_failed)
      assert result.context["status"] == "validation_failed"
      assert result.context["validation_rework_count"] == 1
      assert result.context["review_rework_count"] == "0"
      assert result.context["total_rework_count"] == 1
      assert result.context["rework_kind"] == "validation"
      assert result.context["rework_iteration"] == 1
      assert_closed_and_released(calls)

      validate_calls = Enum.count(calls, fn {n, _} -> n == "coding_reviewed_validation" end)
      assert validate_calls == 2

      prompts = action_prompts(calls)
      assert_single_worker_session(calls, 2)
      assert Enum.at(prompts, 1) =~ "Structured validation feedback JSON"
      assert Enum.at(prompts, 1) =~ "bounded compile feedback"
      refute Enum.at(prompts, 1) =~ "RAW_VALIDATION_STDOUT_SENTINEL"
      refute Enum.at(prompts, 1) =~ "RAW_VALIDATION_STDERR_SENTINEL"
      assert Enum.at(prompts, 1) =~ "ONLY one valid JSON object and no prose or Markdown"
      refute Enum.at(prompts, 1) =~ "ONLY one JSON object"
      refute called?(calls, "coding_reviewed_commit")
    end

    test "default validation capacity exceeds without rework and retains workspace" do
      assert {{:ok, result}, calls} = run_fixture(:validation_capacity_exceeded)
      assert result.context["status"] == "validation_capacity_exceeded"
      assert result.context["validation.reason"] == "validation_capacity_exceeded"
      assert result.context["validation.passed"] == false

      assert result.context["validation.termination"] == %{
               "timed_out" => false,
               "killed" => true,
               "output_limit_exceeded" => false,
               "cancelled" => false
             }

      # Infrastructure capacity is not a worker validation failure: one validate,
      # zero validation-rework sends/counter increments, worker close, retain.
      assert Enum.count(calls, fn {n, _} -> n == "coding_reviewed_validation" end) == 1
      assert Enum.count(calls, fn {n, _} -> n == "acp_send_message" end) == 1
      assert_single_worker_session(calls, 1)
      assert result.context["validation_rework_count"] in [nil, "0", 0]
      assert result.context["total_rework_count"] in [nil, "0", 0]
      refute "inc_validation_rework_count" in result.completed_nodes
      refute "inc_validation_total_rework_count" in result.completed_nodes
      refute "build_validation_rework_prompt" in result.completed_nodes
      refute "mark_validation_rework_kind" in result.completed_nodes
      refute called?(calls, "coding_reviewed_commit")
      assert "status_validation_capacity_exceeded" in result.completed_nodes
      assert "close_worker" in result.completed_nodes
      assert_release_mode(calls, "retain")
      assert_closed_and_released(calls)
    end

    test "cross_app capacity loops to the next original batch without rework or close_worker" do
      {{:ok, result}, calls, _plan, _compilation} =
        run_compiled_v2_fixture(:cross_app_capacity_then_complete, "design_required", %{
          "validation_profile" => "cross_app"
        })

      assert result.final_outcome.status in [:success, "success"] or
               result.context["status"] == "change_committed"

      validate_calls = action_calls(calls, "coding_reviewed_validation")
      assert length(validate_calls) >= 2
      first_args = Enum.at(validate_calls, 0)
      second_args = Enum.at(validate_calls, 1)
      assert seed_window_args?(first_args)
      progress = second_args["cross_app_progress"] || second_args[:cross_app_progress]

      binding =
        second_args["cross_app_progress_binding"] || second_args[:cross_app_progress_binding]

      assert is_map(progress)
      assert is_map(binding)
      assert progress["next_batch_index"] == 2
      assert binding["static_stage_receipt_digest"] == String.duplicate("a", 64)

      assert result.context["validation.progress_binding"]["static_stage_receipt_digest"] ==
               binding["static_stage_receipt_digest"]

      refute "inc_validation_rework_count" in result.completed_nodes
      refute "inc_validation_total_rework_count" in result.completed_nodes
      refute "build_validation_rework_prompt" in result.completed_nodes
      assert_single_worker_session(calls, 2)
      assert result.context["validation_rework_count"] in [nil, "0", 0]
      assert result.context["total_rework_count"] in [nil, "0", 0]
      assert called?(calls, "coding_reviewed_commit")
      assert_cross_app_progress_budget(result.context)
    end

    test "cross_app tampered resumed progress fails validate and never reaches commit or review" do
      {{:ok, result}, calls, _plan, _compilation} =
        run_compiled_v2_fixture(
          :cross_app_capacity_then_tampered_resume,
          "design_required",
          %{
            "validation_profile" => "cross_app"
          }
        )

      assert result.context["status"] == "validation_failed"
      assert "status_validation_failed" in result.completed_nodes
      refute called?(calls, "coding_reviewed_commit")
      refute called?(calls, "council_review_change")
      assert length(action_calls(calls, "coding_reviewed_validation")) >= 2
    end

    test "cross_app completed flags with in_progress status cannot reach commit" do
      {{:ok, result}, calls, _plan, _compilation} =
        run_compiled_v2_fixture(
          :cross_app_completed_flags_in_progress_status,
          "design_required",
          %{
            "validation_profile" => "cross_app"
          }
        )

      refute called?(calls, "coding_reviewed_commit")
      refute called?(calls, "council_review_change")
      assert result.context["status"] in ["pipeline_error", "validation_failed"]
    end

    test "cross_app legacy capacity envelope cannot enter continuation or domain rework" do
      {{:ok, result}, calls, _plan, _compilation} =
        run_compiled_v2_fixture(:cross_app_legacy_capacity_exceeded, "design_required", %{
          "validation_profile" => "cross_app"
        })

      assert result.context["status"] == "validation_capacity_exceeded"
      assert "status_validation_capacity_exceeded" in result.completed_nodes
      refute "route_cross_app_window" in result.completed_nodes
      refute "inc_validation_rework_count" in result.completed_nodes
      refute "inc_validation_total_rework_count" in result.completed_nodes
      refute "build_validation_rework_prompt" in result.completed_nodes
      assert length(action_calls(calls, "coding_reviewed_validation")) == 1
      refute called?(calls, "coding_reviewed_commit")
      assert_release_mode(calls, "retain")
      assert_closed_and_released(calls)
    end

    test "cross_app domain rework clears progress and reseeds instead of reusing the old receipt" do
      {{:ok, result}, calls, _plan, _compilation} =
        run_compiled_v2_fixture(
          :cross_app_capacity_then_domain_rework,
          "design_required",
          %{
            "validation_profile" => "cross_app"
          }
        )

      validate_calls = action_calls(calls, "coding_reviewed_validation")
      assert length(validate_calls) >= 3
      first_args = Enum.at(validate_calls, 0)
      second_args = Enum.at(validate_calls, 1)
      third_args = Enum.at(validate_calls, 2)
      assert seed_window_args?(first_args)

      second_binding =
        second_args["cross_app_progress_binding"] || second_args[:cross_app_progress_binding]

      assert is_map(second_binding)
      assert second_binding["static_stage_receipt_digest"] == String.duplicate("a", 64)
      assert seed_window_args?(third_args)
      assert "clear_cross_app_progress" in result.completed_nodes
      assert "clear_cross_app_progress_binding" in result.completed_nodes
      assert "build_validation_rework_prompt" in result.completed_nodes

      assert result.context["validation.progress_binding"]["static_stage_receipt_digest"] ==
               String.duplicate("b", 64)

      refute result.context["validation.progress_binding"]["static_stage_receipt_digest"] ==
               second_binding["static_stage_receipt_digest"]

      assert_single_worker_session(calls, 3)
      assert_cross_app_progress_budget(result.context)
    end

    test "repeated council rework exhausts only the review retry" do
      assert {{:ok, result}, calls} = run_fixture(:review_requires_rework)
      assert result.context["status"] == "rework_exhausted"
      assert result.context["legacy_status"] == "review_requires_rework"
      assert result.context["validation_rework_count"] == "0"
      assert result.context["review_rework_count"] == 2
      assert result.context["total_rework_count"] == 2
      assert result.context["rework_kind"] == "review"
      assert result.context["rework_iteration"] == 2
      assert result.context["review_cycle"] == 3
      assert_closed_and_released(calls)

      assert Enum.count(calls, fn {name, _args} -> name == "council_review_change" end) == 3
      prompts = action_prompts(calls)
      assert_single_worker_session(calls, 3)
      assert Enum.at(prompts, 1) =~ "Structured review feedback JSON"
      assert Enum.at(prompts, 1) =~ "bounded council feedback"
      assert Enum.at(prompts, 1) =~ "ONLY one valid JSON object and no prose or Markdown"
      refute Enum.at(prompts, 1) =~ "ONLY one JSON object"
    end

    test "cycle one reaches the real request boundary as an integer with empty delta evidence" do
      assert {{:ok, result}, calls} = run_fixture(:change_committed)
      assert result.context["status"] == "change_committed"

      assert [{"council_review_change", review_args}] =
               Enum.filter(calls, fn {name, _args} -> name == "council_review_change" end)

      assert review_args["review_cycle"] == 1
      assert review_args["finding_ledger"] == %{}
      assert review_args["delta_diff"] == ""
      assert review_args["delta_files"] == []
      assert review_args["delta_ranges"] == %{}
      refute Map.has_key?(review_args, "prior_candidate_commit")

      assert {:ok, request} = Arbor.Actions.Council.build_code_review_request(review_args)
      assert request.review_cycle == 1

      assert [{"coding_workspace_committed_change", material_args}] =
               Enum.filter(calls, fn {name, _args} ->
                 name == "coding_workspace_committed_change"
               end)

      refute Map.has_key?(material_args, "prior_commit")
    end

    test "cycle two carries the prior commit, scoped delta, and completed ledger" do
      assert {{:ok, result}, calls} = run_fixture(:resolved_finding_accepted)
      assert result.context["status"] == "change_committed"
      assert result.context["review_cycle"] == 2
      assert result.context["review_disposition"] == "accept"

      [first_material, second_material] =
        calls
        |> Enum.filter(fn {name, _args} -> name == "coding_workspace_committed_change" end)
        |> Enum.map(&elem(&1, 1))

      refute Map.has_key?(first_material, "prior_commit")
      assert second_material["prior_commit"] == "commit-review-1"
      assert second_material["commit"] == "commit-review-2"

      [first_review, second_review] =
        calls
        |> Enum.filter(fn {name, _args} -> name == "council_review_change" end)
        |> Enum.map(&elem(&1, 1))

      assert first_review["review_cycle"] == 1
      assert second_review["review_cycle"] == 2
      assert second_review["prior_candidate_commit"] == "commit-review-1"
      assert second_review["finding_ledger"]["review_cycle"] == 1
      assert second_review["delta_diff"] =~ "cycle delta"
      assert second_review["delta_files"] == ["file.ex"]
      assert second_review["delta_ranges"] == %{"file.ex" => [[1, 3]]}

      assert Enum.all?(result.context["finding_ledger"]["findings"], fn {_id, finding} ->
               finding["state"] == "fixed"
             end)
    end

    test "new in-delta blocker reworks and is resolved on cycle three" do
      assert {{:ok, result}, calls} = run_fixture(:in_delta_blocker_reworks)
      assert result.context["status"] == "change_committed"
      assert result.context["review_cycle"] == 3
      assert result.context["review_rework_count"] == 2
      assert Enum.count(calls, fn {name, _args} -> name == "council_review_change" end) == 3

      cycle_two =
        calls
        |> Enum.filter(fn {name, _args} -> name == "council_review_change" end)
        |> Enum.at(1)
        |> elem(1)

      assert cycle_two["delta_ranges"] == %{"file.ex" => [[1, 3]]}
      assert result.context["review_disposition"] == "accept"

      assert Enum.all?(result.context["finding_ledger"]["findings"], fn {_id, finding} ->
               finding["state"] == "fixed"
             end)
    end

    test "outside-delta finding is retained as a non-blocking side channel" do
      assert {{:ok, result}, calls} = run_fixture(:outside_delta_side_channel)
      assert result.context["status"] == "change_committed"
      assert result.context["review_cycle"] == 2
      assert result.context["review_disposition"] == "accept"
      assert Enum.count(calls, fn {name, _args} -> name == "council_review_change" end) == 2

      assert [%{"reason" => "outside_delta", "title" => "outside-delta side channel"}] =
               Enum.map(
                 result.context["finding_ledger"]["out_of_scope"],
                 &Map.take(&1, ["reason", "title"])
               )
    end

    test "two council reworks reach cycle three before category exhaustion" do
      assert {{:ok, result}, calls} = run_fixture(:two_review_reworks_exhaust)
      assert result.context["status"] == "rework_exhausted"
      assert result.context["review_cycle"] == 3
      assert result.context["review_rework_count"] == 2
      assert result.context["total_rework_count"] == 2
      assert Enum.count(calls, fn {name, _args} -> name == "council_review_change" end) == 3
      assert_single_worker_session(calls, 3)
    end

    test "validation retry then successful council retry reuse one worker session" do
      assert {{:ok, result}, calls} = run_fixture(:validation_then_review_rework_success)
      assert result.context["status"] == "change_committed"
      assert result.context["validation_rework_count"] == 1
      assert result.context["review_rework_count"] == 1
      assert result.context["total_rework_count"] == 2
      assert result.context["rework_kind"] == "review"
      assert result.context["rework_iteration"] == 2

      prompts = action_prompts(calls)
      assert_single_worker_session(calls, 3)
      assert Enum.at(prompts, 1) =~ "Structured validation feedback JSON"
      assert Enum.at(prompts, 1) =~ "bounded compile feedback"
      refute Enum.at(prompts, 1) =~ "RAW_VALIDATION_STDOUT_SENTINEL"
      refute Enum.at(prompts, 1) =~ "RAW_VALIDATION_STDERR_SENTINEL"
      assert Enum.at(prompts, 2) =~ "Structured review feedback JSON"
      assert Enum.at(prompts, 2) =~ "bounded council feedback"

      assert Enum.all?(
               prompts,
               &String.contains?(&1, "ONLY one valid JSON object and no prose or Markdown")
             )

      refute Enum.any?(prompts, &String.contains?(&1, "ONLY one JSON"))
      refute "error_review_tier_invalid" in result.completed_nodes
      assert_closed_and_released(calls)
    end

    test "hard total remains two when validation and repeated review exhaust" do
      assert {{:ok, result}, calls} = run_fixture(:rework_exhausted)
      assert result.context["status"] == "rework_exhausted"
      assert result.context["legacy_status"] == "review_requires_rework"
      assert result.context["validation_rework_count"] == 1
      assert result.context["review_rework_count"] == 1
      assert result.context["total_rework_count"] == 2
      assert result.context["rework_kind"] == "review"
      assert result.context["rework_iteration"] == 2
      assert_single_worker_session(calls, 3)
      assert_closed_and_released(calls)
    end

    test "operator denial of commit produces approval_denied with cleanup" do
      assert {{:ok, result}, calls} = run_fixture(:commit_approval_denied)
      assert result.context["status"] == "approval_denied"
      assert result.context["error"] == "approval_denied"
      assert result.context["approval_request_id"] == "irq_commit_denied_1"
      assert result.context["approval_note"] == "operator denied this commit"
      refute result.context["status"] == "pipeline_error"
      refute "status_pipeline_error_then_close" in result.completed_nodes
      refute called?(calls, "council_review_change")
      assert Enum.count(calls, fn {n, _} -> n == "coding_reviewed_commit" end) == 1
      assert_single_worker_session(calls, 1)
      assert_closed_and_released(calls)
      assert_json_clean_context(result.context)
    end

    test "operator rework uses one worker, second implement, shared budget, then fresh commit" do
      assert {{:ok, result}, calls} = run_fixture(:commit_approval_rework_success)
      assert result.context["status"] == "change_committed"
      assert result.context["operator_rework_count"] == 1
      assert result.context["validation_rework_count"] == "0"
      assert result.context["review_rework_count"] == "0"
      assert result.context["total_rework_count"] == 1
      assert result.context["rework_kind"] == "operator_approval"
      assert result.context["rework_iteration"] == 1
      assert result.context["commit_hash"] == "commitrework456"

      prompts = action_prompts(calls)
      # First implement + operator rework implement (no protocol repair)
      assert_single_worker_session(calls, 2)
      assert Enum.at(prompts, 1) =~ "Operator requested rework"
      assert Enum.at(prompts, 1) =~ "please fix the public API name"
      assert Enum.at(prompts, 1) =~ "ONLY one valid JSON object and no prose or Markdown"
      refute Enum.at(prompts, 1) =~ "ONLY one JSON object"

      commit_calls = Enum.filter(calls, fn {n, _} -> n == "coding_reviewed_commit" end)
      assert length(commit_calls) == 2

      validate_calls = Enum.count(calls, fn {n, _} -> n == "coding_reviewed_validation" end)
      assert validate_calls == 2

      # Council review only after the successful fresh commit, never on the
      # rejected interaction control outcome.
      assert Enum.count(calls, fn {n, _} -> n == "council_review_change" end) == 1
      refute "status_pipeline_error_then_close" in result.completed_nodes
      assert_closed_and_released(calls)
      assert_json_clean_context(result.context)
    end

    test "exhausted operator rework terminates deterministically" do
      assert {{:ok, result}, calls} = run_fixture(:commit_approval_rework_exhausted)
      assert result.context["status"] == "rework_exhausted"
      refute Map.has_key?(result.context, "legacy_status")
      assert result.context["error"] == "operator_approval_rework_exhausted"
      assert result.context["operator_rework_count"] == 1
      assert result.context["total_rework_count"] == 1
      assert result.context["rework_kind"] == "operator_approval"
      assert result.context["approval_request_id"] == "irq_commit_rework_exhausted_2"
      # Two implement turns (initial + one operator rework), two commit attempts
      # (first rework control, second rework control that exhausts category).
      assert_single_worker_session(calls, 2)
      assert Enum.count(calls, fn {n, _} -> n == "coding_reviewed_commit" end) == 2
      refute called?(calls, "council_review_change")
      assert_closed_and_released(calls)
      assert_json_clean_context(result.context)
    end

    test "validation rework then operator rework hits shared total budget" do
      assert {{:ok, result}, calls} = run_fixture(:validation_then_operator_rework_exhausted)
      assert result.context["status"] == "rework_exhausted"
      assert result.context["error"] == "operator_approval_rework_exhausted"
      refute Map.has_key?(result.context, "legacy_status")
      assert result.context["validation_rework_count"] == 1
      assert result.context["operator_rework_count"] == 1
      assert result.context["total_rework_count"] == 2
      assert result.context["rework_kind"] == "operator_approval"
      # implement, validation rework implement, operator rework implement
      assert_single_worker_session(calls, 3)
      assert_closed_and_released(calls)
    end

    test "review_rejected" do
      assert {{:ok, result}, calls} = run_fixture(:review_rejected)
      assert result.context["status"] == "review_rejected"
      assert_closed_and_released(calls)
      refute called?(calls, "git_pr")
    end

    test "review_failed on council error" do
      assert {{:ok, result}, calls} = run_fixture(:review_failed)
      assert result.context["status"] == "review_failed"
      assert result.context["error"] == "council_review_failed"
      assert_closed_and_released(calls)
      assert_json_clean_context(result.context)
    end

    for scenario <- [:unknown_review_tier, :missing_review_tier] do
      test "#{scenario} fails closed as review_failed and cleans up" do
        assert {{:ok, result}, calls} = run_fixture(unquote(scenario))
        assert result.context["status"] == "review_failed"
        assert result.context["error"] == "review_tier_invalid_or_missing"
        assert "error_review_tier_invalid" in result.completed_nodes
        refute called?(calls, "git_pr")
        assert_single_worker_session(calls, 1)
        assert_closed_and_released(calls)
        assert_json_clean_context(result.context)
      end
    end

    test "malformed completed review cycle fails closed as review_failed" do
      assert {{:ok, result}, calls} = run_fixture(:malformed_review_cycle)
      assert result.context["status"] == "review_failed"
      assert result.context["error"] == "review_cycle_invalid_or_missing"
      assert "error_review_cycle_invalid" in result.completed_nodes
      refute called?(calls, "git_pr")
      assert_closed_and_released(calls)
    end

    test "human_review_required without PR" do
      assert {{:ok, result}, calls} = run_fixture(:human_review_required)
      assert result.context["status"] == "human_review_required"
      assert_closed_and_released(calls)
      refute called?(calls, "git_pr")
    end

    test "pr_failed" do
      assert {{:ok, result}, calls} = run_fixture(:pr_failed, %{"open_pr" => "true"})
      assert result.context["status"] == "pr_failed"
      assert result.context["error"] == "draft_pr_failed"
      assert_closed_and_released(calls)
      assert called?(calls, "git_pr")
      assert_json_clean_context(result.context)
    end

    test "pr_created" do
      assert {{:ok, result}, calls} = run_fixture(:pr_created, %{"open_pr" => "true"})
      assert result.context["status"] == "pr_created"
      assert_closed_and_released(calls)
      assert called?(calls, "git_pr")
    end

    test "change_committed without PR" do
      assert {{:ok, result}, calls} = run_fixture(:change_committed)
      assert result.context["status"] == "change_committed"
      assert_closed_and_released(calls)
      assert called?(calls, "coding_reviewed_commit")
      refute called?(calls, "git_pr")
      assert result.context["commit_hash"] == "commitabc123"
      assert result.context["worker_provider_session_id"] == "sess_1"

      assert {"acp_start_session", start_args} =
               Enum.find(calls, fn {name, _args} -> name == "acp_start_session" end)

      assert start_args["use_pool"] == "true"

      assert {"acp_close_session", close_args} =
               Enum.find(calls, fn {name, _args} -> name == "acp_close_session" end)

      assert close_args["return_to_pool"] == true

      assert {"coding_workspace_committed_change", materialize_args} =
               Enum.find(calls, fn {name, _args} ->
                 name == "coding_workspace_committed_change"
               end)

      assert materialize_args["commit"] == "commitabc123"
      refute "error_review_tier_invalid" in result.completed_nodes
      refute "extract_worker_status" in result.completed_nodes
      assert "inspect_workspace" in result.completed_nodes
      assert "parse_worker_terminal" in result.completed_nodes
      assert result.context["protocol_retry_count"] in [0, "0"]
      assert_json_clean_context(result.context)
      assert_opaque_handles(result.context)
    end

    test "uncompiled graphs keep a constant commit subject and ignore runtime task text" do
      hostile_task = "docs; rm -rf /tmp/example `touch /tmp/example`"

      assert {{:ok, result}, calls} =
               run_fixture(:change_committed, %{"task" => hostile_task})

      assert result.context["status"] == "change_committed"

      assert {"coding_reviewed_commit", commit_args} =
               Enum.find(calls, fn {name, _args} -> name == "coding_reviewed_commit" end)

      assert commit_args["message"] == "Reviewed coding change"
      assert commit_args["workspace_id"] == "ws_fixture_1"
      refute commit_args["message"] =~ hostile_task
      assert_closed_and_released(calls)
    end

    test "compiled coding_reviewed_commit receives the derived reviewed-task subject" do
      long_task = String.duplicate("reviewed task word ", 10)

      long_expected =
        String.duplicate("reviewed task word ", 3) <> "reviewed task"

      rtl_override = "\u202E"
      zero_width_space = "\u200B"

      long_with_format_controls =
        String.duplicate("reviewed task word ", 5) <>
          rtl_override <>
          zero_width_space <>
          String.duplicate("reviewed task word ", 5)

      cases = [
        {"Implement the compiled v2 fixture change", "Implement the compiled v2 fixture change"},
        {"Fix the pipeline\n\nwith extra detail\tnow", "Fix the pipeline with extra detail now"},
        {long_task, long_expected},
        {"Réparer le pipeline de commit 日本語", "Réparer le pipeline de commit 日本語"},
        {"Fix the pipeline" <> rtl_override <> "now", "Fix the pipeline now"},
        {"Fix" <> zero_width_space <> "the pipeline", "Fix the pipeline"},
        {long_with_format_controls, long_expected}
      ]

      for {task, expected} <- cases do
        assert {{:ok, result}, calls, plan, compilation} =
                 run_compiled_v2_fixture(:change_committed, "direct", %{"task" => task})

        assert plan.task == task
        assert result.context["status"] == "change_committed"

        assert {"coding_reviewed_commit", commit_args} =
                 Enum.find(calls, fn {name, _args} -> name == "coding_reviewed_commit" end)

        assert commit_args["message"] == expected
        assert String.valid?(commit_args["message"])
        assert byte_size(commit_args["message"]) <= 72
        refute String.contains?(commit_args["message"], "\n")
        refute String.contains?(commit_args["message"], "\u202E")
        refute String.contains?(commit_args["message"], "\u200B")
        refute commit_args["message"] =~ ~r/[\p{C}]/u
        refute compilation.dot_source =~ "Coding agent change"
        assert_closed_and_released(calls)
      end
    end

    test "clean self-commit adopts HEAD and still goes through coding_reviewed_commit gate" do
      assert {{:ok, result}, calls} =
               run_fixture(:self_commit_adopt, %{"submit_review" => "false", "open_pr" => "false"})

      assert result.context["status"] == "change_committed"
      assert result.context["commit_hash"] == "selfcommit9999"
      assert called?(calls, "coding_reviewed_commit")
      assert_closed_and_released(calls)
    end

    test "fake-run contexts are JSON-clean with only opaque workspace/worker strings" do
      assert {{:ok, result}, _calls} = run_fixture(:change_committed)
      assert_json_clean_context(result.context)
      assert_opaque_handles(result.context)

      refute Enum.any?(result.context, fn {_k, v} ->
               is_pid(v) or is_function(v) or is_reference(v)
             end)
    end

    test "arbitrary narrative worker text plus changed workspace proceeds after format-only retry" do
      assert {{:ok, result}, calls} = run_fixture(:narrative_changed)
      assert result.context["status"] == "change_committed"
      # Narrative is invalid terminal JSON once; format-only retry then inspect.
      assert result.context["protocol_retry_count"] in [1, "1"]
      assert result.context["validation_rework_count"] == "0"
      assert result.context["review_rework_count"] == "0"
      assert result.context["total_rework_count"] == "0"
      refute Map.has_key?(result.context, "error")
      refute result.context["error"] == "worker_protocol_invalid_json_after_retry"

      # Initial implement + one format-only repair send (same session).
      assert_single_worker_session(calls, 2)
      assert called?(calls, "coding_workspace_inspect")
      assert called?(calls, "coding_reviewed_validation")
      assert called?(calls, "coding_worker_terminal_parse")
      assert called_with_prompt?(calls, "FORMAT REPAIR ONLY")
      refute called_with_prompt?(calls, "ONLY one JSON object")
      refute "extract_worker_status" in result.completed_nodes
      assert "inspect_workspace" in result.completed_nodes
      assert_closed_and_released(calls)
      assert_json_clean_context(result.context)
    end

    test "valid advisory terminal JSON proceeds without format retry" do
      assert {{:ok, result}, calls} = run_fixture(:change_committed)
      assert result.context["status"] == "change_committed"
      assert result.context["protocol_retry_count"] in [0, "0"]
      assert result.context["worker_terminal.valid"] in [true, "true"]
      assert result.context["worker_terminal.status"] == "implemented"
      refute "inc_protocol_retry_count" in result.completed_nodes
      assert "parse_worker_terminal" in result.completed_nodes
      assert "inspect_workspace" in result.completed_nodes
      assert_single_worker_session(calls, 1)
      assert_closed_and_released(calls)
    end

    test "repeated invalid terminal retains protocol evidence and still inspects workspace" do
      assert {{:ok, result}, calls} = run_fixture(:repeated_invalid_terminal)
      assert result.context["status"] == "change_committed"
      assert result.context["protocol_retry_count"] in [1, "1"]

      assert result.context["worker_terminal.valid"] in [false, "false"] or
               result.context["worker_terminal_protocol_error"] == "invalid_json"

      assert "inspect_workspace" in result.completed_nodes
      assert "mark_protocol_invalid_evidence" in result.completed_nodes
      assert called?(calls, "coding_reviewed_validation")
      # Worker text never decided outcome — validation still ran.
      refute result.context["status"] == "no_changes"
      assert_closed_and_released(calls)
    end

    test "validation approval rework enters same-session validation rework path" do
      assert {{:ok, result}, calls} = run_fixture(:validation_approval_rework)
      assert result.context["status"] == "change_committed"
      assert result.context["validation_rework_count"] in [1, "1"]
      assert result.context["approval_request_id"] == "irq_validation_rework_1"
      assert result.context["approval_note"] == "fix the failing assertion"
      prompts = action_prompts(calls)
      assert Enum.any?(prompts, &String.contains?(&1, "Operator approval note"))
      assert_closed_and_released(calls)
    end

    test "validation approval deny fails closed without commit" do
      assert {{:ok, result}, calls} = run_fixture(:validation_approval_denied)
      assert result.context["status"] == "validation_failed"
      assert result.context["approval_request_id"] == "irq_validation_deny_1"
      refute called?(calls, "coding_reviewed_commit")
      assert_closed_and_released(calls)
    end

    test "validation approval unknown fails closed" do
      assert {{:ok, result}, calls} = run_fixture(:validation_approval_unknown)
      assert result.context["status"] in ["pipeline_error", "validation_failed"]
      refute called?(calls, "coding_reviewed_commit")
      assert_closed_and_released(calls)
    end

    test "narrative validation rework continues through owner-observed inspection" do
      assert {{:ok, result}, calls} =
               run_fixture(:narrative_validation_rework, %{
                 "validation_candidate_tree_oid" => "synthetic-final-tree",
                 "validation_observed_at" => "synthetic-final-time"
               })

      assert result.context["status"] == "change_committed"
      # Task-level one-shot protocol budget: first narrative invalid spends the
      # single format-only retry; second-turn narrative invalid proceeds to inspect.
      assert result.context["protocol_retry_count"] in [1, "1"]
      assert result.context["validation_rework_count"] == 1
      assert result.context["review_rework_count"] == "0"
      assert result.context["total_rework_count"] == 1
      refute Map.has_key?(result.context, "error")

      prompts = action_prompts(calls)
      # initial implement + one format repair + rework implement (no second repair)
      assert_single_worker_session(calls, 3)
      format_repairs = Enum.filter(prompts, &String.contains?(&1, "FORMAT REPAIR ONLY"))
      assert length(format_repairs) == 1
      assert "mark_protocol_invalid_evidence" in result.completed_nodes
      rework_prompt = Enum.find(prompts, &String.contains?(&1, "Validation rework required"))
      assert rework_prompt =~ "Structured validation feedback JSON"
      assert rework_prompt =~ "ONLY one valid JSON object and no prose or Markdown"
      refute rework_prompt =~ "ONLY one JSON object"
      # Every turn performs pre-turn, post-turn, and fresh validation inspection.
      assert_validation_inspections(calls, 2)

      assert [first_capture, second_capture] = validation_captures()
      assert first_capture[:committable_tree_oid] == String.duplicate("a", 39) <> "1"
      assert first_capture[:committable_tree_observed_at] == "2026-07-25T12:00:01Z"
      assert second_capture[:committable_tree_oid] == String.duplicate("a", 39) <> "2"
      assert second_capture[:committable_tree_observed_at] == "2026-07-25T12:00:02Z"
      refute first_capture[:committable_tree_oid] == second_capture[:committable_tree_oid]

      refute first_capture[:committable_tree_observed_at] ==
               second_capture[:committable_tree_observed_at]

      assert result.context["validation_candidate_tree_oid"] ==
               second_capture[:committable_tree_oid]

      assert result.context["validation_observed_at"] ==
               second_capture[:committable_tree_observed_at]

      refute result.context["validation_candidate_tree_oid"] == "synthetic-final-tree"
      refute result.context["validation_observed_at"] == "synthetic-final-time"
      assert_closed_and_released(calls)
      assert_json_clean_context(result.context)
    end

    test "narrative review rework continues through owner-observed inspection" do
      assert {{:ok, result}, calls} = run_fixture(:narrative_review_rework)

      assert result.context["status"] == "change_committed"
      assert result.context["protocol_retry_count"] in [1, "1"]
      assert result.context["validation_rework_count"] == "0"
      assert result.context["review_rework_count"] == 1
      assert result.context["total_rework_count"] == 1
      refute Map.has_key?(result.context, "error")

      prompts = action_prompts(calls)
      # initial implement + one format repair + rework implement (budget already spent)
      assert_single_worker_session(calls, 3)
      format_repairs = Enum.filter(prompts, &String.contains?(&1, "FORMAT REPAIR ONLY"))
      assert length(format_repairs) == 1
      assert "mark_protocol_invalid_evidence" in result.completed_nodes
      rework_prompt = Enum.find(prompts, &String.contains?(&1, "Code review requested rework"))
      assert rework_prompt =~ "Structured review feedback JSON"
      assert rework_prompt =~ "ONLY one valid JSON object and no prose or Markdown"
      refute rework_prompt =~ "ONLY one JSON object"
      assert_validation_inspections(calls, 2)
      assert_closed_and_released(calls)
      assert_json_clean_context(result.context)
    end

    test "packaged graph has advisory protocol path that always reaches inspect" do
      dot = load_dot()
      refute dot =~ "repair_worker_protocol"
      refute dot =~ "extract_worker_status"
      refute dot =~ "route_worker_status"
      refute dot =~ "worker_protocol_invalid_json_after_retry"
      assert dot =~ "coding_worker_terminal_parse"
      assert dot =~ "build_protocol_format_repair_prompt"
      assert dot =~ "mark_protocol_invalid_evidence"
      refute dot =~ "reset_protocol_retry_count"
      assert dot =~ "coding_reviewed_validation"
      assert dot =~ "route_validation_interaction"
      assert dot =~ "coding_workspace_inspect"
      assert dot =~ "output_key=\"protocol_retry_count\""
      assert dot =~ "acp_session_status"
      assert dot =~ "retry_recovered_send"
      assert dot =~ "worker_provider_session_id"
      assert dot =~ "param.failure_mode=\"delivery_receipt\""
    end

    test "initial open_worker FS_NOT_FOUND with fallback proceeds as fresh_recovery" do
      # Narrow DOT patch mirrors CodingPlan.Compiler rewrite for explicit resume:
      # static param.session_id + param.fallback_to_fresh_on_resume_unavailable=true.
      # Fake acp_start_session returns the StartSession post-fallback envelope
      # (real classify/retry is covered by arbor_actions StartSession tests).
      # Continuity is not an open_worker router key; load-bearing proof is that
      # open_worker succeeds (does not terminalize) and the replacement managed
      # handle + post-open continuity reach the implement path.
      dot = explicit_resume_open_worker_dot(fallback: true)

      assert {{:ok, result}, calls} =
               run_fixture(:initial_resume_fs_not_found_recovery, %{}, dot)

      assert result.context["status"] == "change_committed"
      # Managed handle + provider conversation from the fresh-recovery open.
      assert result.context["worker_session_id"] == "acp_worker_fixture_fresh"

      assert result.context["worker_provider_session_id"] ==
               "provider_sess_fresh_after_fs_not_found"

      continuity =
        result.context["worker.continuity"] ||
          get_in(result.context, ["worker", "continuity"])

      assert continuity == "fresh_recovery"

      starts = Enum.filter(calls, fn {name, _} -> name == "acp_start_session" end)
      assert length(starts) == 1
      {_name, start_args} = hd(starts)
      assert start_args["session_id"] == "provider-session-from-prior-task"
      assert start_args["fallback_to_fresh_on_resume_unavailable"] in [true, "true"]

      # Implement must run on the replacement worker — proof open_worker did not
      # terminalize and the replacement handle was hoisted.
      sends = Enum.filter(calls, fn {name, _} -> name == "acp_send_message" end)
      assert length(sends) >= 1

      assert Enum.at(sends, 0) |> elem(1) |> Map.fetch!("worker_session_id") ==
               "acp_worker_fixture_fresh"

      refute called?(calls, "coding_workspace_recovery_summary")
      assert_closed_and_released(calls)
      assert_json_clean_context(result.context)
    end

    test "initial open_worker FS_NOT_FOUND without fallback terminalizes at open_worker" do
      dot = explicit_resume_open_worker_dot(fallback: false)

      assert {{:ok, result}, calls} =
               run_fixture(:initial_resume_fs_not_found_no_fallback, %{}, dot)

      assert result.context["status"] == "pipeline_error"
      starts = Enum.filter(calls, fn {name, _} -> name == "acp_start_session" end)
      assert length(starts) == 1
      {_name, start_args} = hd(starts)
      assert start_args["session_id"] == "provider-session-from-prior-task"
      refute Map.get(start_args, "fallback_to_fresh_on_resume_unavailable") in [true, "true"]
      refute called?(calls, "acp_send_message")
      # open_worker failed before a managed handle existed; release still runs.
      assert called?(calls, "coding_workspace_release")
      refute called?(calls, "acp_close_session")
    end

    test "provider account exhaustion terminates without session recovery" do
      assert {{:ok, result}, calls} = run_fixture(:provider_account_exhausted)

      assert result.context["status"] == "pipeline_error"
      assert result.context["error"] == "worker_provider_account_exhausted"

      assert result.context["worker_failure_reason"] ==
               "ACP provider account credits exhausted or monthly spending limit reached (HTTP 403)"

      assert result.context["worker_send_recovery_count"] == "0"
      assert length(Enum.filter(calls, fn {name, _} -> name == "acp_send_message" end)) == 1
      assert length(Enum.filter(calls, fn {name, _} -> name == "acp_start_session" end)) == 1
      refute called?(calls, "acp_session_status")

      assert {"acp_send_message", send_args} =
               Enum.find(calls, fn {name, _args} -> name == "acp_send_message" end)

      assert send_args["failure_mode"] == "delivery_receipt"
      assert_closed_and_released(calls)
      assert_json_clean_context(result.context)
    end

    test "send failure resumes the current prompt once on a replacement worker" do
      assert {{:ok, result}, calls} = run_fixture(:recovery_resumed_success)
      assert result.context["status"] == "change_committed"
      assert result.context["worker_send_recovery_count"] == 1

      starts = Enum.filter(calls, fn {name, _args} -> name == "acp_start_session" end)
      sends = Enum.filter(calls, fn {name, _args} -> name == "acp_send_message" end)
      closes = Enum.filter(calls, fn {name, _args} -> name == "acp_close_session" end)

      assert length(starts) == 2
      assert length(sends) == 2
      assert length(closes) == 2

      assert Enum.at(sends, 0) |> elem(1) |> Map.fetch!("prompt") ==
               Enum.at(sends, 1) |> elem(1) |> Map.fetch!("prompt")

      assert Enum.at(starts, 1) |> elem(1) |> Map.fetch!("session_id") == "status_sess_1"
      assert Enum.at(closes, 0) |> elem(1) |> Map.fetch!("return_to_pool") == false
      assert result.context["worker_provider_session_id"] == "sess_2"
      assert_closed_and_released(calls)
    end

    test "uncertain transport send mutates then resumed recovery preserves the original baseline" do
      # Regression for uncertain ACP send recovery: the first send returns a
      # transport failure but the workspace already mutated (the send may have
      # executed). Recovery opens a replacement worker and retries the same
      # pending prompt; the recovered send succeeds without further mutation.
      # Post-turn inspection must compare against the ORIGINAL pre-turn
      # baseline, observe progress from the uncertain send, and route to
      # validation/commit — never no_changes. Invariant is asserted
      # deterministically without depending on any specific provider's
      # transport-failure semantics.
      assert {{:ok, result}, calls} = run_fixture(:uncertain_send_recovery)

      assert result.context["status"] == "change_committed"
      refute result.context["status"] == "no_changes"
      assert result.context["worker_send_recovery_count"] == 1

      starts = Enum.filter(calls, fn {name, _args} -> name == "acp_start_session" end)
      sends = Enum.filter(calls, fn {name, _args} -> name == "acp_send_message" end)
      closes = Enum.filter(calls, fn {name, _args} -> name == "acp_close_session" end)

      # One bounded recovery: exactly two sends, two opens, two closes.
      assert length(starts) == 2
      assert length(sends) == 2
      assert length(closes) == 2

      # Resumed continuity retries the same pending prompt (byte-equal).
      first_prompt = Enum.at(sends, 0) |> elem(1) |> Map.fetch!("prompt")
      recovered_prompt = Enum.at(sends, 1) |> elem(1) |> Map.fetch!("prompt")
      assert first_prompt == recovered_prompt

      # The original logical-turn baseline (captured before the uncertain send)
      # is preserved through recovery and is the value the post-turn owner
      # inspection received. A regression that re-captured the baseline
      # mid-recovery would overwrite this with the mutated fingerprint and the
      # post-turn comparison would observe no progress → no_changes.
      assert result.context["baseline_fingerprint"] == "fp-clean"

      [post_turn_inspect_args] =
        calls
        |> Enum.filter(fn {name, args} ->
          name == "coding_workspace_inspect" and
            Map.has_key?(args, "baseline_fingerprint")
        end)
        |> Enum.map(&elem(&1, 1))

      assert post_turn_inspect_args["baseline_fingerprint"] == "fp-clean"

      # Explicit mutation timing: exactly one mutation (from the uncertain
      # send). The recovered send performed no additional mutation — the
      # recovery-time pre-turn capture and the post-turn inspect observe the
      # same mutated fingerprint.
      assert result.context["pre_turn.fingerprint"] == "fp-uncertain-mutated-1"
      assert result.context["inspect.fingerprint"] == "fp-uncertain-mutated-1"

      assert result.context["worker_provider_session_id"] == "sess_2"
      assert_closed_and_released(calls)
      assert_json_clean_context(result.context)
    end

    test "fresh recovery summarizes the workspace and replaces the pending prompt" do
      assert {{:ok, result}, calls} = run_fixture(:recovery_fresh_success)
      assert result.context["status"] == "change_committed"
      assert result.context["worker_send_recovery_count"] == 1

      sends = Enum.filter(calls, fn {name, _args} -> name == "acp_send_message" end)
      assert length(sends) == 2
      original_prompt = Enum.at(sends, 0) |> elem(1) |> Map.fetch!("prompt")
      recovered_prompt = Enum.at(sends, 1) |> elem(1) |> Map.fetch!("prompt")
      assert recovered_prompt == "RECOVERY SUMMARY\n" <> original_prompt
      refute recovered_prompt == original_prompt

      assert {"coding_workspace_recovery_summary", summary_args} =
               Enum.find(calls, fn {name, _args} ->
                 name == "coding_workspace_recovery_summary"
               end)

      assert summary_args["workspace_id"] == "ws_fixture_1"
      assert summary_args["task"] == "fixture task for recovery_fresh_success"
      assert summary_args["pending_prompt"] == original_prompt
      assert_closed_and_released(calls)
    end

    test "successful status with an empty session id preserves the captured provider id" do
      assert {{:ok, result}, calls} = run_fixture(:recovery_status_empty_preserves_id)
      assert result.context["status"] == "change_committed"

      assert {"acp_start_session", replacement_args} =
               calls
               |> Enum.filter(fn {name, _args} -> name == "acp_start_session" end)
               |> List.last()

      assert replacement_args["session_id"] == "sess_1"
      refute called?(calls, "coding_workspace_recovery_summary")
      assert_closed_and_released(calls)
    end

    for scenario <- [:recovery_status_failure_with_id, :recovery_status_empty_no_id] do
      test "#{scenario} applies the provider-id gate before reopening" do
        assert {{:ok, result}, calls} = run_fixture(unquote(scenario))

        assert result.context["status"] == "change_committed" or
                 result.context["status"] == "pipeline_error"

        starts = Enum.filter(calls, fn {name, _args} -> name == "acp_start_session" end)

        if unquote(scenario) == :recovery_status_failure_with_id do
          assert length(starts) == 2
          assert Enum.at(starts, 1) |> elem(1) |> Map.fetch!("session_id") == "sess_1"
        else
          assert length(starts) == 1
          assert result.context["error"] == "worker_provider_session_id_missing"
        end

        assert_closed_and_released(calls)
      end
    end

    test "status failure without a captured provider id fails terminally" do
      assert {{:ok, result}, calls} = run_fixture(:recovery_status_failed_without_id)
      assert result.context["status"] == "pipeline_error"
      assert result.context["error"] == "worker_provider_session_id_missing"
      assert length(Enum.filter(calls, fn {name, _} -> name == "acp_start_session" end)) == 1
      assert_closed_and_released(calls)
    end

    test "stale close failure is terminal and still closes/releases the worker" do
      assert {{:ok, result}, calls} = run_fixture(:recovery_close_failed)
      assert result.context["status"] == "pipeline_error"
      assert result.context["error"] == "worker_stale_close_failed"
      assert length(Enum.filter(calls, fn {name, _} -> name == "acp_start_session" end)) == 1
      assert_closed_and_released(calls)
    end

    test "replacement open failure is terminal without a duplicate live worker" do
      assert {{:ok, result}, calls} = run_fixture(:recovery_reopen_failed)
      assert result.context["status"] == "pipeline_error"
      assert result.context["error"] == "worker_recovery_reopen_failed"
      assert length(Enum.filter(calls, fn {name, _} -> name == "acp_start_session" end)) == 2
      assert length(Enum.filter(calls, fn {name, _} -> name == "acp_send_message" end)) == 1
      assert_closed_and_released(calls)
    end

    test "recovered send failure does not trigger a second recovery attempt" do
      assert {{:ok, result}, calls} = run_fixture(:recovery_second_send_failed)
      assert result.context["status"] == "pipeline_error"
      assert result.context["error"] == "worker_recovery_send_failed"
      assert result.context["worker_send_recovery_count"] == 1
      assert length(Enum.filter(calls, fn {name, _} -> name == "acp_send_message" end)) == 2
      assert length(Enum.filter(calls, fn {name, _} -> name == "acp_session_status" end)) == 1
      assert length(Enum.filter(calls, fn {name, _} -> name == "acp_start_session" end)) == 2
      assert_closed_and_released(calls)
    end

    test "provider account exhaustion after recovery terminates without another recovery" do
      assert {{:ok, result}, calls} = run_fixture(:recovery_provider_account_exhausted)
      assert result.context["status"] == "pipeline_error"
      assert result.context["error"] == "worker_provider_account_exhausted"
      assert result.context["worker_send_recovery_count"] == 1
      assert length(Enum.filter(calls, fn {name, _} -> name == "acp_send_message" end)) == 2
      assert length(Enum.filter(calls, fn {name, _} -> name == "acp_session_status" end)) == 1
      assert length(Enum.filter(calls, fn {name, _} -> name == "acp_start_session" end)) == 2
      assert_closed_and_released(calls)
    end

    for scenario <- [:recovery_continuity_new, :recovery_continuity_unknown] do
      test "#{scenario} fails closed without retrying the prompt" do
        assert {{:ok, result}, calls} = run_fixture(unquote(scenario))
        assert result.context["status"] == "pipeline_error"
        assert result.context["error"] == "worker_recovery_continuity_invalid"
        assert length(Enum.filter(calls, fn {name, _} -> name == "acp_send_message" end)) == 1
        assert length(Enum.filter(calls, fn {name, _} -> name == "acp_start_session" end)) == 2
        assert_closed_and_released(calls)
      end
    end
  end

  describe "hard-failure routing and cleanup" do
    test "acquire failure is pipeline_error without workspace release" do
      assert {{:ok, result}, calls} = run_fixture(:acquire_failed)
      assert result.context["status"] == "pipeline_error"
      refute called?(calls, "coding_workspace_release")
      refute called?(calls, "acp_close_session")
    end

    test "worker open failure releases workspace only" do
      assert {{:ok, result}, calls} = run_fixture(:worker_open_failed)
      assert result.context["status"] == "pipeline_error"
      assert_released(calls)
      refute called?(calls, "acp_close_session")
      refute called?(calls, "acp_send_message")
    end

    @tag :security_regression
    test "security regression: a mismatched dependency baseline blocks ACP worker admission and releases the workspace" do
      assert {{:ok, result}, calls} = run_fixture(:dependency_baseline_mismatch)
      assert result.context["status"] == "pipeline_error"
      assert called?(calls, "coding_dependency_baseline_check")
      assert_released(calls)
      assert_release_mode(calls, "retain")
      refute called?(calls, "acp_start_session")
      refute called?(calls, "acp_close_session")
      refute called?(calls, "acp_send_message")
    end

    test "matching dependency baseline continues to worker open" do
      assert {{:ok, result}, calls} = run_fixture(:no_changes)
      assert called?(calls, "coding_dependency_baseline_check")
      assert called?(calls, "acp_start_session")

      assert {"coding_dependency_baseline_check", dependency_args} =
               Enum.find(calls, fn {name, _args} ->
                 name == "coding_dependency_baseline_check"
               end)

      assert dependency_args["repo_path"] == "/tmp/repo"
      assert dependency_args["base_commit"] == "basecommit0001"
      refute Map.has_key?(dependency_args, "worktree_path")

      dependency_check_index =
        Enum.find_index(calls, fn {name, _} -> name == "coding_dependency_baseline_check" end)

      worker_open_index =
        Enum.find_index(calls, fn {name, _} -> name == "acp_start_session" end)

      assert is_integer(dependency_check_index)
      assert is_integer(worker_open_index)
      assert dependency_check_index < worker_open_index
      refute result.context["status"] == "pipeline_error"
    end

    test "implement hard failure sets pipeline_error and cleans up" do
      assert {{:ok, result}, calls} = run_fixture(:implement_hard_fail)
      assert result.context["status"] == "pipeline_error"
      assert_closed_and_released(calls)
    end

    test "workspace inspect hard failure sets pipeline_error and cleans up" do
      assert {{:ok, result}, calls} = run_fixture(:inspect_hard_fail)
      assert result.context["status"] == "pipeline_error"
      assert_closed_and_released(calls)
    end

    test "validation hard failure sets validation_failed and cleans up" do
      assert {{:ok, result}, calls} = run_fixture(:validation_hard_fail)
      assert result.context["status"] == "validation_failed"
      assert_closed_and_released(calls)
      # Validation fails before the commit gate.
      refute called?(calls, "coding_reviewed_commit")
    end

    test "commit hard failure sets pipeline_error and cleans up" do
      assert {{:ok, result}, calls} = run_fixture(:commit_hard_fail)
      assert result.context["status"] == "pipeline_error"
      assert_closed_and_released(calls)
    end

    test "committed review-material failure sets review_failed and cleans up" do
      assert {{:ok, result}, calls} = run_fixture(:committed_change_failed)
      assert result.context["status"] == "review_failed"
      assert result.context["error"] == "committed_change_materialization_failed"
      assert_closed_and_released(calls)
      refute called?(calls, "council_review_change")
      assert_json_clean_context(result.context)
    end

    test "close failure still releases workspace" do
      assert {{:ok, result}, calls} = run_fixture(:close_failed)
      assert result.context["status"] == "change_committed"
      assert called?(calls, "acp_close_session")
      assert_released(calls)
    end
  end
end
