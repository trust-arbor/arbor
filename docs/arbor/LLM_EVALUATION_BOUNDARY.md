# LLM evaluation boundary

`Arbor.LLM.Eval` is the public catalogue and provider-readiness surface for
LLM evaluations. The Boundary export is exactly `{LLM.Eval, []}`. Its only
operations are `subject/1`, `subject_names/0`, and `preflight/1,2`. Root now has
28 names and 33 arities; there are no forwarding aliases for these operations.

| Retired Root operation | Canonical operation |
| --- | --- |
| `Arbor.LLM.eval_subject/1` | `Arbor.LLM.Eval.subject/1` |
| `Arbor.LLM.eval_subject_names/0` | `Arbor.LLM.Eval.subject_names/0` |
| `Arbor.LLM.preflight_eval_provider/1,2` | `Arbor.LLM.Eval.preflight/1,2` |

`subject("llm")` returns the existing `Arbor.LLM.Eval.Subject` module. Other
names, case variants, module-name strings and non-string values return nil.
`subject_names/0` keeps the closed `["llm"]` list and its existing ordering.
The Subject module remains separately exported and implements the same
`Arbor.Eval.Subject` contract. No contract, struct, stored subject identity or
Orchestrator compatibility wrapper is renamed.

`preflight(provider, opts \\ [])` retains the existing exact delegation,
validation precedence, closed options and errors. Only exact subscription
routes use local account health without OAuth refresh. Other providers use
the existing catalogue; cold or forced availability checks may make bounded
HTTP probes. This API does not request model inference, admit a request or
prove operator identity. Readiness is an observation that can become stale;
actual requests still use the unchanged authorization, budget, sensitivity,
deadline and response checks. The private ProviderResolver and FixtureSet
engines remain unexported.

Actions keeps subject resolution in the order `Arbor.Eval`, then
`Arbor.LLM.Eval`, then `Arbor.AI`, including its passthrough default and unknown
name errors. The CLI keeps its preflight before creating any EvalRun and all
existing error formatting. The two production callers, owning tests, exact
Boundary and Root guards, public documentation and DOT comment move together.
AI's similarly named catalogue is unchanged.

The active compiled import inventory on base `73f432100` found the Actions
RunEval subject lookup and Orchestrator eval CLI preflight. The tracked-source
inventory also covers literal dispatch/export assertions, tests and active
text. This finite inventory cannot prove arbitrary computed or external users
absent. External clients must migrate the retired Root calls explicitly.

No product configuration, runtime engine, default, policy, dependency or level
changes. LLM remains L3 with its existing literal sibling dependencies. Use a
normal deployment restart and fresh source/runtime qualification. Existing
Root source fingerprints and the changed DOT comment's source digest must
fail closed until normal requalification; never hot-repin active sessions or
rewrite stored receipts. The DOT graph's executable structure is unchanged.

This is reference preparation, not another physical package adoption or
M1/M2 completion. Validation and exact-head Grok review are recorded in the
separate verification and roadmap notes; documentation alone grants no credit.
