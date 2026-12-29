# Bounded LLM payload API

The next reference cleanup separates bounded external-data handling from the
`Arbor.LLM` inference facade. `Arbor.LLM.Payloads` owns six public operations;
the existing response-budget and embedding-response implementations stay private.
The strict package boundary gains exactly `{LLM.Payloads, []}`.

| Existing Root operation | Canonical `Arbor.LLM.Payloads` operation |
| --- | --- |
| `validate_decoded_term/2` | `validate/2` |
| `decode_bounded_json/2` | `decode_json/2` |
| `decode_bounded_json_numbers/3` | `decode_json_numbers/3` |
| `exact_unit_number?/1` | `unit_number?/1` |
| `finite_number?/1` | `finite_number?/1` |
| `decode_embedding_response/2` | `decode_embeddings/2` |

Retire the six Root names in the same change as their callers. Keep one name per
operation and no forwarding compatibility aliases on Root. The measured Root
surface falls from 52 names / 62 arities to 46 names / 56 arities; Payloads has
six names / six arities. These counts omit compiler metadata and struct hooks.
This is a partial reference cleanup, not a claim that every remaining LLM API
has been narrowed.

## Measured consumers

The dev BEAM import-table census on `4beb24d87` identifies these external
production modules for the six operations:

- `Arbor.AI.AcpSession`: decoded-term validation and finite numbers.
- `Arbor.AI.AcpPool.ToolServer`: decoded-term validation.
- `Arbor.AI.AcpSession.RuntimeHome`: bounded JSON decoding.
- `Arbor.AI.Eval.Graders.EmbeddingSimilarity`: ordered embedding decoding.
- `Arbor.AI.Eval.Graders.IntentConformance`: tracked JSON number lexemes and checks.
- `Arbor.AI.Eval.RetrievalSupport`: validation, bounded JSON and finite numbers.
- `Arbor.Memory.HybridSearch`: decoded-term validation.

The import table, rather than a source-string count, defines the measured
caller set. Source searches also locate existing embedding regression tests
that call Root directly. Other `finite_number?` functions and ResponseBudget's
internal calls are separate operations, not targets for a global replacement.

## Preserved contract

Forward every original argument to the same implementation and retain its
result, validation order, error tuple, option processing and hard ceilings.
Keep indexed embeddings bound to their submitted input positions. Preserve
source and nested tool-argument JSON validation and exact numeric lexemes;
this API handles complete payloads rather than streaming argument fragments.
Endpoint policy, sensitivity admission, deadline inheritance, cancellation,
provider selection, inference and client configuration stay outside Payloads.

Document valid limit options and numeric/embedding semantics on the public
module so a caller can use it without reading implementation modules. Keep
ResponseBudget, JSONPreflight and the internal transport Boundary unexported.
Retain all existing strict-boundary checks while adding the named facade.
Use public behavior regressions and compiled caller checks; preserve existing
test inputs and assertions when changing their route.
