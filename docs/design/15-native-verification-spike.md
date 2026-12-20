# 15 — Native verification spike: Sealean as a C-source proof route (#273)

## 1. Status, pins, method, limits

**Status.** This is a time-boxed, scratch-only research spike for issue #273 under the verified-native-core roadmap
(#263). It evaluates whether Sealean, at the pinned public revision below, is a usable C-source proof route for the
native C cores, attempts one minimal sequential slice translation and kernel-checked contract, and records a
go/no-go recommendation. It is **docs-only**: no production, runtime, C, Lean model, test or benchmark change is
made, no LeanIn-to-Sealean refactor is performed, no LeanIn Lean/C/test toolchain is changed, and **no toolchain
commitment** is made. All prototype and probe artifacts live in an external scratch work directory outside the
repository and are **not committed**. This report is a research record, not a runnable setup recipe; its command
transcripts are historical observations from that uncommitted scratch tree. The result affects only this decision
record and the status
cross-references in [`docs/design/13-runtime-contract.md`](13-runtime-contract.md),
[`docs/proof-strategy.md`](../proof-strategy.md) and [`docs/decisions.md`](../decisions.md) (D38 follow-up).

**Package note (2026-12-20).** The `c/sync_core.c` studied below now lives at `leanin-core/c/sync_core.c`; the runtime seam and abstract contract are in `leanin-core/`, the concrete models and C trace harnesses are in `leanin-core-proofs/`, and the #263/#278 formal route targets `leanin-core-proofs`. The historical observations and pins below are unchanged.

**Pins.**

- LeanIn worktree base: `8e91ef711646867d9caa0e7604570e57f973c553` (`wi/s273`), with the C cores
  `c/sync_core.c`, `c/lane_handoff_common.c`, `c/lane_handoff_spsc.c`, `c/lane_handoff_mpsc.c`,
  `c/pinned_cell.c` and `c/netuv.c`.
- Sealean public clone: a pinned external Sealean clone at HEAD `9d819f10411d02c2c7890bd1e1f6517597b5310e`; its
  tracked files were not edited.
- Lean toolchain: `lean-toolchain` is `leanprover/lean4:v4.35.0`; the recorded Lean version report is
  `Lean (version 4.35.0, x86_64-unknown-linux-gnu, commit eb6cafb7290e8bd5f2937522d8d804f58f02bafc, Release)`.
- `lake` used: the `lake` on `PATH` (`/nix/store/xcjsvv8l1rhid9axzlxlc786bzja7phl-lake/bin/lake`). The
  `~/.elan/bin/lake` path does not exist on this host, so all recorded commands use `lake` directly.
- Scratch work directory: external and uncommitted, containing `Probe.lean`, `SyncRingSlice.lean`, `sync_ring.c`,
  `probes/*.c`, preprocessed `sync_core.i`/`lane_handoff_common.i` and command logs.

**Method.** Sealean's frontend (`Sealean.C.Frontend.Parser.parseUnit` then
`Sealean.C.Frontend.Translate.translateUnit`) was driven by a scratch `Probe.lean` over the real LeanIn C core files,
their preprocessed forms, and small one-construct units taken from the cores. A scratch
`SyncRingSlice.lean` read the slice `sync_ring.c` at elaboration time, parsed and translated it through the same
frontend, emitted the resulting `Program` as a reducible definition, proved `checkProgram` by the kernel, and proved
a source-level contract over `initState`, `SStep`, `SRunN` and `SHaltsTo`.

**Limits.** The evidence is observed at the pinned revisions and commands recorded in section 8. It establishes what
this frontend accepts or refuses and that one tiny sequential translated term satisfies a returning/fault-freedom
contract with the listed axioms. It does **not** establish that parsing/translation preserves C meaning (the
frontend and reader are trusted, not proved), does not connect the emitted `Program` to compiled machine code or a C
compiler/ABI, does not model globals, struct layout, pointer depth beyond one, pthread/C11 concurrency or weak
memory, Lean FFI/GC/refcount/external classes, or libuv/OS calls, and does not prove anything about the real channel,
semaphore, lane-handoff or pinned-cell state machines. The prototype translates only the sequential ring-index
arithmetic, not a channel or memory operation. Any future C-source proof route still owes the C-text-to-term,
compiler/ABI/hardware, and concurrency assumptions recorded as gaps below.

## 2. Observed evidence

**Evidence presentation.** All commands below are historical observations from an uncommitted external scratch tree.
The scratch inputs (`Probe.lean`, `SyncRingSlice.lean`, `sync_ring.c`, `probes/*.c`, preprocessed files and logs)
were not committed; this report is a research record, not a runnable setup recipe.

### 2.1 Sealean build and axiom check

The clone's `.lake` already contained a partial build from an earlier interrupted attempt; the completed historical
run was:

```text
Historical command observation (scratch inputs uncommitted; not a runnable recipe)
cd /tmp/sealean-spike
lake build
bash tests/checks/axioms.sh
```

Observed:

- The historical build run exited 0 and printed `Build completed successfully (128 jobs).`
- The historical axiom-check script run exited 0. It compiled the `Sealean/Checks.lean` module, produced 710
  `depends on axioms:` lines, and listed only `propext`, `Classical.choice` and `Quot.sound`; `sorryAx` was
  absent (0 matches). The script's own allowed-axiom and no-`sorryAx` checks passed.

### 2.2 Real C core probes

`Probe.lean` reads the input path, calls `parseUnit path src`, then `translateUnit`, and prints the structured
error fields (`kind`, `construct`, `file`, `line`, `col`, and `detail` for `TranslateError`) or
`OK functions=<n> checkProgram=<bool>` plus each function's name, return type and parameter types. Its historical
invocation was:

```text
Historical command observation (scratch inputs uncommitted; not a runnable recipe)
cd /tmp/sealean-spike
lake env lean --run /tmp/sealean-spike-work/Probe.lean <input-path>
```

The `file` field of each error is the exact input path passed to `Probe.lean`; it is elided to `<input>` in the
transcriptions below, while every other field is verbatim.

Raw source attempts (each exited 1):

```text
c/sync_core.c           ParseError kind=Sealean.C.Frontend.Lexer.ParseErrorKind.lexical construct=#include file=<input> line=1 col=1
c/lane_handoff_common.c ParseError kind=Sealean.C.Frontend.Lexer.ParseErrorKind.lexical construct=#include file=<input> line=1 col=1
c/lane_handoff_spsc.c   ParseError kind=Sealean.C.Frontend.Lexer.ParseErrorKind.lexical construct=#include file=<input> line=1 col=1
c/lane_handoff_mpsc.c   ParseError kind=Sealean.C.Frontend.Lexer.ParseErrorKind.lexical construct=#include file=<input> line=1 col=1
c/pinned_cell.c         ParseError kind=Sealean.C.Frontend.Lexer.ParseErrorKind.lexical construct=#include file=<input> line=1 col=1
c/netuv.c               ParseError kind=Sealean.C.Frontend.Lexer.ParseErrorKind.lexical construct=#define file=<input> line=1 col=1
```

Preprocessing attempt: the Lean 4.35.0 include directory resolved, so the historical preprocessing step ran
successfully on two cores:

```text
Historical command observation (scratch inputs uncommitted; not a runnable recipe)
LP=$(lean --print-prefix)
cc -E -P -I"$LP/include" c/sync_core.c -o /tmp/sealean-spike-work/sync_core.i
cc -E -P -I"$LP/include" c/lane_handoff_common.c -o /tmp/sealean-spike-work/lane_handoff_common.i
```

Both preprocessing runs exited 0; the outputs had 4773 and 4168 lines respectively. Probing those preprocessed files through
`Probe.lean` still hit the lexer/directive boundary (each exited 1):

```text
sync_core.i           ParseError kind=Sealean.C.Frontend.Lexer.ParseErrorKind.lexical construct=#pragma file=<input> line=1 col=1
lane_handoff_common.i ParseError kind=Sealean.C.Frontend.Lexer.ParseErrorKind.lexical construct=#pragma file=<input> line=1 col=1
```

This is a parser/lexer refusal on the preprocessed text, not a setup failure: preprocessing itself succeeded.

### 2.3 Construct probes

Each input in the external scratch `probes/` directory isolates one construct from the real cores and was exercised
by the same recorded `Probe.lean` run. The observed outputs (exit 1 unless shown as `OK`, which exited 0) are:

```text
include-directive.c      ParseError kind=Sealean.C.Frontend.Lexer.ParseErrorKind.lexical construct=#include file=<input> line=1 col=1
file-object.c            TranslateError kind=Sealean.C.Frontend.Translate.TranslateErrorKind.unsupportedConstruct construct=Declaration_base file=<input> line=1 col=12 detail=file-scope object definition
file-object-class.c      ParseError kind=Sealean.C.Frontend.Lexer.ParseErrorKind.unsupportedConstruct construct=unexpected token '*' file=<input> line=1 col=28
file-object-class2.c     TranslateError kind=Sealean.C.Frontend.Translate.TranslateErrorKind.unsupportedConstruct construct=Declaration_base file=<input> line=1 col=28 detail=file-scope object definition
once-global.c            ParseError kind=Sealean.C.Frontend.Lexer.ParseErrorKind.unsupportedConstruct construct=unexpected token 'g_sync_classes_once' file=<input> line=1 col=23
once-global2.c           TranslateError kind=Sealean.C.Frontend.Translate.TranslateErrorKind.unsupportedConstruct construct=Declaration_base file=<input> line=1 col=23 detail=file-scope object definition
atomic-global.c          ParseError kind=Sealean.C.Frontend.Lexer.ParseErrorKind.unsupportedConstruct construct=TSpec_Atomic file=<input> line=1 col=8
atomic-local.c           ParseError kind=Sealean.C.Frontend.Lexer.ParseErrorKind.unsupportedConstruct construct=TSpec_Atomic file=<input> line=1 col=16
alignas-local.c          TranslateError kind=Sealean.C.Frontend.Translate.TranslateErrorKind.unsupportedConstruct construct=AS_expr file=<input> line=1 col=16 detail=alignment specifier
thread-local.c           TranslateError kind=Sealean.C.Frontend.Translate.TranslateErrorKind.unsupportedConstruct construct=SC_Thread_local file=<input> line=1 col=16 detail=a storage class in a block declaration
ptr-depth2.c             TranslateError kind=Sealean.C.Frontend.Translate.TranslateErrorKind.unsupportedConstruct construct=PDecl file=<input> line=1 col=21 detail=pointer depth two or more
struct-def.c             ParseError kind=Sealean.C.Frontend.Lexer.ParseErrorKind.unsupportedConstruct construct=TSpec_Atomic file=<input> line=1 col=3
struct-def-plain.c       TranslateError kind=Sealean.C.Frontend.Translate.TranslateErrorKind.unsupportedConstruct construct=Declaration_base file= line=0 col=0 detail=empty declarator list
struct-ptr-depth2.c      TranslateError kind=Sealean.C.Frontend.Translate.TranslateErrorKind.unsupportedConstruct construct=Declaration_base file= line=0 col=0 detail=empty declarator list
struct-param.c           TranslateError kind=Sealean.C.Frontend.Translate.TranslateErrorKind.unsupportedConstruct construct=Declaration_base file= line=0 col=0 detail=empty declarator list
typedef-struct.c         OK functions=0 checkProgram=true
typedef-struct-use.c     TranslateError kind=Sealean.C.Frontend.Translate.TranslateErrorKind.typeError construct=TSpec_name file=<input> line=1 col=8 detail=opaque typedef sync_waiter_list_t: type specifier TSpec_struct
pthread-type-param.c     ParseError kind=Sealean.C.Frontend.Lexer.ParseErrorKind.unsupportedConstruct construct=identifier_list file=<input> line=1 col=8
pthread-call.c           TranslateError kind=Sealean.C.Frontend.Translate.TranslateErrorKind.typeError construct=inferProgram file=<input> line=1 col=1 detail=call to undefined function pthread_mutex_lock
pthread-once-call.c      TranslateError kind=Sealean.C.Frontend.Translate.TranslateErrorKind.typeError construct=inferProgram file=<input> line=1 col=1 detail=call to undefined function pthread_once
lean-object-param.c      ParseError kind=Sealean.C.Frontend.Lexer.ParseErrorKind.unsupportedConstruct construct=identifier_list file=<input> line=1 col=8
lean-export.c            ParseError kind=Sealean.C.Frontend.Lexer.ParseErrorKind.unsupportedConstruct construct=unexpected token 'lean_object' file=<input> line=1 col=13
lean-inc-call.c          TranslateError kind=Sealean.C.Frontend.Translate.TranslateErrorKind.typeError construct=inferProgram file=<input> line=1 col=1 detail=call to undefined function lean_inc
lean-dec-call.c          TranslateError kind=Sealean.C.Frontend.Translate.TranslateErrorKind.typeError construct=inferProgram file=<input> line=1 col=1 detail=call to undefined function lean_dec
lean-mark-mt.c           TranslateError kind=Sealean.C.Frontend.Translate.TranslateErrorKind.typeError construct=inferProgram file=<input> line=1 col=1 detail=call to undefined function lean_mark_mt
lean-alloc-external-call.c TranslateError kind=Sealean.C.Frontend.Translate.TranslateErrorKind.typeError construct=inferProgram file=<input> line=1 col=1 detail=call to undefined function lean_alloc_external
lean-apply-1-call.c      TranslateError kind=Sealean.C.Frontend.Translate.TranslateErrorKind.typeError construct=inferProgram file=<input> line=1 col=1 detail=call to undefined function lean_apply_1
eventfd-call.c           TranslateError kind=Sealean.C.Frontend.Translate.TranslateErrorKind.typeError construct=inferProgram file=<input> line=1 col=1 detail=call to undefined function eventfd
write-call.c             TranslateError kind=Sealean.C.Frontend.Translate.TranslateErrorKind.typeError construct=inferProgram file=<input> line=1 col=1 detail=library call argument is not assignable to its parameter kind
close-call.c             OK functions=1 checkProgram=true
                         func f ret=Sealean.C.Source.STy.void params=[]
calloc-call.c            OK functions=1 checkProgram=true
                         func f ret=Sealean.C.Source.STy.void params=[]
free-call.c              OK functions=1 checkProgram=true
                         func f ret=Sealean.C.Source.STy.void params=[("o", Sealean.C.Source.STy.ptr (Sealean.C.Source.STy.void))]
uv-type-param.c          ParseError kind=Sealean.C.Frontend.Lexer.ParseErrorKind.unsupportedConstruct construct=identifier_list file=<input> line=1 col=8
uv-spawn-call.c          TranslateError kind=Sealean.C.Frontend.Translate.TranslateErrorKind.typeError construct=inferProgram file=<input> line=1 col=1 detail=call to undefined function uv_spawn
uv-tcp-init-call.c       TranslateError kind=Sealean.C.Frontend.Translate.TranslateErrorKind.typeError construct=inferProgram file=<input> line=1 col=1 detail=call to undefined function uv_tcp_init
```

The fixture manifest entries were corroborated by probing the actual `.c.i` fixtures through the same recorded
`Probe.lean` run (all exited 1):

```text
tests/frontend/refusal/ptr-depth2.c.i      TranslateError kind=Sealean.C.Frontend.Translate.TranslateErrorKind.unsupportedConstruct construct=PDecl file=refusal/ptr-depth2.c line=1 col=21 detail=pointer depth two or more
tests/frontend/refusal/file-object.c.i     TranslateError kind=Sealean.C.Frontend.Translate.TranslateErrorKind.unsupportedConstruct construct=Declaration_base file=refusal/file-object.c line=1 col=5 detail=file-scope object definition
tests/frontend/refusal/struct-type.c.i     TranslateError kind=Sealean.C.Frontend.Translate.TranslateErrorKind.unsupportedConstruct construct=TSpec_struct file=refusal/struct-type.c line=1 col=16 detail=struct tag S is outside the layout registry
tests/frontend/refusal/sc-thread-local.c.i TranslateError kind=Sealean.C.Frontend.Translate.TranslateErrorKind.unsupportedConstruct construct=SC_Thread_local file=refusal/sc-thread-local.c line=1 col=16 detail=a storage class in a block declaration
```

Two details matter for the gap analysis. First, a typedef with a struct definition (`typedef struct sync_waiter_list
{ ... } sync_waiter_list_t;`) is accepted with zero functions, because `translateTypedefs` records an unaccepted
specifier as an opaque typedef (`Sealean/C/Frontend/Translate.lean:1241-1261`); using the typedef later is refused
with `TSpec_name` `opaque typedef sync_waiter_list_t: type specifier TSpec_struct`. Second, `close`, `calloc` and
`free` are accepted as typed library calls because Sealean's `externSigs` carries the frozen external inventory
(`Sealean/C/Source/Typing.lean:368-488`, including `calloc` at line 384, `close` at 385, `free` at 404 and `write`
at 460), but the source semantics gives a transition only to `memcpy`; every other library name returns
`.error .undefinedValue` (`Sealean/C/Source/Exec.lean:141-149`, `:689-696`). `write` is likewise in the signature
table and is refused here only because the probe's argument kinds did not match its signature.

### 2.4 Minimal scratch prototype: `sync_ring_next`

The scratch C slice is:

```c
typedef unsigned long long uint64_t;

uint64_t sync_ring_next(uint64_t index, uint64_t ring_cap) {
  return (index + 1 == ring_cap) ? 0 : index + 1;
}
```

Probing it through the same frontend printed:

```text
OK functions=1 checkProgram=true
  func sync_ring_next ret=Sealean.C.Source.STy.u64 params=[("index", Sealean.C.Source.STy.u64), ("ring_cap", Sealean.C.Source.STy.u64)]
```

The emitted body is `SStmt.ret (some (SExpr.cond (SExpr.cmp .eq ...) (SExpr.num 0 .int) (SExpr.arith .add ...)))`.

The external scratch `SyncRingSlice.lean` reads the external scratch `sync_ring.c` at elaboration time, calls
`parseUnit` and `translateUnit`, throws on any `.error`, and emits the `Program` as a reducible definition
`syncRingProgram` using `Sealean.C.Source.emitProgramExpr` (the same emission shape as
`Sealean/C/Source/Program.lean:1003-1051`). It then proves:

- `syncRingProgram_typed_check : checkProgram syncRingProgram = true` by `decide`;
- `syncRingProgram_lookup : syncRingProgram.lookup "sync_ring_next" = some syncRingFunc` by `decide`, where
  `syncRingFunc` is the extracted function shape (parameters `("index", .u64)` and `("ring_cap", .u64)`, body the
  conditional return);
- `eval_sliceExpr` and `castVal_sliceExpr`: on every input with `1 ≤ ringCap < 2^64`, `0 ≤ index < ringCap`, the
  conditional expression evaluates without fault to `.int (if index + 1 = ringCap then 0 else index + 1)`;
- `slice_step_exists` / `slice_step_eq`: the single step from
  `initState syncRingFunc syncRingProgram [.int index, .int ringCap] m` always returns that value with the unchanged
  heap `m`; and `slice_run_ret` / `slice_run_fault`: no run from that initial state can end in a fault or a
  different return, and the state cannot diverge;
- `sync_ring_next_returning_fault_free`: for all `index ringCap : Int` and `m : Sealean.Mem` with
  `1 ≤ ringCap`, `ringCap < 2^64`, `0 ≤ index`, `index < ringCap`,
  `SHaltsTo (initState syncRingFunc syncRingProgram [.int index, .int ringCap] m)
  (.ret (.int (if index + 1 = ringCap then 0 else index + 1)) m)`, every halting return has that same value and heap
  `m`, no `SHaltsTo ... (.fault fl)` holds for any fault, and `¬ SDiverges` that initial state.

Historical command and exact output:

```text
Historical command observation (scratch inputs uncommitted; not a runnable recipe)
cd /tmp/sealean-spike
lake env lean /tmp/sealean-spike-work/SyncRingSlice.lean
```

```text
exit=0
'S273Spike.syncRingProgram_typed_check' depends on axioms: [propext]
'S273Spike.syncRingProgram_lookup' does not depend on any axioms
'S273Spike.sync_ring_next_returning_fault_free' depends on axioms: [propext, Classical.choice, Quot.sound]
```

No `sorryAx` appears; the theorem's axioms are within the permitted set `{propext, Classical.choice, Quot.sound}`.
This is a source-level contract over the **emitted term**, under the admitted sequential semantics; it is not a
proof about compiled C, the real `sync_chan_push_locked`/`sync_chan_pop_locked` state machine, or any concurrent
behavior. The real wrap expression appears at `c/sync_core.c:289` and `:296`.

### 2.5 Source anchors

LeanIn C cores (the observed refusals above match these anchors):

- `c/sync_core.c:39-46` (`#include <lean/lean.h>`, pthread, stdatomic, stdlib); `:60-65` `sync_waiter_list_t` with
  node pointers; `:67-81` `sync_node` with `_Atomic(uint32_t) state`, `_Atomic(pthread_mutex_t *) owner_lock` and
  `lean_object *` fields; `:85-93` `sync_sem_t` with `pthread_mutex_t`, `_Atomic`, `uint32_t *limbs`; `:95-108`
  `sync_chan_t` with `pthread_mutex_t`, `_Atomic` flags, `lean_object **ring` and waiter lists; `:110-114` static
  `lean_external_class *` globals, `pthread_once_t` and `_Atomic(uint64_t)` global; `:286-299` ring push/pop with
  the `? 0 : ...` wrap.
- `c/lane_handoff_common.c:35-41` includes; `:47-57` `lane_slot`/`lane_slot_table` with `_Atomic(uint64_t)` and
  `lean_object *item`.
- `c/lane_handoff_spsc.c:99-112` `spsc_ring` with `lean_object **slots`, `_Atomic`, `_Alignas(64)` fields;
  `:119-120` static class and `pthread_once_t`; doorbell `eventfd`/`write`/`close` usage appears in the file and
  its header comment (`:1-38`).
- `c/lane_handoff_mpsc.c:23-28` includes; `:31-33` `extern` prototypes for the HCORE slot table; `:35-59` `lane_mpsc`
  with `pthread_mutex_t` and owned `lean_object *` child slots.
- `c/pinned_cell.c:50` `#include <uv.h>`; `:58-61` self-referential `pinned_node`; `:63-91` `pinned_cell_t` with
  `uv_mutex_t lock`, `pinned_node *` heads, `_Atomic(uint64_t)` fields and owner/foreign lists.
- `c/netuv.c:120-132` `_GNU_SOURCE`, `lean.h`, `uv.h`, POSIX/socket/unistd/stdio headers.

Sealean anchors:

- `Sealean/C/Frontend/Parser.lean:1393-1402` (`parseUnit` on preprocessed text);
  `Sealean/C/Frontend/Lexer.lean:36-50` (`ParseError`), `:1-27` directive/preprocessor boundary.
- `Sealean/C/Frontend/Translate.lean:485-504` (`Q_Atomic` refusal and `PDecl` depth-two refusal), `:1334`
  (`Declaration_base` file-scope object refusal), `:1241-1261` (typedef handling records opaque entries),
  `:1350` (`translateUnit` runs `inferProgram` and `checkProgram` before returning).
- `Sealean/C/Source/Exec.lean:139-149` (`externExec` models only `memcpy`, everything else
  `.error .undefinedValue`), `:689-696` (`externCallExec`), `:760` (`bindParams`), `:804-1105` (`SOutcome`,
  `SStep`, `SRunN`, `SHaltsTo`), `:1106` (`initState`).
- `Sealean/C/Source/Typing.lean:368-488` (`externSigs` frozen 85-symbol signature inventory; `libSig` at 473).
- `Sealean/C/Source/Program.lean:1003-1051` (`emitProgramExpr` and the `sourceProgram` emission pattern).
- `docs/planning/c-coverage.md:175-220` (struct/file-scope/pointer-depth/preprocessor subset boundary);
  `docs/c-semantics.md:834-864` (deliberate differences from C/CompCert, including no global environment, no
  foreign ABI, only typed library calls, no code generation) and `:866-875` (the frontend is trusted, the kernel
  checks the term equality, not C-meaning preservation).

### 2.6 Sealean source-route analysis (not independently re-probed in this spike)

A source-reading analysis of the pinned Sealean tree, supplied as gap analysis for this spike rather than obtained
from the `Probe.lean` runs above, records the following for the LeanIn C cores. The counts and slice pointers below
are from that analysis and are to be re-checked if they become load-bearing:

- **Two Sealean C routes.** (a) the whole-unit adapter over the strict admitted subset, and (b) the source-pinned
  slice reader (used for WAL/Pillow/btree) that projects named spans with `pins.tsv`/`source-map.tsv` and an
  elaboration-time Lean reader. The pinned `pins.tsv`/`source-map.tsv` files exist in the clone for
  `c/newuidmap`, `c/pillow`, `c/sqlite-btree` and `c/sqlite`. The source-pinned slice route is the realistic Sealean
  route for LeanIn C; whole-file translation is not close.
- **`c/sync_core.c` blockers:** 4 struct definitions (`TSpec_struct` refused; registry tags only), 4
  file-scope globals, 53 `LEAN_EXPORT`/attributes, pointer depth ≥2 in 5 declarations, 9 `_Atomic` plus 61
  `atomic_*_explicit` operations with no memory-order model, address-of-field, pthread (59) and Lean FFI (238)
  calls outside `libSig`/assignment-form externs, limited operators (`|=` and similar), and dereference/member/
  address forms.
- **`c/netuv.c` blockers:** 8 structs, 13 globals, 68 `**` pointers, 2676 `->`, 929 `uv_` references,
  108 `__atomic_*` builtins, 160 `LEAN_EXPORT`, and libc/socket/fs externs — whole-file translation is not close;
  only pinned single-function slices are plausible.
- **Candidate first slices:** `raw_index` (primary; blocked by `*out`/dereference and the prelude/macros; close to
  the raw-registry speedup) and `sync_sem_cold_dec_locked` (secondary; pure borrow/normalize loop, blocked by the
  `sync_sem_t` struct registry and pointer-field indexing). On this LeanIn base `raw_index` is defined at
  `c/netuv.c:1599`, while the supplied analysis cites `c/netuv.c:2714`; `sync_sem_cold_dec_locked` is at
  `c/sync_core.c:731`. Other candidates named in the analysis were `res_token_index`,
  `sync_list_push_locked`/`sync_list_unlink_locked` and `sync_sem_permits_zero_locked`. Not first slices:
  teardown, `netuv` `raw_drain`/`ctx_free_impl`/`raw_registry`.
- **Reusable gate patterns for later formal-impact work (#274):** source-pin span table/`pins.tsv`/`source-map.tsv`,
  one-line mutation plus kernel check/refute, refusal + affirmative twin manifests, axiom audit rejecting
  `sorryAx`, and same-detector affirmative controls. The Iris-Lean v4.35.0 tag exists but its build is unverified
  here and it is sequentially consistent only; `Std.WP` still has no `IO`/`Task`/`Promise`/`ST`/concurrency
  instance.
- **Decision scope:** a bounded go/no-go with no LeanIn edits and no Sealean commitment.

## 3. Sealean fit map against #263 and #264–#274

| Issue | Sealean fit today | Consequence |
| --- | --- | --- |
| **#263** overall trust boundary/roadmap | Only sequential admitted-subset source semantics; no globals, general struct definitions/layout, depth-two pointers, pthread/C11 atomics/concurrency, Lean FFI/GC/refcount, syscalls/libuv; frontend trusted; no C-source-to-term or compiler/binary correspondence. | No milestone discharged. Roadmap trust boundary is unchanged. |
| **#264** `sync_core` channel concrete Lean model | Useful only for pure scalar/shape helpers in the admitted subset (as the prototype shows); the real channel TU fails at includes/structs/globals/pthread/atomics/FFI/pointer depth and cannot be translated or proved. | Concrete Lean model remains the route; Sealean cannot replace it for the channel. |
| **#265** `sync_core` C trace/differential harness | No concurrent trace semantics, no interleavings, no translation of the core. | Trace/differential harness remains necessary; Sealean offers no concurrent trace evidence. |
| **#266** `sync_core` semaphore/mutex/waiter | Blocked by `pthread_mutex_t`/`pthread_once_t`, `_Atomic`, structs, pointer nodes and Lean object ownership; no translation of the TU. | Blocked by frontend and semantics gaps; unaffected. |
| **#267** lock-free atomic/weak-memory semantics | No C11 atomics (`TSpec_Atomic` parse refusal), no concurrency/interleaving/linearizability or weak-memory model. | Cannot settle or mechanize this route; weak-memory assumption remains trusted/separate. |
| **#268** SPSC arm/doorbell | Blocked by structs, `_Atomic`, `_Alignas`, `pthread_once`, `eventfd`/`write`/`close`, FFI/ownership and lock-free semantics. | No translation/proof path; remains trusted/tested control work. |
| **#269** MPSC/control | Blocked by `pthread_mutex_t`, structs, FFI, slot ownership and atomics; no translation. | No translation/proof path; remains trusted/tested state machine. |
| **#270** pinned-cell | Blocked by `uv_mutex_t`, structs/self-referential nodes, `_Atomic`, linked nodes, `lean_mark_mt`/finalizer/refcount and libuv headers. | No translation/proof path; remains trusted/tested state machine. |
| **#271** Lean runtime ABI/GC/refcount/mark-MT/external-class | Not modelled: no Lean ABI, FFI, GC, refcount, mark-MT, external-class or finalizer semantics; `lean_object`/`LEAN_EXPORT`/`lean_inc`/`lean_dec`/`lean_mark_mt`/`lean_alloc_external`/`lean_apply_1` are refused or undefined calls; the extern table is real signatures plus only `memcpy` in `Exec`. | Requires a separate ABI/GC model; not covered by Sealean today. |
| **#272** event-loop/libuv capability seam | Libuv/uv types and syscalls are not modelled (`#include <uv.h>` refused; `uv_mutex_t` param parse refusal; `uv_spawn`/`uv_tcp_init`/`eventfd` undefined calls); abstract capability seam remains separate. | Backend seam and trusted libuv/OS assumptions remain separate; no Sealean model. |
| **#273** route decision | Observed evidence in this report plus the source-pinned-slice analysis in section 2.6; realistic Sealean shape is pinned single-function slices, starting with `raw_index`/`sync_sem_cold_dec_locked`, not whole-unit translation. | **NO-GO on adopting Sealean-style C semantics as the #273 route now**; bounded go/no-go, no LeanIn edits and no toolchain commitment. |
| **#274** formal-impact map/CI | No assumption, obligation or TCB disposition is changed by this spike; model/contracts/CI are untouched. | No change; any later route must attach its own assumptions/obligations/dispositions without claiming proof. |

**Two route shapes and candidate slices (source-route analysis, section 2.6).** Sealean has two C entry routes:
the whole-unit adapter over the strict admitted subset and the source-pinned slice reader that projects named spans
with `pins.tsv`/`source-map.tsv` and an elaboration-time Lean reader. For LeanIn's C cores, the source-pinned slice
route is the realistic one; whole-file translation of `c/sync_core.c` or `c/netuv.c` is not close (the blocker
counts in section 2.6 are far beyond the admitted subset). Even on that route the candidate slices are pure
sequential helpers: the primary candidate is `raw_index` (`c/netuv.c:1599` on this base; the supplied analysis
cites `:2714`), blocked by `*out`/dereference/prelude macros, and the secondary candidate is
`sync_sem_cold_dec_locked` (`c/sync_core.c:731`), blocked by the `sync_sem_t` struct registry and pointer-field
indexing; other candidates named in the analysis were `res_token_index`,
`sync_list_push_locked`/`sync_list_unlink_locked` and `sync_sem_permits_zero_locked`. Teardown, `netuv`
`raw_drain`/`ctx_free_impl`/`raw_registry` are not first slices.
These are sequential helper slices, not translations of the concurrent state machines, and they do not close the
fit-map gaps below by themselves.

## 4. Explicit gaps for the concurrent cores

| Gap | Observed evidence and source anchors | Consequence for LeanIn's cores |
| --- | --- | --- |
| File-scope globals / static class / once state | `file-object.c`, `file-object-class2.c`, `once-global*.c` refuse `Declaration_base` file-scope object definition; `Translate.lean:1334`; `c/sync_core.c:110-114`; `c/lane_handoff_spsc.c:119-120`; `docs/planning/c-coverage.md:178-182`; no global environment in the source model (`docs/c-semantics.md:847`). | The per-class globals, `pthread_once_t` and atomic sequence counters cannot even be declared. |
| Struct definitions/layout/self-referential nodes/nested aggregates | Struct definitions are refused (observed `Declaration_base` empty-declarator-list for plain struct definitions; opaque typedef for typedef struct; fixture `struct-type.c.i` `TSpec_struct`); `Translate.lean:1241-1261`; anchors `c/sync_core.c:60-108`, `c/lane_handoff_common.c:47-57`, `c/lane_handoff_mpsc.c:35-59`, `c/pinned_cell.c:58-91`; `docs/c-semantics.md:850-851` (layout is a fixed registry, not a layout function). | `sync_chan_t`, `sync_sem_t`, `sync_node`, `lane_slot_table`, `spsc_ring`, `lane_mpsc`, `pinned_node` and `pinned_cell_t` cannot be parsed/translated or laid out; no extensible registry or field access for them. |
| Pointer depth ≥2 / pointer-heavy shapes | `ptr-depth2.c` and fixture `ptr-depth2.c.i` refuse `PDecl` `pointer depth two or more`; `Translate.lean:493-505`; real `lean_object **ring` (`c/sync_core.c:99`) and `lean_object **slots` (`c/lane_handoff_spsc.c:102`); `pinned_node **`/list heads (`c/pinned_cell.c`). | Ring/slot arrays and pointer-to-pointer nodes are outside the admitted type system. |
| pthread mutex/once/condvar/threads and C11 `_Atomic`/`_Alignas`/`_Thread_local`/memory ordering/weak memory | `_Atomic` refused by parser (`TSpec_Atomic`); `_Alignas` refused (`AS_expr` alignment specifier); `_Thread_local` refused (`SC_Thread_local`); pthread types/params refused (`identifier_list` or `Declaration_base`); pthread calls undefined; `c/sync_core.c:85-108`, `c/lane_handoff_spsc.c:99-112`, `c/lane_handoff_mpsc.c:37`, `c/pinned_cell.c:66`; `docs/c-semantics.md:834-856` records the sequential differences and no concurrency model. | No lock, atomic publication, release/acquire ordering, weak-memory, interleaving, linearizability or progress/fairness semantics exists; the concurrent cores are outside the model. |
| Lean FFI / GC / refcount / mark-MT / external-class / finalizer / ABI | `lean_object` params and `LEAN_EXPORT` refused at parse; `lean_inc`/`lean_dec`/`lean_mark_mt`/`lean_alloc_external`/`lean_apply_1` refused as undefined functions; `c/sync_core.c:116-159` and external-class registration/finalizers/foreach; `docs/c-semantics.md:847-849` (no global environment, no foreign ABI/instruction model, library calls typed only). | Lean object ownership, GC safety, multi-threaded marking, external-class registration and finalizer cleanup are not modelled; no ABI/FFI correspondence. |
| Syscalls / libuv / libc calls | `eventfd`, `pthread_mutex_lock`, `pthread_once`, `uv_spawn`, `uv_tcp_init` refuse as undefined functions; `write` is in `externSigs` but argument-kind mismatch refused in the probe; `close`/`calloc`/`free` are accepted as typed library calls because they are in `externSigs`, yet `externExec` (`Exec.lean:141-149`) models only `memcpy` and returns `.error .undefinedValue` for every other library name; `c/netuv.c:120-132`; `c/pinned_cell.c:50`. | No OS, libuv, fd/eventfd, allocation or destruction semantics; a typed library call alone is not a foreign transition. |
| Preprocessor / macros / conditional compilation | Raw cores refuse `#include`/`#define` as lexical directives; the preprocessed files still refuse `#pragma`; `docs/planning/c-coverage.md:218-220` states the boundary; parser consumes preprocessed text only and no preprocessor is modelled or verified. | Header expansion, macros (`SIZE_MAX`, `UINT64_MAX`, `NATIVE_SYNC_TEST`, `LEAN_EXPORT`, `PINNED_CELL_BENCH_ONLY`) and conditional compilation are outside the checked path; preprocessing is trusted external activity. |
| Trusted frontend/adapter; no C-source-to-term or compiler/binary/ABI correspondence | `Translate.lean:1350` returns the term after `inferProgram`/`checkProgram`; `docs/c-semantics.md:866-875` says the frontend is trusted and the kernel checks the term, not C meaning; `docs/c-semantics.md:856` records no code generation. | The prototype's theorem is about the emitted `Program`, not the C text's meaning or compiled code; no binary/ABI/compiler correspondence is proved. |
| Sequential-only source semantics | `SStep`/`SRunN`/`SHaltsTo` (`Exec.lean:804-1105`) step a single `SState`; `initState` binds one call's parameters; no thread, shared memory or scheduling relation; no linearizability/weak-memory/progress/fairness theorem. | Interleavings, data races, mutex ordering, doorbell coalescing and liveness of the concurrent cores cannot be expressed or proved. |
| Library/extern call semantics | `externSigs`/`libSig` (`Typing.lean:368-488`) type 85 frozen symbols plus `memcpy`/`have_sub_uids`/`seprintf`; `externExec` (`Exec.lean:141-149`) has a transition only for `memcpy`. | Calls like `malloc`/`calloc`/`free`/`close`/`write`/`pthread_*`/`uv_*` have no LeanIn-relevant foreign semantics; `memcpy` is the only modelled library call. |

## 5. Options, costs/scope, recommendation

### Option A — Sealean-style C semantics

Good fit only for **pure sequential helpers that stay inside the admitted subset**: scalar integer expressions,
one-level pointers, locals/blocks/control flow, and the `memcpy` library transition. The proof prototype for
`sync_ring_next` shows that a small sequential arithmetic slice can be parsed, translated, checked and proved
returning/fault-free with no `sorryAx` and only allowed axioms.

The realistic Sealean shape for LeanIn C is the source-pinned slice reader (section 2.6), which can attempt
named single-function spans and their pins; the whole-unit adapter is far from the real files. Even the candidate
first slices (`raw_index`, `sync_sem_cold_dec_locked`) are sequential helpers blocked by dereference/
prelude macros or struct-pointer indexing, not channel/state-machine proofs.

It does **not** cover the real concurrent cores: file-scope globals, struct definitions and layout,
pointer depth ≥2, pthread mutex/once/threads, C11 `_Atomic`/`_Alignas`/weak memory, Lean FFI/GC/refcount/mark-MT/
external classes/finalizers, syscalls/libuv, preprocessor/macros, or the C-to-term/compiler correspondence. The
frontend is trusted and tested, not proved. Scaling Sealean to the real cores would be new source semantics
(globals, layout, concurrency/weak memory, foreign ABI, FFI/GC) and new frontend support, not a small extension; it
also does not by itself solve compiler/binary/ABI correspondence. Scope is high and it still leaves the central
concurrent semantics unproved.

### Option B — Another C verifier / C semantics (e.g. Clight-like or a C11/concurrency-aware separation-logic semantics)

This is the preferred direction **if** a real C-source proof route is pursued later. It can bring an existing
concurrency-aware semantics (C11 atomics/weak memory, mutex/interleaving model, separation logic) and a deliberate
compiler/ABI boundary, but it still requires selecting the exact semantics fragment, integrating it with Lean or a
cross-prover boundary, and explicitly modelling the Lean ABI/GC/refcount/mark-MT/external-class boundary and the
OS/libuv seam. It does not make those assumptions disappear; it makes them stated obligations. Scope is medium-high
and is gated by #267, #271, #272 and a separate route decision; it is not a small edit to the current pure model.

### Option C — Verified codegen

Verified codegen avoids proving arbitrary existing C by replacing or regenerating the native core (or a
subset) through a verified compiler/lowering. It has high architectural scope: it conflicts with the current
no-refactor constraint, requires a code generator/lowering and a verified compiler or proof-producing
translation, and still leaves the hardware, OS, libuv and Lean runtime assumptions (though they can be made more
explicit). It is a later architectural alternative, not the #273 default.

### Recommendation

**NO-GO on adopting Sealean-style C semantics as the #273 route now.** Do not commit LeanIn to a Sealean
toolchain or port. Keep the current evidence path: pure Lean concrete models plus C differential/trace conformance
(#264–#270), with the D38 assumptions/obligations still open and no native refinement, ABI, compiler or weak-memory
claim added. For any future actual C-source proof route, prefer **another concurrency/C11-aware C verifier or C
semantics** as the direction, gated on #267 (atomics/weak memory), #271 (Lean ABI/GC/refcount), #272 (event-loop/
libuv seam) and a separate route decision; treat verified codegen as a later alternative. No toolchain commitment
and no production/runtime/C/Lean/test change follows from this spike.

## 6. Trust boundary

The trust boundary is unchanged and remains at least:

- the Lean kernel and the permitted axioms `{propext, Classical.choice, Quot.sound}` (the prototype's theorem
  names only these, with no `sorryAx`);
- the C compiler/ABI/linker/codegen, hardware and weak-memory behavior (no compiler or binary correspondence is
  proved);
- the OS/pthreads/libuv implementation and scheduling/weak-memory behavior (no model or proof here);
- the Lean runtime, GC, reference counting, `lean_mark_mt`, external-class registration, finalizers and the
  Lean/native ABI (unmodelled by Sealean);
- the Sealean reader/parser/translator/frontend and its binding to the pinned source bytes (tested, not proved);
  the kernel checks the emitted term and `checkProgram`, not that parsing/translation preserves C meaning;
- the admitted sequential source semantics itself (LP64, abstract blocks, no globals/foreign ABI, only modeled
  `memcpy` extern transition) and the fact that it does not express interleavings, weak memory, linearizability or
  progress/fairness;
- every D38 trusted-base assumption and all eight refinement obligations remain undischarged; no obligation is
  marked discharged, no TCB row is removed or added to the formal register, and no new runtime route is advertised.

The spike changes none of the 12 trusted-base assumptions, 8 obligations, TCB rows or discharge status recorded in
[`docs/design/13-runtime-contract.md`](13-runtime-contract.md) and [`docs/proof-strategy.md`](../proof-strategy.md).

## 7. Open questions and next steps

1. Which concurrency/C11 semantics fragment would a future C-source proof route target (release/acquire atomics,
   mutex, interleavings, linearizability, weak memory, eventfd/pthread, progress/fairness), and is the proof
   vehicle Lean-native or a Rocq/Iris-style separation logic?
2. How should a Lean ABI/GC/refcount/mark-MT/external-class/finalizer boundary be modelled and proved (e.g. a
   verified shim or a small generated ABI with stated assumptions), and how are external classes and finalizers
   tied to Lean's runtime model?
3. How should `c/netuv.c`/libuv or an own backend be covered — keep the backend as a trusted seam with a small
   explicit interface, or model selected adapter operations — and how is the preprocessor/macro layer handled
   (trusted pinned preprocessing vs verified)?
4. What evidence would justify revisiting Sealean for sequential admitted-subset slices (e.g. a proved frontend/
   reader correspondence, more scalar helpers, explicit extern contracts), and is a separate route decision issue
   needed with its own assumptions/obligations and formal-impact map (#274)?
5. Should verified codegen be evaluated as a later alternative to C-source proof, or is keeping the hand-written C
   core + pure Lean models + differential/trace controls the intended near-term path?
6. What cost/scope gate should attach to #267/#271/#272 before another verifier or concurrency semantics is
   considered, without making an implicit toolchain or runtime commitment now?
7. If a bounded Sealean slice experiment is revisited later, should it use the source-pinned slice route with
   `pins.tsv`/`source-map.tsv` and the formal-impact (#274) gate patterns (one-line mutation plus kernel check/refute,
   refusal + affirmative twin manifests, `sorryAx`-rejecting axiom audit, affirmative same-detector controls),
   starting with `raw_index` or `sync_sem_cold_dec_locked`, and how would its bounded go/no-go be authorized
   separately without a LeanIn or Sealean commitment?

## 8. Evidence log

**Revision and toolchain provenance.** LeanIn base `8e91ef711646867d9caa0e7604570e57f973c553`; Sealean clone at
HEAD `9d819f10411d02c2c7890bd1e1f6517597b5310e` in a pinned external clone (tracked files not edited);
`lean-toolchain` `leanprover/lean4:v4.35.0`; recorded Lean version commit
`eb6cafb7290e8bd5f2937522d8d804f58f02bafc`; `lake` from
`/nix/store/xcjsvv8l1rhid9axzlxlc786bzja7phl-lake/bin/lake` (`~/.elan/bin/lake` absent). The external scratch
build log records that the clone had a partial `.lake` from an interrupted attempt and the build run completed the
remaining build to 128 jobs.

**Historical command observations and observed results.**

| Historical observation | Result |
| --- | --- |
| Sealean build run | exit 0, `Build completed successfully (128 jobs).` |
| Sealean axiom-check script run | exit 0; 710 `depends on axioms:` lines; only `propext`, `Classical.choice`, `Quot.sound`; no `sorryAx` |
| Probe run over six raw cores | exit 1 each; `#include`/`#define` lexical refusals recorded in §2.2 |
| Preprocessor run over two cores | exit 0; 4773 and 4168 lines; subsequent Probe run exit 1 with `#pragma` lexical refusal |
| Probe run over construct probes and four `.c.i` fixtures | exact outputs recorded in §2.3 |
| SyncRingSlice Lean run | exit 0; axioms `[propext]` for `syncRingProgram_typed_check`, none for `syncRingProgram_lookup`, `[propext, Classical.choice, Quot.sound]` for `sync_ring_next_returning_fault_free`; no `sorryAx` |

**Scratch-only provenance.** Files created only in the external, uncommitted scratch work directory: `Probe.lean`,
`SyncRingSlice.lean`, `sync_ring.c`, `probes/*.c`, preprocessed `sync_core.i`/`lane_handoff_common.i`, and
command/output logs (`build.log`, `axioms.out`, `probe-results*.txt`, `slice.out`). No scratch file, prototype
module, log or extracted term was copied into the repository; no repository file outside the four documentation
paths (`docs/decisions.md`, `docs/design/13-runtime-contract.md`, `docs/proof-strategy.md` and this report) was
edited; no test, Lean, C or runtime source was changed; no commit, push, merge or PR was created by this spike.

**Sealean/zigolean occurrence census (base revision).** On base `8e91ef711646867d9caa0e7604570e57f973c553`,
`Sealean|zigolean` appeared in 22 lines across 11 files: `ROADMAP.md:3,44,45,59,61,63`,
`docs/PERFORMANCE.md:2564`, `docs/decisions.md:677,703,739`, `docs/design/12-machine-spec.md:283`,
`docs/design/13-runtime-contract.md:1858`, `docs/design/14-direct-machine-fast-path.md:15,476`,
`docs/primitive-theory.md:236`, `docs/releases/0.22.0.md:31`, `tests/lower-layer-contract.md:533,1443`,
`tests/lower-layer-contract.sh:377,1715,6299` and `bench/results/campaign-d4669d0.md:117`. All occurrences outside
the four documentation files edited by this change are left unchanged; they remain true because this spike adds no
Sealean or zigolean implementation, port, runtime surface or test/toolchain commitment. The D38 follow-up, D38
non-goal wording and contract/proof-strategy status pointers preserve the existing statements and add no new
supported route.
