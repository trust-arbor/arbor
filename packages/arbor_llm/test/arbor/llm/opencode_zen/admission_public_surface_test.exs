defmodule Arbor.LLM.OpenCodeZen.AdmissionPublicSurfaceTest do
  use ExUnit.Case, async: true

  @moduletag :fast

  alias Arbor.LLM.OpenCodeZen.{Admission, AdmissionCore}

  @payload %{
    "version" => 2,
    "recorded_at" => "2026-12-14",
    "models" => [
      %{
        "id" => "ready-free",
        "evidence" => %{
          "tier1" => %{"passed" => true},
          "tier2" => %{"passed" => false, "skipped" => true}
        }
      },
      %{
        "id" => "pending-free",
        "evidence" => %{"tier1" => %{"passed" => true}}
      },
      %{
        "id" => "failed-tier2-free",
        "reason" => "tier2_failed",
        "evidence" => %{
          "tier1" => %{"passed" => true},
          "tier2" => %{"passed" => false}
        }
      },
      %{
        "id" => "failed-free",
        "reason" => "tier1_no_tool_call",
        "evidence" => %{"tier1" => %{"passed" => false}}
      }
    ]
  }

  test "new/1 preserves the catalog state derived by the admission core" do
    assert Admission.new(@payload) == AdmissionCore.new(@payload)
    assert Admission.new(nil) == AdmissionCore.new(nil)
  end

  test "admitted_ids/1 exposes the same ordered decisions" do
    state = AdmissionCore.new(@payload)

    assert Admission.admitted_ids(state) == AdmissionCore.admitted_ids(state)
    assert Admission.admitted_ids(state) == ["ready-free", "pending-free"]
  end

  test "rejected/1 exposes the same recorded rejection" do
    state = AdmissionCore.new(@payload)

    assert Admission.rejected(state) == AdmissionCore.rejected(state)

    assert Enum.map(Admission.rejected(state), & &1["id"]) ==
             ["failed-tier2-free", "failed-free"]
  end

  test "record/2 preserves recorded tier evidence and verdict" do
    attrs = %{
      tier1: %{passed: true, eval: "mechanical_tool_call"},
      tier2: %{passed: true, eval: "proposal_reached"}
    }

    assert Admission.record("candidate-free", attrs) ==
             AdmissionCore.record("candidate-free", attrs)
  end

  test "well_formed_tool_call?/1 accepts the same wire shape and rejects bad arguments" do
    valid = %{
      content_parts: [%{kind: :tool_call, name: "ping", arguments: ~s({"ok":true})}]
    }

    invalid = %{
      content_parts: [%{kind: :tool_call, name: "ping", arguments: "[1,2]"}]
    }

    assert Admission.well_formed_tool_call?(valid) ==
             AdmissionCore.well_formed_tool_call?(valid)

    assert Admission.well_formed_tool_call?(valid)

    assert Admission.well_formed_tool_call?(invalid) ==
             AdmissionCore.well_formed_tool_call?(invalid)

    refute Admission.well_formed_tool_call?(invalid)
  end

  test "show/1 preserves the catalog disclosure and unreachable section" do
    state =
      AdmissionCore.new(%{
        "recorded_at" => "2026-12-14",
        "models" => [
          %{
            "id" => "measured-failure-free",
            "reason" => "tier1_no_tool_call",
            "evidence" => %{"tier1" => %{"passed" => false}}
          },
          %{
            "id" => "unreachable-free",
            "reason" => "unreachable_no_response",
            "evidence" => %{}
          }
        ]
      })

    listing = Admission.show(state)

    assert listing == AdmissionCore.show(state)

    assert [_, measured, unreachable] =
             String.split(listing, ["Failed evaluation", "Unreachable on Arbor's terms"])

    assert measured =~ "measured-failure-free"
    refute measured =~ "unreachable-free"
    assert listing =~ "unreachable-free"
    assert unreachable =~ "unreachable-free"
    refute unreachable =~ "measured-failure-free"
  end
end
