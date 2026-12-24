defmodule Arbor.Trust.ApprovalRecordSecurityRegressionTest do
  @moduledoc """
  Security regression: an approval takes effect only if its record is stored.

  Before, the record was a signal that nobody stored, so after a restart nothing said
  that a person had approved a call, and a broken store went unnoticed.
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
      if opts[:required], do: send(self(), {:recorded, category, type, data})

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

    answer = Map.merge(expected, %{source: :interaction, request_id: "irq_record"})
    :persistent_term.put(Source, answer)
    :persistent_term.put(Host, :ok)
    %{expected: expected}
  end

  test "security regression: the receipt is handed out after its record is stored", ctx do
    assert {:ok, _receipt} = issue(ctx.expected)

    assert_received {:recorded, :security, :approval_receipt_issued, data}

    assert data == %{
             source: :interaction,
             request_id: "irq_record",
             principal_id: ctx.expected.principal_id,
             resource_uri: @resource
           }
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

  defp issue(expected),
    do: Trust.issue_approval_receipt(:interaction, "irq_record", expected, %{"path" => "a"})
end
