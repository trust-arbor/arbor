# Arbor compiler-cache patch

Upstream Boundary 0.11.0, MIT license retained. Only
`lib/boundary/mix/view.ex` changes semantics from the installed source distribution.
Other Elixir files are formatted for Arbor’s normal commit hook; their ASTs and
literal values were verified unchanged.

A cached view drops local apps intentionally. When a local dependency declares no
boundaries, refreshing its empty explicit definitions cannot reconstruct the
implicit boundary created by a full build. The refresh also needs loaded app
ownership to interpret a dependency's modules. Load the app/dependencies before
refresh and rebuild the view when a referenced local app needs an implicit
boundary. Compiler reference manifests are preserved; no forced compiler task,
warning suppression, dependency exception or boundary declaration is introduced.

Arbor's umbrella overrides this compile-only tool to this checked-in source.
Standalone packages keep their existing Hex requirement. Run the regression in
`apps/arbor_commands/test/arbor/repo_guards/boundary_cached_implicit_dependency_test.exs`.
It exercises cold, cached and incremental valid builds plus cold/cached rejection
of a forbidden cross-boundary call. Applying the original View source makes the
valid cached-build regression fail.
