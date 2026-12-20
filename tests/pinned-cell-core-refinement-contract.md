# Pinned cell concrete-model trace conformance contract (#270)

`c/pinned_cell.c` implements the private pinned lane's native cell: an owner-only FIFO, a foreign
inbound FIFO guarded by a `uv_mutex_t` submission mutex, an owner-only detached foreign backlog,
a readiness word, diagnostic counters, admission closure and a tombstone. The pure-Lean concrete
model in `LeanIn/Model/PinnedCellCore.lean` describes the cell's `sequential operation semantics`
under a `single-threaded` serialized execution premise. This contract fixes the empirical
C-to-concrete-model trace boundary between those two implementations, together with the
documentation, probe-boundary, source and axiom checks exercised by the same fixture.

This is **empirical C-to-concrete-model** trace evidence only under the stated assumptions. It is
`not a C-source proof`, `not a weak-memory proof` and `not a refinement` of `c/pinned_cell.c`. It
does not establish `linearizability`, `progress`, fairness or concurrent safety, and it `does not
claim that` the shipped C source implements the model's transitions. None of the eight obligations
is discharged; `all eight obligations remain undischarged` and P8 remains open. The model is not a
proof of `c/pinned_cell.c`.

## Actor and boundary

**Actor.** A maintainer or developer invokes
`tests/pinned-cell-core-refinement-contract.sh <scenario>` from the repository root through the
pinned development shell.

**External boundary.** The shell fixture invocation, its exit status and its `|`-separated
`key=value` records. The fixture compiles a temporary `-DPINNED_CELL_TEST` object of
`c/pinned_cell.c`, compiles `tests/pinned-cell-core-refinement-driver.c`, builds a temporary Lean
harness importing `LeanIn.Model.PinnedCellCore`, compiles the model's generated C, and links one
temporary executable with the pinned toolchain. The C driver executes the real exported
`np_pinned_cell_*` operations, reads the read-only `np_pinned_test_*` probes, and owns a counted
external payload class. The Lean harness parses the same script grammar and compares the C trace
with the model's executable `apply`. No assertion reads a private Lean field, a C structure
address, a network service, a language model, a live clock or system entropy.

**Commands.**

```sh
nix develop -c bash tests/pinned-cell-core-refinement-contract.sh PCC1
nix develop -c bash tests/pinned-cell-core-refinement-contract.sh PCC2
nix develop -c bash tests/pinned-cell-core-refinement-contract.sh PCC3
nix develop -c bash tests/pinned-cell-core-refinement-contract.sh PCC4
nix develop -c bash tests/pinned-cell-core-refinement-contract.sh PCC5
nix develop -c bash tests/pinned-cell-core-refinement-contract.sh PCC6
nix develop -c bash tests/pinned-cell-core-refinement-contract.sh PCC7
```

The fixture also accepts a `base` selector that extracts the nominated pre-fix revision into a
temporary directory and prints the base-boundary observation records described below.

**Exit status.** `0` means every relation of the selected scenario holds. `1` means a scenario
assertion, comparator, mutation, documentation or axiom relation failed. `2` is a setup, build,
compile, link, watchdog, precondition, staged-premise, script-parser or record-parser failure and
is never a pass.

**Fixture bounds.** Watchdogs `LEANIN_PINNED_CELL_TRACE_WATCHDOG=300`,
`LEANIN_PINNED_CELL_TRACE_BUILD_WATCHDOG=1800`, `LEANIN_PINNED_CELL_TRACE_MEM=4G` and
`LEANIN_PINNED_CELL_TRACE_MEM_KB=4194304`; one scenario per invocation; one harness process; no
parallel fan-out; temporary workspace removed on exit; no tracked writes outside the owned files.

## Scenarios

### PCC1 — scripted trace and transition conformance

Eight scripts, `326` steps total. Each case emits
`trace|role=differential|case=<name>|steps=<n>|mismatches=0|done=1`; the batch emits
`batch|role=differential|scripts=8|steps=326|mismatches=0|done=1`; the summary is
`pcc1|role=summary|scripts=8|steps=326|mismatches=0|done=1`. The fixture checks case step counts
`[9, 8, 12, 13, 10, 12, 6, 256]`, sum `326`, `mismatches=0` and `done=1`.

1. `owner-fifo-prefer` (9): `new`, `pushOwner 1`, `pushOwner 2`, `setPrefer 7`, `take`,
   `setPrefer 5`, `take`, `setPrefer 9`, `take`.
2. `foreign-backlog-order` (8): `new`, `tryPushForeign 10`, `tryPushForeign 11`,
   `tryPushForeign 12`, four `take` steps.
3. `owner-priority-over-backlog-and-inbound` (12): `new`, `pushOwner 1`, `tryPushForeign 20`,
   `tryPushForeign 21`, `take`, `pushOwner 2`, `take`, `tryPushForeign 22`, four `take` steps.
4. `close-admission-mixed` (13): `new`, `pushOwner 1`, `tryPushForeign 2`, `closeAdmission`,
   `tryPushForeign 3`, `pushOwner 4`, `pushAfterClose 5`, `tryPushForeign 6`, five `take` steps.
5. `take-empty-prefer-and-held-drop` (10): `new`, `setPrefer 3`, `take`, `pushOwner 1`,
   `setPrefer 4`, `take`, `pushOwner 2`, `take`, `dropHeld 1`, `dropHeld 2`.
6. `destroy-lifecycle` (12): `new`, `pushOwner 1`, `tryPushForeign 2`, `setPrefer 11`, `destroy`,
   `closeAdmission`, `destroy`, `tryPushForeign 3`, `pushOwner 4`, `pushAfterClose 5`,
   `setPrefer 12`, `take`.
7. `finalize-live` (6): `new`, `pushOwner 1`, `pushOwner 2`, `tryPushForeign 3`, `take`,
   `finalize`.
8. `max-width-bounds` (256): `new`; 127 `pushOwner` steps with item `i` equal to
   `18446744073709551615 - i` for `i=0..126`; `setPrefer 18446744073709551615`; 127 `take` steps.

### PCC2 — ownership and lifecycle controls

Six controls. Each emits `lifecycle|role=ownership|case=<name>|...|done=1`; the summary is
`pcc2|role=summary|cases=6|controls=6|done=1`. `control-drop` is the calibration control: a
calibration mismatch is a setup/precondition failure (`2`). The five ownership and lifecycle cases
are assertion controls whose mismatches exit `1`, and their additive relations bind both named
operands.

1. `control-drop`: creates a payload tag `900`, observes its tag, `lean_is_mt` (`0`) and reference
   count (`1`), and drops it. The finalizer count moves from `0` to `before + 1`.
2. `retained-alias-refusal-unmarked`: a payload tag `3` is retained through an explicit `lean_inc`
   alias, a closed cell refuses it through `tryPushForeign`, and the alias keeps it readable and
   unmarked while its count falls from `2` to `1`. The finalizer count is unchanged during the
   refusal and rises by `1` when the alias is dropped; the cell remains closed with empty queues,
   depth `0`, readiness `0` and `destroyed=0`.
3. `accepted-marked-destroy-once`: an accepted foreign push is marked multi-threaded with reference
   count `1`; the first `destroy` releases it once (`+1`), while a second `destroy` and the shell
   `lean_dec` leave the finalizer count unchanged. Destroyed and closed are `1`, depth and
   readiness are `0`, and every queue is empty.
4. `taken-held-survives-destroy`: a taken item tag `8` is held with MT `1` and count `1`; `destroy`
   leaves it unfinalized, its drop finalizes it once (`+1`), and the cell reads `taken=1`, depth
   `0`, destroyed and closed `1`, and preference `0` after the take and after destroy.
5. `shell-finalize-releases-queues-once`: before the shell drop the cell lists owner `2`, foreign
   `3`, backlog `-`, readiness `1`, depth `2`, taken `1`, preference `0`, closed and destroyed
   `0`, and a held tag `1` with MT `1` and count `1`. Dropping the last cell reference releases
   both queued payloads (`+2`); dropping the held payload adds `1`.
6. `tombstone-late-push-refusals`: after `destroy` the tombstone keeps closed `1`, destroyed `1`,
   empty queues and zero depth/readiness/taken/preference. Late `pushOwner` tag `9` and
   `pushAfterClose` tag `10` are refused unmarked: each explicit alias count falls `2` to `1`,
   remains MT `0` and readable, and contributes one finalizer only when the alias is dropped.

### PCC3 — bounded deterministic exhaustive and seeded schedules

```text
trace|role=differential|case=exhaustive-core|schedules=399|steps=1932|mismatches=0|done=1
trace|role=differential|case=generated-seeded|schedules=96|steps=768|mismatches=0|done=1
batch|role=differential|schedules=495|steps=2700|mismatches=0|done=1
pcc3|role=summary|batches=2|schedules=495|steps=2700|mismatches=0|done=1
```

- `exhaustive-core`: the seven-operation alphabet `pushOwner <fresh>`, `tryPushForeign <fresh>`,
  `pushAfterClose <fresh>`, `take`, `closeAdmission`, `setPrefer <value>`, `destroy`; all
  sequences of length `1` through `3`; each script is `new` + sequence + `finalize`. At 0-based
  position `pos`, fresh push id is `1000 + pos` and `setPrefer` value is `200 + pos`. Lengths
  `1`, `2`, `3` contribute `21`, `196` and `1715` schedules: `399` schedules and `1932` steps.
- `generated-seeded`: seeds `1`, `265`, `4242`; 32 schedules per seed (`96`); schedule `idx` has
  length `L = 1 + (idx % 12)`. Fixed 64-bit wrapping LCG
  `s' = s * 6364136223846793005 + 1442695040888963407`, initial
  `g0.s = seed * 6364136223846793005 + UInt64.ofNat (idx + 1)`. Per position `r1` selects
  `r1 % 7` over the same alphabet and `r2` is the `setPrefer` value; fresh push id is
  `100000 + idx * 1000 + j`; the script is `new` + `L` operations + `finalize`. Per seed the
  lengths sum to `192`, giving `256` steps; total `96` schedules and `768` steps.
- Total `495` schedules and `2700` steps, with no clock, entropy or subprocess fan-out.

### PCC4 — comparator mutation and parser negative controls

The mutation base script has 15 steps: `new`, `pushOwner 1`, `pushOwner 2`, `tryPushForeign 3`,
`tryPushForeign 4`, `take`, `take`, `tryPushForeign 5`, `take`, `take`, `pushAfterClose 6`,
`closeAdmission`, `setPrefer 9`, `destroy`, `take`. The positive control is
`ctl|role=positive-control|case=valid-pair|accepted=1|steps=15|done=1`.

Fourteen single-field mutations each emit
`ctl|role=mutation-control|case=<name>|rejected=1|step=<n>|field=<f>|done=1` and must reject with
`step=<n> field=<f>`:

| case | step | field |
| --- | --- | --- |
| `outcome` | 6 | `outcome` |
| `value` | 9 | `value` |
| `owner-order` | 3 | `cell.owner` |
| `foreign-order` | 5 | `cell.foreign` |
| `backlog-count` | 9 | `cell.backlog` |
| `ready` | 5 | `cell.ready` |
| `depth` | 5 | `cell.depth` |
| `taken` | 6 | `cell.taken` |
| `prefer` | 13 | `cell.prefer` |
| `closed` | 12 | `cell.closed` |
| `destroyed` | 14 | `cell.destroyed` |
| `held` | 6 | `held` |
| `marked` | 4 | `marked` |
| `finalized` | 14 | `finalized` |

`swapped-traces` compares the two-step script `[new, pushOwner 5]` with the base script in both
directions; both reject `step=2 field=cell.owner`. `truncated-steps` drops the last trace step,
rejects `step=15 field=steps`, and emits
`ctl|role=truncated-steps-control|case=truncated-steps|rejected=1|step=15|field=steps|done=1`.

Trace-parser controls emit
`ctl|role=trace-parser-control|case=<name>|rejected=1|diagnostic=<diag>|done=1`:
`truncated-line` omits `finalized` and requires `expected 8 fields after trace`; `malformed-line`
uses `step=x` and requires `malformed field 'step=x'`.

Driver/parser controls run the same parser with a script path and emit
`parse|role=driver-parser|case=<name>|accepted=0|status=2|diagnostic=<diag>|done=1` with exit `2`
for `unknown-op` (`unknown op`), `first-not-new` (`first operation must be new`), `duplicate-new`
(`duplicate new`), `op-after-finalize` (`operation after finalize`), `duplicate-item`
(`duplicate item id`), `drop-unheld` (`not held`), `id-overflow` (`exceeds u64 bound`,
`pushOwner 18446744073709551616`), `prefer-overflow` (`exceeds u64 bound`,
`setPrefer 18446744073709551616`), `malformed-line` (`expects`, `pushOwner 1 2`) and
`step-overflow` (`script step overflow`, `new` plus 256 unique pushes). The valid script
`new\npushOwner 1\ntake\n` emits
`parse|role=driver-parser|case=valid|accepted=1|steps=3|done=1` and exits `0`.

The summary is
`pcc4|role=summary|positive=1|mutationControls=14|swapped=1|truncated=1|traceParserControls=2|driverNegativeControls=10|driverPositiveControl=1|done=1`.

### PCC5 — documentation, assumptions and limits detector

The detector normalizes whitespace on `tests/pinned-cell-core-refinement-contract.md` and
`docs/design/18-pinned-cell-refinement.md` and checks exact case-sensitive terms. The fifteen
common terms are `#270`, `empirical C-to-concrete-model`, `not a C-source proof`,
`not a weak-memory proof`, `not a refinement`, `linearizability`, `progress`,
`all eight obligations remain undischarged`, `single-threaded`, `uv_mutex_t`, `PINNED_CELL_TEST`,
`Lean C ABI`, `Linux x86_64`, `does not claim that` and `sequential operation semantics`. The
contract page additionally requires `PCC1`, `PCC2`, `PCC3`, `PCC4`, `PCC5`, `PCC6`, `PCC7`,
`Script grammar`, `Canonical trace grammar`, `np_pinned_test_owner_at`,
`np_pinned_test_foreign_at`, `np_pinned_test_backlog_at`, `np_pinned_test_closed`,
`np_pinned_test_destroyed`, `retained-alias`, `exactly-once` and `finalized`.

The retired claim that the concrete model proves `c/pinned_cell.c` is forbidden and would be
logged as `stale-term: <rel>: <phrase>`; both real pages must pass. Five isolated-copy negative
controls must be rejected by the same detector: `c-source-proof`, `weak-memory-proof`,
`discharged-obligations`, `removed-limits` and `stale-claim-present`, each printing
`ctl|role=doc-negative-control|case=<name>|rejected=1|relation=<expected>|done=1`. The summary is
`pcc5|role=summary|pages=2|commonTerms=15|contractTerms=17|negativeControls=5|done=1`.

### PCC6 — test-only probe, production archive and bench archive boundary

The fixture builds `pinned_cell` and `pinned_cell_bench`, inspects
`.lake/build/lib/libpinned_cell.a` (`pinned_cell.o`) and
`.lake/build/lib/libpinned_cell_bench.a` (`pinned_cell_bench.o`), and compiles production,
`-DPINNED_CELL_TEST` and bench objects.

- Production archive and object: exactly twelve `np_pinned_cell_*` symbols defined as text `T`
  — `np_pinned_cell_new`, `np_pinned_cell_push_owner`, `np_pinned_cell_try_push_foreign`,
  `np_pinned_cell_push_after_close`, `np_pinned_cell_take`, `np_pinned_cell_depth`,
  `np_pinned_cell_taken`, `np_pinned_cell_ready`, `np_pinned_cell_prefer`,
  `np_pinned_cell_set_prefer`, `np_pinned_cell_close`, `np_pinned_cell_destroy` — and zero
  `np_pinned_test_`, zero `np_pinned_probe_` and zero `np_pinned_bench_cell_` symbols.
- Test object: exactly twelve `np_pinned_cell_*` production symbols and exactly eight
  `np_pinned_test_*` probe symbols defined as `T`; zero `np_pinned_probe_` and zero
  `np_pinned_bench_cell_` symbols.
- Bench archive and object: exactly thirteen `np_pinned_bench_cell_*` symbols (`new`, `push_owner`,
  `try_push_foreign`, `push_after_close`, `take`, `depth`, `taken`, `ready`, `prefer`,
  `set_prefer`, `close`, `destroy`, `is_destroyed`) and exactly eighteen `np_pinned_probe_*`
  symbols (`payload_new`, `payload_tag`, `payload_finalizers`, `cell_finalizers`, `reset`,
  `push_mt_sample`, `lock_attempts`, `reset_lock_attempts`, `is_mt`, `rc`, `visit_new`,
  `mark_persistent`, `unmarked_shell_new`, `queue_unmarked`, `mark_mt`, `visits`,
  `hold_submission`, `release_submission`), in both the archive and the compiled object, with
  zero `np_pinned_test_` symbols.
- Preprocessor counts with and without `-DPINNED_CELL_TEST`: each of the eight probe names is `0`
  without the define and `1` with it; the control `np_pinned_cell_new` is at least `1` in both.

The summary is
`pcc6|role=summary|object=pinned_cell.o|requiredSymbols=12|missing=0|productionTestSymbols=0|productionProbeSymbols=0|productionBenchSymbols=0|testProductionSymbols=12|testProbes=8|testBenchSymbols=0|testProbeSymbols=0|benchObject=pinned_cell_bench.o|benchCellSymbols=13|benchProbeSymbols=18|benchTestSymbols=0|preprocessorProdTestSymbols=0|preprocessorTestProbeMatches=8|preprocessorControl=1|done=1`.

### PCC7 — axiom and `sorry` audit over the forty theorems and forbidden-axiom control

The fixture builds `LeanIn.Model.PinnedCellCore`, strips comments from the model and checks for
zero `sorry`, zero `axiom` declarations, zero `@[extern`, zero `FFI`, zero standalone `IO` and
zero `libuv`/`uv_`. The same run finds an affirmative `@[extern]` control in
`LeanIn/Runtime/PinnedCell.lean` and a synthetic `sorry` control, and records
`pcc7|role=source-control|forbidden=0|externControl=<n>|sorryControl=<n>|done=1`.

The temporary Lean auditor resolves all forty fully qualified theorem names as theorems, rejects
unknown, duplicate or non-theorem names, collects axioms, permits only
`propext`, `Classical.choice` and `Quot.sound`, rejects `sorryAx`, and records
`pcc7|role=axiom-audit|theorems=40|allowed=propext,Classical.choice,Quot.sound|forbidden=0|done=1`.
The theorem manifest, all names under `LeanIn.Model.PinnedCellCore.`, is: `step_apply`,
`perm_cons_append`, `perm_erase_cons`, `not_mem_of_nodup_append_cons`, `mem_queues_iff`,
`mem_queues_owner`, `mem_queues_foreign`, `mem_queues_backlog`, `queues_owner_append`,
`queues_foreign_append`, `queues_take_owner`, `queues_take_backlog`, `queues_take_inbound`,
`isEmpty_append_singleton`, `init_inv`, `teardown_state_inv`, `step_preserves_inv`,
`mem_append_of_mem_left`, `trace_invariant`, `trace_preserves_inv`, `step_refines_spec`,
`refused_push_releases_item_unmarked`, `accepted_push_marks_and_queues`,
`take_transfers_owned_ref`, `take_none_is_stutter`, `stale_ready_unreachable`,
`destroy_releases_queues_once`, `finalize_releases_queues_once`,
`destroy_finalize_idempotent`, `finalize_destroy_idempotent`, `reachable_take_order_witness`,
`reachable_close_destroy_witness`, `reachable_prefer_witness`,
`mutant_unmarked_foreign_push_breaks_inv`, `mutant_foreign_push_missing_ready_breaks_inv`,
`mutant_foreign_push_ignoring_close_breaks_spec`, `mutant_take_skipping_backlog_breaks_order`,
`mutant_failed_take_clearing_prefer_breaks_spec`, `mutant_destroy_leaving_queues_breaks_inv`,
`mutant_destroy_releasing_held_breaks_inv`.

The forbidden-axiom control declares `axiom pccForbiddenAxiom : True` and
`theorem pccForbiddenUses : True := pccForbiddenAxiom`; the same auditor must reject it nonzero
naming both and records
`pcc7|role=forbidden-axiom-control|case=custom-axiom|rejected=1|axiom=pccForbiddenAxiom|theorem=pccForbiddenUses|done=1`.
The summary is
`pcc7|role=summary|theorems=40|sourceControls=2|forbiddenAxiomControls=1|allowedAxioms=3|done=1`.

## Script grammar

One operation per non-empty line; blank lines and lines whose first non-whitespace character is `#`
are ignored. Whitespace is ASCII space, tab or carriage return. One cell per script; the first
operation must be `new` and there is exactly one `new`.

```text
new
pushOwner <itemId>
tryPushForeign <itemId>
pushAfterClose <itemId>
take
dropHeld <itemId>
closeAdmission
setPrefer <value>
destroy
finalize
```

`itemId` and `value` are decimal `u64` of at most 20 digits bounded by `18446744073709551615`.
Every push must name a fresh item id not used by any earlier push in the script; a duplicate
pushed item id is a setup failure (`2`). `dropHeld <itemId>` is valid only when `itemId` is
currently held (returned by an earlier `take` and not yet dropped); otherwise it is a setup failure
(`2`). `finalize` is terminal, so any operation after it is a setup failure (`2`). A `new`
allocation failure is a setup failure (`2`), never a trace outcome.

Bounds: at most `256` steps per script including `new` and `finalize`; at most `8` tokens per line;
token at most `63` bytes; line at most `256` bytes; at most `256` live items across queues and
held; canonical trace record at most `16384` bytes; total trace at most
`256 * 16384 = 4194304` bytes (4 MiB). Formatter truncation or overflow is a setup failure (`2`),
never a partial record or a pass.

Script validation failures are setup failures (exit `2`) with named diagnostics: unknown op,
wrong argument count, malformed or overflowing decimal, first op not `new`, duplicate `new`, op
after `finalize`, duplicate pushed item id, `dropHeld` item not held, step overflow, token or line
overflow, and NUL byte.

## Canonical trace grammar

One line per executed step, 1-based:

```text
trace|step=<n>|op=<name>|outcome=<canonical>|value=<itemId|->|cell=<owner>:<foreign>:<backlog>:<ready>:<depth>:<taken>:<prefer>:<closed>:<destroyed>|held=<sorted itemIds or ->|marked=<sorted live-MT itemIds or ->|finalized=<n>
```

- `outcome`: `new=ok`; `pushOwner`, `tryPushForeign` and `pushAfterClose` are `accepted|refused`;
  `take=some|none`; `dropHeld`, `closeAdmission`, `setPrefer`, `destroy` and `finalize` are `unit`.
- `value`: the returned tag for `take=some`, otherwise `-`.
- `cell`: `-` only on `finalize`, when the cell has been released; otherwise nine colon-separated
  fields in the order `owner`, `foreign`, `backlog`, `ready`, `depth`, `taken`, `prefer`, `closed`,
  `destroyed`. The three queue fields are comma-separated FIFO head-to-tail tags or `-`; `ready`,
  `closed` and `destroyed` are `0|1`; `depth` and `taken` are decimal counts; `prefer` is a decimal
  u64.
- `held`: sorted ascending comma-separated tags of payloads taken and not dropped, or `-`.
- `marked`: sorted ascending comma-separated tags of live payloads in the queues or held with
  `lean_is_mt == 1`, or `-`; on `finalize`, only held payloads remain live.
- `finalized`: cumulative driver payload finalizer count since script start, reset to `0` per
  script or case.

## Exact C/model mapping and normalization

| Field | C source (real exports, probes, driver payload class) | Model source (`State` / `apply`) |
| --- | --- | --- |
| `step`, `op` | driver counter and script op name | script op index and name |
| `outcome` | `new` ok; `pushOwner` and `pushAfterClose` accepted iff the pushed tag is observed in the post-step owner or foreign queue, else refused; `tryPushForeign` return `1`/`0`; `take` returned `Option` some or none; others unit | `apply` `Outcome` (`.push accepted/refused`, `.take some/none`, `.unit`) |
| `value` | returned payload tag for `take some` | item id of `.take (.some x)`, else `-` |
| `cell.owner/foreign/backlog` | `np_pinned_test_*_len` and `_at` head-to-tail, tag read through the driver payload class | `s.owner`, `s.foreign`, `s.backlog` |
| `cell.ready/depth/taken/prefer` | real exports `np_pinned_cell_ready`, `_depth`, `_taken`, `_prefer` | `s.ready`, `s.depth`, `s.taken`, `s.prefer` |
| `cell.closed/destroyed` | probes `np_pinned_test_closed`, `np_pinned_test_destroyed` | `s.closed`, `s.destroyed` |
| `held` | driver-held table sorted ascending | `s.held` sorted |
| `marked` | live payloads from queues via `_at` and from held, filtered by `lean_is_mt`, sorted | sorted live queues and held filtered by marked membership (`s.owner ++ s.foreign ++ s.backlog ++ s.held`) |
| `finalized` | driver payload finalizer atomic count | `s.released.length` (exact under the trace premises: fresh unique tags, no aliases, `dropHeld` drops the held reference, `destroy` and `finalize` release queued references once) |
| `cell` on `finalize` | `-` because the shell finalizer freed the cell | rendered `-`; post-finalize `held`, `marked` and `finalized` are compared |

The model's `new` step uses `init`; subsequent operations execute `apply` from `init`, and
`finalize` renders its cell field as `-`. The comparator checks, per step, `step`, `op`, `outcome`,
`value`, `cell.owner`, `cell.foreign`, `cell.backlog`, `cell.ready`, `cell.depth`, `cell.taken`,
`cell.prefer`, `cell.closed`, `cell.destroyed`, `held`, `marked` and `finalized`; a list-length
mismatch is `field=steps`. The first mismatch prints
`step=<n> field=<f> c=<...> model=<...>`. Excluded from comparison: pointer addresses, error text,
mutex acquisition counts, shell-finalizer counts, GC timing, thread identity, and ghost ledger
order beyond the `held`/`marked`/`finalized` projections.

## Test-only probe API and driver payload

`c/pinned_cell.c` ends with an append-only `#ifdef PINNED_CELL_TEST` block adding exactly eight
read-only probes: `np_pinned_test_closed`, `np_pinned_test_destroyed`,
`np_pinned_test_owner_len`, `np_pinned_test_foreign_len`, `np_pinned_test_backlog_len`,
`np_pinned_test_owner_at`, `np_pinned_test_foreign_at` and `np_pinned_test_backlog_at`. Each takes
a borrowed cell, allocates nothing, mutates nothing, takes no submission lock and runs on the
single-threaded test driver's thread. The `_at` probes return a borrowed payload pointer at the
logical head-to-tail index or `NULL` when out of range; that pointer must not be retained, marked or
released. The production archive and bench build define none of these symbols.

The driver owns a counted external payload class `pinned_trace_payload_t { uint64_t tag; }`, created
with `lean_alloc_external` and registered once through `pthread_once` with a non-null empty
`foreach`. Its finalizer atomically increments the driver's payload finalizer counter and frees the
payload. Trace scripts create a fresh payload for each push with tag equal to the item id and no
retained aliases. A push transfers the owned reference to the cell. `take` returns an owned `Some`
wrapper holding the transferred item; the driver stores that wrapper in its held table and calls
`lean_dec` on it for `dropHeld` or cleanup, giving exactly-once release. `finalize` calls `lean_dec`
on the last cell reference so the shell finalizer runs synchronously and releases queued payloads;
remaining held wrappers are released after the trace record is emitted. The finalizer count is
reset at the start of each trace script and each PCC2 case after prior objects are released. PCC2
uses explicit `lean_inc` aliases as ownership controls outside the differential trace oracle.

## Base-boundary observation

All seven scenarios have the `new surface` classification at the nominated pre-fix revision
`acd8278bb0fa6feb75c67b05bafbaba4362fdcbc`: the intended external boundary is absent under any name
there, so there is no assertion red and no reconstructed cut. The `base` selector extracts that
revision with `git archive` into a temporary directory outside the repository and prints:

```text
base|rev=acd8278bb0fa6feb75c67b05bafbaba4362fdcbc|role=absence-evidence|pathsAbsent=4/4|tokenMatches=0|probeMatches=0|modelRefsInTestsDocsC=0|done=1
base|rev=acd8278bb0fa6feb75c67b05bafbaba4362fdcbc|role=detector-validity-control|filesPresent=5/5|controlMatches=>0|modelNamespaceMatches=1|done=1
base|rev=acd8278bb0fa6feb75c67b05bafbaba4362fdcbc|role=equivalent-exposure|benchProbeMatches=>0|pinnedTestGuardMatches=0|modelRefsOutsideModelAndRoadmap=0|equivalentBoundary=0|done=1
```

- **Absence evidence.** The four new boundary files (`tests/pinned-cell-core-refinement-contract.md`,
  `tests/pinned-cell-core-refinement-contract.sh`, `tests/pinned-cell-core-refinement-driver.c`,
  `docs/design/18-pinned-cell-refinement.md`) are absent (`0/4` present). Whole-archive fixed-string
  searches find no `np_pinned_test_`, `pcc_trace_script`, `pcc_lifecycle_case` or `PCC1`
  through `PCC7`; `c/pinned_cell.c` has neither `np_pinned_test_` nor
  `PINNED_CELL_TEST`; and `PinnedCellCore` appears nowhere under `tests`, `docs` or `c`. ROADMAP.md
  names planned paths and the formal-impact fixture mentions `PINNED_CELL_TEST` as an ignored guard
  macro; those pre-existing mentions are not boundary presence.
- **Detector-validity control.** The same file detector finds `c/pinned_cell.c`,
  `LeanIn/Runtime/PinnedCell.lean`, `LeanIn/Model/PinnedCellCore.lean`,
  `tests/sync-core-channel-trace-contract.sh` and `docs/design/04-pinning.md` (`5/5`). The
  fixed-string detector finds `np_pinned_probe_payload_new`, `np_pinned_bench_cell_`,
  `PINNED_CELL_BENCH_ONLY` and `uv_mutex_t` in base `c/pinned_cell.c` (each `>0`) and
  `namespace LeanIn.Model.PinnedCellCore` in the model (`1`).
- **Equivalent exposure.** The base production exports only the twelve `np_pinned_cell_*`
  operations and reads; it has no queue item-pointer probe, no closed/destroyed probe and no
  `np_pinned_test_*`. The bench-only `np_pinned_probe_*` entries act on the separate
  `np_pinned_bench_cell_*` copy and bench payload, not on production read-only probes. The existing
  pinned-private-lane, lane-handoff, sync-core-channel and formal-impact fixtures target other
  subjects and none imports or compares `LeanIn.Model.PinnedCellCore` or emits pinned-cell traces.
  No equivalent boundary exists under another name.

## Assumptions and limits

- **Single-threaded serialized driver.** The script order is the sole transition order; there are
  no concurrent operations, races or interleavings. The `uv_mutex_t` submission mutex supplies the
  mutual-exclusion premise matching the model's atomic sequential transition; no weak-memory or
  mutex-ordering claim beyond serial execution is made.
- **Empirical conformance only.** The harness compares shipped `c/pinned_cell.c` exports to
  `LeanIn.Model.PinnedCellCore` on `Linux x86_64` under the pinned `Lean C ABI`. It is not a
  C-source proof, not a refinement, not a weak-memory or atomic-ordering proof, not a
  linearizability, progress or fairness proof, and not a concurrent-schedule proof. It does not
  model allocation failure or counter wrap, and it discharges none of the eight obligations;
  `all eight obligations remain undischarged` and P8 is open. A mismatch falsifies that trace word
  only; bounded green traces do not establish universal conformance.
- **Payload and ownership premises.** Trace scripts use fresh unique u64 tags and no retained
  aliases. Payloads are driver-owned counted external objects with a non-null empty `foreach`, so
  marking does not traverse queued payloads. `dropHeld` is the caller release of a taken payload.
  `finalize` is the driver's `lean_dec` of the last cell reference invoking the synchronous shell
  finalizer under the pinned toolchain. Production has no shell-finalizer counter. PCC2 `lean_inc`
  aliases are explicit controls outside the differential oracle, and `dropHeld` release is
  exactly-once by the held-table contract.
- **Bounds.** At most 256 steps, 8 tokens per line, 63-byte tokens, 256-byte lines, 20-digit u64
  ids and preference values, at most 256 live items, a 16384-byte canonical record and a 4 MiB
  total trace; truncation or overflow is setup failure `2`, never a partial record or a pass.
- **Documentation detector limit.** PCC5 checks exact term presence and stale-phrase absence on
  the two owned pages and isolated near-miss copies; it does not prove prose accuracy.
- **Change rule.** A conformance mismatch or model defect is reported rather than hidden; only a
  confined model or proof correction preserving the public types, `Op`/`Outcome` shape and trace
  realization preserves this contract without a fresh boundary decision.
