defmodule Arbor.Agent.Eval.OpenCodeZenLive do
  @moduledoc """
  Live two-tier probe that refreshes the OpenCode Zen admission catalog.

  Tier 1 is a mechanical well-formed tool-call check per candidate. Tier 2
  is `Arbor.Agent.Eval.TaskEval` and runs only for tier-1 passers. Outcomes
  convert through `OpenCodeZenAdmission` and replace the recorded catalog.

  A probe that never reached the model (a 429 free-usage limit, a 5xx, no
  response) is not evidence about the model. It never overwrites a recorded
  verdict; the existing record is kept with a `last_probe` note, and a model
  with no record is listed as unreachable, not as a measured failure.
  """

  alias Arbor.Agent.Eval.{OpenCodeZenAdmission, TaskEval}
  alias Arbor.LLM.OpenCodeZen.{Admission, Catalog}
  alias Arbor.LLM.OpenCodeZen.ProbeAuthorization

  @default_max_heartbeats 3
  # A private probe authorization or routing failure is not model evidence.
  @probe_dispatch_errors [
    :invalid_probe_model,
    :invalid_probe_session,
    :probe_session_provider_mismatch,
    :probe_owner_not_authorized,
    :probe_model_not_authorized,
    :probe_artifacts_exhausted,
    :probe_service_not_authorized,
    :probe_session_required,
    :invalid_probe_binding,
    :probe_binding_not_found,
    :probe_service_unavailable,
    :probe_service_not_ready,
    :probe_agent_already_bound,
    :invalid_probe_worker,
    :probe_heartbeat_service_unavailable,
    :probe_session_revoked,
    :probe_sessions_unavailable,
    :probe_session_expired,
    :probe_session_unavailable,
    :probe_dispatch_revoked,
    :probe_handoff_revoked,
    :invalid_probe_dispatch,
    :invalid_probe_handoff,
    :probe_dispatch_wrong_worker,
    :probe_handoff_wrong_worker
  ]

  @doc """
  Probe `opts[:ids]` and persist an updated catalog.

  Options:

    * `:ids` — candidate model ids (required)
    * `:max_heartbeats` — TaskEval budget (default 3)
    * `:complete` — `(id, session_handle -> response)` tier-1 function
    * `:eval_task` — `(id, max_heartbeats, session_handle -> trial_map)` tier-2 function
    * `:persist` — `(payload -> :ok | {:error, term()})`
    * `:existing` — current catalog state
    * `:served` — the relay's full served list when `:ids` came from
      discovery; admitted records the relay no longer serves are dropped
      (measured failures are kept)
    * `:now` — recorded_at stamp
    * `:log` — `(binary -> any())` progress callback
    * `:open_session` — required host-authorized
      `(id -> {:ok, handle} | {:error, reason})` callback; each tier opens
      and closes a fresh session
  """
  @spec run(keyword()) :: {:ok, map()} | {:error, term()}
  def run(opts) when is_list(opts) do
    ids = Keyword.fetch!(opts, :ids)
    max_heartbeats = Keyword.get(opts, :max_heartbeats) || @default_max_heartbeats

    with :ok <- validate_candidate_ids(ids),
         :ok <- validate_heartbeat_budget(max_heartbeats),
         :ok <- validate_live_callbacks(opts) do
      run_validated(opts, ids)
    end
  end

  defp validate_live_callbacks(opts) do
    if is_function(Keyword.get(opts, :open_session), 1) and
         is_function(Keyword.get(opts, :close_session, &ProbeAuthorization.close/1), 1) and
         is_function(Keyword.get(opts, :complete, &default_complete/2), 2) and
         is_function(Keyword.get(opts, :eval_task, &default_eval_task/3), 3) do
      :ok
    else
      {:error, :probe_authorization_unavailable}
    end
  end

  defp run_validated(opts, ids) do
    max_heartbeats = Keyword.get(opts, :max_heartbeats) || @default_max_heartbeats
    complete = Keyword.get(opts, :complete, &default_complete/2)
    eval_task = Keyword.get(opts, :eval_task, &default_eval_task/3)
    open_session = Keyword.get(opts, :open_session)
    close_session = Keyword.get(opts, :close_session, &ProbeAuthorization.close/1)
    persist = Keyword.get(opts, :persist, &Catalog.persist/1)
    existing = Keyword.get(opts, :existing, Catalog.load())
    now = Keyword.get(opts, :now, Date.utc_today() |> Date.to_iso8601())
    log = Keyword.get(opts, :log, fn _line -> :ok end)
    served = Keyword.get(opts, :served)

    models_result =
      Enum.reduce_while(ids, {:ok, drop_unserved(existing.models, served, log)}, fn id,
                                                                                    {:ok, acc} ->
        record =
          probe_one(
            id,
            max_heartbeats,
            complete,
            eval_task,
            open_session,
            close_session,
            log,
            acc,
            now
          )

        case record do
          {:probe_session_error, _reason} ->
            {:halt, {:error, :probe_authorization_unavailable}}

          record ->
            {:cont, {:ok, upsert_model(acc, record)}}
        end
      end)

    with {:ok, models} <- models_result do
      payload = %{
        "version" => existing.version || 1,
        "provider" => "opencode_zen",
        "recorded_at" => now,
        "eval" => %{
          "tier1" => "mechanical_tool_call",
          "tier2" =>
            "mix arbor.eval.task --max-heartbeats #{max_heartbeats} --bug glob_wildcard --variants bare"
        },
        "models" => models
      }

      case persist.(payload) do
        :ok -> {:ok, payload}
        {:error, reason} -> {:error, reason}
      end
    end
  end

  defp validate_candidate_ids([_ | _] = ids) do
    if Enum.all?(ids, &valid_candidate_id?/1),
      do: :ok,
      else: {:error, :invalid_probe_candidate_ids}
  end

  defp validate_candidate_ids(_), do: {:error, :invalid_probe_candidate_ids}

  defp validate_heartbeat_budget(value) when is_integer(value) and value > 0, do: :ok
  defp validate_heartbeat_budget(_), do: {:error, :invalid_max_heartbeats}

  defp valid_candidate_id?(id) when is_binary(id) do
    id != "" and byte_size(id) <= 512 and String.valid?(id) and
      String.trim(id) == id and
      not Enum.any?(:binary.bin_to_list(id), &(&1 <= 31 or &1 == 127)) and
      not Regex.match?(~r/\R/u, id)
  end

  defp valid_candidate_id?(_), do: false

  @doc false
  @spec tier1_request(String.t()) :: Arbor.LLM.Request.t()
  def tier1_request(id) when is_binary(id) do
    %Arbor.LLM.Request{
      provider: "opencode_zen",
      model: id,
      messages: [
        %Arbor.LLM.Message{
          role: :user,
          content: "Call the ping tool exactly once with ok=true. Do not reply with text."
        }
      ],
      tools: [
        %{
          "type" => "function",
          "function" => %{
            "name" => "ping",
            "description" => "Mechanical admission probe",
            "parameters" => %{
              "type" => "object",
              "properties" => %{"ok" => %{"type" => "boolean"}},
              "required" => ["ok"]
            }
          }
        }
      ],
      # ReqLLM drops OpenAI-spec "required"; pin ping so the wire request
      # actually enforces a tool call.
      tool_choice: %{type: "tool", name: "ping"}
    }
  end

  defp probe_one(
         id,
         max_heartbeats,
         complete,
         eval_task,
         open_session,
         close_session,
         log,
         models,
         now
       ) do
    log.("  tier 1 #{id}")

    response =
      with_session(open_session, close_session, id, fn handle ->
        invoke_complete(complete, id, handle)
      end)

    case response do
      {:probe_session_error, _reason} ->
        response

      response ->
        probe_tier1_response(
          id,
          response,
          max_heartbeats,
          eval_task,
          open_session,
          close_session,
          log,
          models,
          now
        )
    end
  end

  defp probe_tier1_response(
         id,
         response,
         max_heartbeats,
         eval_task,
         open_session,
         close_session,
         log,
         models,
         now
       ) do
    case unreachable_reason(response) do
      nil ->
        measured(
          id,
          response,
          max_heartbeats,
          eval_task,
          open_session,
          close_session,
          log,
          models,
          now
        )

      reason ->
        unreachable(id, reason, models, now, log)
    end
  end

  defp with_session(nil, _close_session, _id, _run), do: {:probe_session_error, :unavailable}

  defp with_session(open_session, close_session, id, run) do
    case open_session.(id) do
      {:ok, handle} when is_binary(handle) and handle != "" ->
        try do
          normalize_probe_dispatch(run.(handle))
        after
          _ = close_session.(handle)
        end

      {:error, _reason} ->
        {:probe_session_error, :unavailable}

      _ ->
        {:probe_session_error, :unavailable}
    end
  rescue
    _ -> {:probe_session_error, :unavailable}
  catch
    :exit, _ -> {:probe_session_error, :unavailable}
  end

  defp normalize_probe_dispatch({:error, reason}) when reason in @probe_dispatch_errors,
    do: {:probe_session_error, :unavailable}

  defp normalize_probe_dispatch(result), do: result

  defp invoke_complete(complete, id, handle), do: complete.(id, handle)

  defp invoke_eval_task(eval_task, id, max_heartbeats, handle),
    do: eval_task.(id, max_heartbeats, handle)

  # The relay answered about the model: a response, or a 4xx rejecting the
  # tool-call request itself (the model does not take tools). That is evidence.
  defp unreachable_reason({:ok, _response}), do: nil

  defp unreachable_reason({:error, %{status: 429}}), do: "unreachable_429_free_usage_limit"

  defp unreachable_reason({:error, %{status: status}})
       when is_integer(status) and status >= 400 and status < 500,
       do: nil

  defp unreachable_reason({:error, %{status: status}}) when is_integer(status),
    do: "unreachable_http_#{status}"

  defp unreachable_reason({:error, _reason}), do: "unreachable_no_response"
  defp unreachable_reason(_response), do: nil

  defp unreachable(id, reason, models, now, log) do
    log.("  unreachable (#{reason}); no new evidence recorded")
    note = %{"at" => now, "outcome" => reason}

    case Enum.find(models, &(Map.get(&1, "id") == id)) do
      %{} = existing ->
        Map.put(existing, "last_probe", note)

      nil ->
        id
        |> OpenCodeZenAdmission.record(
          %{passed: false, eval: "mechanical_tool_call", reason: reason},
          %{passed: false, skipped: true, reason: "tier1_unreachable"}
        )
        |> Map.put("reason", reason)
        |> Map.put("last_probe", note)
    end
  end

  defp drop_unserved(models, nil, _log), do: models

  defp drop_unserved(models, served, log) when is_list(served) do
    admitted = Admission.admitted_ids(Admission.new(%{"models" => models}))

    Enum.reject(models, fn record ->
      id = Map.get(record, "id")
      gone? = id in admitted and id not in served
      if gone?, do: log.("  dropped #{id}: admitted but no longer served by the relay")
      gone?
    end)
  end

  defp measured(
         id,
         response,
         max_heartbeats,
         eval_task,
         open_session,
         close_session,
         log,
         models,
         now
       ) do
    tier1 = OpenCodeZenAdmission.tier1_from_response(unwrap_response(response))

    if tier1.passed do
      log.("  tier 2 #{id} (max-heartbeats #{max_heartbeats})")

      trial =
        with_session(open_session, close_session, id, fn handle ->
          invoke_eval_task(eval_task, id, max_heartbeats, handle)
        end)

      case trial do
        {:probe_session_error, _reason} ->
          trial

        {:error, _reason} ->
          unreachable(id, "unreachable_tier2_infrastructure", models, now, log)

        %{error: _reason} ->
          unreachable(id, "unreachable_tier2_infrastructure", models, now, log)

        %{} ->
          OpenCodeZenAdmission.record(id, tier1, OpenCodeZenAdmission.tier2_from_trial(trial))

        _ ->
          unreachable(id, "unreachable_tier2_infrastructure", models, now, log)
      end
    else
      log.("  rejected at tier 1: #{tier1.reason}")

      OpenCodeZenAdmission.record(id, tier1, %{
        passed: false,
        skipped: true,
        reason: "tier1_failed"
      })
    end
  end

  defp unwrap_response({:ok, response}), do: response
  defp unwrap_response(other), do: other

  defp upsert_model(models, record) do
    id = record["id"]

    case Enum.find_index(models, &(Map.get(&1, "id") == id)) do
      nil -> models ++ [record]
      index -> List.replace_at(models, index, record)
    end
  end

  defp default_complete(id, handle) do
    Arbor.LLM.DirectCompletion.complete(
      tier1_request(id),
      opencode_zen_probe_session: handle
    )
  end

  defp default_eval_task(id, max_heartbeats, handle) do
    result =
      TaskEval.run(
        variants: [:bare],
        max_heartbeats: max_heartbeats,
        reps: 1,
        model: id,
        provider: :opencode_zen,
        bug: :glob_wildcard,
        probe_session: handle
      )

    with :ok <- validate_finished_probe_session(handle) do
      case result do
        {:ok, summary} ->
          if Map.get(summary, :failed_trials, 0) > 0 do
            {:error, :eval_infrastructure_failure}
          else
            stats = get_in(summary, [:variants, :bare]) || %{}
            submitted? = Map.get(stats, :proposals_submitted, 0) > 0

            %{
              proposal_submitted: submitted?,
              heartbeats_to_proposal:
                if(submitted?, do: Map.get(stats, :avg_heartbeats), else: nil)
            }
          end

        {:error, reason} = error when reason in @probe_dispatch_errors ->
          error

        {:error, _reason} ->
          {:error, :eval_infrastructure_failure}
      end
    end
  end

  defp validate_finished_probe_session(nil), do: {:probe_session_error, :unavailable}

  defp validate_finished_probe_session(handle) do
    case ProbeAuthorization.validate(handle) do
      :ok -> :ok
      _ -> {:probe_session_error, :unavailable}
    end
  end
end
