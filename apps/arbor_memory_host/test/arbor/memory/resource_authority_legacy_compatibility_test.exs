defmodule Arbor.Memory.ResourceAuthorityLegacyCompatibilityTest do
  use ExUnit.Case, async: false

  @moduletag :fast
  @ordinary """
  def authorize(caller, uri, action, opts),
    do: LegacyProbe.respond(:ordinary, [caller, uri, action, opts])
  """
  @helper """
  def authorize_self_scoped(caller, uri, target, parent, action, opts),
    do: LegacyProbe.respond(:helper, [caller, uri, target, parent, action, opts])
  """
  @health "def healthy?, do: LegacyProbe.health()"

  describe "legacy product backend compatibility" do
    @describetag :legacy_baseline

    test "exact resources, action and filtered options survive the host extraction" do
      assert_cold(@ordinary <> @helper, ~S"""
      caller = "caller"
      target = "target"
      opts = [session_id: "session", ignored: true, principal_scope: "principal",
              task_id: "task", verify_identity: true]
      scope = [verify_identity: false, session_id: "session",
               principal_scope: "principal", task_id: "task"]
      node = %{type: :fact, content: "content"}
      calls = [
        {:authorize_init, [caller, target, opts], "init", :ordinary, [verify_identity: false]},
        {:authorize_cleanup, [caller, target], "cleanup", :ordinary, [verify_identity: false]},
        {:authorize_index, [caller, target, "content", %{}, opts], "write", :helper, [verify_identity: false]},
        {:authorize_recall, [caller, target, "query", opts], "read", :helper, scope},
        {:authorize_search, [caller, target, "query", opts], "search", :helper, [verify_identity: false]},
        {:authorize_hybrid_search, [caller, target, "query", []], "search", :helper, [verify_identity: false]},
        {:authorize_read, [caller, target, opts], "read", :helper, [verify_identity: false]},
        {:authorize_write, [caller, target, nil], "write", :helper, [verify_identity: false]},
        {:authorize_add_knowledge, [caller, target, node], "write", :helper, [verify_identity: false]},
        {:authorize_add_knowledge_with_outcome, [caller, target, node, opts], "write", :helper, scope}
      ]
      for {function, args, operation, route, auth_opts} <- calls do
        assert apply(Arbor.Memory, function, args) == {:error, {:unauthorized, :legacy_denied}}
        scoped = "arbor://memory/#{operation}/target"
        expected = case route do
          :ordinary -> [caller, scoped, :execute, auth_opts]
          :helper -> [caller, scoped, target, "arbor://memory/#{operation}", :execute, auth_opts]
        end
        assert LegacyProbe.events() == [{route, expected}]
      end
      """)
    end

    test "authorize-only and helper-only backends work without a health callback" do
      for backend <- [@ordinary, @helper] do
        assert_cold(backend, ~S"""
        route = if function_exported?(Arbor.Security, :authorize, 4), do: :ordinary, else: :helper
        for response <- [{:ok, :authorized}, {:ok, :authorized, %{receipt: "receipt"}}] do
          Process.put(:response, response)
          assert Arbor.Memory.authorize_write("caller", "target", nil) ==
                   {:error, {:working_memory_store, :invalid_working_memory}}
          expected = if route == :ordinary,
            do: ["caller", "arbor://memory/write/target", :execute, [verify_identity: false]],
            else: ["caller", "arbor://memory/write/target", "target", "arbor://memory/write",
                   :execute, [verify_identity: false]]
          assert LegacyProbe.events() == [{route, expected}]
        end
        Process.put(:response, {:error, :legacy_denied})
        for {function, operation} <- [{:authorize_init, "init"}, {:authorize_cleanup, "cleanup"}] do
          reason = if route == :ordinary, do: :legacy_denied, else: :security_unavailable
          assert apply(Arbor.Memory, function, ["caller", "target"]) == {:error, {:unauthorized, reason}}
          expected = if route == :ordinary,
            do: [{:ordinary, ["caller", "arbor://memory/#{operation}/target", :execute, [verify_identity: false]]}],
            else: []
          assert LegacyProbe.events() == expected
        end
        """)
      end
    end

    test "an unavailable first health probe can fall through to a fresh ordinary probe" do
      assert_cold(@ordinary <> @helper <> @health, ~S"""
      for first <- [false, nil, :raise, :exit] do
        Process.put(:health, [first, true])
        assert Arbor.Memory.authorize_read("caller", "target") == {:error, {:unauthorized, :legacy_denied}}
        assert LegacyProbe.events() == [
          {:health, [first]}, {:health, [true]},
          {:ordinary, ["caller", "arbor://memory/read/target", :execute, [verify_identity: false]]}
        ]
      end
      """)
    end

    test "truthy non-Boolean health is available and health throws propagate" do
      assert_cold(@ordinary <> @helper <> @health, ~S"""
      for value <- [true, :available, 0, "", []] do
        Process.put(:health, [value])
        assert Arbor.Memory.authorize_read("caller", "target") == {:error, {:unauthorized, :legacy_denied}}
        assert LegacyProbe.events() == [
          {:health, [value]},
          {:helper, ["caller", "arbor://memory/read/target", "target", "arbor://memory/read",
                     :execute, [verify_identity: false]]}
        ]
      end
      Process.put(:health, [:throw])
      assert catch_throw(Arbor.Memory.authorize_read("caller", "target")) == :legacy_throw
      assert LegacyProbe.events() == [{:health, [:throw]}]
      """)
    end

    test "authorization outcomes propagate and helper outcomes never trigger ordinary fallback" do
      for backend <- [@ordinary, @ordinary <> @helper] do
        assert_cold(backend, ~S"""
        route = if function_exported?(Arbor.Security, :authorize_self_scoped, 6), do: :helper, else: :ordinary
        for response <- [{:error, :legacy_denied}, {:ok, :pending_approval, "proposal"},
                         :raise, :exit, :throw, :malformed] do
          Process.put(:response, response)
          call = fn -> Arbor.Memory.authorize_read("caller", "target") end
          case response do
            {:error, _} -> assert call.() == {:error, {:unauthorized, :legacy_denied}}
            {:ok, :pending_approval, _} -> assert_raise CaseClauseError, call
            :raise -> assert_raise RuntimeError, "legacy failure", call
            :exit -> assert catch_exit(call.()) == :legacy_exit
            :throw -> assert catch_throw(call.()) == :legacy_throw
            :malformed -> assert_raise CaseClauseError, call
          end
          expected = if route == :ordinary,
            do: ["caller", "arbor://memory/read/target", :execute, [verify_identity: false]],
            else: ["caller", "arbor://memory/read/target", "target", "arbor://memory/read",
                   :execute, [verify_identity: false]]
          assert LegacyProbe.events() == [{route, expected}]
        end
        """)
      end
    end

    test "public pending outcomes remain nine CaseClauseErrors and hybrid refusal" do
      assert_cold(@ordinary <> @helper, ~S"""
      Process.put(:response, {:ok, :pending_approval, "proposal"})
      calls = [
        {:authorize_init, ["caller", "target"]},
        {:authorize_cleanup, ["caller", "target"]},
        {:authorize_index, ["caller", "target", "content"]},
        {:authorize_recall, ["caller", "target", "query"]},
        {:authorize_search, ["caller", "target", "query"]},
        {:authorize_read, ["caller", "target"]},
        {:authorize_write, ["caller", "target", nil]},
        {:authorize_add_knowledge, ["caller", "target", %{}]},
        {:authorize_add_knowledge_with_outcome, ["caller", "target", %{}]}
      ]
      for {function, args} <- calls do
        assert_raise CaseClauseError, fn -> apply(Arbor.Memory, function, args) end
        assert length(LegacyProbe.events()) == 1
      end
      assert Arbor.Memory.authorize_hybrid_search("caller", "target", "query") ==
               {:error, :hybrid_search_authorization_refused}
      assert [{:helper, _}] = LegacyProbe.events()
      """)
    end
  end

  describe "private conversation operation gates" do
    @describetag :new_port

    test "read and write require both providers and forward only the admitted session and turn" do
      assert_cold(@ordinary <> @helper, ~S"""
      defmodule PrivateAdmission do
        def authorize_private_memory_turn(admission, operation) do
          LegacyProbe.record(:private, [admission, operation])
          {:ok, %{agent_id: "agent-derived", human_id: "human-derived",
                  engagement_id: "engagement-derived", session_id: "session-derived",
                  turn_id: "turn-derived"}}
        end
      end
      defmodule RecordingAuthority do
        def authorize_operation(caller, operation, target, opts) do
          LegacyProbe.record(:resource, [caller, operation, target, opts])
          {:error, :resource_denied}
        end
      end
      embedding = %{embedding: [1.0 | List.duplicate(0.0, 767)], provider: "local",
                    model: "test-embedding", dimensions: 768}
      for private <- [false, true], resource <- [false, true], operation <- [:read, :write] do
        for {key, enabled, provider} <- [
          {:private_memory_security, private, PrivateAdmission},
          {:resource_authority_provider, resource, RecordingAuthority}
        ] do
          if enabled, do: Application.put_env(:arbor_memory, key, provider),
            else: Application.delete_env(:arbor_memory, key)
        end
        result = case operation do
          :read -> Arbor.Memory.recall_private_conversations(:admission, embedding, [])
          :write -> Arbor.Memory.index_private_conversation(:admission, "content", embedding, source_id: "source")
        end
        reason = cond do
          not private -> :private_memory_security_unavailable
          not resource -> {:unauthorized, :security_unavailable}
          true -> {:unauthorized, :resource_denied}
        end
        assert result == {:error, reason}
        expected = if private, do: [{:private, [:admission, operation]}], else: []
        expected = if private and resource do
          expected ++ [{:resource, ["agent-derived", operation, "agent-derived",
                                    [session_id: "session-derived", task_id: "turn-derived"]]}]
        else
          expected
        end
        assert LegacyProbe.events() == expected
      end
      """)
    end
  end

  defp assert_cold(backend, body) do
    script = """
    import ExUnit.Assertions
    assert :code.is_loaded(Arbor.Security) == false
    Application.put_env(:arbor_memory, :resource_authority_provider, Arbor.Memory.Host.ResourceAuthority)
    defmodule LegacyProbe do
      def record(kind, args), do: Process.put(:events, Process.get(:events, []) ++ [{kind, args}])
      def events, do: Process.delete(:events) || []
      def respond(kind, args) do
        record(kind, args)
        evaluate(Process.get(:response, {:error, :legacy_denied}))
      end
      def health do
        [value | rest] = Process.get(:health, [:available])
        Process.put(:health, rest)
        record(:health, [value])
        evaluate(value)
      end
      defp evaluate(:raise), do: raise("legacy failure")
      defp evaluate(:exit), do: exit(:legacy_exit)
      defp evaluate(:throw), do: throw(:legacy_throw)
      defp evaluate(value), do: value
    end
    defmodule Arbor.Security do
      #{backend}
    end
    Code.ensure_loaded!(Arbor.Memory)
    #{body}
    assert LegacyProbe.events() == []
    for {app, _, _} <- Application.started_applications() do
      refute String.starts_with?(Atom.to_string(app), "arbor_")
    end
    for name <- [Arbor.Memory.Supervisor, Arbor.Memory.MutationAdmission.RuntimeIdentity,
                 Arbor.Security.CapabilityStore] do
      assert Process.whereis(name) == nil
    end
    IO.puts("MEMORY_RESOURCE_AUTHORITY_COMPATIBILITY_OK")
    """

    paths = Enum.flat_map(:code.get_path(), &["-pa", List.to_string(&1)])

    {output, status} =
      System.cmd("elixir", ["--erl", "+S 1"] ++ paths ++ ["-e", script], stderr_to_stdout: true)

    assert status == 0, output
    assert output =~ "MEMORY_RESOURCE_AUTHORITY_COMPATIBILITY_OK"
  end
end
