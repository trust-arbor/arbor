defmodule Arbor.Dashboard.MemoryAccessTest do
  # What the pages show is tested in live/memory_access_security_regression_test.exs.
  #
  # NOT async: changes the login settings and the list of readers.
  use ExUnit.Case, async: false

  alias Arbor.Dashboard.{MemoryAccess, OidcAuth, ProjectConfig, TestBrowser}
  alias Arbor.Security
  alias Arbor.Security.{SessionToken, TestIdentityMutation}

  @moduletag :fast

  setup_all do
    :ok = Arbor.Security.TestBootstrap.start!()
    :ok
  end

  setup do
    keys = [
      {:arbor_capabilities, :oidc},
      {:arbor_capabilities, :session_token_secret},
      {:arbor_dashboard, :local_dev_operator},
      {:arbor_dashboard, :memory_readers}
    ]

    previous = Enum.map(keys, fn {app, key} -> {app, key, Application.fetch_env(app, key)} end)

    on_exit(fn ->
      Enum.each(previous, fn
        {app, key, {:ok, value}} -> Application.put_env(app, key, value)
        {app, key, :error} -> Application.delete_env(app, key)
      end)
    end)

    Application.put_env(:arbor_capabilities, :oidc, [])

    Application.put_env(
      :arbor_capabilities,
      :session_token_secret,
      "isolated-memory-access-secret-32-bytes"
    )

    :ok
  end

  describe "a person on the operator's list" do
    setup do
      reader = TestBrowser.register_person!("reader-#{System.unique_integer([:positive])}")
      {:ok, token} = SessionToken.generate(reader)
      Application.put_env(:arbor_dashboard, :memory_readers, [reader])
      %{reader: reader, token: token}
    end

    test "reads with their own session and with nothing else", %{reader: reader, token: token} do
      other = TestBrowser.register_person!("other-#{System.unique_integer([:positive])}")
      {:ok, others_token} = SessionToken.generate(other)

      assert may_read?(reader, token)

      for {person, proof} <- [
            {reader, nil},
            {reader, ""},
            {reader, "forged"},
            {reader, others_token},
            {other, token},
            {other, others_token},
            {nil, token},
            {nil, nil}
          ] do
        refute may_read?(person, proof), inspect({person, proof})
      end
    end

    test "reads no longer after logging out", %{reader: reader, token: token} do
      assert may_read?(reader, token)
      assert :ok = Security.revoke_human_session(reader, token)
      refute may_read?(reader, token)
    end

    test "reads no longer once suspended", %{reader: reader, token: token} do
      assert may_read?(reader, token)
      assert :ok = TestIdentityMutation.suspend(reader)
      refute may_read?(reader, token)
    end
  end

  test "the list is what ARBOR_DASHBOARD_MEMORY_READERS says, and empty without it" do
    for {value, readers} <- [
          {nil, []},
          {" , ", []},
          {"human_a", ["human_a"]},
          {"human_a, human_b,", ["human_a", "human_b"]}
        ] do
      config = ProjectConfig.read(:dev, %{"ARBOR_DASHBOARD_MEMORY_READERS" => value})
      assert {value, config[:arbor_dashboard][:memory_readers]} == {value, readers}
    end
  end

  test "the local operator reads only where a dashboard has one" do
    Application.put_env(:arbor_dashboard, :local_dev_operator, true)
    operator = OidcAuth.local_dev_operator_id()

    assert may_read?(operator, nil, true)
    refute may_read?(operator, nil, false)
    refute may_read?("human_other", nil, true)

    Application.put_env(:arbor_dashboard, :local_dev_operator, false)
    refute may_read?(operator, nil, true)

    # With a login there is a proof to ask for.
    Application.put_env(:arbor_dashboard, :local_dev_operator, true)

    Application.put_env(:arbor_capabilities, :oidc,
      providers: [%{issuer: "https://login.example", client_id: "dashboard"}]
    )

    refute may_read?(operator, nil, true)
  end

  # What `Nav` makes of a browser's session.
  defp may_read?(person, token, local_operator? \\ false) do
    assigns = %{
      __changed__: %{},
      current_agent_id: person,
      session_token: token,
      local_dev_operator?: local_operator?
    }

    answers =
      for agent <- ["agent_someone", :every],
          do: MemoryAccess.may_read?(%Phoenix.LiveView.Socket{assigns: assigns}, agent)

    assert [answer] = Enum.uniq(answers)
    answer
  end
end
