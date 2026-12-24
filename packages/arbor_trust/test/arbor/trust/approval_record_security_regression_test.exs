defmodule Arbor.Trust.ApprovalRecordSecurityRegressionTest do
  @moduledoc """
  Security regression: an approval takes effect only if its record is stored.

  Before, the record was a signal that nobody stored, so after a restart nothing said
  that a person had approved or refused a call, and a broken store went unnoticed.
  """
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Arbor.Trust
  alias Arbor.Trust.ConfirmationTracker

  @moduletag :fast

  @resource "arbor://code/write/plans"

  defmodule Source do
    @behaviour Arbor.Trust.Contracts.ApprovalEvidenceProvider

    def answered_approval(_source, _id),
      do: {:ok, :persistent_term.get(__MODULE__)}
  end

  defmodule Host do
    @behaviour Arbor.Trust.Contracts.Observation

    def emit(category, type, data, opts) do
      send(self(), {if(opts[:required], do: :recorded, else: :reported), category, type, data})

      case :persistent_term.get(__MODULE__) do
        answer when is_function(answer) -> answer.()
        answer -> answer
      end
    end
  end

  setup do
    start_supervised!({ConfirmationTracker, test_isolated_owner: true})

    for {key, value} <- [approval_evidence_provider: Source, observation: Host] do
      previous = Application.fetch_env(:arbor_trust, key)
      Application.put_env(:arbor_trust, key, value)

      on_exit(fn ->
        case previous do
          {:ok, value} -> Application.put_env(:arbor_trust, key, value)
          :error -> Application.delete_env(:arbor_trust, key)
        end
      end)
    end

    agent_id = "agent_record_#{System.unique_integer([:positive])}"

    expected = %{
      agent_id: agent_id,
      principal_id: agent_id,
      resource_uri: @resource,
      decision: :approve
    }

    answer =
      Map.merge(expected, %{
        source: :interaction,
        request_id: "irq_record",
        verified_human_id: "human_record"
      })

    :persistent_term.put(Source, answer)
    :persistent_term.put(Host, :ok)
    %{expected: expected, answer: answer}
  end

  test "security regression: the receipt is handed out after its record is stored", ctx do
    assert {:ok, _receipt} = issue(ctx.expected)

    assert_received {:recorded, :security, :approval_granted, data}

    assert data == %{
             source: :interaction,
             request_id: "irq_record",
             principal_id: ctx.expected.principal_id,
             resource_uri: @resource,
             answered_by: "human_record"
           }
  end

  test "security regression: a refusal is stored once, with the person who refused", ctx do
    for decision <- [:deny, :rework] do
      id = "irq_#{decision}"
      expected = %{ctx.expected | decision: decision}
      answer = Map.merge(ctx.answer, %{decision: decision, request_id: id})
      :persistent_term.put(Source, answer)

      assert {:ok, :recorded} = Trust.record_approval_answer(:interaction, id, expected)
      assert_received {:reported, :security, :approval_refused, data}

      assert data == %{
               source: :interaction,
               request_id: id,
               principal_id: ctx.expected.principal_id,
               resource_uri: @resource,
               answered_by: "human_record",
               decision: decision
             }

      # The facade that took the answer and the call that waited for it both report it.
      assert {:ok, :duplicate} = Trust.record_approval_answer(:interaction, id, expected)
      refute_received {:reported, :security, :approval_refused, _data}
    end
  end

  test "nobody is named when the answer came without a verified session", ctx do
    :persistent_term.put(Source, Map.delete(ctx.answer, :verified_human_id))
    assert {:ok, _receipt} = issue(ctx.expected)
    assert_received {:recorded, :security, :approval_granted, %{answered_by: nil}}
  end

  test "security regression: a yes that needs no receipt is stored all the same", ctx do
    assert :ok = confirm(ctx.expected)
    assert_received {:recorded, :security, :approval_granted, %{request_id: "irq_record"}}

    :persistent_term.put(Host, {:error, :persist_failed})
    capture_log(fn -> assert {:error, :approval_not_recorded} = confirm(ctx.expected) end)
  end

  test "what nobody approved is not confirmed", ctx do
    assert {:error, _reason} = confirm(%{ctx.expected | resource_uri: @resource <> "/other"})
    assert {:error, _reason} = confirm(Map.delete(ctx.expected, :decision))

    refused = %{ctx.expected | decision: :deny}
    :persistent_term.put(Source, %{ctx.answer | decision: :deny})
    assert {:error, :approval_evidence_mismatch} = confirm(ctx.expected)
    assert {:error, :approval_not_granted} = confirm(refused)
    refute_received {:recorded, _, _, _}
  end

  test "security regression: a refusal is stored when there is no room to remember it", ctx do
    # What thousands of answers leave behind.
    :sys.replace_state(ConfirmationTracker, fn state ->
      %{state | answers: Map.new(1..10_000, &{{:interaction, "irq_#{&1}"}, %{}})}
    end)

    :persistent_term.put(Source, %{ctx.answer | decision: :deny})
    expected = %{ctx.expected | decision: :deny}

    assert {:error, :confirmation_capacity} =
             Trust.record_approval_answer(:interaction, "irq_record", expected)

    assert_received {:reported, :security, :approval_refused, %{request_id: "irq_record"}}
  end

  test "a yes is not reported before it takes effect", ctx do
    assert {:ok, :recorded} =
             Trust.record_approval_answer(:interaction, "irq_record", ctx.expected)

    refute_received {_, :security, _type, _data}
  end

  test "security regression: without its record an approval is refused", ctx do
    for answer <- [
          {:error, :persist_failed},
          :error,
          # Nobody knows what this means, so it is no confirmation either.
          {:ok, :perhaps},
          fn -> raise "store" end,
          fn -> exit(:store) end
        ] do
      :persistent_term.put(Host, answer)

      capture_log(fn ->
        assert {:error, :approval_not_recorded} = issue(ctx.expected)
      end)
    end
  end

  test "a host that keeps no such records approves as before", ctx do
    :persistent_term.put(Host, :unstored)
    assert {:ok, _receipt} = issue(ctx.expected)

    Application.delete_env(:arbor_trust, :observation)
    assert {:ok, _receipt} = issue(ctx.expected)
  end

  test "an approval that is not valid leaves no record of one", ctx do
    assert {:error, _reason} = issue(%{ctx.expected | resource_uri: @resource <> "/other"})
    refute_received {:recorded, _, _, _}
  end

  defp confirm(expected), do: Trust.confirm_approval(:interaction, "irq_record", expected)

  defp issue(expected),
    do: Trust.issue_approval_receipt(:interaction, "irq_record", expected, %{"path" => "a"})
end
