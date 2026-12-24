defmodule Arbor.Security.RefusalRecordSecurityRegressionTest do
  @moduledoc """
  Security regression: the log of security events says what was refused, and only that.

  A call that a grant for a more general address permits left a refusal, for the exact
  address that was tried first.
  """
  use ExUnit.Case, async: false

  alias Arbor.Security
  alias Arbor.Security.TestSupport.RecordingEventLogAdapter, as: Log

  @moduletag :fast
  @moduletag :security_regression

  @parent "arbor://historian/query"

  defmodule StoreWithoutAnswer do
    def find_authorizing(_principal_id, _resource_uri), do: exit(:timeout)
  end

  setup do
    me = "agent_refusal_#{System.unique_integer([:positive])}"
    on_exit(fn -> Security.CapabilityStore.revoke_all_fixture(me) end)
    {:ok, me: me, mine: "#{@parent}/agent:#{me}"}
  end

  describe "an exact address and a more general one" do
    test "security regression: what the general one permits does not look refused", ctx do
      grant!(ctx.me, @parent)
      assert {:ok, :authorized} = look_at_mine(ctx)
      assert recorded(ctx.me) == [{:authorization_granted, @parent, nil}]
    end

    test "without a grant there is one refusal, for what was asked for", ctx do
      assert {:error, :unauthorized} = look_at_mine(ctx)
      assert recorded(ctx.me) == [{:authorization_denied, ctx.mine, ":unauthorized"}]
    end

    test "a grant for the exact address that is used up leaves it to the general one", ctx do
      grant!(ctx.me, ctx.mine, constraints: %{rate_limit: 1})
      assert {:ok, :authorized} = look_at_mine(ctx)
      assert [{:authorization_granted, mine, nil}] = recorded(ctx.me)
      assert mine == ctx.mine

      assert {:error, {:constraint_violated, :rate_limit, _}} = look_at_mine(ctx)
      assert [{:authorization_denied, ^mine, _reason}] = recorded(ctx.me)

      grant!(ctx.me, @parent)
      assert {:ok, :authorized} = look_at_mine(ctx)

      assert [{:authorization_denied, ^mine, _reason}, {:authorization_granted, @parent, nil}] =
               recorded(ctx.me)
    end

    test "resources_to_ask/2 leaves out what no grant covers", ctx do
      both = [ctx.mine, @parent]
      assert Security.resources_to_ask(ctx.me, both) == [ctx.mine]

      grant!(ctx.me, @parent)
      assert Security.resources_to_ask(ctx.me, both) == [@parent]

      grant!(ctx.me, ctx.mine)
      assert Security.resources_to_ask(ctx.me, both) == both
      assert recorded(ctx.me) == []

      # Then the decision has to say what is wrong.
      put_env(:capability_store_module, StoreWithoutAnswer)
      assert Security.resources_to_ask(ctx.me <> "_other", both) == both
    end
  end

  defp look_at_mine(%{me: me, mine: mine}),
    do: Security.authorize_self_scoped(me, mine, me, @parent, :query, verify_identity: false)

  defp grant!(principal, resource, opts \\ []) do
    grant = Keyword.merge([principal: principal, resource: resource], opts)
    assert {:ok, _capability} = Security.grant_fixture(grant)
    Log.reset()
  end

  # What was decided for the principal since the last call.
  defp recorded(principal) do
    decisions =
      for {:persist_security_event, type, %{principal_id: ^principal} = data} <- Log.invocations(),
          type in [:authorization_granted, :authorization_denied],
          do: {type, data.resource_uri, data[:reason]}

    Log.reset()
    decisions
  end

  defp put_env(key, value) do
    previous = Application.fetch_env(:arbor_capabilities, key)
    Application.put_env(:arbor_capabilities, key, value)

    on_exit(fn ->
      case previous do
        {:ok, old} -> Application.put_env(:arbor_capabilities, key, old)
        :error -> Application.delete_env(:arbor_capabilities, key)
      end
    end)
  end
end
