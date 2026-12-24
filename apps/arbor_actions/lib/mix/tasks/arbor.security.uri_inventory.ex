defmodule Mix.Tasks.Arbor.Security.UriInventory do
  @shortdoc "Cross-reference arbor:// URI usage against the registry and actions"

  @moduledoc """
  Inventory every `arbor://` URI namespace used in the codebase and cross-
  reference it against the canonical registry and the set of Arbor actions, to
  triage registry gaps.

      mix arbor.security.uri_inventory          # all namespaces
      mix arbor.security.uri_inventory --gaps   # only namespaces with gaps
      mix arbor.security.uri_inventory --dead   # registered prefixes with no code usage
      mix arbor.security.uri_inventory --root DIR  # one folder instead of apps and packages

  Columns: namespace, in registry?, action-backed?, uncovered URI count, and a
  recommendation (register / register sub-path / triage / ok). Does not start the
  application.
  """

  use Mix.Task

  alias Arbor.Actions.Security.UriInventory

  @switches [gaps: :boolean, dead: :boolean, root: :string]

  @impl Mix.Task
  def run(argv) do
    Mix.Task.run("compile")
    {opts, _, _} = OptionParser.parse(argv, switches: @switches)
    roots = Keyword.get(opts, :root) || ["apps", "packages"]

    if opts[:dead] do
      print_dead_prefixes(roots)
    else
      print_namespace_inventory(roots, opts)
    end
  end

  defp print_namespace_inventory(roots, opts) do
    rows = UriInventory.build(roots)
    rows = if opts[:gaps], do: Enum.reject(rows, &(&1.uncovered == [])), else: rows

    Mix.shell().info(header())

    Enum.each(rows, fn r ->
      Mix.shell().info(
        "#{pad(r.namespace, 16)} #{yn(r.in_registry)}#{yn(r.action_backed)}" <>
          "#{yn(r.authorized_at_callsite)} #{pad(to_string(length(r.uncovered)), 4)} #{r.recommendation}"
      )
    end)

    gaps = Enum.count(rows, &(&1.uncovered != []))
    Mix.shell().info("\n#{length(rows)} namespaces, #{gaps} with gaps.")
  end

  defp print_dead_prefixes(roots) do
    rows = UriInventory.dead_registry_prefixes(roots)

    Mix.shell().info(dead_header())

    Enum.each(rows, fn r ->
      Mix.shell().info("#{pad(r.prefix, 36)} #{r.recommendation}")
    end)

    Mix.shell().info("\n#{length(rows)} registered prefixes with no code literal usage.")
  end

  defp header do
    "#{pad("namespace", 16)} reg act auth gap   recommendation\n" <>
      String.duplicate("-", 64)
  end

  defp dead_header do
    "#{pad("registered prefix", 36)} recommendation\n" <>
      String.duplicate("-", 88)
  end

  defp yn(true), do: " ✓ "
  defp yn(false), do: " · "
  defp pad(s, n), do: String.pad_trailing(s, n)
end
