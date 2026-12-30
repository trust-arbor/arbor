defmodule Arbor.Memory.ResourceAuthorityPortTest do
  use ExUnit.Case, async: false

  @moduletag :fast

  test "security regression: an absent provider never selects loaded Security" do
    for result <- [{:ok, :authorized}, {:error, :literal_security_denied}] do
      assert_cold(
        ~S"""
        Application.delete_env(:arbor_memory, :resource_authority_provider)

        assert Arbor.Memory.authorize_write("caller", "target", nil) ==
                 {:error, {:unauthorized, :security_unavailable}}

        refute_receive {:literal_security_call, _}, 0
        """,
        result
      )
    end
  end

  test "security regression: invalid providers never fall back to loaded Security" do
    for result <- [{:ok, :authorized}, {:error, :literal_security_denied}] do
      assert_cold(
        ~S"""
        for provider <- [nil, true, false, "Arbor.Security", 42, [], %{},
                         MissingResourceAuthorityProvider, MissingCallback] do
          Application.put_env(:arbor_memory, :resource_authority_provider, provider)

          assert Arbor.Memory.authorize_write("caller", "target", nil) ==
                   {:error, {:unauthorized, :security_unavailable}}

          refute_receive {:literal_security_call, _}, 0
        end
        """,
        result
      )
    end
  end

  test "configured operation provider receives exact operations, identities and filtered scopes" do
    assert_cold(~S"""
    Application.put_env(:arbor_memory, :resource_authority_provider, RecordingAuthority)
    caller = "caller-distinct"
    target = "target-distinct"
    opts = [verify_identity: true, task_id: "task", limit: 3,
            principal_scope: {:opaque, "principal"}, session_id: "session", ignored: true]
    scope = [task_id: "task", principal_scope: {:opaque, "principal"}, session_id: "session"]
    node = %{type: :fact, content: "content"}

    calls = [
      {:authorize_init, [caller, target, opts], :init, []},
      {:authorize_cleanup, [caller, target], :cleanup, []},
      {:authorize_index, [caller, target, "content", %{}, opts], :write, []},
      {:authorize_recall, [caller, target, "query", opts], :read, scope},
      {:authorize_search, [caller, target, "query", opts], :search, []},
      {:authorize_hybrid_search, [caller, target, "query", [limit: 3]], :search, []},
      {:authorize_read, [caller, target, opts], :read, []},
      {:authorize_write, [caller, target, nil], :write, []},
      {:authorize_add_knowledge, [caller, target, node], :write, []},
      {:authorize_add_knowledge_with_outcome, [caller, target, node, opts], :write, scope}
    ]

    for {function, args, operation, expected_scope} <- calls do
      assert apply(Arbor.Memory, function, args) ==
               {:error, {:unauthorized, :operation_provider_denied}}

      assert_receive {:operation_call, ^caller, ^operation, ^target, ^expected_scope}, 0
      refute_receive {:operation_call, _, _, _, _}, 0
      refute_receive {:literal_security_call, _}, 0
    end

    # Re-resolve the trusted binding on each public authorization invocation.
    Application.put_env(:arbor_memory, :resource_authority_provider, MissingCallback)
    assert Arbor.Memory.authorize_read(caller, target) ==
             {:error, {:unauthorized, :security_unavailable}}
    refute_receive {:operation_call, _, _, _, _}, 0

    Application.put_env(:arbor_memory, :resource_authority_provider, RecordingAuthority)
    assert Arbor.Memory.authorize_read(caller, target) ==
             {:error, {:unauthorized, :operation_provider_denied}}
    assert_receive {:operation_call, ^caller, :read, ^target, []}, 0
    refute_receive {:literal_security_call, _}, 0
    """)
  end

  test "unbound calls skip host URI construction and retain earlier option validation" do
    assert_cold(~S"""
    Application.delete_env(:arbor_memory, :resource_authority_provider)

    assert Arbor.Memory.authorize_init("caller", %{}) ==
             {:error, {:unauthorized, :security_unavailable}}

    assert_raise FunctionClauseError, fn ->
      Arbor.Memory.authorize_recall("caller", "target", "query", :invalid_options)
    end

    assert_raise FunctionClauseError, fn ->
      Arbor.Memory.authorize_add_knowledge_with_outcome("caller", "target", %{}, :invalid_options)
    end

    assert Arbor.Memory.authorize_hybrid_search("caller", "target", "query", session_id: "session") ==
             {:error, :invalid_hybrid_search_request}

    refute_receive {:operation_call, _, _, _, _}, 0
    refute_receive {:literal_security_call, _}, 0
    """)
  end

  defp assert_cold(body, security_result \\ {:error, :literal_security_denied}) do
    script = """
    import ExUnit.Assertions
    assert :code.is_loaded(Arbor.Security) == false
    Process.put(:literal_security_result, #{inspect(security_result)})

    defmodule Arbor.Security do
      def healthy? do
        send(self(), {:literal_security_call, :healthy?})
        true
      end

      def authorize(_caller, _resource, _action, _opts), do: record(:authorize)
      def authorize_self_scoped(_caller, _resource, _target, _parent, _action, _opts),
        do: record(:authorize_self_scoped)

      defp record(callback) do
        send(self(), {:literal_security_call, callback})
        Process.get(:literal_security_result)
      end
    end

    defmodule MissingCallback do
      def authorize_operation(_, _, _), do: raise("wrong arity must not be called")
    end

    defmodule RecordingAuthority do
      def authorize_operation(caller, operation, target, opts) do
        send(self(), {:operation_call, caller, operation, target, opts})
        {:error, :operation_provider_denied}
      end
    end

    Code.ensure_loaded!(Arbor.Memory)
    #{body}

    for {app, _, _} <- Application.started_applications() do
      refute String.starts_with?(Atom.to_string(app), "arbor_")
    end

    for name <- [Arbor.Memory.Supervisor, Arbor.Memory.MutationAdmission.RuntimeIdentity,
                 Arbor.Security.CapabilityStore] do
      assert Process.whereis(name) == nil
    end

    IO.puts("MEMORY_RESOURCE_AUTHORITY_COLD_OK")
    """

    paths = Enum.flat_map(:code.get_path(), &["-pa", List.to_string(&1)])

    {output, status} =
      System.cmd("elixir", ["--erl", "+S 1"] ++ paths ++ ["-e", script], stderr_to_stdout: true)

    assert status == 0, output
    assert output =~ "MEMORY_RESOURCE_AUTHORITY_COLD_OK"
  end
end
