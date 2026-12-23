Code.require_file("../../support/approval_answer_fixture.ex", __DIR__)

defmodule Arbor.Security.MemoryReadAuthorityTest do
  # NOT async: changes the security settings.
  use ExUnit.Case, async: false

  alias Arbor.Security
  alias Arbor.Security.SessionToken
  alias Arbor.Security.TestIdentityMutation
  alias Arbor.Security.TestSupport.ApprovalAnswerFixture, as: Fixture

  @moduletag :fast
  @refused {:error, :memory_read_required}

  defmodule Council do
    # Where a request for approval would go.
    def healthy?, do: true

    def submit(proposal, _opts) do
      send(Application.fetch_env!(:arbor_capabilities, :memory_read_observer), proposal)
      {:ok, "proposal"}
    end
  end

  setup do
    context = Fixture.setup!(store_signing_key: true)
    previous = Application.fetch_env(:arbor_capabilities, :consensus_module)

    on_exit(fn ->
      Application.delete_env(:arbor_capabilities, :memory_read_observer)

      case previous do
        {:ok, module} -> Application.put_env(:arbor_capabilities, :consensus_module, module)
        :error -> Application.delete_env(:arbor_capabilities, :consensus_module)
      end
    end)

    Application.put_env(:arbor_capabilities, :memory_read_observer, self())
    Application.put_env(:arbor_capabilities, :consensus_module, Council)
    context
  end

  test "a grant covers the memory it names, until it is revoked", ctx do
    assert read(ctx) == @refused

    grant = Fixture.grant!(ctx.human_id, "arbor://memory/read/#{ctx.agent_id}")

    assert read(ctx) == :ok
    assert read(%{ctx | agent_id: ctx.agent_id <> "1"}) == @refused

    assert :ok = Security.revoke_fixture(grant.id)
    assert read(ctx) == @refused
  end

  test "a grant for every memory, or for everything, covers each", ctx do
    for resource <- ["arbor://memory/read/**", "arbor://**"] do
      grant = Fixture.grant!(ctx.human_id, resource)
      assert {resource, read(ctx)} == {resource, :ok}
      assert :ok = Security.revoke_fixture(grant.id)
    end
  end

  test "every agent's memory takes a grant for every agent", ctx do
    for {resource, answer} <- [
          {"arbor://memory/read/#{ctx.agent_id}", @refused},
          {"arbor://memory/read/**", :ok},
          {"arbor://**", :ok}
        ] do
      grant = Fixture.grant!(ctx.human_id, resource)
      assert {resource, read(%{ctx | agent_id: :every})} == {resource, answer}
      assert :ok = Security.revoke_fixture(grant.id)
    end

    assert read(%{ctx | agent_id: :every}) == @refused
  end

  test "a grant for something else about memory does not", ctx do
    for resource <- [
          "arbor://memory/write/#{ctx.agent_id}",
          "arbor://memory/search/**",
          "arbor://memory/read"
        ] do
      grant = Fixture.grant!(ctx.human_id, resource)
      assert {resource, read(ctx)} == {resource, @refused}
      assert :ok = Security.revoke_fixture(grant.id)
    end
  end

  test "a grant counts only if it holds for every look, and nobody is asked", ctx do
    hour = DateTime.utc_now().hour
    closed = %{start_hour: rem(hour + 2, 24), end_hour: rem(hour + 3, 24)}

    for {opts, answer} <- [
          {[constraints: %{requires_approval: true}], @refused},
          {[constraints: %{rate_limit: 1_000}], @refused},
          {[constraints: %{time_window: closed}], @refused},
          {[max_uses: 1_000], @refused},
          {[constraints: %{time_window: %{start_hour: 0, end_hour: 24}}], :ok},
          {[constraints: %{requires_approval: false}], :ok}
        ] do
      grant = Fixture.grant!(ctx.human_id, "arbor://memory/read/#{ctx.agent_id}", opts)
      assert {opts, read(ctx)} == {opts, answer}
      assert :ok = Security.revoke_fixture(grant.id)
    end

    refute_received _request
  end

  test "it takes the session of the person who holds the grant", ctx do
    Fixture.grant!(ctx.human_id, "arbor://memory/read/**")
    other = Fixture.human!()
    {:ok, others_token} = SessionToken.generate(other)

    for token <- [nil, "", "forged", others_token] do
      assert {token, read(%{ctx | token: token})} == {token, @refused}
    end

    assert read(%{ctx | human_id: other, token: others_token}) == @refused
    assert read(%{ctx | human_id: nil}) == @refused
    assert read(ctx) == :ok
  end

  test "a person who logged out or was suspended reads nothing", ctx do
    Fixture.grant!(ctx.human_id, "arbor://memory/read/**")
    {:ok, second_token} = SessionToken.generate(ctx.human_id)

    assert :ok = Security.revoke_human_session(ctx.human_id, ctx.token)
    assert read(ctx) == @refused
    assert read(%{ctx | token: second_token}) == :ok

    assert :ok = TestIdentityMutation.suspend(ctx.human_id)
    assert read(%{ctx | token: second_token}) == @refused
  end

  test "the agent id cannot name another resource", ctx do
    Fixture.grant!(ctx.human_id, "arbor://memory/read/**")

    for id <-
          ["", "*", "**", "..", "../x", "x/y", "x y", "x\n", String.duplicate("a", 257)] ++
            [nil, :agent, 1] do
      assert {id, read(%{ctx | agent_id: id})} == {id, @refused}
    end
  end

  defp read(ctx), do: Security.authorize_memory_read(ctx.human_id, ctx.agent_id, ctx.token)
end
