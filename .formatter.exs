# Used by "mix format"
# The root hook passes standalone/vendor files explicitly. Import Breeze's
# exported Elixir DSL options without loading its standalone HTML plugin here.
{breeze_formatter, _binding} =
  Code.eval_file(Path.join(__DIR__, "clients/arbor_breeze/vendor/breeze/.formatter.exs"))

breeze_locals =
  breeze_formatter
  |> Keyword.fetch!(:export)
  |> Keyword.fetch!(:locals_without_parens)

[
  inputs: ["{mix,.formatter}.exs", "{config,lib,test}/**/*.{ex,exs}"],
  locals_without_parens: breeze_locals,
  subdirectories: [
    "apps/*",
    "packages/arbor_kernel",
    "packages/arbor_registry",
    "packages/arbor_custody",
    "packages/arbor_support",
    "packages/arbor_oauth",
    "packages/arbor_llm",
    "packages/arbor_memory",
    "packages/arbor_action_runtime",
    "packages/arbor_scheduler",
    "packages/arbor_capabilities",
    "packages/arbor_capabilities_signals",
    "packages/arbor_capabilities_oidc",
    "packages/arbor_signals",
    "packages/arbor_trust",
    "packages/arbor_historian",
    "packages/arbor_persistence",
    "packages/arbor_persistence_sql",
    "packages/arbor_persistence_eventstore"
  ]
]
