defmodule Arbor.Security.RevokeHumanSessionSecurityRegressionTest do
  # The facade could issue and verify a human session token but not end one, so
  # a browser logout had no way to kill the bearer it had been given.
  use ExUnit.Case, async: false

  alias Arbor.Security
  alias Arbor.Security.SessionToken
  alias Arbor.Security.TestConversationSession

  @moduletag :fast
  @moduletag :security_regression

  @owner "human_session_owner"
  @secret "isolated-logout-proof-test-at-least-thirty-two-bytes"

  # A verifier whose registry never confirms the revocation.
  defmodule UnconfirmedRevocation do
    def revoke(_token, _principal), do: {:error, :session_registry_unavailable}
  end

  # A verifier that can check a session but has no way to end one.
  defmodule NoRevocation do
    def verify(_token), do: {:ok, "human_session_owner"}
  end

  setup do
    keys = [:session_token_secret, :session_token_module]
    previous = Map.new(keys, &{&1, Application.fetch_env(:arbor_capabilities, &1)})

    Application.put_env(:arbor_capabilities, :session_token_secret, @secret)
    Application.put_env(:arbor_capabilities, :session_token_module, SessionToken)

    on_exit(fn ->
      Enum.each(previous, fn
        {key, {:ok, value}} -> Application.put_env(:arbor_capabilities, key, value)
        {key, :error} -> Application.delete_env(:arbor_capabilities, key)
      end)
    end)

    {:ok, token} = SessionToken.generate(@owner)
    assert :ok = Security.verify_human_session(@owner, token)

    %{token: token}
  end

  test "security regression: revoking a human session kills its token at once", %{token: token} do
    assert :ok = Security.revoke_human_session(@owner, token)

    assert {:error, :unauthorized} = Security.verify_human_session(@owner, token)
    assert {:error, :session_revoked} = SessionToken.verify(token)
  end

  test "security regression: a token issued to another principal is refused and stays live",
       %{token: token} do
    for principal <- ["human_other", "agent_session_owner", "", nil] do
      assert {:error, :unauthorized} = Security.revoke_human_session(principal, token)
    end

    assert :ok = Security.verify_human_session(@owner, token)
  end

  test "security regression: only the named session ends, not the subject's other logins",
       %{token: token} do
    {:ok, other_browser} = SessionToken.generate(@owner)

    assert :ok = Security.revoke_human_session(@owner, token)

    assert {:error, :unauthorized} = Security.verify_human_session(@owner, token)
    assert :ok = Security.verify_human_session(@owner, other_browser)
  end

  test "security regression: a session that is already over answers :ok and stays over",
       %{token: token} do
    now = System.os_time(:second)
    expired = resign(token, &%{&1 | iat: now - 120, exp: now - 60})
    never_registered = resign(token, &%{&1 | sid: String.duplicate("0", 32)})

    assert :ok = Security.revoke_human_session(@owner, token)

    for over <- [token, expired, never_registered] do
      assert :ok = Security.revoke_human_session(@owner, over)
      assert {:error, :unauthorized} = Security.verify_human_session(@owner, over)
    end

    # Still bound to its subject: a dead token does not open the call to others.
    assert {:error, :unauthorized} = Security.revoke_human_session("human_other", token)
  end

  test "security regression: forged and malformed tokens are refused and revoke nothing",
       %{token: token} do
    {:ok, <<first, rest::binary>>} = Base.url_decode64(token, padding: false)
    forged = Base.url_encode64(<<Bitwise.bxor(first, 1), rest::binary>>, padding: false)

    for bad <- [forged, "malformed", "", nil, String.duplicate("a", 4097)] do
      assert {:error, :unauthorized} = Security.revoke_human_session(@owner, bad)
    end

    assert :ok = Security.verify_human_session(@owner, token)
  end

  test "security regression: a scoped conversation proof is not a browser session to end" do
    {:ok, proof} = TestConversationSession.issue(@owner, "agent_target")

    assert {:error, :unauthorized} = Security.revoke_human_session(@owner, proof)

    assert {:ok, @owner} =
             SessionToken.verify_for(proof, "arbor://chat/agent/agent_target", :chat)
  end

  test "security regression: an unconfirmed revocation is never reported as done",
       %{token: token} do
    for verifier <- [UnconfirmedRevocation, NoRevocation] do
      Application.put_env(:arbor_capabilities, :session_token_module, verifier)
      assert {:error, :unauthorized} = Security.revoke_human_session(@owner, token)
    end
  end

  # An authentic token (signed with this test's secret) carrying changed claims.
  defp resign(token, change) do
    {:ok, <<_mac::binary-size(32), bytes::binary>>} = Base.url_decode64(token, padding: false)

    bytes = bytes |> :erlang.binary_to_term([:safe]) |> change.() |> :erlang.term_to_binary()
    Base.url_encode64(:crypto.mac(:hmac, :sha256, @secret, bytes) <> bytes, padding: false)
  end
end
