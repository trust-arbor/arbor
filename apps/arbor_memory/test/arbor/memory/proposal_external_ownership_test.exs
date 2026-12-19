defmodule Arbor.Memory.ProposalExternalOwnershipTest do
  @moduledoc """
  Keep Proposal internals within Memory's production source. Consumers use
  the existing `Arbor.Memory` proposal operations instead.
  """

  use ExUnit.Case, async: true

  @moduletag :fast
  @root Path.expand("../../../../..", __DIR__)
  @consumer_paths [
    "apps/arbor_actions/lib/arbor/actions/session_goals.ex",
    "apps/arbor_agent/lib/arbor/agent/eval/task_eval.ex",
    "apps/arbor_agent/lib/arbor/agent/mental_executor.ex",
    "apps/arbor_orchestrator/lib/arbor/orchestrator/session/result_processor.ex"
  ]

  test "production consumers do not name Arbor.Memory.Proposal" do
    paths = external_sources()

    # Pin representative files so a broken source inventory cannot pass empty.
    for path <- @consumer_paths, do: assert(path in paths)
    assert "packages/arbor_signals/lib/arbor/signals.ex" in paths

    hits =
      for path <- paths,
          path |> source!() |> proposal_reference?(),
          do: path

    assert hits == [], "external Proposal references: #{inspect(hits)}"
  end

  test "detector catches direct, aliased, grouped, and apply-based access" do
    for source <- [
          "defmodule Direct do\n  def run, do: Arbor.Memory.Proposal.create(\"a\", :fact, %{})\nend",
          "defmodule Aliased do\n  alias Arbor.Memory.Proposal, as: P\n  def run, do: P.list_pending(\"a\")\nend",
          "defmodule Grouped do\n  alias Arbor.Memory.{Proposal, GoalStore}\n  def run, do: Proposal.list_pending(\"a\")\nend",
          "defmodule Applied do\n  def run, do: apply(Arbor.Memory.Proposal, :accept, [\"a\", \"p\"])\nend"
        ] do
      assert proposal_reference?(source)
    end

    refute proposal_reference?("defmodule Docs do\n  @moduledoc \"Arbor.Memory.Proposal\"\nend")
  end

  defp external_sources do
    for source_root <- ["apps", "packages"],
        extension <- ["ex", "exs"],
        absolute <-
          Path.wildcard(
            Path.join(@root, "#{source_root}/*/lib/**/*.#{extension}"),
            match_dot: true
          ),
        relative = Path.relative_to(absolute, @root),
        not String.starts_with?(relative, "apps/arbor_memory/lib/"),
        not String.starts_with?(relative, "packages/arbor_memory/lib/") do
      case File.lstat(absolute) do
        {:ok, %File.Stat{type: :regular}} ->
          relative

        {:ok, %File.Stat{type: type}} ->
          raise "non-regular production source: #{relative} (#{type})"

        {:error, reason} ->
          raise "unreadable production source: #{relative} (#{inspect(reason)})"
      end
    end
    |> Enum.sort()
  end

  defp source!(relative), do: File.read!(Path.join(@root, relative))

  defp proposal_reference?(source) do
    ast = Code.string_to_quoted!(source)

    {_ast, found?} =
      Macro.prewalk(ast, false, fn
        {:__aliases__, _, [:Arbor, :Memory, :Proposal]} = node, _found? ->
          {node, true}

        {{:., _, [{:__aliases__, _, [:Arbor, :Memory]}, :{}]}, _, members} = node, found? ->
          {node, found? or Enum.any?(members, &proposal_member?/1)}

        node, found? ->
          {node, found?}
      end)

    found?
  end

  defp proposal_member?({:__aliases__, _, [:Proposal]}), do: true
  defp proposal_member?(_), do: false
end
