defmodule Arbor.Memory.PrivateAuthorityPortTest do
  use ExUnit.Case, async: false

  alias Arbor.Memory.PrivateAuthority

  @unavailable :private_goal_authority_unavailable
  @calls [
    {:authorize_private_memory_turn, [nil, :read]},
    {:attest_private_memory_record, [nil, %{}]},
    {:verify_private_memory_record, [%{}, %{}]},
    {:attest_private_memory_source, [nil, %{}]},
    {:verify_private_memory_source, [%{}, %{}]},
    {:attest_private_memory_record_from_source, [nil, %{}, %{}, %{}]},
    {:attest_private_goal_snapshot, [nil, %{}]},
    {:verify_private_goal_snapshot, [%{}, %{}]},
    {:attest_private_relationship_snapshot, [nil, %{}]},
    {:verify_private_relationship_snapshot, [%{}, %{}]}
  ]

  defmodule AllCallbacks do
    def authorize_private_memory_turn(_, _), do: response()
    def attest_private_memory_record(_, _), do: response()
    def verify_private_memory_record(_, _), do: response()
    def attest_private_memory_source(_, _), do: response()
    def verify_private_memory_source(_, _), do: response()
    def attest_private_memory_record_from_source(_, _, _, _), do: response()
    def attest_private_goal_snapshot(_, _), do: response()
    def verify_private_goal_snapshot(_, _), do: response()
    def attest_private_relationship_snapshot(_, _), do: response()
    def verify_private_relationship_snapshot(_, _), do: response()

    defp response do
      case Process.get(:private_authority_port_test_response) do
        :crash -> raise "authority down"
        value -> value
      end
    end
  end

  defmodule MalformedScope do
    def authorize_private_memory_turn(_admission, _operation), do: {:ok, %{}}
  end

  defmodule MalformedStamp do
    def attest_private_goal_snapshot(_admission, _descriptor), do: {:ok, %{}}
  end

  defmodule MalformedVerification do
    def verify_private_goal_snapshot(_descriptor, _stamp), do: {:ok, true}
  end

  defmodule Denied do
    def authorize_private_memory_turn(_admission, _operation), do: {:error, :receipt_revoked}
  end

  defmodule Crashing do
    def authorize_private_memory_turn(_admission, _operation), do: raise("authority down")
  end

  defmodule Partial do
    def authorize_private_memory_turn(_admission, _operation) do
      {:ok,
       %{
         agent_id: "agent",
         human_id: "human",
         engagement_id: "engagement",
         session_id: "session",
         turn_id: "turn"
       }}
    end
  end

  setup do
    previous = Application.fetch_env(:arbor_memory, :private_memory_security)

    on_exit(fn ->
      case previous do
        {:ok, provider} -> Application.put_env(:arbor_memory, :private_memory_security, provider)
        :error -> Application.delete_env(:arbor_memory, :private_memory_security)
      end
    end)
  end

  test "an absent provider stays unbound even when Security is loaded" do
    assert Code.ensure_loaded?(Arbor.Security)
    assert Code.ensure_loaded?(Arbor.Security.MemoryAccess)
    Application.delete_env(:arbor_memory, :private_memory_security)

    assert {:error, @unavailable} =
             PrivateAuthority.call(:authorize_private_memory_turn, [nil, :read], @unavailable)

    assert {:error, @unavailable} =
             PrivateAuthority.require_callback(:verify_private_goal_snapshot, 2, @unavailable)
  end

  test "the focused product provider keeps every existing callback and its closed denial" do
    provider = Arbor.Security.MemoryAccess
    assert Code.ensure_loaded?(provider)
    Application.put_env(:arbor_memory, :private_memory_security, provider)

    for {callback, args} <- @calls do
      assert :ok = PrivateAuthority.require_callback(callback, length(args), @unavailable)
      assert {:error, reason} = PrivateAuthority.call(callback, args, @unavailable)
      refute reason == @unavailable
    end
  end

  test "invalid binding and missing callback fail closed" do
    Application.put_env(:arbor_memory, :private_memory_security, "Arbor.Security")

    assert {:error, @unavailable} =
             PrivateAuthority.call(:authorize_private_memory_turn, [nil, :read], @unavailable)

    Application.put_env(:arbor_memory, :private_memory_security, Partial)

    assert {:ok, %{agent_id: "agent"}} =
             PrivateAuthority.call(:authorize_private_memory_turn, [nil, :read], @unavailable)

    assert {:error, @unavailable} =
             PrivateAuthority.call(:verify_private_goal_snapshot, [%{}, %{}], @unavailable)
  end

  test "all ten callbacks reject invalid, malformed, and crashing providers" do
    Application.put_env(:arbor_memory, :private_memory_security, "invalid.provider")

    for {callback, args} <- @calls do
      assert {:error, @unavailable} = PrivateAuthority.call(callback, args, @unavailable)
    end

    Application.put_env(:arbor_memory, :private_memory_security, AllCallbacks)

    for response <- [:malformed, :crash] do
      Process.put(:private_authority_port_test_response, response)

      for {callback, args} <- @calls do
        assert {:error, @unavailable} = PrivateAuthority.call(callback, args, @unavailable)
      end
    end
  end

  test "malformed authorization, stamp, and verification success results fail closed" do
    Application.put_env(:arbor_memory, :private_memory_security, MalformedScope)

    assert {:error, @unavailable} =
             PrivateAuthority.call(:authorize_private_memory_turn, [nil, :read], @unavailable)

    Application.put_env(:arbor_memory, :private_memory_security, MalformedStamp)

    assert {:error, @unavailable} =
             PrivateAuthority.call(:attest_private_goal_snapshot, [nil, %{}], @unavailable)

    Application.put_env(:arbor_memory, :private_memory_security, MalformedVerification)

    assert {:error, @unavailable} =
             PrivateAuthority.call(:verify_private_goal_snapshot, [%{}, %{}], @unavailable)
  end

  test "a substantive denial is preserved and a provider crash is unavailable" do
    Application.put_env(:arbor_memory, :private_memory_security, Denied)

    assert {:error, :receipt_revoked} =
             PrivateAuthority.call(:authorize_private_memory_turn, [nil, :write], @unavailable)

    Application.put_env(:arbor_memory, :private_memory_security, Crashing)

    assert {:error, @unavailable} =
             PrivateAuthority.call(:authorize_private_memory_turn, [nil, :write], @unavailable)
  end
end
