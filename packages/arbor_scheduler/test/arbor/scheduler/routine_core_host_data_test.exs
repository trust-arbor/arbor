defmodule Arbor.Scheduler.RoutineCoreHostDataTest do
  use ExUnit.Case, async: true

  alias Arbor.Scheduler.Cores.RoutineCore

  @moduletag :fast

  @intent %{
    "version" => 1,
    "routine" => "morning_digest",
    "manifest_digest" => "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
    "scheduled_at" => "2027-01-01T00:00:00Z",
    "request_id" => "request_0123456789abcdef",
    "parents" => [
      %{
        "resource_uri" => "arbor://orchestrator/execute",
        "capability_id" => "cap_0123456789abcdef",
        "capability_digest" => "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
      }
    ]
  }

  @canonical "[[\"manifest_digest\",\"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\"]," <>
               "[\"parents\",[[[\"capability_digest\"," <>
               "\"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb\"]," <>
               "[\"capability_id\",\"cap_0123456789abcdef\"]," <>
               "[\"resource_uri\",\"arbor://orchestrator/execute\"]]]]," <>
               "[\"request_id\",\"request_0123456789abcdef\"],[\"routine\",\"morning_digest\"]," <>
               "[\"scheduled_at\",\"2027-01-01T00:00:00Z\"],[\"version\",1]]"

  test "an explicit allowed product ID retains all six original fields and canonical bytes" do
    assert {:ok, accepted} = RoutineCore.intent(@intent, ["morning_digest"])
    assert accepted === @intent
    assert map_size(accepted) == 6
    assert RoutineCore.canonical(accepted) == @canonical

    expected = "arbor.scheduler.owner-request.v1" <> <<0>> <> "enqueue" <> <<0>> <> @canonical
    assert {:ok, ^expected} = RoutineCore.payload(:enqueue, @intent, ["morning_digest"])
  end

  test "the caller's compiled IDs select routines without an implicit product catalogue" do
    independent = Map.put(@intent, "routine", "independent_fixture")
    assert {:ok, ^independent} = RoutineCore.intent(independent, ["independent_fixture"])

    assert {:error, :invalid_routine_intent} =
             RoutineCore.intent(@intent, ["independent_fixture"])

    assert {:error, :invalid_routine_intent} =
             RoutineCore.intent(independent, ["morning_digest"])

    assert {:error, :invalid_routine_intent} = RoutineCore.intent(independent, [])
    assert {:error, :invalid_routine_intent} = RoutineCore.payload(:enqueue, @intent)
  end

  test "malformed, improper or oversized allowed-ID inputs fail with the existing error" do
    for ids <- [
          nil,
          %{},
          "morning_digest",
          ["morning_digest" | :tail],
          ["morning_digest", :not_a_string],
          ["morning_digest", ""],
          ["morning_digest", <<0xFF>>],
          ["morning_digest", String.duplicate("x", 129)],
          List.duplicate("morning_digest", 33)
        ] do
      assert {:error, :invalid_routine_intent} = RoutineCore.intent(@intent, ids)
    end

    ids = Enum.map(1..32, &"fixture_#{&1}")
    intent = Map.put(@intent, "routine", "fixture_32")
    assert {:ok, ^intent} = RoutineCore.intent(intent, ids)
  end

  test "selected IDs do not relax exact intent shape, parent selection or scheduling syntax" do
    allowed = ["morning_digest"]
    parent = hd(@intent["parents"])

    invalid = [
      Map.delete(@intent, "parents"),
      Map.put(@intent, "unexpected", true),
      Map.put(@intent, "version", 2),
      Map.put(@intent, "routine", :morning_digest),
      Map.put(@intent, "manifest_digest", String.duplicate("A", 64)),
      Map.put(@intent, "request_id", "short"),
      Map.put(@intent, "scheduled_at", "2027-01-01T00:00:00.000Z"),
      Map.put(@intent, "parents", []),
      Map.put(@intent, "parents", [parent, parent]),
      Map.put(@intent, "parents", [parent | :tail]),
      Map.put(@intent, "parents", [Map.put(parent, "constraints", %{})]),
      Map.put(@intent, "parents", [Map.delete(parent, "capability_digest")])
    ]

    for value <- invalid do
      assert {:error, :invalid_routine_intent} = RoutineCore.intent(value, allowed)
    end
  end

  test "list and cancel retain their two-argument payloads independent of routine IDs" do
    list =
      "arbor.scheduler.owner-request.v1" <>
        <<0>> <>
        "list" <>
        <<0>> <>
        "[[\"before_id\",null],[\"limit\",20]]"

    cancel = "arbor.scheduler.owner-request.v1" <> <<0>> <> "cancel" <> <<0>> <> "7"

    assert {:ok, ^list} = RoutineCore.payload(:list, %{})
    assert {:ok, ^list} = RoutineCore.payload(:list, %{}, ["independent_fixture"])
    assert {:ok, ^cancel} = RoutineCore.payload(:cancel, 7)
    assert {:ok, ^cancel} = RoutineCore.payload(:cancel, 7, ["independent_fixture"])

    assert {:error, :invalid_routine_filters} = RoutineCore.payload(:list, %{"unknown" => 1})
    assert {:error, :invalid_routine_request} = RoutineCore.payload(:cancel, 0)
    assert {:error, :invalid_routine_request} = RoutineCore.payload(:unsupported, @intent, [])
  end
end
