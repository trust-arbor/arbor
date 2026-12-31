# Arbor Support

Filesystem safety, safe atom conversion, sensitivity screening, prompt sanitization
and pagination cursors for Elixir. This passive package owns the existing
`Arbor.Common.SafePath`, `Arbor.Common.SafeAtom`, `Arbor.Common.SensitiveData`,
`Arbor.Common.SensitivityClassifier`, `Arbor.Common.PromptSanitizer`,
`Arbor.Common.Sanitizers.PromptInjection`, `Arbor.Common.Pagination.Cursor`,
`Arbor.Common.LazyLoader`, `Arbor.Common.Time` and
`Arbor.Common.LoadedModuleIdentity` modules. Their public
functions, error vocabulary, nested struct and exception identities, and
algorithms are unchanged. The time helper formats timestamps and durations
for display and prompts.

`LazyLoader.exported?/3` checks whether an optional module is loadable and
exports a function. It starts no process and keeps the existing module name.

`LoadedModuleIdentity.sha256/1` identifies the retrievable BEAM bytes only when
both loaded-code MD5 observations match those bytes. Missing object code and
loaded/object mismatches fail closed with the existing errors. Its module name
and algorithm are preserved from Kernel Runtime; it starts no process and has
no host dependency. Rebuilding can change BEAM metadata and therefore the
identity; active fingerprinted work needs its normal deployment/restart boundary.

```elixir
{:arbor_support, "~> 0.1.0-dev"}
```

The library depends only on passive `arbor_kernel` among first-party packages,
for the existing sanitizer behaviour and taint contract. It has no application
callback, supervisor, provider gate or background process. Each helper subtree
is an independent strict Boundary root. SafePath exports its existing `RootBinding` and
`TraversalError` identities; the generated native artifact remains internal.

`SafeAtom` converts only existing or explicitly admitted atoms and preserves
its collection handling. `SensitiveData` retains the existing PII and
secret detection/redaction patterns. `SafePath` retains path validation,
symlink-aware resolution, root bindings and descriptor-bound read operations.
Callers still own authorization and the lifetime of each read operation.

`SafePath.resolve_real_allow_missing/1` resolves links for a path that may not
exist yet. It was private when the package was adopted.
`SafePath.resolve_all_allow_missing/1` does so for many paths and looks up the
directories they share only once.

`SafePath.fold_case/1` gives all spellings of one file name the same form, for
guards that protect a path by its name. On macOS and Windows, `.SSH` opens `.ssh`.

`Arbor.Common.HomeCredentialPaths` lists the credential files and directories
that common tools and Arbor itself keep in a home directory, such as
`~/.aws/credentials` and `~/.arbor/security`. It is data for guards to share. It
matches no paths and denies nothing by itself.

`Arbor.Common.Pagination.Cursor` provides timestamp/ID cursor encoding and
ordered filtering, including microsecond DateTime comparisons. Invalid cursor
strings fail closed with `:error` when parsed and an empty list when filtering;
an empty ID is invalid. A nil filter cursor retains the existing unfiltered result.
The higher-level `Arbor.Common.Pagination` module remains in Kernel Runtime.

`PromptSanitizer` and `Sanitizers.PromptInjection` retain the existing nonce-tagged
delimiters, detection rules and taint updates. `SensitivityClassifier` retains
the existing labels and routing decisions over `SensitiveData`. No classifier,
sanitizer or taint algorithm changes as part of the ownership move.

## Native reader

The package builds its reader from `c_src/arbor_safe_path_reader.c` using the
host C compiler (`cc`). A C compiler and the existing POSIX facilities are
build prerequisites. No prebuilt executable is published, downloaded or
resolved from another Arbor application's build or `priv` directory.

The custom compiler embeds the resulting bytes and their source/binary hashes
in the unchanged `Arbor.Common.SafePath.NativeReaderArtifact` module. Compiler
output is non-executable build data. The runtime materializes and seals the
helper for its own bounded descriptor operation, retaining the existing
materialization cleanup, path/root identity, timeout and protocol protections.

Generated data and Elixir source live under
`Mix.Project.build_path()/generated/arbor_support`. The compiler registers
that source directory after Mix applies dependency build-path overrides. This
uses the pinned build-only `Mix.ProjectStack.merge_config/1` internal to
append and deduplicate the generated directory without discarding existing
`elixirc_paths`. Source registration uses Mix's relative keys for generated
files inside the project and absolute keys for external build roots. Both the
default standalone build and externally selected build directories are supported. It changes no configuration when invoked for another app;
`clean/0` only removes this package's generated and legacy outputs. Runtime
code has no Mix dependency.

## Adoption and tests

Source, owning tests, native reader and compiler are adopted from Arbor Main
`14c2566fb`. `ADOPTION_SOURCE_MAP.json` records the original source hashes and
the bounded relocation changes. Original Kernel Runtime source ownership is
removed in the same adoption; no parallel helper implementation is introduced.

The cursor and its unchanged owning tests are adopted separately from Main
`655a0528f`. `CURSOR_ADOPTION.json` records their original Git blob identities
and source/target hashes. The only source addition is its independent strict
Boundary declaration; the original Support adoption map remains historical.

The `LazyLoader` bridge moved from Kernel Runtime in a later RL-6 cleanup.
Its module name and `exported?/3` implementation are unchanged; Support is
its sole compiled owner.

The owning suites live in `test/arbor/common`. Test-only SafePath race hooks
are compiled only when `:arbor_support, :expose_test_fixtures` is explicitly
true. The package's test configuration enables them; production defaults do
not. Consumer apps retain their current `Arbor.Common.*` calls and add the
package dependency instead of compiling another copy.

The Hex payload contains only `lib`, `c_src`, `mix.exs`, this README and the
license. Tests, configuration, source-map evidence, generated artifacts and
qualification fixtures are excluded. Publication remains a separate decision.
