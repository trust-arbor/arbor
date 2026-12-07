defmodule Arbor.Security.VerifyHumanSessionTest do
  use ExUnit.Case, async: false

  alias Arbor.Security
  alias Arbor.Security.SessionToken
  alias Arbor.Security.TestConversationSession

  @moduletag :fast

  setup do
    keys = [:session_token_secret, :session_token_module]
    previous = Map.new(keys, &{&1, Application.fetch_env(:arbor_capabilities, &1)})

    Application.put_env(
      :arbor_capabilities,
      :session_token_secret,
      "isolated-login-proof-test-at-least-thirty-two-bytes"
    )

    Application.put_env(:arbor_capabilities, :session_token_module, SessionToken)

    on_exit(fn ->
      Enum.each(previous, fn
        {key, {:ok, value}} -> Application.put_env(:arbor_capabilities, key, value)
        {key, :error} -> Application.delete_env(:arbor_capabilities, key)
      end)
    end)

    :ok
  end

  test "valid exact human subject authenticates without resource authority" do
    {:ok, token} = SessionToken.generate("human_session_owner")
    assert :ok = Security.verify_human_session("human_session_owner", token)
    assert {:error, :unauthorized} = Security.verify_human_session("human_other", token)
  end

  test "security regression: expired or malformed session proof is rejected" do
    expired = expired_token("human_session_owner")

    for token <- [expired, "malformed", "", nil, String.duplicate("a", 4097)],
        do:
          assert(
            {:error, :unauthorized} = Security.verify_human_session("human_session_owner", token)
          )
  end

  test "security regression: scoped conversation proof cannot become general dashboard login" do
    {:ok, token} = TestConversationSession.issue("human_session_owner", "agent_target")

    assert {:ok, "human_session_owner"} =
             SessionToken.verify_for(token, "arbor://chat/agent/agent_target", :chat)

    assert {:error, :invalid_token_scope} =
             SessionToken.verify_for(token, "arbor://chat/agent/agent_other", :chat)

    assert {:error, :unauthorized} = Security.verify_human_session("human_session_owner", token)
  end

  test "nonhuman token cannot authenticate a human dashboard session" do
    {:ok, token} = SessionToken.generate("agent_caller")
    assert {:error, :unauthorized} = Security.verify_human_session("agent_caller", token)
  end

  defp expired_token(principal) do
    {:ok, token} = SessionToken.generate(principal)

    {:ok, <<_signature::binary-size(32), bytes::binary>>} =
      Base.url_decode64(token, padding: false)

    now = System.os_time(:second)

    payload =
      bytes
      |> :erlang.binary_to_term([:safe])
      |> Map.merge(%{iat: now - 120, exp: now - 60})

    expired_bytes = :erlang.term_to_binary(payload)
    secret = Application.fetch_env!(:arbor_capabilities, :session_token_secret)
    signature = :crypto.mac(:hmac, :sha256, secret, expired_bytes)
    Base.url_encode64(signature <> expired_bytes, padding: false)
  end
end
