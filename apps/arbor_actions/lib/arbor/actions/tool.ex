defmodule Arbor.Actions.Tool do
  @moduledoc """
  Tool discovery actions for progressive tool disclosure.

  Agents use `FindTools` to discover additional tools on demand rather than
  having all ~149 tools loaded into context at once. Results are full OpenAI-format
  tool schemas so the agent can use discovered tools immediately.

  ## Authorization

  - FindTools: `arbor://agent/discover_tools`
  """

  defmodule FindTools do
    alias Arbor.Actions.Catalog, as: ActionCatalog
    alias Arbor.Actions.Observations, as: ActionObservations

    @moduledoc """
    Search for available tools by query and return their full schemas.

    Backed by `CapabilityResolver.search/2` for discovery across all
    registries (actions, skills, pipelines). Discovery returns all matching
    tools — exposure is not gated by trust; capabilities still gate execution.
    Returns OpenAI-format tool definitions so the agent can call discovered
    tools in the same turn.

    ## Parameters

    | Name | Type | Required | Description |
    |------|------|----------|-------------|
    | `query` | string | yes | Natural language query describing what tools you need |
    | `limit` | integer | no | Max tools to return (default: 10) |
    """

    use Jido.Action,
      name: "tool_find_tools",
      description:
        "Find a tool you do not currently have. Describe the TASK in plain language " <>
          "(e.g. \"look up Elixir docs\", \"list files in a directory\", \"query event history\"); " <>
          "the search is semantic, so you do not need to know a tool's name. Only tools you are " <>
          "allowed to obtain are returned, with full schemas you can call in this same turn. " <>
          "Some may require approval when called. Do not search for tools already in your list.",
      category: "tool",
      tags: ["tool", "discovery", "search", "progressive"],
      schema: [
        query: [type: :string, required: true, doc: "What tools do you need? Describe the task."],
        limit: [type: :integer, default: 10, doc: "Max tools to return"]
      ]

    alias Arbor.Actions.Config

    require Logger

    def taint_roles, do: %{query: :control, limit: :data}

    @impl true
    def run(params, context) do
      query = params[:query]
      limit = params[:limit] || 10

      ActionObservations.emit_started(__MODULE__, %{query: query, limit: limit})

      resolver = Arbor.Common.CapabilityResolver
      executor_mod = executor_module()

      # Constrain results to what THIS agent can actually obtain. Discovery over
      # the full catalog let an agent "find" a blocked or unmintable tool and
      # then fail to run it; with the catalog gone from the prompt this is the
      # only place the model learns what exists, so it must be truthful.
      allowed = obtainable_names(context)

      tools =
        if Code.ensure_loaded?(resolver) and function_exported?(resolver, :search, 2) do
          try do
            matches =
              resolver.search(query, limit: limit, kind: :action)

            matches
            |> Enum.flat_map(&match_to_tool_schema(&1, executor_mod))
            |> Enum.uniq_by(fn tool -> get_in(tool, ["function", "name"]) end)
          rescue
            _ -> fallback_search(query, limit, executor_mod)
          end
        else
          # Fallback: search action names directly
          fallback_search(query, limit, executor_mod)
        end

      tools =
        case allowed do
          :any ->
            tools

          %MapSet{} ->
            Enum.filter(tools, &MapSet.member?(allowed, get_in(&1, ["function", "name"])))
        end

      tool_names = Enum.map(tools, fn t -> get_in(t, ["function", "name"]) end)

      ActionObservations.emit_completed(__MODULE__, %{
        count: length(tools),
        tool_names: tool_names
      })

      # Prompt-shape the result: the model sees this map serialized as the tool
      # result. Give it an imperative summary so it CALLS what it found instead of
      # re-searching (the discovery loop). ToolLoop's extract_discovered_tools/2
      # matches on :tools/:discovered_tool_names — the extra key is inert there.
      {:ok,
       %{
         instruction: discovery_instruction(tool_names),
         tools: tools,
         count: length(tools),
         discovered_tool_names: tool_names
       }}
    end

    # :any when there is no agent in context (non-agent callers keep the full
    # catalog); otherwise the discoverable set. Trust unavailable → nothing.
    defp obtainable_names(context) do
      case context[:agent_id] || context["agent_id"] do
        id when is_binary(id) and id != "" ->
          case ActionCatalog.discoverable_tool_names(id) do
            {:ok, names} -> MapSet.new(names)
            {:error, _} -> MapSet.new()
          end

        _ ->
          :any
      end
    end

    defp discovery_instruction([]),
      do:
        "No obtainable tool matched. Do NOT repeat this search with reworded queries — use a " <>
          "tool already in your list, or tell the user this capability is unavailable to you."

    defp discovery_instruction(tool_names) do
      names = Enum.join(tool_names, ", ")

      "These #{length(tool_names)} tools are now callable THIS turn: #{names}. " <>
        "Call the one you need directly — do NOT search for these again."
    end

    # Convert a CapabilityMatch to OpenAI tool schema(s)
    defp match_to_tool_schema(match, executor_mod) do
      descriptor = match.descriptor
      metadata = descriptor.metadata || %{}

      # Actions have a :module in metadata — convert to tool schema
      module = metadata[:module] || metadata["module"]

      cond do
        module != nil and is_atom(module) and pipeline_internal_action?(module) ->
          []

        module != nil and is_atom(module) and function_exported?(module, :to_tool, 0) ->
          tool = module.to_tool()
          [apply(executor_mod, :to_openai_format, [tool])]

        descriptor.kind == :action and descriptor.source_ref != nil ->
          # Try resolving by source_ref (action name)
          case resolve_by_name(descriptor.source_ref, executor_mod) do
            {:ok, defs} -> defs
            :error -> []
          end

        true ->
          []
      end
    rescue
      _ -> []
    end

    defp resolve_by_name(name, executor_mod) do
      defs = apply(executor_mod, :definitions, [[name]])

      if defs != [] do
        {:ok, defs}
      else
        :error
      end
    rescue
      _ -> :error
    end

    # Fallback when CapabilityResolver is unavailable: substring match on action names
    defp fallback_search(query, limit, executor_mod) do
      actions_mod = Arbor.Actions.Catalog

      if Code.ensure_loaded?(actions_mod) and function_exported?(actions_mod, :all_actions, 0) do
        query_lower = String.downcase(query)
        query_words = String.split(query_lower, ~r/\s+/)

        exposed =
          cond do
            function_exported?(actions_mod, :exposed_actions, 0) ->
              apply(actions_mod, :exposed_actions, [])

            function_exported?(actions_mod, :all_actions, 0) ->
              apply(actions_mod, :all_actions, [])
              |> Enum.reject(&pipeline_internal_action?/1)

            true ->
              []
          end

        exposed
        |> Enum.filter(fn module ->
          tool = module.to_tool()
          name = String.downcase(tool.name || "")
          desc = String.downcase(tool.description || "")
          text = name <> " " <> desc

          Enum.any?(query_words, &String.contains?(text, &1))
        end)
        |> Enum.take(limit)
        |> Enum.map(fn module ->
          apply(executor_mod, :to_openai_format, [module.to_tool()])
        end)
      else
        []
      end
    rescue
      _ -> []
    end

    defp executor_module do
      Config.llm_tool_adapter()
    end

    # Prefer central Arbor.Actions.Catalog.pipeline_internal_action?/1; local fallback
    # keeps FindTools resilient if the facade is mid-upgrade.
    defp pipeline_internal_action?(module) when is_atom(module) do
      actions_mod = Arbor.Actions.Catalog

      if Code.ensure_loaded?(actions_mod) and
           function_exported?(actions_mod, :pipeline_internal_action?, 1) do
        apply(actions_mod, :pipeline_internal_action?, [module])
      else
        case Code.ensure_loaded(module) do
          {:module, ^module} ->
            tags =
              if function_exported?(module, :tags, 0) do
                module.tags()
              else
                []
              end

            "pipeline_internal" in Enum.map(List.wrap(tags), &to_string/1)

          _ ->
            false
        end
      end
    rescue
      _ -> false
    end
  end
end
