defmodule Arbor.Agent.Eval.OpenCodeZenAdmissionTest do
  use ExUnit.Case, async: true
  @moduletag :fast

  alias Arbor.Agent.Eval.OpenCodeZenAdmission
  alias Arbor.LLM.OpenCodeZen.Admission

  test "tier 1 fails when the model emits no well-formed tool call" do
    evidence =
      OpenCodeZenAdmission.tier1_from_response(%{
        content_parts: [%{kind: :text, text: "I will look at the file"}]
      })

    assert evidence.passed == false
    assert evidence.reason =~ "no well-formed tool call"
  end

  test "tier 2 fails when the eval never reaches a proposal" do
    evidence =
      OpenCodeZenAdmission.tier2_from_trial(%{
        proposal_submitted: false,
        heartbeats_to_proposal: nil
      })

    assert evidence.passed == false
    assert evidence.reason == "no proposal submitted"
  end

  test "a model that cannot tool-call is recorded as rejected" do
    record =
      OpenCodeZenAdmission.record(
        "nemotron-3-nano-free",
        OpenCodeZenAdmission.tier1_from_response(%{content_parts: []}),
        OpenCodeZenAdmission.tier2_from_trial(%{proposal_submitted: false})
      )

    state = Admission.new(%{"models" => [record]})
    assert Admission.admitted_ids(state) == []
    assert hd(Admission.rejected(state))["reason"] == "tier1_no_tool_call"
  end

  test "mix arbor.eval.opencode_zen derive reproduces the committed admitted list" do
    {admitted, rejected} = Mix.Tasks.Arbor.Eval.OpencodeZen.derive_from_recorded()

    # Refreshed 2026-11-14: the relay no longer serves the first two former
    # entries, and every served candidate answered 429 to honest attribution.
    assert admitted == ["nemotron-3.5-lightning-free"]

    assert Enum.any?(rejected, &(&1["id"] == "laguna-s-2.1-free"))
  end

  test "live preflight refuses nonpositive heartbeat budgets before authentication" do
    task = Mix.Tasks.Arbor.Eval.OpencodeZen

    assert {:ok, 3} = task.validate_max_heartbeats(nil)
    assert {:ok, 1} = task.validate_max_heartbeats(1)
    assert {:error, _} = task.validate_max_heartbeats(0)
    assert {:error, _} = task.validate_max_heartbeats(-1)
  end

  test "an explicitly malformed heartbeat option is refused before authentication" do
    assert {:error, :invalid_max_heartbeats} =
             Mix.Tasks.Arbor.Eval.OpencodeZen.parse_options([
               "--live",
               "--max-heartbeats",
               "abc"
             ])
  end
end

defmodule Arbor.Agent.Eval.OpenCodeZenLiveTest do
  use ExUnit.Case, async: false
  @moduletag :fast

  alias Arbor.Agent.Eval.{OpenCodeZenAdmission, OpenCodeZenLive}
  alias Arbor.LLM.OpenCodeZen.{Admission, Catalog}

  test "the default writer persists the probe result to the configured catalog" do
    previous_path = Application.fetch_env(:arbor_llm, :opencode_zen_admission_path)

    path =
      Path.join(
        System.tmp_dir!(),
        "opencode-zen-live-catalog-#{System.unique_integer([:positive])}.json"
      )

    Application.put_env(:arbor_llm, :opencode_zen_admission_path, path)

    on_exit(fn ->
      case previous_path do
        {:ok, value} -> Application.put_env(:arbor_llm, :opencode_zen_admission_path, value)
        :error -> Application.delete_env(:arbor_llm, :opencode_zen_admission_path)
      end

      File.rm(path)
    end)

    assert {:ok, payload} =
             OpenCodeZenLive.run(
               ids: ["candidate-free"],
               existing: Admission.new(%{"models" => []}),
               now: "2026-12-14",
               open_session: fn _id -> {:ok, "fixture-session"} end,
               close_session: fn _handle -> :ok end,
               complete: fn _id, _handle -> {:error, %{status: 429}} end
             )

    assert File.read!(path) == JSON.encode!(payload) <> "\n"
    assert Catalog.load() == Admission.new(payload)
  end

  test "live probe runs both advertised tiers and updates the recorded catalog" do
    parent = self()

    passing = %{
      content_parts: [%{kind: :tool_call, name: "ping", arguments: %{"ok" => true}}]
    }

    {:ok, payload} =
      OpenCodeZenLive.run(
        ids: ["glm-4.6-flash", "nemotron-3-nano-free"],
        max_heartbeats: 2,
        existing: Admission.new(%{"models" => []}),
        now: "2026-08-21",
        open_session: fn _id -> {:ok, "fixture-session"} end,
        close_session: fn _handle -> :ok end,
        complete: fn id, _handle ->
          send(parent, {:tier1, id})

          if id == "glm-4.6-flash" do
            {:ok, passing}
          else
            {:ok, %{content_parts: [%{kind: :text, text: "no tools"}]}}
          end
        end,
        eval_task: fn id, max_heartbeats, _handle ->
          send(parent, {:tier2, id, max_heartbeats})
          %{proposal_submitted: true, heartbeats_to_proposal: max_heartbeats}
        end,
        persist: fn payload ->
          send(parent, {:persisted, payload})
          :ok
        end
      )

    assert_received {:tier1, "glm-4.6-flash"}
    assert_received {:tier1, "nemotron-3-nano-free"}
    assert_received {:tier2, "glm-4.6-flash", 2}
    refute_received {:tier2, "nemotron-3-nano-free", _}
    assert_received {:persisted, ^payload}

    catalog = Admission.new(payload)
    assert Admission.admitted_ids(catalog) == ["glm-4.6-flash"]

    nano = Enum.find(Admission.rejected(catalog), &(&1["id"] == "nemotron-3-nano-free"))
    assert nano["reason"] == "tier1_no_tool_call"
    assert get_in(payload, ["eval", "tier2"]) =~ "--max-heartbeats 2"
  end

  test "live probe uses a fresh private session for each tier and closes both" do
    parent = self()
    passing = %{content_parts: [%{kind: :tool_call, name: "ping", arguments: %{"ok" => true}}]}

    assert {:ok, _payload} =
             OpenCodeZenLive.run(
               ids: ["candidate-free"],
               existing: Admission.new(%{"models" => []}),
               now: "2026-12-15",
               open_session: fn id ->
                 handle = Base.encode16(:crypto.strong_rand_bytes(16))
                 send(parent, {:opened, id, handle})
                 {:ok, handle}
               end,
               close_session: fn handle ->
                 send(parent, {:closed, handle})
                 :ok
               end,
               complete: fn id, handle ->
                 send(parent, {:tier1_with_handle, id, handle})
                 {:ok, passing}
               end,
               eval_task: fn id, _max_heartbeats, handle ->
                 send(parent, {:tier2_with_handle, id, handle})
                 %{proposal_submitted: true, heartbeats_to_proposal: 1}
               end,
               persist: fn _ -> :ok end
             )

    assert_receive {:opened, "candidate-free", first}
    assert_receive {:tier1_with_handle, "candidate-free", ^first}
    assert_receive {:closed, ^first}
    assert_receive {:opened, "candidate-free", second}
    refute first == second
    assert_receive {:tier2_with_handle, "candidate-free", ^second}
    assert_receive {:closed, ^second}
  end

  test "failed session authorization does not persist or change the catalog" do
    kept = admitted_record("kept-free")

    assert {:error, :probe_authorization_unavailable} =
             OpenCodeZenLive.run(
               ids: ["kept-free"],
               existing: Admission.new(%{"models" => [kept]}),
               now: "2026-12-15",
               open_session: fn _ -> {:error, :probe_authorization_refused} end,
               complete: fn _id, _handle -> flunk("must not reach the model") end,
               persist: fn _ -> flunk("must not persist without authorization") end
             )
  end

  test "live catalog updates require a host session before a model dispatch" do
    parent = self()

    assert {:error, :probe_authorization_unavailable} =
             OpenCodeZenLive.run(
               ids: ["already-admitted-free"],
               existing: Admission.new(%{"models" => [admitted_record("already-admitted-free")]}),
               complete: fn _id, _handle ->
                 send(parent, :dispatched)
                 {:error, %{status: 429}}
               end,
               persist: fn _ ->
                 send(parent, :persisted)
                 :ok
               end
             )

    refute_received :dispatched
    refute_received :persisted
  end

  test "a completion callback that ignores the session handle is refused before opening" do
    parent = self()

    assert {:error, :probe_authorization_unavailable} =
             OpenCodeZenLive.run(
               ids: ["candidate-free"],
               existing: Admission.new(%{"models" => []}),
               open_session: fn _ ->
                 send(parent, :opened)
                 {:ok, "fixture-session"}
               end,
               complete: fn _id ->
                 send(parent, :dispatched)
                 {:error, %{status: 429}}
               end,
               persist: fn _ ->
                 send(parent, :persisted)
                 :ok
               end
             )

    refute_received :opened
    refute_received :dispatched
    refute_received :persisted
  end

  test "an eval callback that ignores the session handle is refused before tier 1" do
    parent = self()
    passing = %{content_parts: [%{kind: :tool_call, name: "ping", arguments: %{"ok" => true}}]}

    assert {:error, :probe_authorization_unavailable} =
             OpenCodeZenLive.run(
               ids: ["candidate-free"],
               existing: Admission.new(%{"models" => []}),
               open_session: fn _ ->
                 send(parent, :opened)
                 {:ok, "fixture-session"}
               end,
               complete: fn _id, _handle ->
                 send(parent, :dispatched)
                 {:ok, passing}
               end,
               eval_task: fn _id, _budget ->
                 send(parent, :evaluated)
                 %{proposal_submitted: true, heartbeats_to_proposal: 1}
               end,
               persist: fn _ ->
                 send(parent, :persisted)
                 :ok
               end
             )

    refute_received :opened
    refute_received :dispatched
    refute_received :evaluated
    refute_received :persisted
  end

  test "an empty candidate list cannot rewrite a recorded catalog without authorization" do
    kept = admitted_record("kept-free")

    assert {:error, :invalid_probe_candidate_ids} =
             OpenCodeZenLive.run(
               ids: [],
               served: [],
               existing: Admission.new(%{"models" => [kept]}),
               open_session: fn _ -> flunk("must not open") end,
               log: fn _ -> flunk("must not log") end,
               persist: fn _ -> flunk("must not persist") end
             )
  end

  test "a malformed successful session reply does not authorize a probe" do
    assert {:error, :probe_authorization_unavailable} =
             OpenCodeZenLive.run(
               ids: ["candidate-free"],
               existing: Admission.new(%{"models" => []}),
               open_session: fn _ -> {:ok, nil} end,
               complete: fn _id, _handle -> flunk("must not reach the model") end,
               persist: fn _ -> flunk("must not persist") end
             )
  end

  test "candidate IDs with control characters are rejected before logging or persistence" do
    for separator <- ["\n", "\u0085", "\u2028", "\u2029"] do
      assert {:error, :invalid_probe_candidate_ids} =
               OpenCodeZenLive.run(
                 ids: ["candidate-free#{separator}forged progress"],
                 existing: Admission.new(%{"models" => []}),
                 open_session: fn _ -> flunk("must not open") end,
                 log: fn _ -> flunk("must not log") end,
                 persist: fn _ -> flunk("must not persist") end
               )
    end
  end

  test "a direct live caller cannot record an evaluation with zero heartbeats" do
    assert {:error, :invalid_max_heartbeats} =
             OpenCodeZenLive.run(
               ids: ["candidate-free"],
               max_heartbeats: 0,
               existing: Admission.new(%{"models" => []}),
               complete: fn _, _ -> flunk("must not call model") end,
               persist: fn _ -> flunk("must not persist") end
             )
  end

  test "a later tier authorization failure aborts the entire catalog write" do
    parent = self()

    assert {:error, :probe_authorization_unavailable} =
             OpenCodeZenLive.run(
               ids: ["candidate-free"],
               existing: Admission.new(%{"models" => []}),
               open_session: fn _ ->
                 case Process.get(:session_open_count, 0) do
                   0 ->
                     Process.put(:session_open_count, 1)
                     {:ok, "first-handle"}

                   _ ->
                     {:error, :grant_revoked}
                 end
               end,
               close_session: fn _ -> :ok end,
               complete: fn _id, _handle ->
                 {:ok,
                  %{
                    content_parts: [%{kind: :tool_call, name: "ping", arguments: %{"ok" => true}}]
                  }}
               end,
               eval_task: fn _, _, _ -> flunk("tier 2 must not reach the model") end,
               persist: fn _ ->
                 send(parent, :persisted)
                 :ok
               end
             )

    refute_received :persisted
    Process.delete(:session_open_count)
  end

  test "tier 1 dispatch revocation aborts without dropping recorded models" do
    parent = self()
    kept = admitted_record("kept-free")
    existing = Admission.new(%{"models" => [kept]})

    assert {:error, :probe_authorization_unavailable} =
             OpenCodeZenLive.run(
               ids: ["candidate-free"],
               served: [],
               existing: existing,
               open_session: fn _ -> {:ok, "tier1-handle"} end,
               close_session: fn _ -> :ok end,
               complete: fn _id, _handle -> {:error, :probe_session_revoked} end,
               persist: fn _ ->
                 send(parent, :persisted)
                 :ok
               end
             )

    assert existing.models == [kept]
    refute_received :persisted
  end

  test "a lost tier 1 dispatch proof aborts without replacing the catalog" do
    parent = self()
    kept = admitted_record("kept-free")

    assert {:error, :probe_authorization_unavailable} =
             OpenCodeZenLive.run(
               ids: ["candidate-free"],
               served: [],
               existing: Admission.new(%{"models" => [kept]}),
               open_session: fn _ -> {:ok, "tier1-handle"} end,
               close_session: fn _ -> :ok end,
               complete: fn _id, _handle -> {:error, :invalid_probe_dispatch} end,
               persist: fn _ ->
                 send(parent, :persisted)
                 :ok
               end
             )

    refute_received :persisted
  end

  test "probe worker and model refusals abort a tier 1 catalog update" do
    for reason <- [:probe_dispatch_wrong_worker, :probe_model_not_authorized] do
      assert {:error, :probe_authorization_unavailable} =
               OpenCodeZenLive.run(
                 ids: ["candidate-free"],
                 existing: Admission.new(%{"models" => []}),
                 open_session: fn _ -> {:ok, "fixture-session"} end,
                 close_session: fn _ -> :ok end,
                 complete: fn _id, _handle -> {:error, reason} end,
                 persist: fn _ -> flunk("must not persist after #{reason}") end
               )
    end
  end

  test "tier 2 dispatch store failure aborts without rewriting the catalog" do
    parent = self()
    kept = admitted_record("kept-free")
    existing = Admission.new(%{"models" => [kept]})
    passing = %{content_parts: [%{kind: :tool_call, name: "ping", arguments: %{"ok" => true}}]}

    assert {:error, :probe_authorization_unavailable} =
             OpenCodeZenLive.run(
               ids: ["candidate-free"],
               served: [],
               existing: existing,
               open_session: fn _ -> {:ok, "tier-handle"} end,
               close_session: fn _ -> :ok end,
               complete: fn _id, _handle -> {:ok, passing} end,
               eval_task: fn _id, _budget, _handle -> {:error, :probe_sessions_unavailable} end,
               persist: fn _ ->
                 send(parent, :persisted)
                 :ok
               end
             )

    assert existing.models == [kept]
    refute_received :persisted
  end

  test "a lost tier 2 handoff aborts without rewriting the catalog" do
    parent = self()
    passing = %{content_parts: [%{kind: :tool_call, name: "ping", arguments: %{"ok" => true}}]}

    assert {:error, :probe_authorization_unavailable} =
             OpenCodeZenLive.run(
               ids: ["candidate-free"],
               existing: Admission.new(%{"models" => [admitted_record("kept-free")]}),
               open_session: fn _ -> {:ok, "tier-handle"} end,
               close_session: fn _ -> :ok end,
               complete: fn _id, _handle -> {:ok, passing} end,
               eval_task: fn _id, _budget, _handle -> {:error, :invalid_probe_handoff} end,
               persist: fn _ ->
                 send(parent, :persisted)
                 :ok
               end
             )

    refute_received :persisted
  end

  test "tier 2 probe control-plane failures abort the catalog update" do
    passing = %{content_parts: [%{kind: :tool_call, name: "ping", arguments: %{"ok" => true}}]}

    for reason <- [
          :probe_handoff_wrong_worker,
          :probe_service_unavailable,
          :invalid_probe_worker,
          :probe_heartbeat_service_unavailable
        ] do
      assert {:error, :probe_authorization_unavailable} =
               OpenCodeZenLive.run(
                 ids: ["candidate-free"],
                 existing: Admission.new(%{"models" => []}),
                 open_session: fn _ -> {:ok, "fixture-session"} end,
                 close_session: fn _ -> :ok end,
                 complete: fn _id, _handle -> {:ok, passing} end,
                 eval_task: fn _id, _budget, _handle -> {:error, reason} end,
                 persist: fn _ -> flunk("must not persist after #{reason}") end
               )
    end
  end

  defp admitted_record(id) do
    OpenCodeZenAdmission.record(
      id,
      %{passed: true, eval: "mechanical_tool_call"},
      %{passed: false, skipped: true, reason: "harness_unavailable"}
    )
  end

  defp run_quietly(opts) do
    OpenCodeZenLive.run(
      Keyword.merge(
        [
          max_heartbeats: 1,
          now: "2026-11-14",
          open_session: fn _id -> {:ok, "fixture-session"} end,
          close_session: fn _handle -> :ok end,
          eval_task: fn _id, _hb, _handle -> flunk("tier 2 must not run") end,
          persist: fn _payload -> :ok end
        ],
        opts
      )
    )
  end

  # A 429 from the free relay (or no response) says nothing about the model.
  # On 2026-11-14 every candidate answered 429 FreeUsageLimitError; recording
  # that as "no well-formed tool call" would have rejected them all.
  test "a probe that never reaches the model keeps the recorded verdict" do
    {:ok, payload} =
      run_quietly(
        ids: ["kept-free"],
        existing: Admission.new(%{"models" => [admitted_record("kept-free")]}),
        complete: fn _id, _handle ->
          {:error, %{status: 429, message: "Free usage limit reached"}}
        end
      )

    catalog = Admission.new(payload)
    assert Admission.admitted_ids(catalog) == ["kept-free"]

    assert [%{"last_probe" => %{"outcome" => "unreachable_429_free_usage_limit"}}] =
             catalog.models
  end

  test "an unreachable new candidate is listed as unreachable, not as a failed model" do
    {:ok, payload} =
      run_quietly(
        ids: ["new-free", "down-free"],
        existing: Admission.new(%{"models" => []}),
        complete: fn
          "new-free", _handle -> {:error, %{status: 429}}
          "down-free", _handle -> {:error, :econnrefused}
        end
      )

    catalog = Admission.new(payload)
    assert Admission.admitted_ids(catalog) == []

    reasons = Map.new(catalog.models, &{&1["id"], &1["reason"]})

    assert reasons == %{
             "new-free" => "unreachable_429_free_usage_limit",
             "down-free" => "unreachable_no_response"
           }

    [_, unreachable] = String.split(Admission.show(catalog), "Unreachable on Arbor's terms")
    assert unreachable =~ "new-free"
    assert unreachable =~ "down-free"
  end

  test "a 4xx rejecting the tool-call request is still a measured failure" do
    {:ok, payload} =
      run_quietly(
        ids: ["no-tools-free"],
        existing: Admission.new(%{"models" => []}),
        complete: fn _id, _handle -> {:error, %{status: 400, message: "tools not supported"}} end
      )

    assert [%{"id" => "no-tools-free", "reason" => "tier1_no_tool_call"}] = payload["models"]
  end

  test "a discovery run drops admitted models the relay no longer serves" do
    failed =
      OpenCodeZenAdmission.record(
        "failed-free",
        %{passed: false, eval: "mechanical_tool_call"},
        %{passed: false, skipped: true}
      )

    {:ok, payload} =
      run_quietly(
        ids: ["kept-free"],
        served: ["kept-free"],
        existing:
          Admission.new(%{
            "models" => [admitted_record("gone-free"), admitted_record("kept-free"), failed]
          }),
        complete: fn _id, _handle -> {:error, %{status: 429}} end
      )

    assert Enum.map(payload["models"], & &1["id"]) == ["kept-free", "failed-free"]
  end

  test "tier-1 probe assembles an enforcing tool_choice on the outbound request" do
    request = OpenCodeZenLive.tier1_request("glm-4.6-flash")
    opts = Arbor.LLM.Adapter.ReqLLM.build_req_opts(request, [])

    assert opts[:tool_choice] == %{type: "tool", name: "ping"}
    assert Enum.any?(opts[:tools], &(&1.name == "ping"))
  end
end
