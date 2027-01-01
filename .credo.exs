# Credo configuration for Arbor
#
# Includes custom security checks for BEAM-specific vulnerabilities.
# See lib/credo/checks/security/ for implementations.

%{
  configs: [
    %{
      name: "default",
      files: %{
        included: [
          "lib/",
          "src/",
          "test/",
          "apps/*/lib/",
          "apps/*/src/",
          "apps/*/test/",
          "packages/arbor_kernel/lib/",
          "packages/arbor_kernel/test/",
          "packages/arbor_custody/lib/",
          "packages/arbor_custody/test/",
          "packages/arbor_registry/lib/",
          "packages/arbor_registry/test/",
          "packages/arbor_support/lib/",
          "packages/arbor_support/test/",
          "packages/arbor_oauth/lib/",
          "packages/arbor_oauth/test/",
          "packages/arbor_capabilities/lib/",
          "packages/arbor_capabilities/test/",
          "packages/arbor_capabilities_signals/lib/",
          "packages/arbor_capabilities_signals/test/",
          "packages/arbor_capabilities_oidc/lib/",
          "packages/arbor_capabilities_oidc/test/",
          "packages/arbor_signals/lib/",
          "packages/arbor_signals/test/",
          "packages/arbor_trust/lib/",
          "packages/arbor_trust/test/",
          "packages/arbor_historian/lib/",
          "packages/arbor_historian/test/",
          "packages/arbor_llm/lib/",
          "packages/arbor_llm/test/",
          "packages/arbor_memory/lib/",
          "packages/arbor_memory/test/",
          "packages/arbor_action_runtime/lib/",
          "packages/arbor_action_runtime/test/",
          "packages/arbor_persistence/lib/",
          "packages/arbor_persistence/test/",
          "packages/arbor_persistence_sql/lib/",
          "packages/arbor_persistence_sql/test/",
          "packages/arbor_persistence_eventstore/lib/",
          "packages/arbor_persistence_eventstore/test/"
        ],
        excluded: [
          ~r"/_build/",
          ~r"/deps/",
          ~r"/node_modules/"
        ]
      },
      plugins: [],
      requires: [
        # Load custom security checks
        "lib/credo/checks/security/unsafe_atom_conversion.ex",
        "lib/credo/checks/security/unsafe_binary_to_term.ex",
        "lib/credo/checks/security/unsafe_code_eval.ex",
        "lib/credo/checks/security/unsafe_system_cmd.ex",
        "lib/credo/checks/security/unsafe_regex_compile.ex"
      ],
      strict: true,
      parse_timeout: 5000,
      color: true,
      checks: %{
        enabled: [
          # ============================================================
          # Custom Security Checks (BEAM-specific)
          # ============================================================
          {Credo.Check.Security.UnsafeAtomConversion, []},
          {Credo.Check.Security.UnsafeBinaryToTerm, []},
          {Credo.Check.Security.UnsafeCodeEval, []},
          {Credo.Check.Security.UnsafeSystemCmd, []},
          {Credo.Check.Security.UnsafeRegexCompile, []},

          # ============================================================
          # Standard Credo Checks
          # ============================================================

          # Consistency
          {Credo.Check.Consistency.ExceptionNames, []},
          {Credo.Check.Consistency.LineEndings, []},
          {Credo.Check.Consistency.ParameterPatternMatching, []},
          {Credo.Check.Consistency.SpaceAroundOperators, []},
          {Credo.Check.Consistency.SpaceInParentheses, []},
          {Credo.Check.Consistency.TabsOrSpaces, []},

          # Design
          {Credo.Check.Design.AliasUsage,
           [priority: :low, if_nested_deeper_than: 2, if_called_more_often_than: 0]},
          {Credo.Check.Design.TagTODO, [exit_status: 0]},
          {Credo.Check.Design.TagFIXME, []},

          # Readability
          {Credo.Check.Readability.AliasOrder, []},
          {Credo.Check.Readability.FunctionNames, []},
          {Credo.Check.Readability.LargeNumbers, []},
          {Credo.Check.Readability.MaxLineLength, [priority: :low, max_length: 120]},
          {Credo.Check.Readability.ModuleAttributeNames, []},
          {Credo.Check.Readability.ModuleDoc, []},
          {Credo.Check.Readability.ModuleNames, []},
          {Credo.Check.Readability.ParenthesesInCondition, []},
          {Credo.Check.Readability.ParenthesesOnZeroArityDefs, []},
          {Credo.Check.Readability.PipeIntoAnonymousFunctions, []},
          {Credo.Check.Readability.PredicateFunctionNames, []},
          {Credo.Check.Readability.PreferImplicitTry, []},
          {Credo.Check.Readability.RedundantBlankLines, []},
          {Credo.Check.Readability.Semicolons, []},
          {Credo.Check.Readability.SpaceAfterCommas, []},
          {Credo.Check.Readability.StringSigils, []},
          {Credo.Check.Readability.TrailingBlankLine, []},
          {Credo.Check.Readability.TrailingWhiteSpace, []},
          {Credo.Check.Readability.UnnecessaryAliasExpansion, []},
          {Credo.Check.Readability.VariableNames, []},
          {Credo.Check.Readability.WithSingleClause, []},

          # Refactor
          {Credo.Check.Refactor.CondStatements, []},
          {Credo.Check.Refactor.CyclomaticComplexity, [max_complexity: 15]},
          {Credo.Check.Refactor.FilterCount, []},
          {Credo.Check.Refactor.FilterFilter, []},
          {Credo.Check.Refactor.FunctionArity, [max_arity: 10]},
          {Credo.Check.Refactor.LongQuoteBlocks, []},
          {Credo.Check.Refactor.MapJoin, []},
          {Credo.Check.Refactor.MatchInCondition, []},
          {Credo.Check.Refactor.NegatedConditionsInUnless, []},
          {Credo.Check.Refactor.NegatedConditionsWithElse, []},
          {Credo.Check.Refactor.Nesting, [max_nesting: 3]},
          {Credo.Check.Refactor.RedundantWithClauseResult, []},
          {Credo.Check.Refactor.RejectReject, []},
          {Credo.Check.Refactor.UnlessWithElse, []},
          {Credo.Check.Refactor.WithClauses, []},

          # Warnings
          {Credo.Check.Warning.ApplicationConfigInModuleAttribute, []},
          {Credo.Check.Warning.BoolOperationOnSameValues, []},
          {Credo.Check.Warning.Dbg, []},
          {Credo.Check.Warning.ExpensiveEmptyEnumCheck, []},
          {Credo.Check.Warning.IExPry, []},
          {Credo.Check.Warning.IoInspect, []},
          {Credo.Check.Warning.MissedMetadataKeyInLoggerConfig, []},
          {Credo.Check.Warning.OperationOnSameValues, []},
          {Credo.Check.Warning.OperationWithConstantResult, []},
          {Credo.Check.Warning.RaiseInsideRescue, []},
          {Credo.Check.Warning.SpecWithStruct, []},
          {Credo.Check.Warning.UnsafeExec, []},
          {Credo.Check.Warning.UnusedEnumOperation, []},
          {Credo.Check.Warning.UnusedFileOperation, []},
          {Credo.Check.Warning.UnusedKeywordOperation, []},
          {Credo.Check.Warning.UnusedListOperation, []},
          {Credo.Check.Warning.UnusedPathOperation, []},
          {Credo.Check.Warning.UnusedRegexOperation, []},
          {Credo.Check.Warning.UnusedStringOperation, []},
          {Credo.Check.Warning.UnusedTupleOperation, []},
          {Credo.Check.Warning.WrongTestFileExtension, []}
        ],
        disabled: [
          # Disabled checks with reasons
          {Credo.Check.Refactor.Apply,
           [
             reason:
               "apply/3 is the core runtime bridge pattern (Code.ensure_loaded? + apply) for cross-hierarchy calls"
           ]},
          {Credo.Check.Design.DuplicatedCode, [reason: "Too noisy for umbrella projects"]},
          {Credo.Check.Readability.BlockPipe, [reason: "Conflicts with some valid patterns"]},
          {Credo.Check.Readability.ImplTrue, [reason: "We use @impl true explicitly"]},
          {Credo.Check.Readability.NestedFunctionCalls, [reason: "Too strict for pipelines"]},
          {Credo.Check.Readability.SinglePipe, [reason: "Single pipes are sometimes clearer"]},
          {Credo.Check.Readability.Specs, [reason: "Not requiring specs everywhere yet"]},
          {Credo.Check.Readability.StrictModuleLayout, [reason: "Too strict for our style"]}
        ]
      }
    }
  ]
}
