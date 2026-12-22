# Compiled echo allocation-arc contract

The compiled `defuncEcho` `async` server runs the public `amEcho` raw-effect machine on its
connection loop. Each suspension transition of a raw-effect top-level machine moves the machine state
without constructing a heap `St` object when the machine is eligible for the private state-step
helpers; the public `St` constructors, `step` declaration, `run`, spawn entries and fixture shapes are
unchanged. This page records the focused callgraph contract for that allocation path.

## Running

From the repository root, through the pinned dev shell:

```bash
nix develop -c bash tests/echo-allocation-contract.sh EA1
nix develop -c bash tests/echo-allocation-contract.sh EA2
nix develop -c bash tests/echo-allocation-contract.sh EA3
```

The selector names the scenario; a missing or unknown selector is a setup error. The fixture builds
`defuncEcho`, starts it on an ephemeral local loopback port under Valgrind callgrind with
`--instr-atstart=no`, turns instrumentation on only for the fixed loopback session, turns it off and
lets the process exit write its dump, annotates the dump with
`callgrind_annotate --inclusive=yes --tree=both --threshold=100 --auto=no`, and parses the incoming
call arcs of the `lean_alloc_small_object_core` and `lean_alloc_object` blocks.

Only the local loopback address `127.0.0.1` is used. No external network, language model, live clock,
or elapsed-time assertion participates; the client's rps and elapsed fields are printed as
non-asserting `MEASURE` text only.

The `EA3` selector builds a scratch compiled `async def` loop driver from the tree under test under
its scratch directory, starts it under Valgrind callgrind with `--instr-atstart=no`, waits for the
driver's flushed `awaitop|ready` line on stdout, toggles instrumentation on with
`callgrind_control -i on`, writes the release newline on its stdin FIFO, waits for the driver to exit
and write its dump, and annotates the dump with the same `callgrind_annotate` invocation. The driver
prints `awaitop|value=1000` after the fixed 1,000-await loop. Only a local FIFO carries the
readiness/release handshake; no network, live clock, or elapsed-time assertion participates, and
atomic/allocator/lock counts are printed as non-asserting `ea3|MEASURE|...` text only.

## Exit codes

| status | meaning |
| ------ | ------- |
| 0 | the scenario's `Then` holds and every control holds (`EA1` record identity holds, `EA2`/`EA3` holds), or `MEASURE` completed and wrote its raw records |
| 1 | the scenario's own `Then` failed: `EA1` — the tracked A255 record identity, structure, values or required passages failed the file-text detector; `EA2` — an echoed round was missing or not byte-equal, the round count was not the fixed count, the server exited early, or the selected `amEcho` caller subset reported a nonzero arc count into `lean_alloc_small_object_core`; `EA3` — the driver failed to exit 0 with exactly `awaitop|value=1000` or wrote a non-valgrind stderr failure, or the selected guarded-await caller subset reported a nonzero arc count into `Std_Mutex_atomically` |
| 2 | a setup condition before the assertion: for `EA1`, `python3` or `docs/PERFORMANCE.md` or an owned source file is absent/unreadable or the observation detector guard fails; for `EA2`/`EA3`, the build failed or exceeded its bounded watchdog, a required tool or client is absent, the server did not listen within its bounded watchdog, the driver did not reach readiness within its bounded watchdog, callgrind control, dumping or annotation failed, the annotation lacks a parsed block (including an absent `lean_alloc_closure` block for `EA3`), a validity control failed (including zero selected `LeanIn_Async_Machine_awaitOp` callers into `lean_alloc_closure` for `EA3`), or the client, driver or annotation exceeded the watchdog; for `MEASURE`, an invalid or missing option, an `--out` path inside the repository, a build, client, server, annotation, detector or watchdog failure is also a setup error |

A watchdog expiry bounds a hang and is reported as a setup error, never as the scenario's assertion.

## `### EA1` — A255 measurement-record identity in tracked `docs/PERFORMANCE.md`

- **Actor.** A repository documentation reader/verifier: the fixture reads tracked
  `docs/PERFORMANCE.md` as text and computes local content hashes of the four owned implementation
  files. It builds and executes nothing.
- **External boundary.** The tracked `docs/PERFORMANCE.md` Markdown text at the final tree (its
  headings, Record metadata fenced block, tables, prose and invocation lists), related to the bytes
  of `LeanIn/Async.lean`, `LeanIn/Async/Machine.lean`, `LeanIn/Task/Basic.lean` and
  `LeanIn/Exe/DefuncEcho.lean` by the recorded SHA-256 hashes.
- **Given.** The merged final tree (release/0.26.0 integration, after D254, L256 and C275) with the
  A255 record appended after the complete D254 §18, L256 §19 and C275 §20 sections under the exact
  non-numbered heading ``## A255: compiled
  async echo allocation, refcount and GC reductions (measured against `c4373a6`)``. At base
  `c4373a6`, `docs/PERFORMANCE.md` contains §1–§17 (17 numbered headings), no D254 §18, no L256
  §19, no C275 §20, no A255 record, no A294 §21 and no W291 §22; the merged final tree contains 22
  numbered headings (including D254 §18, L256 §19 and C275 §20 before A255, then the exact A294
  heading ``## 21. Async and executor primitives: paired measurements (measured on
  0a295a9c66317cc1e21aa9dcf69091522dad7075)`` after A255 and the exact W291 heading
  ``## 22. Wake handshake, event-ready loop iteration and write-request allocation (measured on
  02b4c9c against 0ced2e6)`` after §21 as the last top-level heading).
- **When.** The inline file-text detector locates the A255 heading and extracts the record body,
  parses the Record metadata fenced `text` block, subsection headings, Markdown tables and prose,
  recomputes source hashes and paired ratios/statistics from the recorded values, and checks the
  exact MEASURE invocation and raw-file lists.
- **Then.**
  1. **Placement and §1–§22 structure.** Exactly one exact A255 top-level heading is present, the
     exact A294 heading ``## 21. Async and executor primitives: paired measurements (measured
     on 0a295a9c66317cc1e21aa9dcf69091522dad7075)`` appears once after A255, and the exact W291
     heading ``## 22. Wake handshake, event-ready loop iteration and write-request allocation
     (measured on 02b4c9c against 0ced2e6)`` appears once after §21 as the last top-level `## `
     heading. `^## [0-9]+\. ` headings are exactly 22 in numeric order 1..22: the exact
     §15/§16/§17 headings and §17.1–§17.5 subsections are retained unchanged, the
     exact D254 heading ``## 18. Ordinary serveShared single-owner direct delivery and
     pinned-body-await S2 profile (measured on 8b87d04)`` with its five exact §18.1–§18.5
     subsections appears before §19, the exact L256 heading ``## 19. Lock/executor hot-path
     owner-direct and fallback fast paths (measured on 14a0ea4)`` with its seven exact
     §19.1–§19.7 subsections appears after §18, and the exact C275 heading ``## 20. 64-connection
     and multi-worker saturation profile (measured on 3bd6967)`` appears once after §19 and before
     A255, the exact A294 §21 heading appears once after A255, and the exact W291 §22 heading
     appears once after §21, with section order
     §15<§16<§17<§18<§19<§20<§21<§22 and no other numbered top-level heading after §22. Position
     relative to parent headings is checked: all five §17.1–§17.5 subsections appear
     after the exact §17 heading and before the exact §18 heading (and before A255); all five
     §18.1–§18.5 subsections appear after the exact §18 heading and before the exact §19 heading
     (and before A255); and all seven §19.1–§19.7 subsections appear after the exact §19 heading and
     before A255. The A255 heading follows complete §17/§17.1–§17.5, complete §18/§18.1–§18.5,
     complete §19/§19.1–§19.7 and complete §20.
  2. **Record metadata.** A `Record metadata` label heads a fenced `text` block under the A255
     heading with each required key exactly once in `key=value` syntax: `baseCommit` exact 40-hex
     `c4373a601aeeeda8db413209c01520cfdc202e79`, `baseShort` equal to its first 7 characters
     (`c4373a6`), `measuredHead=wi/a255 worktree` (or a 40-hex head with dirty=1) with prose naming
     branch `wi/a255`/base `c4373a6` and the uncommitted worktree, UTC `measuredDate`, nonempty
     `host`/`kernel`/`cpu`, positive integer `cpus`, and `machineSha256`/`taskBasicSha256`/
     `defuncEchoSha256` relationally equal to the current SHA-256 of those three owned source
     files, while the historical A255 `asyncSha256` equals the recorded A255 measured hash
     `83940ece261ab8e2f7ccd0d01479be69112d91cd6ff8ae6d371d9ee03de95660` (A255's own measured
     `LeanIn/Async.lean` provenance; a later internal lowering update is recorded separately by its
     own source-hash provenance without mutating this historical metadata). A scratch malformed
     `asyncSha256` and a scratch well-formed wrong `asyncSha256` each fail the detector with exit 1
     under the same detector before the tracked document is checked. Provenance prose/tables carry host/date/kernel/CPU and per-arm load
     snapshots parsing as three comma-separated positive decimals (or `n/a` only when `/proc/loadavg`
     unavailability is stated).
  3. **A255.2 async record.** The six exact `### A255.1`–`### A255.6` headings occur once each in
     order. The async row table carries all 12 recorded main/repeat base/head rows for the primary
     `1x1000` workers-2 shape, `8x125` workers-2 shape and workers-1 `1x1000` control with pinned
     clean-run total-Ir/memory/allocator values, commit labels, UTC dates and load triples; the
     main/repeat primary per-symbol tables and the eight-column other-shape call-count table cover
     all eight memory/refcount/GC symbols on both sides with pinned calls/self/inclusive Ir; the
     residual table pins all 12 rows of `lean_st_ref_swap`/`lean_st_ref_get`/`lean_mark_mt`
     values; inclusive callgraph/allocation-site evidence names the `amEcho` state/continuation/
     helper callers (`amEcho_step`/`__stateStep_s`) into `lean_alloc_small_object_core`/
     `lean_alloc_object`, records the 2000→0 state-constructor arc reduction with remaining
     3001/3008 selected `lean_alloc_object` arcs, separates object-count reduction from allocator
     effects (no allocator tuning; fewer objects), and records the unowned
     `lean_mark_mt`/`lean_st_ref_swap`/`lean_st_ref_get` residuals.
  4. **A255.3 guarded awaitOp record.** The driver description names `waitLoop`, `awaitOp`,
     `Task.Async.ofIO (pure 1)`, `1000`, the readiness/stdin handshake and `awaitop|value=1000`,
     and carries the exact base/head awaitOp invocation lines. The metric table pins clean main
     total Ir (base 20415528, head 17419715) and `Std_Mutex_atomically`
     total/selected/self/inclusive/matching-block counts (base selected 1000, head 0); the symbol
     table pins calls/self/inclusive Ir for all ten recorded symbols (including base
     `lean_alloc_small_object_core` inclusive Ir 531609 main / 529664 repeat, head 438833); the
     prose pins the repeat base total Ir 20413583 and repeat small inclusive Ir 529664 with the
     recorded main comparison; the selected-caller passage records mutex 1000→0,
     `lean_alloc_closure` 6000→4000 (with 4995/3996 caller breakdown), and
     `lean_alloc_object`/`lean_alloc_small_object_core` selected 0→0; the per-await table pins all
     twelve fields; the provenance/load table pins all four clean-run main/repeat base/head dates
     and load triples.
  5. **A255.4 paired record.** The paired table header requires the explicit
     `cycle|order|base rps|head rps|head/base ratio (head rps / base rps, dimensionless)` columns,
     at least six contiguous cycles 1..N alternating `base head`/`head base` starting `base head`
     with both orders, the six pinned clean-run rps/ratio rows, and each recorded ratio equals that
     cycle's `head rps`/`base rps` within 0.0001. Prose states that `head/base` is the dimensionless
     multiplier computed from the same cycle's two recorded rps rows as `head rps / base rps`.
     Per-cycle load snapshots exist for base/head before/after and match the recorded clean-run
     positive triples. Prose median/range matches the table (ratio median 0.9453, range
     0.7469–1.0989), records the load/noise context and the explicit decision
     `inconclusive; no throughput claim`, and states no timing threshold.
  6. **A255.5 decision, residual, limits, no-threshold.** The section carries an explicit
     `**Decision:** keep` rationale, residuals naming unowned `lean_mark_mt`/`lean_st_ref_swap`/
     `lean_st_ref_get` and the `Item.ofAction` wrapper/`Item` record in unowned `Conn.deliverOn`,
     limits naming shared host/load, local loopback only, client-phase vs whole-process callgrind
     scope, clean-built versus warmed builds (clean, clean-built, warm, not warmed), external
     scratch not committed under `bench/results/`, and no throughput claim when noisy, plus the
     explicit statement that no timing threshold or guaranteed speedup ratio is asserted.
  7. **A255.6 invocations and raw files.** The section lists the 17 exact MEASURE invocation lines
     actually run (nine main commands to `/tmp/a255-measure`, eight repeat commands to
     `/tmp/a255-measure-rep`), the base archive creation/preflight block (`rm -rf /tmp/a255-base`,
     `mkdir -p /tmp/a255-base`, `git archive c4373a601aeeeda8db413209c01520cfdc202e79 | tar -x -C
     /tmp/a255-base`, `sha256sum /tmp/a255-base/LeanIn/Async.lean` with recorded preflight hash
     `b56ea2721ee7215dc75a3172b833f585b54b35708e068d6641c0cd62f70798ca`, `base_extract_rc=0`, and
     no `.lake` before the clean build), the clean build block (`nix develop -c lake build
     defuncEcho controls`, `rm -rf .lake`, `nix develop -c lake build`) with base 149 jobs/head 70
     jobs and both exit 0, clean-not-warmed provenance with earlier warm scratch not used, all 31
     raw external scratch file names (including the four clean-build/run logs, records, paired
     records, and async/awaitop `.cg`/`.annotate.txt`/`.self.annotate.txt` for base/head in both
     directories), and states the raw files were not committed under `bench/results/`.
  8. **No timing assertion.** The detector is pure file-text/no-build: it compares deterministic
     identities, recorded integer/decimal values, ratio/median/range arithmetic and exact strings
     only; no live clock value, throughput/latency threshold, timing inequality, network, LLM, or
     build/run participates.
- **Absence observation helper.** `EA1 --observe <docs/PERFORMANCE.md>` runs the same file-text
  detector in non-asserting observation mode to report absence counts (`a255ExactHeadingCount`,
  `a255SubsectionCount`, base-commit/title/contract/metadata/marker mention counts, top-level
  headings after §17, and equivalent-exposure line count) alongside the detector-validity control
  (§15/§16/§17 headings, §17.1–§17.5 subsections after the §17 heading, 17 numbered headings in
  numeric order, `section18HeadingCount`/`section18SubsectionCount`,
  `section19HeadingCount`/`section19SubsectionCount`, `section20HeadingCount`,
  `section21HeadingCount` and `section22HeadingCount`; base `c4373a6` has 17 numbered headings,
  §15–§17, no §18, no §19, no §20, no A255, no A294 §21 and no W291 §22). The merged final tree has
  22 numbered headings including D254 §18, L256 §19 and C275 §20 before A255, the exact A294 §21
  heading after A255 and the exact W291 §22 heading after §21, while the base
  observation validity control remains green on the 17-numbered base file. It exits 0 when the
  detector-validity control holds and 2 when it fails; it does not assert the A255 record.
- **Why.** The tracked A255 record must bind its measured provenance, source bytes, async/awaitOp
  callgrind values, paired ratio arithmetic and no-threshold disposition to the final tree, and fail
  if the record drifts from the measured values or the owned implementation hashes.

### EA1 parser and records

The inline detector emits one passing summary line:

```text
echo-allocation-contract: EA1 ok: numberedSections=22/22 heading=A255 metadata=12/12 subsections=6/6 asyncRows=12/12 asyncSymbolTables=3/3 awaitMetrics=6/6 awaitSymbols=10/10 perAwait=12/12 pairedCycles=6/6 pairedLoads=6/6 residualRows=12/12 commands=17/17 rawFiles=31/31
```

A failing `Then` exits 1 naming the first failing record check and listing the remaining failed
checks/observed-vs-expected values; missing docs/source files, unreadable inputs or a failed
observation detector-validity control exit 2.

## `### EA2` — deterministic allocator-arc guard on compiled raw-effect `amEcho`

- **Actor.** The compiled public `defuncEcho async` server process started on local loopback and the
  existing loopback echo client `bench/echo-client.py` driving one connection through it, with
  Valgrind callgrind client-phase instrumentation around the fixed session.
- **External boundary.** The compiled public executable's observable outputs: the bytes echoed back
  to the loopback client, and the callgraph/call-arc annotation emitted for the fixed client-phase
  window of `valgrind --tool=callgrind --instr-atstart=no --callgrind-out-file=<scratch>/ea2.cg
  .lake/build/bin/defuncEcho <port> async --workers 2`, annotated with
  `callgrind_annotate --inclusive=yes --tree=both --threshold=100 --auto=no`.
- **Given.** The built `.lake/build/bin/defuncEcho` executable, a free loopback port selected on
  `127.0.0.1`, and a scratch directory. No probe connection is opened to detect readiness: the
  fixture waits for the listening socket's entry in `/proc/net/tcp` at `0100007F:<port-hex>` in state
  `0A`.
- **When.** Instrumentation is toggled on with `callgrind_control -i on`, the client performs one
  connection of 1,000 rounds of 1,024-byte patterned payloads (each round sends the fixed pattern and
  requires the echo to equal it byte-for-byte), instrumentation is toggled off with
  `callgrind_control -i off`, and the server is terminated so the dump is written.
- **Then.**
  1. The client exits zero, emits one `client|rounds=1000|elapsedUs=...|rps=...` summary whose
     `rounds` field equals `1 * 1000 = 1000`, and writes no error to stderr; every echoed payload was
     byte-equal to the sent payload. The server stayed alive until the fixture tore it down.
  2. In the parsed callgraph, the number of call arcs into `lean_alloc_small_object_core` whose caller
     symbol is in the selected subset is exactly zero. The selected subset is every caller symbol
     naming the compiled `amEcho` generated state-step/continuation/helper path: the symbol contains
     `amEcho` and either `amEcho_step` or `__stateStep_s`, excluding the connection-entry wrapper
     whose symbol contains `serveConnection`.
  3. **Same-run affirmative control (parser reach).** The same parser on the same annotation finds a
     nonzero total of incoming call arcs into `lean_alloc_small_object_core`, including the
     connection-entry wrapper's setup arcs, so a zero in (2) cannot come from an annotation or parser
     that never saw the allocator block. The entry-wrapper arc is intentionally excluded from the
     selected subset but remains in the parser's reach.
  4. **Same-run affirmative control (positive selected caller).** The same detector on the same
     annotation finds a nonzero arc count from the selected `amEcho` caller subset into
     `lean_alloc_object` (continuation closures and the request-array object remain), showing the
     caller filter matches real generated `amEcho` symbols.
  5. **Detector self-control.** The fixture copies the annotation into scratch and injects one
     synthetic caller line naming an `amEcho_step...lam` caller into the
     `lean_alloc_small_object_core` block; the same detector must report the selected subset count as
     the original count plus one, and the block total as the original total plus one, proving the
     negative predicate rejects a positive event. The mutated copy is scratch-only and never
     tracked.
  6. **No timing assertion.** No wall-clock, latency, throughput or rps threshold is asserted; the
     client's timing summary is printed as `ea2|MEASURE|...` text only.
- **Why.** Every per-round suspension transition of the compiled raw-effect `amEcho` machine must
  avoid the transient state-constructor `lean_alloc_small_object_core` arcs while preserving the
  machine's byte-exact echo behavior and the generated continuation and request-array allocations.

### Mock and fake shape

No external service, clock or model is used. The only transport is local loopback between the
compiled `defuncEcho async` process and `bench/echo-client.py` over a fixed 1 connection × 1,000
rounds × 1,024 byte patterned payload; the client forks one worker and requires byte-exact equality
on every round. Callgrind wraps the real compiled public binary. The only fake is the detector
self-control: a scratch copy of the annotation text with one injected caller arc, created and deleted
under the fixture's own scratch directory.

### Parser and records

The inline detector reads the `callgrind_annotate --inclusive=yes --tree=both --threshold=100
--auto=no` text, locates the `* ???:lean_alloc_small_object_core` and `* ???:lean_alloc_object`
blocks by their header lines (with or without a binary path suffix), and sums the caller line counts
immediately preceding each header up to the blank separator. It reports:

```text
alloc_small_total=<N>
alloc_small_selected=<N>
alloc_object_total=<N>
alloc_object_selected=<N>
alloc_small_caller=<caller-symbol>|<count>   (one line per selected caller symbol)
alloc_object_caller=<caller-symbol>|<count>  (one line per selected caller symbol)
```

The fixture prints one non-asserting measurement line before its assertion:

```text
ea2|MEASURE|rounds=<N>|expectedRounds=1000|clientExit=<status>|allocSmallTotal=<N>|allocSmallSelected=<N>|allocObjectTotal=<N>|allocObjectSelected=<N>|mutatedAllocSmallSelected=<N>|client=<client summary or ->
```

A failing `Then` prints the scenario id `EA2`, the observed client and arc counts, and the selected
caller symbol names with their counts for both allocator blocks.

## `### EA3` — deterministic lock-free guarded-await arc guard

- **Actor.** An in-process compiled `async def` loop driver built from the repository's public
  LeanIn API — `async def waitLoop (u : Unit) (push : Item → BaseIO Unit) (n : Nat) (acc : Nat) :
  Nat` with `if n == 0 then return acc`, `let x : Nat := await
  (LeanIn.Async.Machine.awaitOp push (LeanIn.Task.Async.ofIO (pure 1)))`, `let n := n - 1`, `let acc
  := acc + x`, `recurse`; its `main` invokes `waitLoop.run () (fun _ => pure ()) 1000 0` with a
  completion and prints `awaitop|value=<v>` — built in scratch from the tree under test under
  Valgrind callgrind client-phase instrumentation.
- **External boundary.** The compiled driver executable's observable outputs: (1) its stdout lines
  `awaitop|ready` followed after the release by `awaitop|value=1000`, exit status 0, and no
  non-valgrind stderr failure or setup error, and (2) the callgraph/call-arc annotation emitted for
  the fixed invocation `valgrind --tool=callgrind --instr-atstart=no
  --callgrind-out-file=<scratch>/ea3.cg <driver> 1000`, with instrumentation toggled on only after
  the driver prints and flushes `awaitop|ready` and blocks reading one byte from stdin, and before
  the fixture writes the release newline to the FIFO. The dump is written when the driver exits and
  annotated with `callgrind_annotate --inclusive=yes --tree=both --threshold=100 --auto=no`. The
  scenario reads the compiled driver's call arcs, not source text or generated `.lean` dumps.
- **Given.** The tree under test with `lake build controls` available, the scratch driver compiled
  and linked from the tree's `controls.rsp` object exports into the fixture's scratch directory, and
  a scratch FIFO plus scratch output/annotation paths. The driver code lives only in the fixture's
  scratch directory and is never tracked.
- **When.** The fixture waits for the driver's flushed `awaitop|ready` line, runs
  `callgrind_control -i on <pid>`, writes a release newline to the FIFO, waits for the driver to
  exit and write its dump, and annotates the dump with the fixed `callgrind_annotate` invocation.
- **Then.**
  1. **Driver value correctness.** The driver exits 0 and writes exactly `awaitop|ready` and one
     `awaitop|value=1000` line (fixed N=1000, one awaited `pure 1` completion per iteration, no
     failed/early/error output); the fixture observes no non-valgrind stderr failure. A
     readiness/pipe/build/annotation/watchdog failure is a setup error (exit 2), never an assertion.
  2. **Zero selected guarded-await arcs into `Std_Mutex_atomically`.** In the parsed client-phase
     annotation, the number of call arcs into any `Std_Mutex_atomically` symbol (block/function name
     contains `Std_Mutex_atomically`, including the inlined
     `...Std_Mutex_atomically___at___00LeanIn_Async_Machine_awaitOp...___redArg` shape) whose caller
     symbol contains `LeanIn_Async_Machine_awaitOp` is exactly zero. At head the
     `Std_Mutex_atomically` block may be absent entirely; absence counts as zero selected and zero
     total arcs and is not a setup error.
  3. **Same-run affirmative control (positive selected caller).** The same detector on the same
     annotation finds nonzero call arcs into `lean_alloc_closure` whose caller symbol contains
     `LeanIn_Async_Machine_awaitOp`, proving the selected caller filter matches real generated
     await symbols even when the mutex block is absent. A missing `lean_alloc_closure` block or a
     zero selected count is a failed validity control (a setup error, exit 2), not this scenario's
     own `Then`.
  4. **Same-run affirmative control (parser reach).** The same parser on the same annotation finds
     nonzero total incoming call arcs into `lean_alloc_object` and nonzero total incoming caller
     arcs into `lean_alloc_small_object_core`, so the zero in (2) cannot come from an annotation or
     parser that never saw allocator blocks. No nonzero total is required on `Std_Mutex_atomically`,
     because absence there is the expected head outcome.
  5. **Detector self-control (mutated annotation).** The fixture copies the annotation into scratch
     and injects one synthetic selected arc — a caller symbol containing
     `LeanIn_Async_Machine_awaitOp` into a `Std_Mutex_atomically` block, adding the block header and
     caller line when the annotation lacks the block and adding one caller line to the existing
     block when present. The same detector must report selected and total `Std_Mutex_atomically`
     counts as original + 1, proving the zero-arc predicate rejects a positive event in both
     block-present and block-absent shapes. The mutated copy is scratch-only and never tracked.
  6. **No timing assertion.** No wall-clock, latency or throughput threshold is asserted;
     `np_atomic_u64_fetch_add_relaxed`, `np_atomic_u64_new`, `lean_alloc_object`,
     `lean_alloc_small_object_core`, `mi_malloc`, `mi_free`, `pthread_mutex_lock`,
     `lean_io_basemutex_new` and the mutex/allocator summaries are printed as non-asserting
     `ea3|MEASURE|...` text only; the fetch-add count is not asserted nonzero.
- **Why.** The LeanIn guarded `Machine.Awaitable` await must avoid per-await lock delivery state on
  the compiled `Machine.awaitOp` path while preserving the driver's awaited-value behavior and the
  remaining allocation path.

### EA3 mock and fake shape

No external service, network, live clock or model is used. The awaited computation is the
synchronous `Task.Async.ofIO (pure 1)` completed in-process on the calling thread with deterministic
fixed iteration count N=1000; the only transport is the driver/fixture readiness FIFO on
stdin/stdout (no socket or non-loopback peer). Callgrind wraps the real compiled driver. The only
fake is the detector self-control: a scratch copy of the annotation text with one injected
caller/block arc, created and deleted under the fixture's own scratch directory.

### EA3 parser and records

The inline detector reads the `callgrind_annotate --inclusive=yes --tree=both --threshold=100
--auto=no` text, collects every block whose header symbol contains `Std_Mutex_atomically` (treating
absence as zero) and every block whose header symbol is exactly `lean_alloc_closure`, and the caller
lines immediately preceding each header up to the blank separator, sums call arcs into
`lean_alloc_closure`, `lean_alloc_object` and `lean_alloc_small_object_core`, and classifies selected
callers whose symbol contains `LeanIn_Async_Machine_awaitOp`. An absent `lean_alloc_closure` block is
a setup error (exit 2). It reports:

```text
mutex_total=<N>
mutex_selected=<N>
alloc_object_total=<N>
alloc_object_selected=<N>
alloc_small_total=<N>
alloc_closure_total=<N>
alloc_closure_selected=<N>
mutex_block=<block-symbol>                          (one line per Std_Mutex_atomically block)
mutex_selected_caller=<caller-symbol>|<count>       (one line per selected mutex caller)
alloc_closure_selected_caller=<caller-symbol>|<count> (one line per selected closure caller)
alloc_object_selected_caller=<caller-symbol>|<count>  (one line per selected object caller)
```

It prints one non-asserting measurement line before its controls:

```text
ea3|MEASURE|driverExit=<status>|value=<v>|mutexTotal=<N>|mutexSelected=<N>|allocObjectTotal=<N>|allocObjectSelected=<N>|allocClosureTotal=<N>|allocClosureSelected=<N>|allocSmallTotal=<N>|mutatedMutexTotal=<N>|mutatedMutexSelected=<N>|fetchAddRelaxed=<N>|atomicNew=<N>|miMalloc=<N>|miFree=<N>|pthreadMutexLock=<N>|baseMutexNew=<N>
ea3|MEASURE|mutexBlocks=<blocks or none>|mutexSelectedCallers=<callers or none>
ea3|MEASURE|allocClosureSelectedCallers=<callers or none>
ea3|MEASURE|allocObjectSelectedCallers=<callers or none>
```

A failing `Then` prints the scenario id `EA3`, the driver exit/value state, the mutex block and
selected caller symbol names with their counts, and the allocator, closure and selected caller names.

## MEASURE mode (non-asserting raw records)

`nix develop -c bash tests/echo-allocation-contract.sh MEASURE ...` is a non-asserting raw-record
mode for the A255 measurement record. It prints only `ea255|measure|...` and `ea255|pair|...` raw
records and never replaces `EA1`, `EA2`, or `EA3`; it asserts no timing, throughput, instruction or
allocation threshold or inequality, contains no `--fail-if`, and never writes `docs/PERFORMANCE.md`,
`bench/results/`, or any tracked file. `lake build` only updates the tree's ignored `.lake` directory.
`MEASURE --help` prints the usage and exits 0.

### Options

- `--workload async|awaitOp|paired` (required).
- `--side base|head` (required for the single-side `async` and `awaitOp` workloads; rejected for
  `paired`).
- `--tree <repo-root>` (defaults to this repository).
- `--base-tree <repo-root>` (`paired` only).
- `--out <dir>` (required; must be outside the repository and the measurement trees; a path inside
  them is a setup error exit 2).
- `--commit <sha>` (identity for a base/isolated tree without `.git`; required for such a tree,
  optional otherwise).
- `--conns <n>` (default 1), `--rounds <n>` (default 1000), `--payload <bytes>` (default 1024),
  `--workers <n>` (default 2), `--iterations <n>` (default 1000), `--cycles <n>` (default 6); each
  must be a positive integer.
- Missing/unknown selectors, unknown options, malformed or non-positive numeric values, and invalid
  workloads or sides are setup errors (exit 2).

### Shared raw record fields

Each single-side run writes to stdout and appends to `<out>/records.txt`:
`ea255|measure|workload=<...>|side=<...>|tree=<abs>|commit=<...>|dirty=<0|1|n/a>`, four
`sourceSha256=<path>:<64hex>` fields in fixed order (`LeanIn/Async.lean`,
`LeanIn/Async/Machine.lean`, `LeanIn/Task/Basic.lean`, `LeanIn/Exe/DefuncEcho.lean`, with `n/a`
when a file is absent), `date=<UTC timestamp>`, `host=<...>`, `kernel=<...>`, `cpu=<...>`,
`cpus=<...>`, `loadBefore=<1,5,15>`, `loadAfter=<1,5,15>`, the exact `command=...` and flags, and
raw outcome fields. Missing host metadata is `n/a`. `dirty` is `1`/`0` for a git tree and `n/a`
for an isolated tree without `.git`. Raw `.cg`, `.annotate.txt`, `.self.annotate.txt` and
`records.txt` files stay under `--out` as external scratch, never in the repository. Transient
build/driver/FIFO/log files live under a `mktemp -d` scratch directory removed on exit. All builds,
clients, callgrind control/annotation, detectors and waits use bounded watchdogs; a watchdog expiry
or setup/build/client/server/annotation/detector failure is a setup error (exit 2). A completed
record exits 0 regardless of noisy throughput or allocation counts.

### `--workload async`

Builds `defuncEcho` in `--tree` (bounded `lake build defuncEcho`), selects an ephemeral free
loopback port on `127.0.0.1`, starts `valgrind --tool=callgrind --instr-atstart=no
--callgrind-out-file=<out>/async-<side>.cg <tree>/.lake/build/bin/defuncEcho <port> async --workers
<workers>`, waits for the listening socket in `/proc/net/tcp` (`0100007F:<port-hex>`, state `0A`,
no probe connection), toggles instrumentation on with `callgrind_control -i on <pid>`, runs
`python3 <tree>/bench/echo-client.py 127.0.0.1 <port> <conns> <rounds> <payload>` (the client's
`client|rounds=...|elapsedUs=...|rps=...` line is raw non-asserting data; a client failure or early
server exit is setup error exit 2), toggles instrumentation off, tears the server down and writes
the dump, then annotates it twice under `<out>/`: the fixed `callgrind_annotate --inclusive=yes
--tree=both --threshold=100 --auto=no` form to `async-<side>.annotate.txt` (inclusive Ir and call
arcs) and the companion `callgrind_annotate --tree=both --threshold=100 --auto=no` form to
`async-<side>.self.annotate.txt` (self Ir from the same dump).

The detector reuses the existing block/caller parsing form and emits `ea255|measure|...` lines for:
`PROGRAM TOTALS` Ir (`programTotalsIr`); self Ir, inclusive Ir and incoming call count for each of
`lean_dec_ref_cold`, `lean_mark_mt`, `mi_free`, `lean_alloc_small_object_core`, `lean_free_object`,
`lean_dec_ref_known`, `mi_malloc`, `lean_alloc_object`, `lean_st_ref_swap` and `lean_st_ref_get`
(`symbol=<name>|selfIr=...|inclusiveIr=...|calls=...`); `allocSmallTotal`/`allocSmallSelected` and
`allocObjectTotal`/`allocObjectSelected` with caller counts; per-round forms
`allocSmallTotalPerRound`, `allocSmallSelectedPerRound`, `allocObjectTotalPerRound`,
`allocObjectSelectedPerRound` over `conns * rounds`; selected `amEcho` caller arcs
(`amEcho_step`/`__stateStep_s`, excluding `serveConnection`) and connection-entry wrapper arcs
(`serveConnection`) into `lean_alloc_small_object_core` and `lean_alloc_object`; and raw caller
arc summaries (`target=<symbol>|callerArc=<caller>|<count>`).

### `--workload awaitOp`

Builds `controls` in `--tree` and compiles the same scratch in-process `async def waitLoop` driver
used by `EA3` (with the `--iterations` count substituted into the loop; driver source only in
scratch, never tracked), linking from the tree's `controls.rsp` and `lake env lean`/`leanc` exports.
It runs the driver with fixed `N=--iterations` awaits of `Machine.awaitOp` over synchronous
`Task.Async.ofIO (pure 1)` under `valgrind --tool=callgrind --instr-atstart=no
--callgrind-out-file=<out>/awaitop-<side>.cg`, using the same readiness-FIFO handshake as `EA3`
(`awaitop|ready`, `callgrind_control -i on`, release newline), annotates the dump to
`awaitop-<side>.annotate.txt` and `awaitop-<side>.self.annotate.txt`, and treats a driver failure
(wrong exit status, missing `awaitop|ready`/`awaitop|value=<N>` line, non-valgrind stderr) as a setup
error exit 2. Records include `programTotalsIr`, self/inclusive Ir and call counts for
`np_atomic_u64_fetch_add_relaxed`, `np_atomic_u64_new`, `lean_alloc_closure`, `lean_alloc_object`,
`lean_alloc_small_object_core`, `mi_malloc`, `mi_free`, `lean_dec_ref_cold`, `pthread_mutex_lock`
and `lean_io_basemutex_new`, `Std_Mutex_atomically` total/selected calls and blocks, selected
`LeanIn_Async_Machine_awaitOp` caller arcs into `Std_Mutex_atomically`, `lean_alloc_closure`,
`lean_alloc_object` and `lean_alloc_small_object_core`, per-await calls/objects, and the driver
`driverExit`/`driverValue`/`expectedValue` fields. Absent allocation/mutex blocks report zero counts;
no threshold is asserted.

### `--workload paired`

Builds `defuncEcho` once in `--base-tree` and once in the head `--tree` (binaries remain in each
tree's ignored `.lake` directory; no tracked file changes). For `cycle` 1..`--cycles`, odd cycles run
in `base head` order and even cycles in `head base` order. Each side picks a fresh ephemeral loopback
port, starts `<tree>/.lake/build/bin/defuncEcho <port> async --workers <workers>` (no callgrind),
records its load snapshot before/after, runs `python3 <tree>/bench/echo-client.py 127.0.0.1 <port>
<conns> <rounds> <payload>`, reads its own cycle's `rps`, tears the server down, and computes
`ratio = headRps / baseRps` to 4 decimals from that cycle's two values with per-cycle state reset
every cycle (never carrying a prior-cycle value). Each cycle appends and prints one line to
`<out>/paired.records.txt`:

```text
ea255|pair|cycle=<n>|order=<base head|head base>|baseRps=<...>|headRps=<...>|ratio=<...>|baseLoadBefore=<...>|baseLoadAfter=<...>|headLoadBefore=<...>|headLoadAfter=<...>
```

The file also carries base/head `ea255|measure|...` provenance lines (host/kernel/cpu/cpus, date,
commits, dirty indicators, the four `sourceSha256` fields per tree in fixed order, overall load
snapshots, exact command and flags) and an `ea255|pair|summary|...` line with cycles, base/head rps
median and range, ratio median and range, host metadata and command. A server/client/watchdog or
setup failure exits 2; noisy rps never fails cycle completion and no throughput threshold is
asserted.
