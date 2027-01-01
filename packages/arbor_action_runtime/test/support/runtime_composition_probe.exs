ExUnit.start(autorun: false)
import ExUnit.Assertions

[mode, config_source] = System.argv()

defmodule RuntimeProbe.Provider do
  defmacro __using__(_) do
    quote do
      def capability_authorization_available? do
        case Application.get_env(:runtime_probe_host, :authority_state, :available) do
          :available -> true
          :unavailable -> false
          :raise -> raise "fixture authority unavailable"
          :exit -> exit(:noproc)
        end
      end

      def normalize_authorization_resource_uri(uri, _opts), do: {:ok, uri}
      def list_capabilities(_principal), do: {:ok, []}
      def capability_authorizes?(_cap, _uri, _opts), do: false
      def record_authorization(_principal, _uri, _result), do: :ok
      def mark_verified(context), do: Map.put(context, :identity_verified, true)
      def prefix_match?(left, right), do: left == right

      def authorize(_principal, _uri, _action, _opts) do
        Process.put(:runtime_probe_authorize_called, true)
        {:ok, :authorized}
      end

      def note_outside_content(_principal), do: :ok

      def enumerate_authority(_principal, _uris),
        do: {:ok, %{candidate_entries: [], held_uris: []}}

      def effective_authority_entry?(_entry), do: false

      def issue_approval_receipt(_source, _id, _decision, _params) do
        Process.put(:probe_receipt_issued, true)
        {:ok, :probe_receipt}
      end

      def effective_mode(_principal, _uri, _opts), do: :allow

      def default_taint_policy,
        do: Application.get_env(:runtime_probe_host, :taint_policy, :permissive)

      def gate_on_premises_egress, do: false
      def egress_gate_enforcing, do: false

      def run(_audit, fun) do
        Process.put(:probe_audit_entered, true)
        fun.()
      end

      def current_id, do: "probe-invocation"
      def admit_effect, do: :ok
      def argument_digest(_params), do: {:ok, "digest"}
      def run_approved(_receipt, _principal, _uri, _action, _digest, fun), do: fun.()

      def run_unapproved(fun) do
        previous = Process.get(:probe_receipt_scope)
        Process.put(:probe_receipt_scope, :unapproved)

        try do
          fun.()
        after
          if previous,
            do: Process.put(:probe_receipt_scope, previous),
            else: Process.delete(:probe_receipt_scope)
        end
      end

      def resolve(_name), do: {:error, :not_found}
      def can_use_as?(level, :control), do: level in [:trusted, :derived]
      def sanitized?(_mask, _name), do: false
      def propagate(_labels), do: :derived
      def list_actions, do: %{sample: [RuntimeProbe.Sample]}
      def action_module_to_name(_module), do: "sample.read"
      def canonical_uri_for(_module, _params), do: "sample://read"
      def capability_uri_prefixes, do: ["sample://read"]
      def action_namespace_capability_profiles, do: []
      def channel_authority_operation(_module), do: :error
      def authorization_file_opts(_module, _uri, _params, _context), do: []
      def self_scoped_uri_prefixes, do: []

      def valid_resource?("sample://" <> _rest) do
        Process.put(:probe_resource_checked, true)
        true
      end

      def valid_resource?(_resource), do: false

      def check(_module, _params, _context) do
        Process.put(:probe_memory_checked, true)
        Application.get_env(:runtime_probe_host, :memory_write_result, :ok)
      end

      def classify(RuntimeProbe.Special) do
        Process.put(
          :probe_special_classified,
          {Process.get(:probe_memory_checked), Process.get(:probe_resource_checked),
           Process.get({Arbor.Actions, :conversation_source}), Process.get(:probe_receipt_scope)}
        )

        :special
      end

      def classify(_module), do: :ordinary

      def execute(RuntimeProbe.Special, _principal, _params, context, run) do
        Process.put(:probe_custody, :prepared)

        try do
          run.(context)
        after
          Process.put(:probe_custody, :discarded)
        end
      end

      def project(_type, _module, _value, ordinary), do: {:ok, ordinary.()}
      def durable_emit(_topic, _type, _data), do: :ok
      def emit(_topic, _type, _data), do: :ok
    end
  end
end

defmodule RuntimeProbe.ProviderA do
  use RuntimeProbe.Provider
end

defmodule RuntimeProbe.ProviderB do
  use RuntimeProbe.Provider
end

defmodule RuntimeProbe.Unowned do
  use RuntimeProbe.Provider
end

defmodule RuntimeProbe.Sample do
  def name, do: "sample_read"
  def to_tool, do: %{name: name(), description: "A fixture read", parameters: %{}}
  def run(params, _context), do: {:ok, params}
  def taint_roles, do: %{path: :control}
end

defmodule RuntimeProbe.Special do
  def name, do: "sample_special"
  def tags, do: ["pipeline_internal"]
  def authorization_resource(params), do: {:ok, Map.get(params, :resource, "sample://special")}

  def run(params, context) do
    Process.put(
      :probe_special_execution,
      {Arbor.Actions.authorized_principal(context, __MODULE__),
       Map.has_key?(context, :conversation_source),
       Process.get({Arbor.Actions, :conversation_source}), Process.get(:probe_receipt_scope),
       Process.get(:probe_custody)}
    )

    if params[:raise], do: raise("fixture failure"), else: {:ok, :special_result}
  end
end

defmodule RuntimeProbe.Composition do
  def rebuild(source, provider, hosts \\ [:runtime_probe_host], overrides \\ %{}) do
    roles =
      ~w(authority verified_context uri_comparison trust policy invocation_audit approval_receipts registry taint catalogue resources memory_write special_admission observation_payload durable_signals signals)a

    providers = if provider, do: Map.new(roles, &{&1, provider}), else: %{}
    providers = Map.merge(providers, overrides)
    Application.put_env(:arbor_action_runtime, :providers, providers)
    Application.put_env(:arbor_action_runtime, :host_applications, hosts)

    Application.put_env(:arbor_action_runtime, :topics, %{
      action: :probe_action,
      security: :probe_security
    })

    module = Arbor.Actions.Runtime.Config
    # This isolated peer rebuilds selection. Hide the original code-path object
    # while compiling so the compiler cannot reload it as a conflicting version.
    core_path =
      :code.which(Arbor.Actions) |> List.to_string() |> Path.dirname() |> String.to_charlist()

    true = :code.del_path(core_path)

    if :code.is_loaded(module) != false do
      :code.purge(module)
      :code.delete(module)
    end

    try do
      Code.compile_file(source)
    after
      true = :code.add_patha(core_path)
    end
  end
end

assert {:ok, _} = Application.ensure_all_started(:arbor_action_runtime)
assert Application.get_application(Arbor.Contracts.Security.Classification) == :arbor_kernel
assert Application.get_application(Arbor.Common.SensitiveData) == :arbor_support

refute Enum.any?(Application.started_applications(), fn {app, _, _} ->
         app in [
           :arbor_actions,
           :arbor_capabilities,
           :arbor_trust,
           :arbor_signals,
           :arbor_kernel_runtime
         ]
       end)

if mode == "approved_principal" do
  spec = %{"type" => "sample.read", "params" => %{}}

  for provider <- [nil, RuntimeProbe.ProviderA] do
    RuntimeProbe.Composition.rebuild(config_source, provider, [])

    for principal <- [nil, 0, :principal, %{}, []] do
      Process.delete(:probe_receipt_issued)

      assert {:error, :invalid_authorization_principal} =
               Arbor.Actions.execute_approved(spec, "irq-probe", principal, %{})

      refute Process.get(:probe_receipt_issued)
    end
  end
else
  if mode == "catalogue_unavailable" do
    for {role, calls} <- [
          {:resources, [fn -> Arbor.Actions.Catalog.tool_modules_for_agent("principal") end]},
          {:catalogue,
           [fn -> Arbor.Actions.Catalog.tool_name_to_canonical_uri("sample.read") end]},
          {:registry, [fn -> Arbor.Actions.Catalog.tool_name_to_canonical_uri("sample.read") end]}
        ] do
      RuntimeProbe.Composition.rebuild(config_source, RuntimeProbe.ProviderA, [], %{role => nil})

      for call <- calls do
        assert_raise ArgumentError, "action runtime is not configured", call
      end
    end

    RuntimeProbe.Composition.rebuild(config_source, RuntimeProbe.ProviderA, [])
    assert [] = Arbor.Actions.Catalog.tool_modules_for_agent(nil)
    assert [] = Arbor.Actions.Catalog.tool_modules_for_agent("")
    assert :error = Arbor.Actions.Catalog.tool_name_to_canonical_uri("unknown")

    assert {:ok, "sample://read"} =
             Arbor.Actions.Catalog.tool_name_to_canonical_uri("sample.read")
  else
    if mode == "unbound" do
      RuntimeProbe.Composition.rebuild(config_source, nil, [])
      assert :ok = Application.ensure_started(:arbor_action_runtime)

      assert {:error, :runtime_unconfigured} =
               Arbor.Actions.authorize_and_execute("principal", RuntimeProbe.Sample, %{})

      assert %{result: {:error, :runtime_unconfigured}, invocation_id: nil} =
               Arbor.Actions.authorize_and_execute_with_receipt(
                 "principal",
                 RuntimeProbe.Sample,
                 %{}
               )

      assert %{result: {:error, :runtime_unconfigured}, effect_admitted: false, outcome: :refused} =
               Arbor.Actions.authorize_and_execute_with_outcome(
                 "principal",
                 RuntimeProbe.Sample,
                 %{}
               )

      assert {:error, :invalid_authorization_principal} =
               Arbor.Actions.authorize_and_execute("", RuntimeProbe.Sample, %{})

      assert {:error, :invalid_authorization_principal} =
               Arbor.Actions.authorize_facade_op(%{}, "sample://read")

      assert {:error, :runtime_unconfigured} =
               Arbor.Actions.authorize_facade_op(%{agent_id: "principal"}, "sample://read")

      assert {:ok, []} = Arbor.Actions.Catalog.discoverable_tool_names(nil)
      assert [] = Arbor.Actions.Catalog.tool_modules_for_agent(nil)
      assert {:error, :runtime_unconfigured} = Arbor.Actions.Catalog.name_to_module("sample.read")

      assert {:error, :runtime_unconfigured} =
               Arbor.Actions.asked_resource(RuntimeProbe.Sample, %{}, %{})

      assert {:error, :runtime_unconfigured} =
               Arbor.Actions.runtime_descriptor(RuntimeProbe.Sample)

      assert :side_effecting = Arbor.Actions.execution_idempotency("sample.read")
      assert [task_id: "t"] = Arbor.Actions.auth_scope(%{task_id: "t"})
      assert {:ok, _digest} = Arbor.Actions.execution_binding_digest(%{"a" => [1, true]})

      assert :ok =
               Arbor.Actions.Observations.emit_started(RuntimeProbe.Sample, %{secret: "private"})

      assert :ok = Arbor.Actions.Observations.emit_event(:event, %{})

      for fun <- [
            &Arbor.Actions.Catalog.list_actions/0,
            &Arbor.Actions.execution_policy_snapshot/0,
            fn -> Arbor.Actions.canonical_uri_for(RuntimeProbe.Sample, %{}) end
          ] do
        assert_raise ArgumentError, "action runtime is not configured", fun
      end

      refute Arbor.Actions.Taint.allowed?(:control, :trusted)
    else
      assert :ok =
               :application.load(
                 {:application, :runtime_probe_host,
                  [
                    description: ~c"Isolated runtime fixture",
                    vsn: ~c"0",
                    applications: [],
                    modules: [
                      RuntimeProbe.Provider,
                      RuntimeProbe.ProviderA,
                      RuntimeProbe.ProviderB,
                      RuntimeProbe.Sample,
                      RuntimeProbe.Special,
                      RuntimeProbe.Composition
                    ]
                  ]}
               )

      RuntimeProbe.Composition.rebuild(config_source, RuntimeProbe.ProviderA)

      if mode == "approval_unconfigured" do
        spec = %{"type" => "sample.read", "params" => %{}}

        for role <- [:memory_write, :trust, :invocation_audit, :durable_signals] do
          RuntimeProbe.Composition.rebuild(
            config_source,
            RuntimeProbe.ProviderA,
            [:runtime_probe_host],
            %{role => nil}
          )

          Process.delete(:probe_receipt_issued)

          assert {:error, :runtime_unconfigured} =
                   Arbor.Actions.execute_approved(spec, "irq-probe", "principal", %{})

          refute Process.get(:probe_receipt_issued), "receipt issued with missing #{role} binding"
        end
      else
        if mode == "configured_precedence" do
          Application.put_env(
            :runtime_probe_host,
            :memory_write_result,
            {:error, :fixture_memory_denied}
          )

          assert %{result: {:error, :fixture_memory_denied}, invocation_id: "probe-invocation"} =
                   Arbor.Actions.authorize_and_execute_with_receipt(" ", RuntimeProbe.Sample, %{})

          assert Process.get(:probe_memory_checked)
          assert Process.get(:probe_audit_entered)
          Application.delete_env(:runtime_probe_host, :memory_write_result)

          assert {:error, {:unknown_action, "unknown"}} =
                   Arbor.Actions.execute_approved(%{"type" => "unknown"}, "irq-probe", " ", %{})

          Process.delete(:probe_receipt_issued)

          assert {:error, :invalid_authorization_principal} =
                   Arbor.Actions.execute_approved(
                     %{"type" => "sample.read"},
                     "irq-probe",
                     " ",
                     %{}
                   )

          refute Process.get(:probe_receipt_issued)

          assert %{
                   result: {:error, :invalid_authorization_principal},
                   invocation_id: "probe-invocation"
                 } =
                   Arbor.Actions.authorize_and_execute_with_receipt(" ", RuntimeProbe.Sample, %{})
        else
          if mode == "special" do
            context = %{conversation_source: :probe_source, allow_pipeline_internal: true}
            source_key = {Arbor.Actions, :conversation_source}
            Process.put(source_key, {:present, :parent_source})
            Process.put(:probe_receipt_scope, :parent_scope)

            Process.delete(:runtime_probe_authorize_called)

            assert {:ok, :special_result} =
                     Arbor.Actions.authorize_and_execute(
                       "principal",
                       RuntimeProbe.Special,
                       %{},
                       context
                     )

            refute Process.get(:runtime_probe_authorize_called)

            assert Process.get(:probe_special_classified) ==
                     {true, true, {:present, :probe_source}, :unapproved}

            assert Process.get(:probe_special_execution) ==
                     {{:ok, "principal"}, false, {:present, :probe_source}, :unapproved,
                      :prepared}

            assert Process.get(:probe_custody) == :discarded
            assert Process.get(source_key) == {:present, :parent_source}
            assert Process.get(:probe_receipt_scope) == :parent_scope

            assert_raise RuntimeError, "fixture failure", fn ->
              Arbor.Actions.authorize_and_execute(
                "principal",
                RuntimeProbe.Special,
                %{raise: true},
                context
              )
            end

            assert Process.get(:probe_custody) == :discarded
            assert Process.get(source_key) == {:present, :parent_source}
            assert Process.get(:probe_receipt_scope) == :parent_scope

            for {params, rejected_context} <- [
                  {%{}, Map.put(context, :agent_id, "other")},
                  {%{resource: "invalid-resource"}, context},
                  {%{}, Map.delete(context, :allow_pipeline_internal)},
                  {%{}, Map.put(context, :pinned_action_bindings, %{})}
                ] do
              Process.delete(:probe_special_classified)
              Process.delete(:runtime_probe_authorize_called)

              assert {:error, _} =
                       Arbor.Actions.authorize_and_execute(
                         "principal",
                         RuntimeProbe.Special,
                         params,
                         rejected_context
                       )

              refute Process.get(:probe_special_classified)
              refute Process.get(:runtime_probe_authorize_called)
            end
          else
            assert :ok = Arbor.Actions.Composition.validate()

            assert {:ok, %{path: "value"}} =
                     Arbor.Actions.authorize_and_execute("principal", RuntimeProbe.Sample, %{
                       path: "value"
                     })

            assert %{result: {:ok, %{}}, invocation_id: "probe-invocation"} =
                     Arbor.Actions.authorize_and_execute_with_receipt(
                       "principal",
                       RuntimeProbe.Sample,
                       %{}
                     )

            assert %{result: {:ok, %{}}, effect_admitted: true, outcome: nil} =
                     Arbor.Actions.authorize_and_execute_with_outcome(
                       "principal",
                       RuntimeProbe.Sample,
                       %{}
                     )

            # Security regression: a granting authority still cannot bypass availability.
            for state <- [:unavailable, :raise, :exit] do
              Application.put_env(:runtime_probe_host, :authority_state, state)
              Process.delete(:runtime_probe_authorize_called)

              assert {:error, :authorization_unavailable} =
                       Arbor.Actions.authorize_facade_op(
                         %{agent_id: "principal"},
                         "sample://read"
                       )

              refute Process.get(:runtime_probe_authorize_called)
            end

            Application.delete_env(:runtime_probe_host, :authority_state)

            assert :ok =
                     Arbor.Actions.authorize_facade_op(%{agent_id: "principal"}, "sample://read")

            first = Arbor.Actions.execution_policy_snapshot()

            expected =
              [:arbor_action_runtime, :runtime_probe_host]
              |> Enum.flat_map(&Application.spec(&1, :modules))
              |> Enum.uniq()
              |> Enum.sort()
              |> Enum.map(&Atom.to_string/1)

            assert Enum.map(first.implementations, &elem(&1, 0)) == expected
            assert first.default_taint_policy == :permissive
            # Late selection writes cannot redirect dispatch. Live policy data still does change.
            Application.put_env(:arbor_action_runtime, :providers, %{})
            assert :ok = Arbor.Actions.Composition.validate()

            assert {:ok, %{}} =
                     Arbor.Actions.authorize_and_execute("principal", RuntimeProbe.Sample, %{})

            Application.put_env(:runtime_probe_host, :taint_policy, :strict)
            assert Arbor.Actions.execution_policy_snapshot().default_taint_policy == :strict

            assert {:error, {:taint_blocked, :path, :derived, :control}} =
                     Arbor.Actions.authorize_and_execute(
                       "principal",
                       RuntimeProbe.Sample,
                       %{path: "derived"},
                       %{taint: :derived}
                     )

            Application.delete_env(:runtime_probe_host, :taint_policy)
            RuntimeProbe.Composition.rebuild(config_source, RuntimeProbe.ProviderB)
            second = Arbor.Actions.execution_policy_snapshot()
            assert first != second

            for module <- [RuntimeProbe.ProviderA, RuntimeProbe.ProviderB] do
              name = Atom.to_string(module)

              assert List.keyfind(first.implementations, name, 0) ==
                       List.keyfind(second.implementations, name, 0)
            end

            config_name = Atom.to_string(Arbor.Actions.Runtime.Config)

            refute List.keyfind(first.implementations, config_name, 0) ==
                     List.keyfind(second.implementations, config_name, 0)

            RuntimeProbe.Composition.rebuild(config_source, RuntimeProbe.ProviderA, [
              :missing_probe_manifest
            ])

            assert_raise ArgumentError,
                         "action runtime is not configured",
                         &Arbor.Actions.execution_policy_snapshot/0

            RuntimeProbe.Composition.rebuild(config_source, RuntimeProbe.Unowned)

            assert_raise ArgumentError,
                         "action runtime is not configured",
                         &Arbor.Actions.execution_policy_snapshot/0
          end
        end
      end
    end
  end
end

IO.puts("RUNTIME_COMPOSITION_PROBE_OK:" <> mode)
