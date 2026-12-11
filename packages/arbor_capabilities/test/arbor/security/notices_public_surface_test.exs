defmodule Arbor.Security.NoticesPublicSurfaceTest do
  use ExUnit.Case, async: true

  @moduletag :fast

  alias Arbor.Security
  alias Arbor.Security.Notices

  test "pure publication facts belong only to the Notices facade" do
    assert Code.ensure_loaded?(Security)
    assert Code.ensure_loaded?(Notices)

    for {old, replacement, arity} <- [
          {:validate_notice_publication_scope, :validate_scope, 1},
          {:validate_notice_publication_value, :validate_value, 2},
          {:notice_publication_facts_digest, :facts_digest, 2}
        ] do
      refute function_exported?(Security, old, arity)
      assert function_exported?(Notices, replacement, arity)
    end
  end

  test "mailbox validation belongs only to the Notices facade" do
    assert Code.ensure_loaded?(Security)
    assert Code.ensure_loaded?(Notices)

    refute function_exported?(Security, :validate_native_notice_mailbox, 2)
    assert function_exported?(Notices, :validate_mailbox, 2)
  end

  test "mailbox validation retains its closed shape and scope checks" do
    principal = "agent_notice_test"
    mailbox = mailbox()

    assert {:ok, ^mailbox} = apply(Notices, :validate_mailbox, [principal, mailbox])

    invalid = [
      Map.put(mailbox, "extra", true),
      Map.delete(mailbox, "owner_id"),
      Map.put(mailbox, "mailbox_id", "not a mailbox"),
      Map.put(mailbox, "recipient_subject_id", "agent_not_human"),
      Map.put(mailbox, "engagement_id", "eng_invalid")
    ]

    for value <- invalid do
      assert {:error, :invalid_notice} = apply(Notices, :validate_mailbox, [principal, value])
    end

    assert {:error, :invalid_notice} = apply(Notices, :validate_mailbox, ["human_wrong", mailbox])
    assert {:error, :invalid_notice} = apply(Notices, :validate_mailbox, [nil, mailbox])
    assert {:error, :invalid_notice} = apply(Notices, :validate_mailbox, [nil, %{}])
  end

  defp mailbox do
    %{
      "mailbox_id" => "owner",
      "recipient_subject_id" => "human_notice_test",
      "owner_id" => "human_notice_test",
      "engagement_id" => "eng_" <> String.duplicate("a", 32)
    }
  end
end
