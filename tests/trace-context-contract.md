# Trace-context contract

`LeanIn.TraceContext` is a pure, dependency-free value type for the W3C Trace Context fields carried on
`LeanIn.Task.Local`: a 128-bit trace id split into `traceIdHi : UInt64` and `traceIdLo : UInt64`, a 64-bit
`spanId : UInt64`, an 8-bit trace `flags : UInt8`, and an optional `traceState : String` whose empty value
means absent. The module also provides the strict W3C `traceparent`/`tracestate` parse/format helpers. The
`Local` structure gains the additive defaulted field `traceContext : TraceContext := {}` beside the legacy
`trace : String` field, whose precedence rule is documented on the fields. The module imports only `Std`
and adds no OTel, HTTP, OTLP or `leanin-otel` dependency to the library or Lake metadata.

## Actor, boundary and mock shape

**Actor.** A public-API Lean probe compiled from `tests/trace-context-contract.lean` against the tree by
`tests/trace-context-contract.sh` and invoking only public `LeanIn.TraceContext` values/helpers and public
`LeanIn.Task.Local`/`Ctx`/`Async` fields and operations; for TRC6, the shell fixture's source/import/metadata
detector with scratch source and metadata controls.

**Boundary.** The public `LeanIn.TraceContext` type and `parseTraceparent`/`formatTraceparent`/
`parseTracestate`/`formatTracestate`/`parseTraceContext`/`hasTraceId`/`hasSpanId`/`isAbsent` helpers; the
public `LeanIn.Task.Local` structure (`traceContext`, `trace`, `requestId`, `deadline` defaults, equality,
updates and copies, and `Ctx` update/rebind copy); the generated record contract of the probe; and the module's
import, source and Lake metadata closure (`LeanIn/TraceContext.lean`, `lakefile.lean`, `lake-manifest.json`).
No network, model, clock, external service or filesystem value input is reached.

**Mock shape.** None for the value/codec operations: pure Lean values and public structure operations. The
shell fixture uses a `mktemp -d` scratch directory for the compiled probe, scratch detector controls and the
isolated base archive, and the existing `lake env lean --stdin -c` / `lake env leanc` compile-link idiom. No
live clock, elapsed-time assertion, network, model or external service is used. The external watchdog only
bounds hangs and is never a `Then`.

## Base revision and new-surface observation

The named base revision is `1640384ff664d64f75256c5df079621af6342efb`. At that revision the intended
external boundary is genuinely absent under any name, so the contract is a `new surface`: there is no
pre-fix assertion red, and no reconstructed cut is staged. `tests/trace-context-contract.sh BASE` stages an
isolated archive with `git archive 1640384ff664d64f75256c5df079621af6342efb | tar -x -C <fresh mktemp
outside the repository>` and never modifies the archive or the working tree.

Two separately named roles establish the observation on the same source/metadata search detector:

- **Absence evidence.** `LeanIn/TraceContext.lean` is absent; a word-bounded search of every base `.lean`
  source for `TraceContext`, `traceContext`, `traceState`, `traceparent`, `tracestate`, `parseTraceparent`,
  `formatTraceparent`, `parseTracestate`, `formatTracestate`, `parseTraceContext`, `traceIdHi`, `traceIdLo`,
  `spanId` and `isAbsent` returns zero hits; a search of the base Lake metadata files returns zero hits.
  (The base `ROADMAP.md` carries a planning-prose mention of `TraceContext`; it is not a module declaration,
  value field or codec boundary, and the search and equivalent-exposure check cover code and metadata.)
- **Detector-validity control.** The same recursive word-bounded search detector over the whole base archive
  (`grep -rnE --include='*.lean'`) finds the known-positive byte-pinned existing `structure Local where` and
  `  trace : String := ""` in `LeanIn/Task/Basic.lean`; secondary fixed-line checks on that file also confirm
  the field line and its doc line `  /-- A tracing context: the one string a log line quotes. -/` each occur
  exactly once at the same revision.
- **Equivalent-exposure check.** A case-insensitive word-bounded search of base `.lean` sources for any
  typed or codec-like alternative under another name (`traceId`, `trace_id`, `spanId`, `span_id`,
  `traceparent`, `tracestate`, `traceContext`, `traceState`, `isAbsent`, `w3c`) returns zero hits; the base
  `Local` structure has exactly three fields (`requestId`, `deadline`, and the legacy `trace : String := ""`)
  and contains no typed trace-context field. No equivalent typed or header-codec boundary exists at the base.

The base archive is inspected as source and metadata; it is not built, and no base build result is used as
absence evidence. The BASE record is:

```text
record:tracecontextbase|case=BASE|baseRev=1640384ff664d64f75256c5df079621af6342efb|moduleFileAbsent=yes|identifierHits=0|metadataHits=0|alternativeHits=0|localFields=3|exposureOk=yes|recursiveControl=yes|recursiveStructure=1|recursiveTrace=1|pinnedLocalTrace=1|pinnedLocalDoc=1|structureLocal=1
```

On the current tree (`LeanIn/TraceContext.lean` present, `Local.traceContext` present), TRC1–TRC6 are the
green contract rows below.

## Scenarios TRC1–TRC6

| ID | Scenario | Given / When | Then (observable record fields) |
| --- | --- | --- | --- |
| **TRC1** | Zero/default absent and ids-only presence | The probe constructs `{} : TraceContext`, `{} : Local`, a flags-only context `{ flags := 1 }` and a state-only context `{ traceState := "a=1" }`, and calls `isAbsent`, `hasTraceId`, `hasSpanId`, `formatTraceparent`, `parseTraceparent ""`, `parseTracestate ""`, `formatTracestate ""`. | `zeroHi=0`, `zeroLo=0`, `zeroSpan=0`, `zeroFlags=0`, `zeroStateLen=0`; `isAbsentZero=yes`; `hasTraceZero=no`, `hasSpanZero=no`; `fmtZero=none`; `localZero=yes` and `localTraceEmpty=yes` (`({} : Local).traceContext == {}` and `.trace == ""`); `parseEmptyParent=none`; `parseEmptyStateEmpty=yes` and `formatEmptyStateEmpty=yes` (both `some ""`); `flagsOnlyAbsent=yes` and `stateOnlyAbsent=yes` (absence is ids-only, so flags-only and state-only invalid contexts are absent); `flagsOnlyFmt=none`, `stateOnlyFmt=none`. |
| **TRC2** | `traceparent` round-trip and strict rejections | The probe parses the W3C example header `00-4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7-01`, formats it back, parses the boundary context `{ traceIdHi := 1, traceIdLo := 0, spanId := 1, flags := 0xff }` through its formatted header, and parses each malformed/out-of-grammar input: non-`00` versions `01-` and `ff-`, uppercase hex, wrong length, misplaced separators, non-hex flag digit, all-zero trace id, all-zero span id, empty and malformed strings; it also formats contexts missing trace or span id. | Parsed fields equal the header: `parsedHi=5474458728733560230` (`0x4bf92f3577b34da6`), `parsedLo=11803532876627986230` (`0xa3ce929d0e0e4736`), `parsedSpan=67667974448284343` (`0x00f067aa0ba902b7`), `parsedFlags=1`, `parsedState=empty`; `formatted=some:00-4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7-01` and `roundTrip=yes`; `boundaryFmt=some:00-00000000000000010000000000000000-0000000000000001-ff` and `boundaryRoundTrip=yes`; `noTraceFmt=none`, `noSpanFmt=none`; all ten rejection fields (`rejVersion01`, `rejVersionFf`, `rejUppercase`, `rejWrongLen`, `rejSeparator`, `rejNonHex`, `rejZeroTrace`, `rejZeroSpan`, `rejEmpty`, `rejMalformed`) are `none`. |
| **TRC3** | `tracestate` grammar, normalization and rejections; combined parse | The probe parses/formats empty input, OWS-surrounded members `" a=1 , b=2 "`, simple and multi-tenant keys, and rejects duplicate keys, 33 members, uppercase/leading-digit/invalid-character keys, empty value, `=` or tab or control character in a value, a >512-byte normalized list, and a >512-byte raw input whose OWS-padded content normalizes within 512 bytes; it calls `parseTraceContext` with a valid header and normalized/rejected state and with an invalid header. | `parseEmpty=empty`, `formatEmpty=empty` (`some ""`); `normalized=some:a=1,b=2`; `formatSimple=some:a=1,b=2`; `multiTenant=some:t@sys=1`; `multiMember=some:rojo=1,congo=t61rcWkgMzE`; all rejection fields (`rejDuplicate`, `rejTooMany`, `rejUppercaseKey`, `rejLeadingDigitKey`, `rejInvalidKeyChar`, `rejEmptyValue`, `rejEqualsInValue`, `rejTabInValue`, `rejControlInValue`, `rejOver512`, `rejRawOver512`, `formatRejDuplicate`) are `none`; combined parse yields `combineState=some:a=1,b=2`, `combineHi=5474458728733560230`, `combineLo=11803532876627986230`, `combineSpan=67667974448284343`, `combineFlags=1`; `combineRejState=none`, `combineRejHeader=none`. |
| **TRC4** | `Local` field defaults, copy/equality and construction compatibility | The probe inspects `{} : Local`; constructs a `Local` with explicit `requestId`, `deadline`, legacy `trace` and typed `traceContext`; updates it; copies it into a `Ctx` literal update and `Ctx.rebind`; compares `TraceContext` values differing in `traceState`, `spanId` or `flags` with both `BEq` and `DecidableEq`; constructs a `Local` with the pre-existing field literal omitting `traceContext`. | `defaultReqId=0`, `defaultDeadline=none`, `defaultTraceLen=0`, `defaultContextZero=yes`; `explicitPreserved=yes`, `explicitTrace=legacy-x`, `explicitState=some:a=1`; `updatePreserved=yes`; `ctxCopyPreserved=yes` and `ctxRebindPreserved=yes` (`traceContext` and `trace` preserved exactly through `Ctx` update and `rebind`); `eqSame=yes`, `eqDiffState=yes`, `eqDiffSpan=yes`, `eqDiffFlags=yes`; `legacyFormPreserved=yes` (omitting `traceContext` still compiles and defaults to `{}`). |
| **TRC5** | Legacy `trace` precedence documentation and independent retention | The shell extracts the `structure Local where` region of `LeanIn/Task/Basic.lean` and checks the field declarations/docstrings; the probe populates both `trace` and `traceContext`, copies the `Local`, and runs a public `Async.withLocal local Async.«local»` step to observe the value carried by the task layer. | The `Local` region contains `trace : String := ""` and `traceContext : TraceContext := {}`, names the legacy tracing context, states readers prefer `traceContext` when it is non-absent, fall back to the legacy `trace` string only when `traceContext` is absent, and states `LeanIn itself reads neither field`; the probe records `bothTrace=legacy-both`, `bothState=some:a=1`, `bothIds=yes`, `retainedBoth=yes`, `runtimeRetainsBoth=yes` (both fields retained independently through the public task-local operation, with no selection or rewriting of one by the runtime). |
| **TRC6** | No OTel/HTTP/OTLP dependency and dependency closure | The shell strips Lean comments from `LeanIn/TraceContext.lean`, scans the remaining code for forbidden dependency tokens (`otel`, `opentelemetry`, `otlp`, `http`, `leanin-otel`) and checks every import is `Std`/`Std.*`; checks `lakefile.lean` requires and `lake-manifest.json` package names plus forbidden tokens in the metadata files. Scratch controls run the same detectors: an allowed `Std`-only module, synthetic `OpenTelemetry.Trace` and `LeanIn.Http` imports, a synthetic `traceOtlp` declaration, and a synthetic `leanin-otel` Lake metadata dependency. | `sourceClean=yes`, `metadataClean=yes`, `forbiddenHits=0`, `importCount=1` (`public import Std`), `requireCount=1` (`require «leanin-core» from "leanin-core"`), `manifestNames=2` (`leanin` and `«leanin-core»`); controls: `allowedControl=pass`, `otelImportControl=flagged`, `httpImportControl=flagged`, `otlpDeclControl=flagged`, `metadataControl=flagged`. |

Preservation `nix develop -c bash tests/executor-contract.sh SC15-O1` is the existing Local-inheritance
scenario; it already passes at the base where the `Local` boundary existed and is not duplicated as a
trace-context row.

## Record grammar and exit status

TRC1–TRC6 print one line `record:tracecontext|case=<ID>|key=value|...`, with the exact field order listed
in the script's `readonly -a trc*_fields` arrays and the expected values in the `expected_trc*` constants;
option values encode `none`, `empty` (for `some ""`) or `some:<value>`, and booleans encode `yes`/`no`.
TRC6 prints one `record:tracecontext|case=TRC6|...` line and writes its detector roles to stderr. BASE
prints one `record:tracecontextbase|case=BASE|...` line and writes the separately named absence-evidence,
detector-validity-control and equivalent-exposure-check roles to stderr. The shell requires the record prefix,
checks the exact ordered field list with a repeated/reordered/missing/empty-field parser self-control before
each run, and fails on a malformed, missing or repeated field as a setup condition.

| Status | Meaning |
| --- | --- |
| 0 | every assertion of the selected scenario's `Then` holds, or BASE's absence, positive-control and exposure observations hold |
| 1 | the selected scenario's own `Then` failed: a probe field value differs from its expected value, the `Local` docstring/declaration detector failed, the real-tree source/metadata detector found a forbidden dependency, or BASE did not confirm the absent surface |
| 2 | a setup condition before the assertion: unknown selector, build/compile/link/run failure, watchdog expiry, probe setup error, missing/repeated/malformed record, parser self-control failure, detector control failure, absent required file, archive extraction failure or absent base file |

## Commands and build recipe

From the repository root:

```bash
nix develop -c bash tests/trace-context-contract.sh TRC1
nix develop -c bash tests/trace-context-contract.sh TRC2
nix develop -c bash tests/trace-context-contract.sh TRC3
nix develop -c bash tests/trace-context-contract.sh TRC4
nix develop -c bash tests/trace-context-contract.sh TRC5
nix develop -c bash tests/trace-context-contract.sh TRC6
nix develop -c bash tests/trace-context-contract.sh BASE
```

TRC1–TRC5 build the library/link archives once per invocation with `lake build LeanIn:static netuv
pinned_cell lane_handoff_common lane_handoff_mpsc lane_handoff_spsc sync_core` (and
`@leanin-core/LeanInCore:static.export` when `leanin-core/lakefile.lean` exists), compile
`tests/trace-context-contract.lean` from stdin with `lake env lean --stdin -c "$tmp/traceContextContract.c"`,
link it into `$tmp` with `lake env leanc` against the same archives and `-luv`, and run it under a
`timeout`-bounded external watchdog (`LEANIN_TRACE_CONTEXT_BUILD_WATCHDOG`, default 600 seconds;
`LEANIN_TRACE_CONTEXT_WATCHDOG`, default 120 seconds). TRC6 and BASE perform no Lean build and need no
executable; BASE uses `LEANIN_TRACE_CONTEXT_BASE_REV` (default
`1640384ff664d64f75256c5df079621af6342efb`).

## Limits

- The probe exercises public pure values and public task-local `Ctx`/`Async` operations; it does not start
  an executor, carrier, socket, timer or blocking pool, and makes no timing or throughput assertion.
- The TRC6 detector is a source/import/Lake-metadata check over `LeanIn/TraceContext.lean`, `lakefile.lean`
  and `lake-manifest.json`, with same-run scratch controls; it does not resolve transitive third-party
  packages beyond those metadata files, and comments in Lean source are stripped before the token scan.
- The BASE observation is a source/metadata search over an unbuilt isolated archive of the base revision;
  it establishes absence of the module/fields/codec in the archived base sources and metadata, not a base
  build result. The base tree's documentation prose mention of `TraceContext` is not an implementation
  boundary and is excluded from the code/metadata search.
