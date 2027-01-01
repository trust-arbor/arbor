defmodule Arbor.Scheduler.Host.StartPolicyTest do
  use ExUnit.Case, async: true

  alias Arbor.Scheduler.Host.StartPolicy

  @moduletag :fast

  test "only one exact Core restart record is compatible" do
    for type <- [:permanent, :transient, :temporary] do
      assert StartPolicy.compatible?([{:arbor_scheduler, type}], type)

      assert StartPolicy.compatible?(
               [{:kernel, :permanent}, {:arbor_scheduler, type}, {:logger, :temporary}],
               type
             )

      refute StartPolicy.compatible?([{:arbor_scheduler, type}], :invalid)
    end
  end

  test "missing, duplicate, contradictory and malformed records fail closed" do
    for records <- [
          nil,
          %{},
          [],
          [{:kernel, :permanent}],
          [{:arbor_scheduler, :temporary}],
          [{:arbor_scheduler, :permanent}, {:arbor_scheduler, :permanent}],
          [{:arbor_scheduler, :permanent}, {:arbor_scheduler, :temporary}],
          [{:arbor_scheduler, :temporary}, {:arbor_scheduler, :permanent}],
          [{:arbor_scheduler, :permanent}, :malformed],
          [{:arbor_scheduler, :permanent}, {"logger", :temporary}],
          [{:arbor_scheduler, :permanent}, {:logger, :unknown}],
          [{:arbor_scheduler, :permanent} | :invalid_tail]
        ] do
      refute StartPolicy.compatible?(records, :permanent), inspect(records)
    end
  end
end
