defmodule Arbor.Security.MemoryAccessPublicSurfaceTest do
  use ExUnit.Case, async: true

  @moduletag :fast

  alias Arbor.Security
  alias Arbor.Security.MemoryAccess

  @operations [
    activate_private_memory_admission: 2,
    attest_private_goal_snapshot: 2,
    attest_private_memory_record: 2,
    attest_private_memory_record_from_source: 4,
    attest_private_memory_source: 2,
    attest_private_relationship_snapshot: 2,
    authorize_private_memory_turn: 2,
    check_private_memory_engagement: 2,
    close_private_memory_admission: 1,
    exchange_private_memory_receipt: 4,
    private_memory_owner_binding: 1,
    verify_private_goal_snapshot: 2,
    verify_private_memory_record: 2,
    verify_private_memory_source: 2,
    verify_private_relationship_snapshot: 2
  ]

  test "private-memory authority has one bounded public facade" do
    assert Code.ensure_loaded?(MemoryAccess)
    assert Application.get_application(MemoryAccess) == :arbor_capabilities
    assert Enum.sort(MemoryAccess.__info__(:functions)) == @operations
  end

  test "the root no longer exposes duplicate private-memory operations" do
    assert Code.ensure_loaded?(Security)

    survivors =
      Enum.filter(@operations, fn {name, arity} -> function_exported?(Security, name, arity) end)

    assert survivors == []
  end

  test "both Boundary profiles export the facade and keep its implementation private" do
    path = Path.expand("../../../lib/arbor/security.ex", __DIR__)
    ast = path |> File.read!() |> Code.string_to_quoted!()

    {_ast, exports} =
      Macro.prewalk(ast, [], fn
        {:use, _, [{:__aliases__, _, [:Boundary]}, opts]} = node, acc ->
          names = opts |> Keyword.fetch!(:exports) |> Enum.map(&Macro.to_string/1)
          {node, [names | acc]}

        node, acc ->
          {node, acc}
      end)

    assert length(exports) == 2

    for profile <- exports do
      assert "MemoryAccess" in profile
      refute "PrivateMemory" in profile
      refute "Contracts.PrivateMemoryAdmission" in profile
      refute "DeliveryReceiptBroker" in profile
    end
  end

  test "security regression: malformed authority fails closed through every public operation" do
    assert Code.ensure_loaded?(MemoryAccess)

    for {name, args, reason} <- [
          {:exchange_private_memory_receipt, [nil, nil, nil, %{}], :invalid_memory_admission},
          {:activate_private_memory_admission, [nil, "engagement"], :invalid_memory_admission},
          {:check_private_memory_engagement, [nil, "engagement"], :invalid_memory_admission},
          {:authorize_private_memory_turn, [nil, :read], :invalid_memory_admission},
          {:close_private_memory_admission, [nil], :invalid_memory_admission},
          {:private_memory_owner_binding, [nil], :unauthorized},
          {:attest_private_memory_record, [nil, %{}], :invalid_memory_admission},
          {:attest_private_memory_source, [nil, %{}], :invalid_memory_admission},
          {:attest_private_memory_record_from_source, [nil, %{}, %{}, %{}],
           :invalid_memory_admission},
          {:attest_private_goal_snapshot, [nil, %{}], :invalid_memory_admission},
          {:attest_private_relationship_snapshot, [nil, %{}], :invalid_memory_admission},
          {:verify_private_memory_record, [%{}, %{}], :invalid_memory_record},
          {:verify_private_memory_source, [%{}, %{}], :invalid_memory_source},
          {:verify_private_goal_snapshot, [%{}, %{}], :invalid_private_goal_snapshot},
          {:verify_private_relationship_snapshot, [%{}, %{}],
           :invalid_private_relationship_snapshot}
        ] do
      assert {:error, ^reason} = apply(MemoryAccess, name, args)
    end
  end
end
