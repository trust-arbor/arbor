defmodule Arbor.LLM.BoundaryOwnershipTest do
  use ExUnit.Case, async: true

  alias Boundary.Mix.Classifier

  @moduletag :fast

  test "the historical helper namespaces retain the canonical LLM application owner" do
    modules = Application.spec(:arbor_llm, :modules) || []

    for module <- [
          Arbor,
          Arbor.LLM,
          Arbor.LLM.Payloads,
          Arbor.LLM.ProviderCatalog,
          Arbor.LLM.ProviderRoutes,
          Arbor.LLM.Accounts,
          Arbor.LLM.Eval,
          Arbor.LLM.OAuth.Login.AuthorizationPrompt,
          Arbor.LLM.OAuth.Login.LoopbackPrompt,
          Arbor.LLM.OAuth.Login.DevicePrompt,
          Arbor.LLM.DirectCompletion,
          Arbor.LLM.Request,
          Arbor.LLM.Response,
          Arbor.LLM.Dispatcher,
          Arbor.LLM.ToolLoop,
          Arbor.LLM.Message,
          Arbor.LLM.ContentPart,
          Arbor.LLM.RequestTimeoutError,
          Arbor.LLM.Eval.Subject,
          Arbor.AI.LLMError,
          Arbor.Orchestrator.ToolHooks
        ] do
      assert module in modules
      assert Application.get_application(module) == :arbor_llm
    end

    assert Arbor.__info__(:functions) == []
    assert Application.spec(:arbor_llm, :mod) == {Arbor.LLM.Application, []}
    assert is_pid(Process.whereis(Arbor.LLM.Supervisor))
  end

  test "the common namespace boundary retains strict checks and exact public exports" do
    [definition] = Keyword.fetch!(Arbor.__info__(:attributes), Boundary)

    assert definition.app == :arbor_llm
    assert definition.opts[:top_level?] == true
    assert definition.opts[:type] == :strict

    assert definition.opts[:exports] == [
             {LLM, []},
             {LLM.Payloads, []},
             {LLM.ProviderCatalog, []},
             {LLM.ProviderRoutes, []},
             {LLM.Accounts, []},
             {LLM.Eval, []},
             {LLM.OAuth.Login.AuthorizationPrompt, []},
             {LLM.OAuth.Login.LoopbackPrompt, []},
             {LLM.OAuth.Login.DevicePrompt, []},
             {LLM.DirectCompletion, []},
             {LLM.OpenCodeZen.Admission, []},
             {LLM.OpenCodeZen.Catalog, []},
             {LLM.OpenCodeZen.DisclosurePrompt, []},
             {LLM.OpenCodeZen.ProbeAuthorization, []},
             {LLM.Request, []},
             {LLM.Response, []},
             {LLM.Fallback, []},
             {LLM.Dispatcher, []},
             {LLM.ToolLoop, []},
             {LLM.Message, []},
             {LLM.ContentPart, []},
             {LLM.RequestTimeoutError, []},
             {LLM.Eval.Subject, []},
             {Contracts, []},
             AI.LLMError,
             Orchestrator.ToolHooks
           ]

    refute Keyword.has_key?(definition.opts, :classify_to)
    refute Keyword.has_key?(definition.opts, :dirty_xrefs)
    refute ExUnit in definition.opts[:deps]

    check = Keyword.get(definition.opts, :check, [])
    refute Keyword.get(check, :in, true) == false
    refute Keyword.get(check, :out, true) == false

    assert Enum.sort(Arbor.LLM.ToolLoop.__info__(:functions)) == [run: 2, run: 3]

    assert Enum.sort(Arbor.LLM.OpenCodeZen.Catalog.__info__(:functions)) == [
             discover: 0,
             load: 0,
             persist: 1
           ]

    assert Arbor.LLM.OpenCodeZen.DisclosurePrompt.__info__(:functions) == [prompt: 0]

    assert Enum.sort(Arbor.LLM.ProviderCatalog.__info__(:functions)) == [
             all: 0,
             all: 1,
             available: 0,
             available: 1,
             capabilities: 1,
             classify: 3,
             get_contract: 1,
             loaded_models: 2,
             refresh: 0
           ]

    assert prompt_accessors(Arbor.LLM.OAuth.Login.AuthorizationPrompt) == [authorize_url: 1]

    assert prompt_accessors(Arbor.LLM.OAuth.Login.LoopbackPrompt) == [
             authorize_url: 1,
             flow: 1
           ]

    assert prompt_accessors(Arbor.LLM.OAuth.Login.DevicePrompt) == [
             user_code: 1,
             verification_uri: 1,
             verification_uri_complete: 1
           ]
  end

  test "eval transport resolution stays inside the library" do
    [definition] = Keyword.fetch!(Arbor.__info__(:attributes), Boundary)

    assert {LLM.Eval.Subject, []} in definition.opts[:exports]
    assert Code.ensure_loaded?(Arbor.LLM.Eval)

    assert Arbor.LLM.Eval.__info__(:functions) == [
             preflight: 1,
             preflight: 2,
             subject: 1,
             subject_names: 0
           ]

    refute {LLM.Eval.ProviderResolver, []} in definition.opts[:exports]
    refute {LLM.Eval.FixtureSet, []} in definition.opts[:exports]

    refute function_exported?(Arbor.LLM, :resolve_eval_transport, 1)
    refute function_exported?(Arbor.LLM, :resolve_eval_fixture_transport, 1)
  end

  test "exception sanitization stays private while public diagnostics remain available" do
    [definition] = Keyword.fetch!(Arbor.__info__(:attributes), Boundary)

    assert Code.ensure_loaded?(Arbor.LLM)
    assert function_exported?(Arbor.LLM, :sanitize_external_reason, 1)
    assert function_exported?(Arbor.LLM, :external_exception_message, 1)
    assert function_exported?(Arbor.LLM, :inspect_external_reason, 1)

    refute function_exported?(Arbor.LLM, :sanitize_external_exception, 1)
    refute {LLM.ExternalTerm, []} in definition.opts[:exports]
  end

  test "timeout option selection belongs to the Deadline implementation" do
    assert Code.ensure_loaded?(Arbor.LLM)
    assert Code.ensure_loaded?(Arbor.LLM.Deadline)

    refute function_exported?(Arbor.LLM, :select_timeout_option, 4)
    assert function_exported?(Arbor.LLM.Deadline, :select, 4)
  end

  test "the actual Boundary classifier never absorbs foreign application modules by prefix" do
    modules = Application.spec(:arbor_llm, :modules) || []
    assert modules != []

    boundaries =
      for root <- [Arbor, Arbor.LLM.TestSupport] do
        [definition] = Keyword.fetch!(root.__info__(:attributes), Boundary)

        :arbor_llm
        |> Boundary.Definition.normalize(root, definition.opts)
        |> Map.put(:name, root)
      end

    classifier =
      Classifier.classify(
        Classifier.new(),
        :arbor_llm,
        modules,
        boundaries
      )

    for module <- modules do
      if module == Arbor or String.starts_with?(Atom.to_string(module), "Elixir.Arbor.") do
        expected =
          if module == Arbor.LLM.TestSupport or
               String.starts_with?(Atom.to_string(module), "Elixir.Arbor.LLM.TestSupport."),
             do: Arbor.LLM.TestSupport,
             else: Arbor

        assert classifier.modules[module] == expected
      else
        assert Code.ensure_loaded?(module)
        assert function_exported?(module, :__impl__, 1)
        refute Map.has_key?(classifier.modules, module)
      end
    end

    for {module, owner} <- [
          {Arbor.Contracts.Security.Taint, :arbor_kernel},
          {Arbor.Eval.Subject, :arbor_kernel},
          {Arbor.Common.SensitivityClassifier, :arbor_support}
        ] do
      assert Application.get_application(module) == owner
      refute module in modules
      refute Map.has_key?(classifier.modules, module)
    end
  end

  test "LLM code dependencies do not start Signals or product authority applications" do
    applications = Application.spec(:arbor_llm, :applications) || []

    assert Enum.sort(
             Enum.filter(applications, fn app ->
               String.starts_with?(Atom.to_string(app), "arbor_")
             end)
           ) == [:arbor_kernel, :arbor_oauth, :arbor_support]

    refute :arbor_signals in applications
    refute :arbor_kernel_runtime in applications
    refute :arbor_capabilities in applications
    refute :arbor_ai in applications
    refute :arbor_orchestrator in applications
    refute :boundary in applications
  end

  defp prompt_accessors(module) do
    module.__info__(:functions)
    |> Enum.reject(fn {name, _arity} -> name == :__struct__ end)
    |> Enum.sort()
  end
end
