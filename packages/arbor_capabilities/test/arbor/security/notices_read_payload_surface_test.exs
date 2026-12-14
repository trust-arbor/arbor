defmodule Arbor.Security.NoticesReadPayloadSurfaceTest do
  use ExUnit.Case, async: true

  alias Arbor.Security
  alias Arbor.Security.Notices

  @engagement "eng_" <> String.duplicate("d", 32)

  test "the Notices facade owns the closed read payload grammar" do
    assert Code.ensure_loaded?(Notices)
    assert function_exported?(Notices, :read_request_payload, 4)
    refute function_exported?(Security, :conversation_notice_read_request_payload, 4)

    assert {:ok, payload} =
             Notices.read_request_payload("human_owner", "agent_a", [limit: 20], @engagement)

    assert payload ==
             ~s(["arbor.conversation.notices.v1","human_owner","agent_a",[null,null,20],"#{@engagement}"])

    assert {:error, :invalid_notice_options} =
             Notices.read_request_payload("human_owner", "agent_a", [limit: 0], @engagement)
  end
end
