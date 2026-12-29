defmodule Arbor.RepoGuards.LLMRoutesAccountsSurfaceTest do
  use ExUnit.Case, async: true

  @moduletag :fast
  @root Path.expand("../../../../..", __DIR__)
  @routes [
    normalize: 1,
    ready?: 1,
    ready_names: 0,
    registry_member?: 1,
    registry_names: 0,
    status: 1
  ]
  @accounts [
    await_openai_loopback_login: 1,
    await_openai_loopback_login: 2,
    complete_openai_login: 3,
    complete_xai_device_login: 1,
    external_auth_payload: 1,
    health: 1,
    start_openai_login: 0,
    start_openai_login: 1,
    start_openai_loopback_login: 0,
    start_openai_loopback_login: 1,
    start_xai_device_login: 0,
    subscription_catalog: 1,
    subscription_catalog: 2
  ]
  @retired ~w(known_providers normalize_provider known_provider? provider_available?
              provider_route available_providers oauth_health oauth_external_auth_payload
              oauth_model_catalog start_openai_login complete_openai_login
              start_openai_loopback_login await_openai_loopback_login
              start_xai_device_login complete_xai_device_login)a
  @remaining [
    authorize_adapter_sensitivity: 5,
    authorize_sensitivity: 3,
    authorize_sensitivity: 4,
    budget_notice: 1,
    budget_notice: 2,
    carry_sensitivity: 2,
    clear_provider_client: 0,
    complete_with_fresh_client: 2,
    configure_provider_client: 1,
    context_window_exceeded?: 1,
    embed_batch: 3,
    embed_batch: 4,
    eval_subject: 1,
    eval_subject_names: 0,
    execution_provider_identity: 2,
    external_exception_message: 1,
    generate: 1,
    generate_object: 1,
    inspect_external_reason: 1,
    normalize_timeout_options: 1,
    normalize_timeout_options: 2,
    preflight_eval_provider: 1,
    preflight_eval_provider: 2,
    protect_sensitivity_request: 5,
    read_bounded_regular_file: 2,
    run_until_deadline: 4,
    run_until_deadline: 5,
    run_with_deadline: 3,
    sanitize_external_reason: 1,
    sensitivity_options: 1,
    stock_tool_transport_identity: 1,
    stream: 1,
    stream_object: 1,
    timeout_option_keys: 0,
    validate_endpoint: 2,
    validate_live_completion_pipeline: 0,
    validate_live_embedding_pipeline: 0
  ]

  test "route observations and account workflows have exact named public surfaces" do
    [boundary] = Keyword.fetch!(Arbor.__info__(:attributes), Boundary)

    for {module, export, functions} <- [
          {Arbor.LLM.ProviderRoutes, {LLM.ProviderRoutes, []}, @routes},
          {Arbor.LLM.Accounts, {LLM.Accounts, []}, @accounts}
        ] do
      assert Code.ensure_loaded?(module)
      assert Enum.sort(module.__info__(:functions)) == functions
      assert export in boundary.opts[:exports]
    end

    for private <- [
          LLM.OAuth,
          LLM.OAuth.Login,
          LLM.OAuth.ModelCatalog,
          LLM.ProviderRegistry,
          LLM.OAuth.Login.LoopbackFlow
        ] do
      refute {private, []} in boundary.opts[:exports]
    end
  end

  test "Root retires all fifteen names without exposing replacement helpers" do
    assert Code.ensure_loaded?(Arbor.LLM)
    assert Arbor.LLM.__info__(:functions) == @remaining
  end

  test "literal dynamic dispatch and export checks do not retain retired Root names" do
    {tracked, 0} = System.cmd("git", ["ls-files", "-z", "--", "apps", "packages"], cd: @root)

    hits =
      tracked
      |> String.split(<<0>>, trim: true)
      |> Enum.filter(&String.ends_with?(&1, [".ex", ".exs"]))
      |> Enum.flat_map(fn path ->
        ast = source(path)

        aliases =
          nodes(ast, fn
            {:alias, _, [{:__aliases__, _, [:Arbor, :LLM]}]} ->
              :LLM

            {:alias, _, [{:__aliases__, _, [:Arbor, :LLM]}, [as: {:__aliases__, _, [name]}]]} ->
              name

            _ ->
              nil
          end)

        nodes(ast, fn
          {name, meta, [target, function, _]}
          when name in [:apply, :function_exported?] and
                 function in @retired ->
            if root_target?(target, aliases), do: {path, meta[:line], name, function}

          {{:., _, [_, name]}, meta, [target, function, _]}
          when name in [:apply, :function_exported?, :capture] and function in @retired ->
            if root_target?(target, aliases), do: {path, meta[:line], name, function}

          _ ->
            nil
        end)
      end)

    assert hits == [], "retired Root names remain in literal dynamic references: #{inspect(hits)}"
  end

  test "ordinary compiled consumers call the named owners" do
    imports = production_imports()

    for {consumer, target, function, arity} <- [
          {Arbor.Orchestrator.LlmRouting.Sensitivity, Arbor.LLM.ProviderRoutes, :registry_names,
           0},
          {Arbor.Actions.Agent.SpawnWorker, Arbor.LLM.ProviderRoutes, :registry_member?, 1},
          {Arbor.Actions.Agent.SpawnWorker, Arbor.LLM.ProviderRoutes, :normalize, 1},
          {Arbor.Actions.AI, Arbor.LLM.ProviderRoutes, :normalize, 1},
          {Arbor.AI.Backends.OpenAIEmbedding, Arbor.LLM.ProviderRoutes, :normalize, 1},
          {Arbor.AI.UnifiedBridge, Arbor.LLM.ProviderRoutes, :normalize, 1},
          {Arbor.Orchestrator.CodingPlan.ReviewPanel, Arbor.LLM.ProviderRoutes, :status, 1},
          {Arbor.Orchestrator.Handlers.LlmHandler, Arbor.LLM.ProviderRoutes, :status, 1},
          {Arbor.AI.AcpSession.RuntimeHome, Arbor.LLM.Accounts, :external_auth_payload, 1},
          {Arbor.AI.ProviderModelCatalogRefresh, Arbor.LLM.Accounts, :subscription_catalog, 2}
        ] do
      assert {^consumer, calls} = Enum.find(imports, &(elem(&1, 0) == consumer))
      assert {target, function, arity} in calls
    end

    retired =
      for {consumer, calls} <- imports,
          {Arbor.LLM, function, arity} <- calls,
          function in @retired,
          do: {consumer, function, arity}

    assert retired == []
  end

  test "volatile health readers capture the account owner" do
    reader = struct!(Arbor.AI.ProviderRouteReadiness).health_reader
    assert :erlang.fun_info(reader, :module) == {:module, Arbor.LLM.Accounts}
    assert :erlang.fun_info(reader, :name) == {:name, :health}
    assert :erlang.fun_info(reader, :arity) == {:arity, 1}

    source = source("apps/arbor_ai/lib/arbor/ai/runtime/route_input_assembler.ex")

    aliases =
      source
      |> nodes(fn
        {:alias, _, [{:__aliases__, _, parts}]} -> {List.last(parts), parts}
        _ -> nil
      end)
      |> Map.new()

    captures =
      nodes(source, fn
        {:&, _,
         [{:/, _, [{{:., _, [{:__aliases__, _, [first | rest]}, function]}, _, []}, arity]}]} ->
          {Module.concat(Map.get(aliases, first, [first]) ++ rest), function, arity}

        _ ->
          nil
      end)

    assert {Arbor.LLM.Accounts, :health, 1} in captures
    refute {Arbor.LLM, :oauth_health, 1} in captures
  end

  test "the configured Consensus route target follows the equivalent public operation" do
    config = source("config/config.exs")

    targets =
      nodes(config, fn
        {:config, _, [:arbor_consensus, options]} when is_list(options) ->
          Keyword.get(options, :provider_route_mfa)

        _ ->
          nil
      end)

    assert [{{:__aliases__, _, [:Arbor, :LLM, :ProviderRoutes]}, :status}] = targets
  end

  test "local and remote login dispatch use Accounts with the health operation" do
    cli = source("apps/arbor_commands/lib/mix/tasks/arbor.login.ex")

    calls =
      nodes(cli, fn
        {{:., _, [{:__aliases__, _, [:Function]}, :capture]}, _, [target, _, _]} ->
          {:local, Macro.to_string(target)}

        {{:., _, [{:__aliases__, _, [:ArborConfig]}, :rpc_result]}, _, [_, target, _, _, _]} ->
          {:remote, Macro.to_string(target)}

        {{:., _, [{:facade, _, _}]}, _, [:health, 1]} ->
          :health

        _ ->
          nil
      end)

    assert {:local, "Accounts"} in calls
    assert {:remote, "Accounts"} in calls
    assert :health in calls
  end

  defp source(path), do: @root |> Path.join(path) |> File.read!() |> Code.string_to_quoted!()

  defp root_target?({:__aliases__, _, [:Arbor, :LLM]}, _aliases), do: true
  defp root_target?({:__aliases__, _, [name]}, aliases), do: name in aliases
  defp root_target?(_, _aliases), do: false

  defp nodes(source, project) do
    {_, found} =
      Macro.prewalk(source, [], fn node, acc ->
        case project.(node) do
          nil -> {node, acc}
          value -> {node, [value | acc]}
        end
      end)

    Enum.reverse(found)
  end

  defp production_imports do
    ebin = Application.app_dir(:arbor_ai, "ebin")
    paths = Path.wildcard(Path.join(Path.dirname(Path.dirname(ebin)), "*/ebin/Elixir.*.beam"))
    assert paths != []

    Enum.flat_map(paths, fn path ->
      {:ok, {module, [imports: imports, compile_info: info]}} =
        :beam_lib.chunks(String.to_charlist(path), [:imports, :compile_info])

      source = info |> Keyword.fetch!(:source) |> to_string() |> Path.expand()
      relative = Path.relative_to(source, @root)

      if String.match?(relative, ~r{\A(?:apps|packages)/[^/]+/lib/}) and
           not String.starts_with?(relative, "packages/arbor_llm/") do
        [{module, imports}]
      else
        []
      end
    end)
  end
end
