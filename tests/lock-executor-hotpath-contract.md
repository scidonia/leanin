# Lock/executor hot-path behavior contract

This contract pins the owner-direct and foreign/control fallback behavior of the public executor, scheduler,
task/channel and default-context driver surfaces at the `controls` boundary:

* owner-thread local queue cycles, priority placement, channel round-trips, two-carrier completion and empty
  post-run residue (`LH1`);
* foreign local-queue and shared-route completion waking a parked owner without a lost wake (`LH2`);
* stop/close/admission refusal, typed channel close settlement and post-stop admitted item drain (`LH3`);
* default-context driver lease owner reentrancy and foreign driver serialization (`LH4`);
* shared-route delivery from an off-lane native-loop-idle carrier, from a lane-bound step and after stop
  (`LH5`, focused regression check);
* multi-worker shared-cell dispatch/wake, owner-lane pinned delivery, registered stop-hook drain, stop-hook
  cancel, accepted/refused stop admission and parked channel-close settlement with no residue (`LH6`, focused
  regression check).

The `EVIDENCE` selector additionally pins the committed §19 measurement record, campaign sidecar and
parameterized harness against the documented evidence claims and the historical §1–§17 boundary; it reads
repository files directly and adds no controls mode. The `INJECT-EVIDENCE` selector pins the committed P280
measurement record, the P280 raw callgrind/perf/CPU/paired records, the campaign sidecar, the formal-impact
disposition rows and the required prior-evidence citations against values derived from those raw records; it
also reads repository files directly and adds no controls mode. The `SCOPE` selector pins the protected file
hashes, the unchanged submission-wake count, absence of the removed default-driver hooks, and—when `.git`
metadata is present—the changed-path allowlist against the base commit.

Every scenario acts at the public boundary `lake exe controls --lock-hotpath <case>` and reads one record:

```text
record:lockhotpath|case=<LHn>|<field1>=<value1>|<field2>=<value2>|...
```

The record is printed on stdout after the `controls for the bridge axioms` baseline header. The prefix is
literal; each token after it is `key=value`; keys are unique and in the exact order below; values contain no
`|`, `=`, whitespace or newline. No scenario asserts a timing relation: an external watchdog bounds a hang as a
setup condition (`exit 2`), never as a scenario result.

## Commands

From the repository root through the pinned development shell:

```bash
nix develop -c lake build controls
nix develop -c bash tests/lock-executor-hotpath-contract.sh PARSER
nix develop -c bash tests/lock-executor-hotpath-contract.sh LH1
nix develop -c bash tests/lock-executor-hotpath-contract.sh LH2
nix develop -c bash tests/lock-executor-hotpath-contract.sh LH3
nix develop -c bash tests/lock-executor-hotpath-contract.sh LH4
nix develop -c bash tests/lock-executor-hotpath-contract.sh LH5
nix develop -c bash tests/lock-executor-hotpath-contract.sh LH6
nix develop -c bash tests/lock-executor-hotpath-contract.sh EVIDENCE
nix develop -c bash tests/lock-executor-hotpath-contract.sh INJECT-EVIDENCE
nix develop -c bash tests/lock-executor-hotpath-contract.sh SCOPE
nix develop -c bash tests/lock-executor-hotpath-contract.sh all
```

The shell builds `controls` once with its own build watchdog, runs `PARSER` (and the record-detector
self-test) before the selected case, then invokes `lake exe controls --lock-hotpath <case>` under
`LEANIN_LOCK_HOTPATH_WATCHDOG` (default 300 seconds). `LEANIN_LOCK_HOTPATH_BUILD_WATCHDOG` (default 1800 seconds)
bounds the single build. `EVIDENCE` neither builds nor runs `controls`: it checks the committed measurement
record, campaign sidecar, harness script and `docs/PERFORMANCE.md` §19 directly. `INJECT-EVIDENCE` also
neither builds nor runs `controls`: it checks the committed P280 record, raw callgrind/perf/CPU/paired records,
campaign sidecar and formal-impact rows directly, deriving its expected values from the raw records. `all` runs
`PARSER` and `LH1`–`LH6` only. `SCOPE` also neither builds nor runs `controls`: it hashes and greps source files
and, when `.git` metadata is present at the repository root, queries git against the base commit; without that
metadata it runs the file and symbol checks only.

## Exit status

| status | meaning |
| --- | --- |
| `0` | the selected scenario's Then and all same-run controls hold |
| `1` | the selected scenario's Then fails on its record fields or relations |
| `2` | setup before the Then: build or executable failure, watchdog expiration, unknown selector, absent, repeated or malformed record/field, or a failed record-detector control |

A missing or malformed record is a setup failure (`2`), never an assertion result; a present, well-formed record
whose values or relations contradict the Then is `1`. For `EVIDENCE`, `0` means every evidence assertion holds,
`1` means a relation or content assertion fails, and `2` means a required evidence file is missing or empty, a
required section or shape is absent or malformed, or a harness script lacks a shell shebang or substantive command.
For `INJECT-EVIDENCE`, `0` means every P280 record/raw/sidecar/formal-impact assertion and same-run detector
control holds, `1` means a relation or content assertion fails, and `2` means a required file is missing or
empty or a required section, raw block or field is absent or malformed.
For `SCOPE`, `0` all pinned hashes/symbol/scope checks hold, `1` a hash, symbol count, removed-hook or
changed-path assertion fails, and `2` a required file or section is missing/unreadable, or `.git` metadata exists
but git, repository access, the base commit, or a required command is unavailable.

## Record detector and same-run controls

`tests/lock-executor-hotpath-contract.sh` implements a strict record reader (`parse_record_line`): it requires
the exact prefix, `|` delimiters with no empty or repeated token, exactly one `key=value` per token, nonempty
alphanumeric key and value, unique keys, exact key order and exact case ID. The shell validates every value
syntax and then checks the relational assertions on the parsed fields.

Each invocation runs the detector control before the control executable and on the produced record:

* accepts the six canonical LH1–LH6 records embedded in the shell;
* rejects structural near-misses — missing field, extra field, duplicate key, reordered fields, wrong case ID,
  malformed delimiter, trailing delimiter, empty value, extra `=` and whitespace in a value (including LH5 and
  LH6 missing/extra/reordered fields);
* rejects relation near-misses (`ownerCycles=31` against `completed=96`, `heldAfter=1` in LH2, for LH5
  wrong `offLaneParked`/`offLaneValue`/`offLaneDelivered`/`onLanePushAccepted`/`onLaneDelivered`/`onLaneValue`,
  duplicate sentinels, `stoppedAdmission=accepted`, `stoppedDelivered=1` and `heldAfter=1`, and for LH6
  wrong worker/round/delivery counts, wrong or duplicated phase sentinels, wrong admissions and delivery counts,
  `stopPostRegister=some`, `stopHookDrained=0`, `canceledHookDrained=1`, `channelCloseResult=value`,
  `heldAfter=1`, `parkedAfter=1` and `stopping=no`);
* parses the existing public-wake PWC4 record shape (`record:publicwake|case=PWC4|...`) with the same reader and
  binds its fields to the base-observed values;
* on the live record, removes its final field and requires the same reader to reject that mutated copy.

## Mock shape

No external system is reached: no network service, language model, filesystem outside the repository's own
test command, or live clock used for ordering or assertion. In-process public `Task.Join` gates, per-case
`Std.Mutex` counters/phase cells, a `Std.Condvar` settle event and `IO.Ref` result cells provide deterministic
handshakes. Dedicated OS threads created with `IO.asTask ... .dedicated` stand in only for the foreign-thread
arms (a non-carrier maker/resolver/closer and a foreign driver entry). Ordering is established by explicit gate
handshakes and observable public state (`Executor.snapshot.parked`, an event after the receiver settles) rather
than elapsed time. LH6 additionally uses public `Runtime.startCarriers` and `Carriers.join`,
public `Executor.ownerStop` register/cancel, public `Executor.tryPushPinnedRaw`/`tryPushInjectRaw`/`stop`, and
public `Runtime.runCarriers` on fresh plain executors; its bounded waits are setup handshakes (a stall is exit 2,
never an assertion result). No private field or test-only production seam is used.

## Base observation and `new surface` classification

The intended boundary of this contract is the combined `controls --lock-hotpath <case>` record surface. At the
nominated base `c4373a601aeeeda8db413209c01520cfdc202e79`, `LeanIn/Test/Control.lean` has no `--lock-hotpath`
dispatcher branch, `LeanIn/Test/Control.lean` and `LeanIn/Exe/Controls.lean` contain no lock-hotpath mode or
record, and `tests/lock-executor-hotpath-contract.{md,sh}` does not exist. Every LH1–LH4 scenario is therefore
classified **`new surface`** at that base: the boundary is genuinely absent under any name, so there is no
pre-change assertion red to observe and no cut is manufactured.

The base observation was made in an isolated extraction of `c4373a6` (the extraction has no `.git`; it carries
the base source tree and a built `.lake/build/bin/controls`). Each fenced base command block below begins with
the literal extraction step, run from the repository root, before changing into the extracted tree. Two separate
roles were observed with distinct role labels: absence evidence and detector-validity controls.

1. **Absence evidence (role: absence).**
   * Source/file search: in the extracted base tree, the command

     ```bash
     base_dir="$(mktemp -d)"
     git archive c4373a601aeeeda8db413209c01520cfdc202e79 | tar -x -C "$base_dir"
     cd "$base_dir"
     ls tests/lock-executor-hotpath-contract.md tests/lock-executor-hotpath-contract.sh
     grep -rn "lock-hotpath\|lockhotpath\|lock_hotpath\|lock hotpath" LeanIn tests
     ```

     exits nonzero on `ls` (both files absent) and the `grep` exits `1` and prints zero lines. The base
     `LeanIn/Test/Control.lean` and `LeanIn/Exe/Controls.lean` SHA-256 values are byte-identical to the
     repository's `c4373a6` blobs (`git diff --stat c4373a6 -- LeanIn/Test/Control.lean
     LeanIn/Exe/Controls.lean` is empty).
   * Invocation detector: from the isolated extraction of `c4373a6`, the exact command

     ```bash
     base_dir="$(mktemp -d)"
     git archive c4373a601aeeeda8db413209c01520cfdc202e79 | tar -x -C "$base_dir"
     cd "$base_dir"
     nix develop -c lake exe controls --lock-hotpath LH1
     ```

     exits `0`, prints the `controls for the bridge axioms` header and the default bridge-axiom controls (it
     falls through to the default controls path), and emits **zero** `record:lockhotpath|` lines
     (`grep -c "record:lockhotpath"` returns `0`, status `1`). No scenario ran; the absence is the missing
     record under the record detector, not a nonzero exit.
   * Equivalent-exposure check: the same search over `LeanIn/` and `tests/` finds no lock-hotpath mode, function,
     record prefix, or contract file under any other name. Existing `--public-wake` and `--join-set` modes cover
     public wake and join records but expose none of the lock/executor hot-path record surface.
2. **Detector-validity controls (role: detector-validity-control, separate from absence).**

   * **Source-search detector-validity control (role: detector-validity-control-source-search).**
     The same source-search detector is shown green at the same base on a known-present term:

     ```bash
     base_dir="$(mktemp -d)"
     git archive c4373a601aeeeda8db413209c01520cfdc202e79 | tar -x -C "$base_dir"
     cd "$base_dir"
     grep -rn "public-wake\|publicwake\|publicWake" LeanIn tests
     ```

     exits `0` and prints `88` matching lines; the first four are

     ```text
     LeanIn/Exe/Controls.lean:26:and every other invocation is the bridge-axiom controls, unchanged. `--public-wake <case>` runs one
     LeanIn/Exe/Controls.lean:27:test-only public-wake contract control case (`PWC1`–`PWC8`; records `record:publicwake|case=<case>|...`). -/
     LeanIn/Exe/Controls.lean:38:  | "--public-wake" :: rest => LeanIn.Test.main ("--public-wake" :: rest)
     LeanIn/Test/Control.lean:21922:The test-only `--public-wake <case>` surface for `tests/public-wake-contract.md`. Each case prints one
     ```

     The same detector on the lock-hotpath terms exits `1` and prints `0` lines, so this control proves the
     source-search detector finds a present term rather than matching nothing.
   * **Invocation/record detector-validity control (role: detector-validity-control-invocation-record).**
     The same invocation-detector and record-reader shape is shown green at the same base on the existing
     public-wake record boundary:

     ```bash
     base_dir="$(mktemp -d)"
     git archive c4373a601aeeeda8db413209c01520cfdc202e79 | tar -x -C "$base_dir"
     cd "$base_dir"
     nix develop -c lake exe controls --public-wake PWC4
     ```

     exits `0`, prints the baseline header and exactly one record

     ```text
     record:publicwake|case=PWC4|sharedParkReturned=1|sharedItem=11|localParkReturned=1|localItem=33|pinnedParkReturned=1|pinnedItem=22|pinnedBroadcastDelta=1|waitForWorkWoken=1
     ```

     (`grep -c "record:publicwake|case=PWC4|"` returns `1`, status `0`). The shell's `parse_record_line` accepts
     this existing record shape and binds its fields to these values in its PARSER control, while rejecting a
     field-removed copy. This control proves the record detector and invocation boundary distinguish an emitting
     public mode from a mode with no record; it is not absence evidence for `--lock-hotpath`.

The fixed implementation must provide the `--lock-hotpath` mode and the LH1–LH4 records; the same contract
bytes then run green on the final bytes.

## LH1 — Owner-thread direct queue cycles and drained completion

**Actor.** A driver program running through public `Runtime.run` on a fresh single-carrier executor, plus a
second phase on a fresh two-carrier executor through public `Runtime.runCarriers`.

**Boundary.** `nix develop -c bash tests/lock-executor-hotpath-contract.sh LH1` / `lake exe controls
--lock-hotpath LH1`; one `record:lockhotpath|case=LH1|...` line.

**Given.** A fresh `Sched.Executor LeanIn.Task.Item 256 1`; a program with 32 cycles, each creating `.high` and
`.normal` spawns through public `Runtime.Spawn.spawn` and an owner-local `Task.Async.spawn`, awaiting all three
with `Task.Async.await`, and performing a `Task.Sync.Channel` send/recv round-trip with a per-cycle sentinel;
a second fresh executor with 2 workers and 16 spawned-and-awaited handles through `Runtime.runCarriers`.

**When.** The single-carrier program runs to completion on the owner thread; each cycle binds every awaited
value to its own expected per-cycle value and checks the channel send/recv pair against its sentinel. The
two-carrier program spawns its 16 handles, awaits each and counts matches. After both runs, public
`Executor.snapshot` fields are read from both executors.

**Then.** One record in exact field order:

```text
record:lockhotpath|case=LH1|ownerCycles=32|completed=96|valuesMatch=yes|channelRounds=32|channelValuesMatch=yes|twoCarrierCompleted=16|heldAfter=0|parkedAfter=0|stopping=no
```

The shell asserts `ownerCycles`, `completed`, `channelRounds` and `twoCarrierCompleted` are nonzero counts bound
to the requested 32/16 loops (`completed == 3 * ownerCycles`, `channelRounds == ownerCycles`), both match
fields are `yes`, both post-run residue fields are `0` across both executors, and the single-carrier executor
is not stopping.

**Why.** Exercises owner-direct local queue placement, `takeOrdinary`/`popInject`/local submission paths and
mirror updates across idle→busy→idle transitions while pinning exact per-iteration values, counts, channel
round-trips and drain.

## LH2 — Foreign local/shared completion wakes a parked owner (no lost wake)

**Actor.** A driver program on one fresh single-carrier executor and a dedicated non-carrier OS thread acting
as foreign maker and resolver.

**Boundary.** `nix develop -c bash tests/lock-executor-hotpath-contract.sh LH2` / `lake exe controls
--lock-hotpath LH2`; one `record:lockhotpath|case=LH2|...` line.

**Given.** A fresh `Sched.Executor LeanIn.Task.Item 256 1`; two pre-created public `Task.Join Nat` cells
(`gateLocal`, `gateShared`) and a shared phase cell. Phase (a): the driver awaits `gateLocal`; the foreign
thread waits until the phase is active and public `snapshot.parked > 0`, records that observation, then calls
public `Runtime.Spawn.spawn e .high child` whose child resolves `gateLocal` with `41` through its local route.
Phase (b): the driver awaits `gateShared`; the foreign thread waits until the phase is active and
`snapshot.parked > 0`, records that observation, then resolves `gateShared` with `42` through public
`Runtime.sharedPush e`.

**When.** The driver awaits each gate in order; the foreign thread performs each phase's action only after the
driver's park is observed in that phase; the program returns both awaited values and the driver reads the
post-run snapshot.

**Then.** One record in exact field order:

```text
record:lockhotpath|case=LH2|localParkedBeforePush=yes|localValue=41|sharedParkedBeforePush=yes|sharedValue=42|cycles=2|heldAfter=0|parkedAfter=0
```

The shell asserts both park-before-action observations are `yes` (a lost wake hangs inside the watchdog as
setup, never a pass), each value is bound to its own phase field (`localValue=41`, `sharedValue=42`), the two
completed park/push phases make `cycles=2`, and both post-run residue fields are `0`.

**Why.** The executor idle/inject mirrors must not let a parked owner sleep past a foreign local-queue
completion or a foreign shared-route resolution.

## LH3 — Stop/close/control fallback preserves drain, refusal and typed close settlement

**Actor.** An owner driver program with a parked channel receiver and an admitted item registered before stop,
plus a dedicated foreign thread issuing close and stop.

**Boundary.** `nix develop -c bash tests/lock-executor-hotpath-contract.sh LH3` / `lake exe controls
--lock-hotpath LH3`; one `record:lockhotpath|case=LH3|...` line.

**Given.** A fresh `Sched.Executor LeanIn.Task.Item 256 1` and a public `Task.Sync.Channel Nat` of capacity 1.
A pre-stop shared-admission probe is made through public
`Executor.tryPushInjectRaw` from the unregistered caller thread and returns accepted; its item increments a
counter and resolves a gate the driver awaits, so the accepted probe is observed taken before any stop. A
separate admitted item is registered on the worker's public `OwnerStop` before stop. The receiver parks on
public `Task.Sync.Channel.recv`.

**When.** The foreign thread waits until the receiver's phase is active and `snapshot.parked > 0`, records that
observation, closes the channel and waits for the receiver's continuation to signal that it settled
`receiverResult=closed` before stop is called. The driver's continuation then awaits the stop gate, and the
foreign thread calls public `Executor.stop` and after publication issues the same public
`Executor.tryPushInjectRaw` operation as an unregistered foreign caller. The stop places the pre-registered
admitted item on the owner lane; the driver drains and fires it after the stop and the program resumes.

**Then.** One record in exact field order:

```text
record:lockhotpath|case=LH3|parkedBeforeClose=yes|receiverResult=closed|closeWokeReceiver=yes|preStopAdmission=accepted|admittedAfterStopRan=yes|postStopAdmission=refused|heldAfter=0|stopping=yes
```

The shell asserts `parkedBeforeClose=yes`, the typed close settlement `receiverResult=closed`,
`closeWokeReceiver=yes` (the receiver settled before the stop call), `preStopAdmission=accepted` and
`postStopAdmission=refused` from the same admission detector in the same run, `admittedAfterStopRan=yes` from
the drained admitted item's counter, post-run `heldAfter=0`, and `stopping=yes`.

**Why.** Stop/close/admission-control paths must keep their published order and fallback even when ordinary
paths may skip locks: drained admitted work and refused unadmitted work are both pinned, with the same detector
distinguishing both outcomes.

## LH4 — Default-context driver lease owner reentrancy and foreign serialization

**Actor.** The owner thread holding the default-context driver session and a dedicated foreign OS thread that
also calls the public default-context driver entry.

**Boundary.** `nix develop -c bash tests/lock-executor-hotpath-contract.sh LH4` / `lake exe controls
--lock-hotpath LH4`; one `record:lockhotpath|case=LH4|...` line.

**Given.** No listener or network. The owner calls public `Runtime.Io.takeover`; starts a dedicated foreign
thread gated by an explicit handshake that signals it is about to call `Runtime.Io.driveOnce true` and then
calls it; the owner waits for that signal, performs a nested public `Runtime.Io.driveOnce true` (owner
reentrancy), releases the session through public `Runtime.Io.releaseDriver`, waits for the foreign drive to
complete, and performs one more public `Runtime.Io.driveOnce true` after release.

**When.** The ordered gate handshakes run the foreign signal, nested owner drive, session release, foreign
drive completion and post-release drive. Each public drive returns a `Bool` result; an exception is reported as
a setup failure marker and never as a false `ok`.

**Then.** One record in exact field order:

```text
record:lockhotpath|case=LH4|nestedOwnerDrive=ok|foreignStartedBeforeRelease=yes|foreignDrive=ok|sessionReleased=yes|postReleaseDrive=ok|errors=none
```

The shell asserts both drive outcomes and the post-release drive are `ok`, `foreignStartedBeforeRelease=yes`
comes from the explicit gate handshake (not a timing race), `sessionReleased=yes` is the observed release that
lets the foreign drive complete, and `errors=none`.

**Why.** Exercises the owner-thread driver lease re-entrant acquire/release and the foreign serialization
fallback without introducing any timing claim.

## LH5 — Focused regression check: shared-route delivery from off-lane, on-lane and stopped surfaces

**Regression scope.** LH5 is a focused regression check of preserved public shared-route delivery, lane-bound
delivery and stopped-executor refusal. The optimization is performance-only, so the public outcomes are
intentionally unchanged.

**Check surface and phases.** The check runs `nix develop -c bash tests/lock-executor-hotpath-contract.sh LH5`
/ `lake exe controls --lock-hotpath LH5` and reads one `record:lockhotpath|case=LH5|...` line. It composes
public `Runtime.startCarriers`, `Runtime.runCarriers`, `Runtime.sharedPush`,
`Sched.Executor.tryPushInjectRaw`, `Executor.snapshot`/`Executor.observe`, `Executor.carrierSnapshots`,
`Carriers.loopObservations`, `Runtime.Hooks.new`, `Runtime.Leaf.awaitSignal`, `Task.Join`/`Task.Cancel`, and
dedicated off-lane OS threads; no private field, live clock, network or model is used (an external watchdog
bounds a hang as setup, never as a check result). Phase (a): a fresh two-worker multi-carrier
`Sched.Executor LeanIn.Task.Item 256 2` with a `Runtime.Spawn.spawn`ed `Runtime.Leaf.awaitSignal` leaf
(`Runtime.Hooks.new`) on worker 0 and carriers started through `Runtime.startCarriers e 2`; before any push,
the handshake waits until worker 0's carrier is in native-loop-driven idle: worker 0's
`Carriers.loopObservations` `pollCount` advanced at least two polls and worker 0's carrier snapshot
`parkCount` is `0`. Worker 1 may be parked on its condvar, so the executor-wide `Executor.observe` parked
count is not required to be `0`. A dedicated off-lane OS thread then calls `Runtime.sharedPush e` with an
item that increments a `Std.Mutex` counter and resolves a `Task.Join` cell with fixed sentinel `71`; the
driver waits for the Join cell to resolve, stops and joins the carriers, and reads the delivered count and
Join value after stop/join quiescence. Phase (b): a fresh two-worker executor and a `Runtime.runCarriers e 2`
program whose lane-bound step calls `Runtime.sharedPush eOn` with a shared item resolving a public
`Task.Join` cell to sentinel `72`, then awaits that Join cell; the item is taken and fired exactly once, no
assertion is made about which carrier takes the shared item, and the delivered count and Join value are read
after `Runtime.runCarriers` has stopped and joined its carriers. Phase (c): after the `Runtime.runCarriers`
stop publishes stopping, a stopped executor with a fresh counter, a raw admission attempt and a shared-route
push of an item that would increment that counter; the off-lane thread issues `Executor.tryPushInjectRaw` on
the stopped executor and a `Runtime.sharedPush` of the counter-incrementing item, then reads the counter and
the public post-stop snapshot. Phase (c) observes refusal, zero delivery and zero post-stop residue only; it
makes no direct assertion about whether a wake was attempted or emitted.

**Record shape and relations.** One record in exact field order:

```text
record:lockhotpath|case=LH5|offLaneParked=yes|offLaneValue=71|offLaneDelivered=1|onLanePushAccepted=yes|onLaneDelivered=1|onLaneValue=72|stoppedAdmission=refused|stoppedDelivered=0|heldAfter=0|parkedAfter=0|stopping=yes
```

The shell asserts `offLaneParked=yes` from the worker-0 native-loop-driven idle handshake; the off-lane
delivery is bound to `offLaneValue=71` and `offLaneDelivered=1`, both read after stop/join quiescence; the
on-lane delivery is bound to `onLanePushAccepted=yes`, `onLaneDelivered=1` and `onLaneValue=72`, read after
`Runtime.runCarriers` stop/join quiescence; the two sentinels are distinct (`offLaneValue != onLaneValue`);
`stoppedAdmission=refused` from `Executor.tryPushInjectRaw` on the stopped executor and `stoppedDelivered=0`
(the refused shared item never runs, while the accepted phase counters were shown `1` by the same detector in
the same run); and `heldAfter=0`, `parkedAfter=0`, `stopping=yes` from the public post-stop snapshot.
`offLaneValue`, `offLaneDelivered`, `onLaneDelivered`, `onLaneValue`, `stoppedDelivered`, `heldAfter` and
`parkedAfter` are decimal counts/values.

**Purpose.** The shared route must deliver exactly once from an off-lane push to a two-worker executor whose
worker-0 carrier is in native-loop-driven idle and from a lane-bound step, while a stopped executor refuses
raw admission and shared-route items and leaves no held or parked residue.

**Limit and `offLaneParked` semantics.** `offLaneParked=yes` denotes native-loop-driven idle of worker 0 at the
handshake: worker 0's `Carriers.loopObservations.pollCount` advanced at least two polls and worker 0's carrier
snapshot `parkCount` is `0`. Worker 1 may be parked on its condvar, so the executor-wide `Executor.observe`
parked count is not constrained. The handshake is not an assertion that the thread is instantaneously inside
`uv_run` at the push instant, and it is not proof that a wake was emitted on this push or that delivery would
fail without a wake; wake elision is attributed by source review and callgrind measurement, not by this record.
The delivered counts and Join values are read only after stop/join quiescence. Phase (c) observes refusal,
zero delivery and zero post-stop residue only, with no direct assertion about wake emission or absence. The
record is deterministic: ordering comes from the explicit native-poll handshake, Join resolution, stop/join
quiescence and mutex counters, with no elapsed-time or timing threshold; it asserts public delivery, refusal
and snapshot outcomes, not the internal skip decision.

## LH6 — Focused multi-worker shared-cell regression across dispatch/wake, owner-lane, stop-hook and close boundaries

**Regression scope.** LH6 is a focused regression check of the changed shared-inject cell across multi-worker
dispatch/wake, owner-lane pinned delivery, registered stop-hook drain, stop-hook cancellation, stop admission
refusal and parked channel-close settlement. The optimization is performance-only, so the public outcomes are
intentionally unchanged; the contract binds each phase's sentinel to its own field and carries no timing
assertion.

**Actor and boundary.** A driver program running `lake exe controls --lock-hotpath LH6` (through
`nix develop -c bash tests/lock-executor-hotpath-contract.sh LH6`) uses fresh plain
`Sched.Executor LeanIn.Task.Item 256` executors and public `LeanIn.Runtime`/`LeanIn.Task` operations; the
observable outcome is one `record:lockhotpath|case=LH6|...` stdout record plus the shell's relational checks on
its parsed fields.

**Given, when and then.** Four phases run on fresh executors:

1. **Parked-owner shared-route wake.** On a fresh single-worker executor under `Runtime.run`, the program
   parks awaiting a Join gate; a dedicated foreign thread waits for the recorded park (`snapshot.parked > 0`
   with the phase set), records that park, and pushes one shared-route item carrying sentinel `101` which
   increments a delivery counter and resolves the gate. The awaited value must be `101`, the counter `1`, and
   the park-before-push observation `yes`.
2. **Multi-worker shared dispatch.** A fresh four-worker executor runs `Runtime.runCarriers` with a program that
   pushes eight shared-route items, each incrementing a delivery counter and resolving its own Join cell with
   sentinel `102`, then awaits every cell through `Task.Async.await`. The matched count must be eight, the
   delivered counter eight (`sharedDispatchDelivered` equals `sharedRounds`), and `sharedDispatchValue` must be
   `102`.
3. **Owner-lane delivery, stop-hook drain, cancel and stop admission.** A fresh two-worker executor starts two
   carriers and waits for a recorded park; it then pushes one item to worker 1's pinned lane through public
   `Executor.tryPushPinnedRaw` carrying sentinel `103` (observed in the Join cell and a counter of `1`), with
   the public snapshot's `pinnedBroadcasts` increasing by one. Before stop, the driver registers one stop hook
   on worker 0 carrying sentinel `104` and one cancel hook on worker 1 then retires it through public
   `OwnerStop.cancel`; it pushes one pre-stop shared-admission item carrying sentinel `106` through
   `Executor.tryPushInjectRaw` (accepted and delivered once), calls `Executor.stop` and joins the carriers. The
   registered stop hook drains exactly once with `stopHookValue=104`; the canceled hook never runs
   (`canceledHookDrained=0`). After stop the same `tryPushInjectRaw` operation is refused with zero delivery,
   and a post-stop `OwnerStop.register` answers `none`.
4. **Parked channel-receiver close settlement.** A fresh single-worker driver runs a program that sends and
   receives sentinel `105` through a `Task.Sync.Channel`, sets its phase and parks in a second `recv`; a
   dedicated foreign thread waits for the recorded park, closes the channel, and the receiver settles
   `.closed`; the program signals an event the foreign thread awaits.

Every post-run public snapshot is read after the phase quiesces (join for the stopped carriers): `heldAfter=0`
and `parkedAfter=0` sum those snapshots, and the stopped executor reports `stopping=yes`.

**Record shape and relations.** One record in exact field order:

```text
record:lockhotpath|case=LH6|multiCarrierWorkers=4|sharedRounds=8|sharedDispatchDelivered=8|sharedDispatchValue=102|sharedDispatchValuesMatch=yes|parkedBeforeShared=yes|wakeSentinel=101|wakeDelivered=1|ownerLaneParked=yes|ownerLaneAdmission=accepted|ownerLaneValue=103|ownerLaneDelivered=1|ownerLaneBroadcastDelta=1|stopPreAdmission=accepted|stopPreDelivered=1|stopPostAdmission=refused|stopPostDelivered=0|stopPostRegister=none|stopHookDrained=1|stopHookValue=104|canceledHookDrained=0|channelParkedBeforeClose=yes|channelCloseValue=105|channelCloseResult=closed|heldAfter=0|parkedAfter=0|stopping=yes
```

The shell validates every value syntax and asserts `multiCarrierWorkers=4`, `sharedRounds=8`,
`sharedDispatchDelivered == sharedRounds == 8`, `sharedDispatchValuesMatch=yes`; the phase sentinels
`wakeSentinel=101`, `sharedDispatchValue=102`, `ownerLaneValue=103`, `stopHookValue=104`,
`channelCloseValue=105` are each bound to their own phase field and pairwise distinct; `parkedBeforeShared=yes`,
`wakeDelivered=1`; `ownerLaneParked=yes`, `ownerLaneAdmission=accepted`, `ownerLaneDelivered=1`,
`ownerLaneBroadcastDelta=1`; the same-run admission detector produces both `stopPreAdmission=accepted` with
`stopPreDelivered=1` and `stopPostAdmission=refused` with `stopPostDelivered=0`, plus
`stopPostRegister=none`; the registered hook drains once (`stopHookDrained=1`) and the canceled hook never runs
(`canceledHookDrained=0`); the parked receiver observes `channelParkedBeforeClose=yes` and settles
`channelCloseResult=closed`; and the post-run snapshots give `heldAfter=0`, `parkedAfter=0`, `stopping=yes`.

**Why.** Splitting the shared cell's hot dispatch/wake state from its cold control state under one lock must
preserve exact multi-worker dispatch/wake, owner-lane delivery, stop-hook registration/cancel/drain,
admission refusal and channel close settlement with no lost delivery and no residue.

**Limit.** The bounded waits are setup handshakes and a stall is a setup error (`exit 2`), never an assertion;
no elapsed-time or timing threshold is asserted. The contract does not assert which carrier takes a shared
item or that a wake was emitted; it records the public delivery, refusal, settlement and snapshot outcomes.

**Base observation and `new surface` classification.** At base revision `f6d09da`
(`f6d09dae536d347972850f9231f586212bb702a4`), in an isolated `git archive f6d09da` extraction outside the
repository (no `.git`/`.lake` before the clean build), the intended boundary is absent under any name, so LH6 is
classified **`new surface`** with no assertion red and no staged cut:

1. **Absence evidence (role: absence).** The source search over the extracted tree,
   `grep -rnE 'LH6|multiCarrierWorkers|sharedRounds|sharedDispatchDelivered|sharedDispatchValue|sharedDispatchValuesMatch|parkedBeforeShared|wakeSentinel|wakeDelivered|ownerLaneParked|ownerLaneAdmission|ownerLaneValue|ownerLaneDelivered|ownerLaneBroadcastDelta|stopPreAdmission|stopPreDelivered|stopPostAdmission|stopPostDelivered|stopPostRegister|stopHookDrained|stopHookValue|canceledHookDrained|channelParkedBeforeClose|channelCloseValue|channelCloseResult' LeanIn tests`,
   exits `1` and prints zero lines: `LeanIn/Test/Control.lean` has no LH6 branch, and
   `tests/lock-executor-hotpath-contract.{md,sh}` has no LH6 case, record or field. The invocation
   `nix develop -c lake exe controls --lock-hotpath LH6` in the extracted tree prints the baseline header and
   the refusal `controls --lock-hotpath takes LH1, LH2, LH3, LH4 or LH5` on stderr, exits `2`, and emits zero
   `record:lockhotpath|case=LH6|` lines; that refusal is the absent-dispatch observation, not an assertion red.
   The equivalent-exposure check over the same base `LeanIn/` and `tests/` finds only the existing LH1–LH5
   records (`record:lockhotpath|case=LH1..LH5`), which cover parts of the surface but carry none of LH6's
   multi-worker dispatch, owner-lane, stop-hook-drain and channel-close fields together under another name.
2. **Detector-validity controls (role: detector-validity-control, separate from absence).** On the same
   extraction and the same detectors: the source-search detector on the known-present `LH5`/`lockhotpath`
   terms (`grep -rnE 'LH5|lockhotpath' LeanIn tests`) finds matching lines (five files), proving the search
   detector finds present artifacts; and `nix develop -c lake exe controls --lock-hotpath LH5` exits `0` and
   emits exactly one LH5 record
   `record:lockhotpath|case=LH5|offLaneParked=yes|offLaneValue=71|offLaneDelivered=1|onLanePushAccepted=yes|onLaneDelivered=1|onLaneValue=72|stoppedAdmission=refused|stoppedDelivered=0|heldAfter=0|parkedAfter=0|stopping=yes`,
   which the base shell's strict parser accepts in the same invocation
   (`nix develop -c bash tests/lock-executor-hotpath-contract.sh LH5` exits `0`: `PARSER ok: accepted 5
   canonical records and the PWC4 record shape; rejected 28 near-misses` and `LH5: focused-alternative check
   holds`).

The fixed implementation provides the `--lock-hotpath` LH6 branch and matches this record shape; the same
contract bytes then run green on the final bytes.

## EVIDENCE — committed measurement record and §19 evidence pin

**Actor.** A reader of `docs/PERFORMANCE.md` §19 and the committed `bench/results/` evidence, verifying that the
measured base/final records, harness commands and documented claims agree and that historical sections §1–§17
are unchanged.

**Boundary.** `nix develop -c bash tests/lock-executor-hotpath-contract.sh EVIDENCE` over four committed
repository files, with no git, build, controls executable, network or live clock:
`bench/results/lock-hotpath-14a0ea4.txt`, `bench/results/campaign-lock-hotpath-14a0ea4.md`,
`bench/results/lock-hotpath-harness-14a0ea4.sh` and `docs/PERFORMANCE.md`.

**Given.** The two measurement records, the parameterized harness and `docs/PERFORMANCE.md` with its historical
§1–§17, the D254 §18 section, and the §19 `## 19. ... (measured on 14a0ea4)` section are present in the repository at the invoked root.

**When.** The `EVIDENCE` selector runs its content checks over those files without building or executing
`controls`.

**Then.** Every assertion below holds.

* **Harness script.** `bench/results/lock-hotpath-harness-14a0ea4.sh` exists, is nonempty, begins with a bash/sh
  shebang, has at least one substantive command line, carries the parameterized `valgrind`/`callgrind`, `perf`,
  `paired`, `wake` and `echo-client` commands, and names none of the uncommitted scratch runners
  (`profile-callgrind.sh`, `profile-perf.sh`, `run-paired.sh`, `run-wake-sanity.sh`, `run-wake3.sh`). Those five
  runner names are also absent from the raw record, the sidecar and `docs/PERFORMANCE.md` §19. Every absence scan
  runs a same-run positive control through the same fixed-string `grep` detector first: `valgrind` is found in the
  harness, the harness path is found in the raw record, sidecar and §19, and `guanyin`/device text is found by the
  case-insensitive extended-`grep` pattern engine before the sidecar vocabulary pattern is run.
* **Raw measurement record.** `bench/results/lock-hotpath-14a0ea4.txt` binds `# base=c4373a601aeeeda8db413209c01520cfdc202e79`
  and `# head=14a0ea4db97f4f99762118013ded8914520e82e8` in its header, contains the callgrind (§1), CPU-time
  profiles (§2), paired throughput (§3), wake-elision regression sanity (§4) and focused-check (§5) sections,
  and names the harness path in §§1–§4. Each base/head shape block in §1.2 binds exactly one
  `SELF_CALLS push_submit` row and one `SELF_CALLS uv_async_send` row to the expected call counts: `async1w1`
  `1002`/`2003`, `async1w2` `1002`/`6006`, `async8w2` `1016`/`6048`, `async8w1` `1016`/`2024`, on both the base
  and head sides. The same blocks are parsed for `TOTAL_IR`, `INCLUSIVE pthread_mutex_lock` and
  `uv_mutex_lock` inclusive Ir, `SELF_CALLS` pthread/uv calls and `std_mutex_lock` calls; the raw final
  `head-async8w2` `ctx_acquire` and `ctx_admit_affine` inclusive Ir values are summed by shell arithmetic
  (`915,914`). Raw §3 `paircycle` rows are parsed for all three six-cycle groups (`workers=2 rounds=5000`,
  `workers=2 rounds=10000`, `workers=1 rounds=5000`), preserving the six `headOverBase` values in order and
  computing each group's median and min–max range. Raw §4.1 `wake` lines yield each worker/side min–max range;
  raw §4.2 base/head lines yield the 16-sample recorded upper-middle (9th sorted) value, min–max range and
  >130 ms count.
* **`docs/PERFORMANCE.md` §19.** The `## 19.` heading names `measured on 14a0ea4`; the section binds the full
  base id `c4373a601aeeeda8db413209c01520cfdc202e79` to the reference tree and the full final id
  `14a0ea4db97f4f99762118013ded8914520e82e8` to the measured final tree; it references
  `bench/results/lock-hotpath-14a0ea4.txt`, `bench/results/campaign-lock-hotpath-14a0ea4.md` and
  `bench/results/lock-hotpath-harness-14a0ea4.sh` (the harness in §19.7 and the committed-file list). It records
  `no throughput claim` wording and a negated timing-threshold statement, records ICF attribution for
  `OwnerToken_mint`/`ProcessWaits` folded generic bodies, labels the paired-throughput cycle column
  `head/base RPS multipliers per paired cycle`, and its submission-wake statement orders `push_submit` before
  `uv_async_send` with the per-shape pairs (`1,002/1,002`, `1,016/1,016`, `2,003/2,003`, `6,006/6,006`,
  `6,048/6,048`, `2,024/2,024`). The §19.2 table cells (total Ir, pthread lock calls, uv lock calls) and prose
  (`std_mutex_lock` calls for all four shapes; pthread inclusive Ir pairs for the three shapes stated) are
  checked against the parsed raw §1.2 values. The §19.3 table contains the raw-derived
  `1,693,670 + 47,160 → 907,334 + 8,580` relation and the raw-derived base total `1,740,830` and final total
  `915,914`; `916,004` is asserted absent after the same fixed-string detector finds the computed total
  present. §19.5 table rows contain exactly the six raw `headOverBase` values, computed median and computed
  range for each paired group; wake ranges and the 16-rep recorded upper-middle medians, ranges and >130 ms
  counts are checked against raw §4. §19.4 (`### 19.4 CPU-time profile delta`) is present and its table rows
  bind the raw §2.2 report sample counts (`674`/`581` and `2309`/`2624`, formatted `674`/`581` and
  `2,309`/`2,624`) and raw §2.1 metadata rps (`142395.3`/`117146.8` and `93452.4`/`80456.9`, formatted with
  commas) to docs and sidecar; the workers-1 top self-time row is derived from raw §2.2
  (`__syscall_cancel_arch_end` 21.96%→24.96%, `syscall` 9.50%→11.53%, `mi_free` 6.38%→2.75%,
  `pthread_mutex_lock` 2.67%→2.24%, `uv__io_poll` 1.48%→2.24%), the workers-2 row keeps its raw §2
  selected-rows reference, and the no-profile-threshold wording remains. §19.7 contains the literal setup lines `scratch=<scratch>`,
  `repo_root="$(pwd)"`, `mkdir -p "$scratch/base-src" "$scratch/cg" "$scratch/perf"`, the base-`c4373a6`
  archive extraction, base/head `nix develop -c lake build defuncEcho controls` builds with copies to
  `$scratch/base-defuncEcho` and `$scratch/head-defuncEcho`,
  `rustc -O "$repo_root/bench/echo-client.rs" -o "$scratch/echo-client"`, `perf_bin=...`, and the literal
  `"$scratch/base-defuncEcho"`, `"$scratch/head-defuncEcho"`, `"$scratch/echo-client"`, `"$scratch/cg/`,
  `"$scratch/perf"` and `"$perf_bin"` command paths. The historical §1–§17 prefix is unchanged: its SHA-256
  digest before the D254 `## 18.` section matches, and its last two nonblank lines before `## 18.` are the
  `vm-head-scoped.annotate.txt` marker and the closing fence.
* **Campaign sidecar.** `bench/results/campaign-lock-hotpath-14a0ea4.md` binds the full base and final ids to
  its `Base commit` and `Measured final commit` lines, carries `Provenance`, `Commands and method`,
  `Limits and residual findings` and `File index` sections, names host `guanyin`, device
  `AMD Ryzen 9 7950X3D` and `Load averages`, references the harness in `Commands and method` and `File index`,
  references the raw record, labels the paired-throughput cycle column
  `head/base RPS multipliers per paired cycle`, matches the submission-wake count ordering, and contains none of
  the authoring-process vocabulary or profile labels matched by the script's whole-token sidecar pattern. Its
  Callgrind table rows bind all four shapes' raw-derived total Ir, pthread/uv inclusive Ir and call counts; its
  paired-throughput rows bind raw-derived ratio lists, medians and ranges; its wake-sanity paragraph binds
  raw-derived ranges, medians and outlier counts. Its CPU-time profile section binds the raw §2.2 workers-1/2
  sample counts and raw §2.1 rps, and contains the exact raw-derived ordered 5-symbol workers-1 percentage
  chain (`__syscall_cancel_arch_end` 21.96% / `syscall` 9.50% / `mi_free` 6.38% / `pthread_mutex_lock` 2.67% /
  `uv__io_poll` 1.48% to 24.96% / 11.53% / 2.75% / 2.24% / 2.24%). The vocabulary scan runs after the same
  case-insensitive extended-`grep` engine finds `guanyin`/device text.
* **Status.** `0` all assertions hold; `1` a relation or content assertion fails (missing expected literal or
  pattern, forbidden literal or vocabulary, altered digest, number, label or wake-count relation); `2` setup is
  missing or malformed (required file missing, unreadable or empty, malformed harness, absent §19/§19.5/§19.7 or
  sidecar section, or absent, repeated or malformed raw per-shape symbol rows).

**Base observation and `new surface` classification.** At `c4373a6` (isolated archive extraction, no `.git`),
the evidence boundary is absent under any name:

1. **Absence evidence (role: absence).** `grep -n '^## 19\.' docs/PERFORMANCE.md` finds zero lines and
   `grep -n '^## 18\.' docs/PERFORMANCE.md` finds zero lines while
   `grep -n '^## 17\.' docs/PERFORMANCE.md` finds one line; `bench/results/lock-hotpath-14a0ea4.txt`,
   `bench/results/campaign-lock-hotpath-14a0ea4.md` and `bench/results/lock-hotpath-harness-14a0ea4.sh` are
   absent; `tests/lock-executor-hotpath-contract.md` and `tests/lock-executor-hotpath-contract.sh` (and their
   `EVIDENCE`/`SCOPE` selectors) are absent. The equivalent-exposure search
   `grep -rn "lock-hotpath\|14a0ea4\|evidence-pin" LeanIn tests docs` returns zero lines.
2. **Detector-validity controls (role: detector-validity-control, separate from absence).** At the same base,
   the same source-search detector on the known-present public-wake terms
   (`grep -rn "public-wake\|publicwake\|publicWake" LeanIn tests`) finds 88 lines; the same controls
   invocation/record boundary `nix develop -c lake exe controls --public-wake PWC4` in the extraction emits
   exactly one `record:publicwake|case=PWC4|...` record. These controls show the search and record detectors
   find present artifacts rather than matching nothing.
3. Classification: **`new surface`**. No pre-change assertion red is claimed or manufactured and no cut is
   staged; the pin is accepted when green on the final bytes.

**Mock shape.** None. The check reads only repository files; it reaches no network service, model, clock or
external system and runs no build or controls executable.

**Limit.** `EVIDENCE` checks the literal setup/invocation text in §19.7 and the harness content; it does not
execute the base/head builds, callgrind, perf, paired-throughput or wake-sanity commands (they need a full
toolchain and measurement host), so reproducibility is pinned by literal setup/command text and committed
harness content rather than a re-run.

## E280 — committed P280 measurement record and raw-evidence pin

**Actor.** A reader of the committed `docs/PERFORMANCE.md` P280 section and the P280 `bench/results/` records
running the pure file-text `INJECT-EVIDENCE` selector (no build, controls executable, network, model or clock).

**Boundary.** `nix develop -c bash tests/lock-executor-hotpath-contract.sh INJECT-EVIDENCE` over
`docs/PERFORMANCE.md`, `bench/results/callgrind-p280-f6d09da.txt`,
`bench/results/profile-p280-{base,head}-async-w{1,2,4,8}.txt`, `bench/results/cpu-p280-f6d09da.txt`,
`bench/results/echo-p280-paired.txt`, `bench/results/campaign-p280-f6d09da.md` and
`bench/results/p280-formal-impact.md`; no build or controls executable is run, and the existing
`bench/results/p280-clean-verify.txt` clean-tree verification receipt (produced on the final reviewed bytes)
is a separate verification record from this measurement capture and is not required by this pin.

**Given.** `docs/PERFORMANCE.md` carries numbered sections `§1`–`§20`, the intact `## E276:` and `## A255:`
headings, and one `## P280:` section between E276 and A255; the committed P280 raw, profile, CPU, paired,
sidecar and formal-impact files are present and nonempty.

**When.** The `INJECT-EVIDENCE` selector parses the raw P280 records, derives formatted totals, Ir/request,
deltas, shares, server µs/request and paired statistics from those raw rows, and checks the P280 record and
sidecar/formal-impact content against the derived values. It also runs pure file-text affirmative/near-miss
detector self-tests (heading order, exact-cell relation, forbidden affirmative-claim regex and its negated
control, derived lane helper-sum relation and its near-miss control) before the file checks; no
record-detector/PARSER self-test or controls executable is needed.

**Then.** Every assertion below holds.

* **Placement and old-section preservation.** `## P280:` appears exactly once after `## E276:` and before
  `## A255:`; the existing E276 and A255 heading lines are unchanged (count one each); `## A255:` is the last
  top-level `## ` heading in `docs/PERFORMANCE.md`; and the top-level numbered `## 1.`–`## 20.` headings are
  exactly 20 in order 1..20.
* **Provenance and raw headers.** Raw callgrind, CPU and paired records bind base `f6d09da`
  (`f6d09dae536d347972850f9231f586212bb702a4`) and head `de2c552`
  (`de2c552881bf11df27de983cfa6626356fb74a2c`); `docs/PERFORMANCE.md` P280.1 names both full and short commit
  ids, date `2026-12-20 UTC`, host `guanyin`, kernel `6.18.68`, device `AMD Ryzen 9 7950X3D 16-Core Processor`,
  32 online logical CPUs, 124.9 GiB RAM, loopback `127.0.0.1`, no CPU pinning, clean archives with no
  `.git`/`.lake` before build, the committed harnesses (`c275-profile-harness-3bd6967.sh cg`/`perf`,
  `c275-buckets.py cg`, `c275-cpu-probe.py`, `lock-hotpath-harness-14a0ea4.sh paired`) and the bounded request
  counts (`2,048 requests per label`, `512,000 requests per label`, `128,000 requests per row`,
  `128,000 requests per arm`).
* **Callgrind table and completeness.** All 16 labels (`base/head` × `main/repeat` × `w1/w2/w4/w8`) have one
  `TOTAL_IR=` row, `UNACCOUNTED_IR=0` and `COMPLETENESS=ok`. Docs P280.2 before/after table rows bind each
  label's total Ir and computed `Ir/req` (`TOTAL_IR / 2,048`, one decimal) and the computed main/repeat deltas
  `-0.07%/-0.02%`, `-1.57%/-1.26%`, `-1.44%/-4.55%`, `-1.71%/-0.97%` to the raw `TOTAL_IR=` lines; the base
  profile table rows bind totals, Ir/req and all five `BUCKET` shares to the raw label blocks.
* **Key attribution.** Base/head w8 main attribution segments in P280.2 bind to the raw `== <label>`
  attribution lines and `TOP_SELF` rows: exact self/inclusive values for `lean_dec_ref_cold` (including the
  bucket-row merge delta), `lean_mark_mt`, `mi_free`, `lean_alloc_small_object_core`,
  `pthread_mutex_lock@@GLIBC_2.2.5`, `popInject`/`tryPushInjectRaw` lambdas, redArg inclusive values,
  `lean_st_ref_swap`, `lean_st_ref_get`, `LaneProvenance.currentLane?`,
  `ctx_acquire`/`ctx_owner_check`/`ctx_release`/`np_uv_ctx_wheel_wake`, `Deque.push`/`Deque.pop`/`stealInto`,
  computed percentage changes, the new `InjectCell` helpers, the replaced base `Std_Mutex_atomically` wrappers,
  and w8 bucket totals.
* **Perf profile files.** All eight `bench/results/profile-p280-{base,head}-async-w{1,2,4,8}.txt` files exist
  nonempty, start with their labeled `# label: <side>-perf-async-w<n>`, bind the side's commit, name the perf
  harness/record command and client record, carry the captured sample-count line and all five labeled `BUCKET`
  lines; P280.3 perf table sample cells and bucket percentages bind to those raw lines, and the w8 top
  self-time symbol percentages bind to the raw top-bucket rows.
* **CPU probe.** `cpu-p280-f6d09da.txt` carries exactly eight `CPU|` rows for base/head × w1/w2/w4/w8 with the
  expected shape; the derived server µs/request values (`4.45/11.48/20.08/37.34` base, `4.22/10.31/18.67/40.31`
  head) are computed from the raw `server_cpu_s`/rounds fields, match the raw derived summary lines and P280.3
  CPU table rows (wall, server/client CPU, server µs/request, comma-formatted rps), and bind the w8 prose
  relation (`40.31 vs 37.34 µs/request`).
* **Paired interleaved echo.** `echo-p280-paired.txt` carries per worker five `paircycle|` and ten `pair|` rows;
  `headOverBase` equals `headRps/baseRps` per cycle, the cycle lists, medians (`0.8355`, `1.1947`, `1.0620`,
  `1.0271`), ranges and base/head RPS medians/ranges are computed from those raw rows, bind the raw summary
  lines and bind the P280.4 table rows and "all ranges cross 1"/no-threshold wording.
* **Campaign sidecar and formal impact.** `campaign-p280-f6d09da.md` carries the expected sections (Provenance,
  Host shape and toolchain, Build state, Measurement windows, Load ranges, Setup, Exact commands, Coverage and
  file index, Observed results, Decision, Next-bottleneck decision note, Limits and residual findings), binds the
  base/head commits, host/device/scope rule, no-cloud statement, harness and P280 file references, keep
  decision, next target, remeasurement trigger and negated no-claim wording. `p280-formal-impact.md` has exactly
  three rows for `LeanIn/Sched/Executor.lean` on `wake-waiter`, `owner-stop-close-drain` and `handoff`, each with
  disposition `semantics preserved + matching controls`, and P280.5 binds that path and summary.
* **Required citations, decision note and limits.** P280.6 binds C275 w8 CPU `5.31→44.30 µs/request` and Ir
  `10,698→33,862` with `3bd6967`; E276 w8 `−21.08%`/`−19.55%`, w4 `−8.38%`/`−9.14%` with `eece6363`/`425a9b5`
  and `no wall-clock claim`; sc-http-lean `h2-shared-n` medians `23.3k` n=1, `29.4k` n=2, `28.7k` n=4,
  `13.4k` n=8 marked as reported external downstream context only, not available in this repository, not
  locally re-measured, with no local commit attribution. P280.6's next-bottleneck decision note also binds its
  head w8 numbers relationally to the raw `== head-cg-async-w8` attribution lines and `TOP_SELF`/`TOP_BY_BUCKET`
  rows: `LaneProvenance.currentLane?` inclusive `2,316,169` and computed `4.34%` of `53,347,574`, self
  `118,244` and `4,223` calls, plus the derived lambda/boxed/mutex helper self sum `798,147` and
  with-entry sum `916,391` (with a near-miss self-test for that sum relation); shared-inject redArg inclusives
  `7,536,007`/`7,524,923` and lambda selfs `531,586`/`660,550`; per-item self values and computed shares for
  `lean_mark_mt` (`4,123,259`/`7.73%`), `lean_dec_ref_cold` (`5,256,621`/`9.85%`), `mi_free`
  (`4,450,072`/`8.34%`) and `lean_alloc_small_object_core` (`2,635,639`/`4.94%`), plus `lean_alloc_object`,
  `Deque.push`/`Deque.pop`/`stealInto`; and `ctx_acquire`/`ctx_owner_check`/`ctx_release`/`np_uv_ctx_wheel_wake`/
  `CarrierLoop.driveOnce` self/inclusive/calls values plus `carrierShift`. The note carries a
  `Chosen next target:` naming `LaneProvenance.currentLane?` and retained `#261`/`#188` dispositions; and a
  `Remeasurement trigger:` naming a fresh clean base/head archive pair and committed harness changes. The
  section carries limits wording (shared host, instruction shares not wall timing, perf user-space not paired
  ratios, single-session CPU rows, paired ranges and no Node/Tokio sweep) and negated
  no-throughput-speedup/no-timing-threshold wording; an affirmative speedup/timing-threshold claim detector
  rejects synthetic positive claims, accepts negated wording and finds none in the P280 section or sidecar.
* **Status.** `0` all assertions and same-run controls hold; `1` a relation or content assertion fails (wrong
  or absent heading value, mismatch between derived raw value and documented value, missing citation/wording,
  forbidden claim or wrong formal-impact row); `2` setup is missing or malformed (required file missing/empty,
  absent P280/subsections, absent/malformed raw block or field, or failed self-test control).

**Base observation and `new surface` classification.** At the nominated base `f6d09da`
(`f6d09dae536d347972850f9231f586212bb702a4`), in the retained clean base archive of `f6d09da` (identical base
source tree with the measurement build; no `.git`), the intended P280 evidence boundary is absent under any
name, so this scenario is classified **`new surface`** with no assertion red and no staged cut:

1. **Absence evidence (role: absence).** `grep -n '^## P280' docs/PERFORMANCE.md` exits `1` and prints zero
   lines; `ls bench/results/*p280*` fails with `No such file or directory`; `grep -rn 'INJECT-EVIDENCE\|E280'
   tests/lock-executor-hotpath-contract.*` exits `1` and prints zero lines (the base contract pages and fixture
   have no `E280` heading, `INJECT-EVIDENCE` selector or record text; the base selector case ends at
   `PARSER | LH1 | ... | LH5 | EVIDENCE | SCOPE | all`). The equivalent-exposure search
   `grep -rn 'P280\|INJECT-EVIDENCE\|E280' LeanIn tests docs bench/results` exits `1` and prints zero lines: no
   post-E276 P280 measurement record exists under another name at that base (the base has only the prior E276 and
   A255 records).
2. **Detector-validity controls (role: detector-validity-control, separate from absence).** On the same base
   archive and the same file-text/search detectors, the known-present E276 boundary is found: `grep -n '^## E276'
   docs/PERFORMANCE.md` prints line `5177` with the E276 heading; the E276 raw/sidecar files
   (`bench/results/callgrind-e276-eece6363.txt`, `bench/results/campaign-e276-eece6363.md`,
   `bench/results/cpu-e276-eece6363.txt`, `bench/results/echo-e276-paired.txt`,
   `bench/results/e276-formal-impact.md`, `bench/results/profile-e276-base-async-w1.txt`) exist nonempty; and
   `systemd-run --user --scope -p MemoryMax=16G -p MemorySwapMax=0 -- nix develop -c bash
   tests/lock-executor-hotpath-contract.sh EVIDENCE` run from that base archive exits `0` with
   `EVIDENCE: Then holds — evidence pin checked bench/results/lock-hotpath-14a0ea4.txt,
   bench/results/campaign-lock-hotpath-14a0ea4.md, bench/results/lock-hotpath-harness-14a0ea4.sh and
   docs/PERFORMANCE.md`. These controls show the same search and file-text evidence detectors find present
   artifacts at the base; they are not absence evidence.
3. Classification: **`new surface`**. No pre-change assertion red is claimed or manufactured and no cut is
   staged; the pin is accepted when green on the final bytes.

**Mock shape.** None. The check reads only repository files; it reaches no network service, model, clock or
external system, runs no build or controls executable, and uses only pure file-text shell/awk/grep checks.

**Limit.** `INJECT-EVIDENCE` pins the committed P280 record, raw/profile/CPU/paired/sidecar/formal-impact files
and their internal relations; it does not re-run callgrind, perf, the CPU probe or the paired echo sweep (they
need a full toolchain and measurement host), and it does not require the existing `bench/results/p280-clean-verify.txt`
clean-tree verification receipt (produced on the final reviewed bytes), which is separate from this measurement capture.

**Why.** The P280 record must remain visibly positioned before A255, consistent with its committed raw evidence
and formal-impact disposition, citing prior evidence with the correct scope and limits, and free of unsupported
speedup or timing-threshold claims.

## SCOPE — changed-path and protected-surface pin (C12)

**Actor.** A reader verifying that L256 (including its integration with merged `release/0.26.0`) changed only
the allowed paths, left the protected source surfaces at their pinned hashes, kept every submission wake
unchanged, and removed the default-driver hook surface.

**Boundary.** `nix develop -c bash tests/lock-executor-hotpath-contract.sh SCOPE` over the repository tree;
with `.git` metadata it also runs git against base `c4373a601aeeeda8db413209c01520cfdc202e79`; without `.git`
metadata (an isolated archive) it runs only the file, hash and symbol checks. No build, controls executable,
network or live clock.

**Given.** The protected files are present; `c/netuv.c` and `LeanIn/Runtime/Io.lean` are present; in a
repository checkout `.git` and the base commit are available.

**When.** The `SCOPE` selector hashes the protected files, counts `uv_async_send` lines in `c/netuv.c`, scans
for removed default-driver tokens, and (when git metadata is present) collects changed paths from base to the
working tree/index and untracked nonignored files.

**Then.** Every assertion below holds.

* **Invariant mapping.** `D254` direct-delivery: `direct` line sets in `c/netuv.c` and `LeanIn/Runtime/Io.lean`,
  `direct_entry_t` in `c/netuv.c`, `npCtxDirectPoll` in `LeanIn/Runtime/Io.lean`, and `setDelivery` in
  `LeanIn/Runtime/Io.lean` (absent in `c/netuv.c`), plus full-function block hashes for all direct-route
  helper declarations and their caller/dispatch/completion blocks. `A255` codegen/allocation: the protected
  hashes of `LeanIn/Async.lean` (the merged release/0.26.0 A255 value; the other eight protected files are at
  their `c4373a6` base hashes, and `LeanIn/Runtime/Basic.lean` is at the E276 digest),
  `LeanIn/Task/Basic.lean`, `LeanIn/Exe/DefuncEcho.lean` (and the remaining protected library/core files). Submission wakes: `uv_async_send` line set in `c/netuv.c`, zero occurrences in
  `LeanIn/Runtime/Io.lean`, and complete function-block hashes for `push_submit` and `np_uv_ctx_writev_t` in
  `c/netuv.c` so a conditional wrap inside either wake site cannot pass on a count alone.
* **Token line-set invariants.** Sorted (`LC_ALL=C sort`) matching-line SHA-256 and exact line counts:
  - `c/netuv.c` `uv_async_send`: 23 lines, `1c410eb6c0a10622c96f2975340b2957aeb671efa5e8aebd129a056bbd0b42b8`;
    `LeanIn/Runtime/Io.lean` `uv_async_send`: 0 lines.
  - `c/netuv.c` `direct`: 236 lines, `4fff32526942face3d642c4d142517c3040641840876b8c8bd2cc09a27d36b2f`;
    `LeanIn/Runtime/Io.lean` `direct`: 212 lines, `9635e425ae4e45172841f16a3be07e71456ddb01c2e68d85119cfff9781e0019`
    (includes the merged D254 doc-comment lines; direct function bodies stay byte-identical).
  - `LeanIn/Runtime/Io.lean` `setDelivery`: 15 lines,
    `bebf742704045d98b3a024b24e24b1f28a3521c56b374819f6185e042dae4bed`; `c/netuv.c` `setDelivery`: 0 lines.
  - `c/netuv.c` `direct_entry_t`: 12 lines,
    `a914c2d8a9fdb95430f66d17828603b73d7b3a50bdcf30abf18064a226166e44`.
  - `LeanIn/Runtime/Io.lean` `npCtxDirectPoll`: 2 lines,
    `b8f57fbce1ba70dee6891e23af7f2741b5896db16ae51de4cdadd1569edf4340`.
* **Submission-wake function blocks.** Extracted by brace-depth `awk` from the `push_submit` definition
  (discarding its forward declaration) and the `LEAN_EXPORT ... np_uv_ctx_writev_t` definition in `c/netuv.c`;
  raw block SHA-256: `push_submit` `72e7eb8f3e8d876985fd34f49a4b17f76cf4bcf79676d783b66849f1baca0739`,
  `np_uv_ctx_writev_t` `39c32dcc9f41cf1f9e883b0f5fd264ae844c74439e959972f31ae9f9b08cbe40`. The
  zero-count absence checks (`uv_async_send` in `LeanIn/Runtime/Io.lean`, `setDelivery` in `c/netuv.c`) first
  find a known-present token through the same fixed-grep detector (`withDefaultLease`, `uv_async_send`).
* **D254 direct-route full-function block pins.** Every direct-route function body is pinned by raw-block
  SHA-256, so token-preserving edits inside a body still fail.
  - `LeanIn/Runtime/Io.lean` (24 top-level declarations, extracted by declaration header plus
    indentation-aware body to the next unindented nonblank line): `directStampMask`, `directNoDeadline`,
    `isDirectTicket`, `directOpRead`, `directOpWrite`, `DirectPoll`, `drainDirectOn`, `connDirectView`,
    `Conn.setDelivery`, `CarrierLoop.directOpCounts`, `DirectViewPlan`, `directViewPlan`, `directReadDone`,
    `directWriteDone`, `DirectAttempt`, `directOwnerOk`, `armDirect`, `noteDirectFallback`, `wakeDirectLoop`,
    `guardDirectCallback`, `DirectReadAdmit`, `CarrierLoop.admitDirectRead`, `directReadAttempt`,
    `directWriteAttempt`.
  - `c/netuv.c` (29 `static`/`LEAN_EXPORT` definitions, extracted by brace-depth `awk` discarding prototypes
    and forward declarations): `direct_index`, `direct_ensure`, `direct_deadline_remove`, `direct_validate`,
    `direct_slot_check`, `direct_mint_stamp`, `direct_insert_checked_locked`, `direct_remove_slot_dec`,
    `direct_drain`, `np_ctx_direct_stamp`, `np_ctx_direct_register`, `np_ctx_direct_take`,
    `np_ctx_direct_clear`, `np_ctx_direct_take_all`, `np_ctx_direct_live`, `np_ctx_direct_next_deadline`,
    `np_ctx_direct_sweep`, `direct_counts_result`, `np_ctx_direct_counts`, `np_ctx_direct_note_fallback`,
    `direct_admit_ctx`, `np_ctx_direct_read`, `direct_copy_bytes`, `direct_copy_chunks`,
    `direct_push_writev`, `np_ctx_direct_write`, `np_ctx_direct_writev`, `direct_poll_result`,
    `np_ctx_direct_poll`.
  - Each block is byte-identical at base `c4373a6` and final and pinned to its exact raw SHA-256 in the script;
    token-preserving body mutation (for example `directReadAttempt` `.taken` → `.fallback`) fails. These
    checks run before and without git metadata, so the isolated-archive fallback includes them.
  - Additional D254 caller/dispatch/completion blocks in `LeanIn/Runtime/Io.lean` are pinned the same way:
    `npCtxDirectPoll` (attribute-prefixed `@[extern ...] private opaque` declaration, extracted after stripping
    the leading attribute), `rawRegistrySelfTest` (`isDirectTicket` check), `readDone` and `opDone`
    (`isDirectTicket` dispatch to `directReadDone`/`directWriteDone`), `CarrierLoop.driveOnce` (the
    `npCtxDirectPoll` call and poll-result handoff), `connectPipePinnedAttempt`, `connectPinnedAttempt` and
    `processSpawnPinned` (`setDelivery` callers; `ownerLegRoute` post-refusal owner-route leg), and
    `recvRaw`, `recvStallRaw`, `sendRaw`, `sendAllRaw`
    (`directReadAttempt`/`directWriteAttempt` dispatch arms including `.taken`/`.fallback`). All added blocks are
    byte-identical at base and final except `recvStallRaw`, whose base differs only in the L256 stall-mirror
    lines (`defaultLoopMirrors`/`defaultStallInsert`/`defaultStallErase`) while its direct dispatch lines are
    unchanged, and `CarrierLoop.driveOnce`, whose base differs only in the E276 `drainAcceptRegs` result return
    while its direct call and poll-result handoff lines are unchanged; each pinned hash is the final full block.
    Token-free caller-arm mutations (for example `recvRaw`
    `.taken` → `.fallback`) fail in both git and no-git modes because these block checks run before the git
    branch.
* **Protected file hashes.** The SHA-256 digest of each file equals its pinned digest (eight equal the
  `c4373a6` base digest; `LeanIn/Async.lean` is pinned at the merged `release/0.26.0` A255 digest
  `8640699e954b510c76f81248d15c5b302cebb2a2da1cb5869d8f2f022f4293c7`, and L256 does not modify it;
  `LeanIn/Runtime/Basic.lean` is pinned at the E276 digest
  `3c97eaf5702b46c70ecd63f1c637432c4d15bae6116e2bab2e4013d1618c4ede`):
  `LeanIn/Runtime/Basic.lean` `3c97eaf5702b46c70ecd63f1c637432c4d15bae6116e2bab2e4013d1618c4ede`;
  `LeanIn/Task/Sync.lean` `bbbb3da413e83de33fc592c9e45df52247353a6d1d4847e60747771e41449d3e`;
  `LeanIn/Sched/OwnerCell.lean` `cf6ba54c06989156281fc7af6792963ab1270e3ae40a780b013e28b0d12243c5`;
  `LeanIn/Sched/Pool.lean` `739ce151f20483a361629eeb85be7d05a01bb0d5a05aeef7ea344b968fae4804`;
  `LeanIn/Runtime/Driver.lean` `b8bfb3239f91ae4e166eb3214c48f9b630b2be3f6465bfd61f2efbe471b1a3bc`;
  `LeanIn/Async.lean` `8640699e954b510c76f81248d15c5b302cebb2a2da1cb5869d8f2f022f4293c7`;
  `LeanIn/Task/Basic.lean` `b1c0b9f6e9780bd0785539ad3eecdd0bec81c9b91873cb24e42e77fd049dc388`;
  `LeanIn/Exe/DefuncEcho.lean` `d4dc1d19cb2c2b0c5b35a5660bdfa32449f9e93dbac3fc129dcbf3eda831b1bc`;
  `c/pinned_cell.c` `3e26dd2b34e1e2cfceed2d3cb544b78820ea98f93c4e297c3692164ae5466d2f`;
  `c/sync_core.c` `9554fd11dcbd4822415ca3079977486c532d3911db5b858c8507af2573de8025`.
* **Submission wakes and removed hooks.** `grep -c uv_async_send c/netuv.c` is exactly `23`; the same
  fixed-string detector finds `uv_async_send` nonempty as its positive control and, when git metadata is present,
  `git show c4373a601aeeeda8db413209c01520cfdc202e79:c/netuv.c` also yields `23`. The tokens
  `np_uv_default_driver`, `np_uv_default_driver_enter` and `np_uv_default_driver_leave` are absent from
  `c/netuv.c` and `LeanIn/Runtime/Io.lean`; before those absence scans the same fixed-string detector finds
  `uv_async_send` in `c/netuv.c` and `withDefaultLease` in `LeanIn/Runtime/Io.lean`.
* **Changed-path allowlist (git metadata present).** The union of `git diff --name-only
  c4373a601aeeeda8db413209c01520cfdc202e79 --`, `git diff --cached --name-only
  c4373a601aeeeda8db413209c01520cfdc202e79 --`, `git diff --name-only
  c4373a601aeeeda8db413209c01520cfdc202e79 HEAD --` and `git ls-files --others --exclude-standard` is a subset of
  the script's exact 115-path `scope_allow` map:
  * the 11 original L256 paths plus `LeanIn/Runtime/Basic.lean` (E276 shared-push wake code), 12 paths:
    `LeanIn/Exe/Controls.lean`, `LeanIn/Runtime/Basic.lean`, `LeanIn/Runtime/Io.lean`,
    `LeanIn/Sched/Executor.lean`, `LeanIn/Test/Control.lean`, `c/netuv.c`, `docs/PERFORMANCE.md`,
    `tests/lock-executor-hotpath-contract.md`, `tests/lock-executor-hotpath-contract.sh`,
    `bench/results/campaign-lock-hotpath-14a0ea4.md`, `bench/results/lock-hotpath-14a0ea4.txt`,
    `bench/results/lock-hotpath-harness-14a0ea4.sh`;
  * the 14 E276 evidence paths: `bench/results/callgrind-e276-eece6363.txt`,
    `bench/results/profile-e276-base-async-w1.txt`, `bench/results/profile-e276-base-async-w2.txt`,
    `bench/results/profile-e276-base-async-w4.txt`, `bench/results/profile-e276-base-async-w8.txt`,
    `bench/results/profile-e276-head-async-w1.txt`, `bench/results/profile-e276-head-async-w2.txt`,
    `bench/results/profile-e276-head-async-w4.txt`, `bench/results/profile-e276-head-async-w8.txt`,
    `bench/results/cpu-e276-eece6363.txt`, `bench/results/echo-e276-paired.txt`,
    `bench/results/campaign-e276-eece6363.md`, `bench/results/e276-formal-impact.md`,
    `bench/results/e276-clean-verify.txt`;
  * the 14 P280 shared-executor optimization evidence paths: `bench/results/callgrind-p280-f6d09da.txt`,
    `bench/results/profile-p280-base-async-w1.txt`, `bench/results/profile-p280-base-async-w2.txt`,
    `bench/results/profile-p280-base-async-w4.txt`, `bench/results/profile-p280-base-async-w8.txt`,
    `bench/results/profile-p280-head-async-w1.txt`, `bench/results/profile-p280-head-async-w2.txt`,
    `bench/results/profile-p280-head-async-w4.txt`, `bench/results/profile-p280-head-async-w8.txt`,
    `bench/results/cpu-p280-f6d09da.txt`, `bench/results/echo-p280-paired.txt`,
    `bench/results/campaign-p280-f6d09da.md`, `bench/results/p280-formal-impact.md`,
    `bench/results/p280-clean-verify.txt`;
  * the 16 additional merged `release/0.26.0` and authorized integration paths:
    `LeanIn/Async.lean`, `LeanIn/Runtime/Net.lean`, `ROADMAP.md`, `docs/async-guide.md`,
    `docs/design/07-compiled-machines.md`, `docs/design/12-machine-spec.md`, `docs/interface.md`,
    `docs/design/02-sharing.md`, `tests/direct-machine-fast-path-contract.md`,
    `tests/direct-machine-fast-path-contract.sh`, `tests/dogfood-census-contract.md`,
    `tests/dogfood-census-contract.sh`, `tests/echo-allocation-contract.md`,
    `tests/echo-allocation-contract.sh`, `tests/machine-direct-connection-contract.md`,
    `tests/machine-direct-connection-contract.sh`;
  * the 4 stop-drain-owned paths: `tests/stop-drain-contract.md`, `tests/stop-drain-contract.sh`,
    `docs/design/05-cancellation.md`, `docs/design/06-io-and-timers.md`;
  * the 55 baseline branch paths already changed at base `eece636`:
    `LeanIn/Model/RuntimeContract.lean`, `README.md`, `bench/results/c275-buckets.py`,
    `bench/results/c275-cpu-probe.py`, `bench/results/c275-profile-harness-3bd6967.sh`,
    `bench/results/callgrind-c275-3bd6967.txt`, `bench/results/campaign-c275-3bd6967.md`,
    `bench/results/cpu-c275-3bd6967.txt`, `bench/results/echo-c275-3bd6967-w1.txt`,
    `bench/results/echo-c275-3bd6967-w2.txt`, `bench/results/echo-c275-3bd6967-w4.txt`,
    `bench/results/echo-c275-3bd6967-w8.txt`, `bench/results/profile-c275-async-w1.txt`,
    `bench/results/profile-c275-async-w2.txt`, `bench/results/profile-c275-async-w4.txt`,
    `bench/results/profile-c275-async-w8.txt`, `bench/results/profile-c275-ceiling-server.txt`,
    `bench/results/profile-c275-client-async-w8.txt`, `bench/results/profile-c275-client-ceiling.txt`,
    `bench/results/profile-c275-cps-w1.txt`, `bench/results/profile-c275-cps-w8.txt`,
    `bench/results/profile-c275-vm-w1.txt`, `docs/decisions.md`, `docs/design/00-glossary.md`,
    `docs/design/04-pinning.md`, `docs/design/13-runtime-contract.md`,
    `docs/design/15-native-verification-spike.md`, `docs/design/16-machine-entry-spike.md`,
    `docs/design/09-proofs.md`, `docs/introduction.md`, `docs/releases/0.27.0.md`,
    `AGENTS.md`, `c/sync_core.c`, `docs/design/03-synchronization.md`,
    `tests/sync-core-channel-trace-contract.md`, `tests/sync-core-channel-trace-contract.sh`,
    `tests/sync-core-channel-trace-driver.c`, `docs/notes/LeanIn_RawRegistry_Theory.md`,
    `docs/pinned-conn.md`, `docs/primitive-theory.md`, `docs/proof-strategy.md`,
    `docs/releases/0.26.0.md`, `docs/releases/0.26.1.md`, `lakefile.lean`,
    `tests/compiled-item-guard-contract.md`, `tests/compiled-item-guard-contract.sh`,
    `tests/formal-impact-contract.md`, `tests/formal-impact-contract.sh`,
    `tests/lower-layer-contract.md`, `tests/lower-layer-contract.sh`,
    `tests/native-registration-contract.md`, `tests/native-registration-contract.sh`,
    `tests/native-registration-driver.c`, `tests/pinned-caller-owned-serve-contract.md`,
    `tests/pinned-caller-owned-serve-contract.sh`.
  Any path outside it fails the Then (`exit 1`).
* **Isolated-archive setup difference.** When `.git` is absent, the changed-path allowlist and base-commit
  count check are skipped and the selector still passes the protected-hash, `c/netuv.c` count-23 and
  removed-hook checks; its success line states that the allowlist check was skipped. When `.git` exists, git
  availability, repository usability and the base commit are required (otherwise setup `exit 2`).
* **Status.** `0` all applicable assertions hold; `1` a hash, count, removed-hook or allowlist assertion fails;
  `2` a required file/section or `.git` prerequisite (git, repository, base commit) is missing or malformed.

**Base observation and `new surface` classification.** At `c4373a6` (isolated base tree/commit, no
worktree changes):

1. **Absence evidence (role: absence).** `tests/lock-executor-hotpath-contract.md` and
   `tests/lock-executor-hotpath-contract.sh` (and the `SCOPE` selector) are absent; no
   `bench/results/lock-hotpath-*` files exist at base; the equivalent-exposure search over `LeanIn/`,
   `tests/` and `docs/` for `lock-hotpath|SCOPE selector|changed-path allowlist|protected-surface pin`
   returns zero lines (and related `lock-hotpath|14a0ea4|evidence-pin` searches return zero lines).
2. **Detector-validity control (role: detector-validity-control, separate from absence).** At the same base,
   the same source-search detector on known-present `public-wake|publicwake|publicWake` terms finds 88 lines
   in `LeanIn tests`; the existing controls invocation boundary `lake exe controls --public-wake PWC4` emits
   exactly one `record:publicwake|case=PWC4|...` record. These show the search and invocation/record detectors
   find present artifacts rather than matching nothing.
3. Classification: **`new surface`**. No pre-change assertion red is claimed or manufactured and no cut is
   staged; the pin is accepted when green on the final bytes.

**Mock shape.** None. The check reads repository files and, when present, runs read-only git queries; it
reaches no network service, model, clock or external system and runs no build or controls executable.

## Interface boundary

The controls live in `LeanIn/Test/Control.lean` as `--lock-hotpath <LH1|LH2|LH3|LH4|LH5|LH6>` and use only public
imports and public operations: `Sched.Executor` (`new`, `snapshot`, `observe`, `carrierSnapshots`,
`tryPushInjectRaw`, `stop`, `ownerStop`, `ownerStop.register`, `isStopping`,
`snapshot.held/parked/stopping`), `Runtime.run`, `Runtime.startCarriers`, `Runtime.runCarriers`,
`Runtime.Spawn.spawn`, `Runtime.sharedPush`, `Runtime.Hooks.new`, `Runtime.Leaf.awaitSignal`,
`Runtime.Io.takeover/driveOnce/releaseDriver`, `Carriers.loopObservations`,
`LeanIn.Task.Async.spawn/await`, `LeanIn.Task.Join.new/value?/resolve`, `LeanIn.Task.Cancel.new`,
`LeanIn.Task.Sync.Channel.new/send/recv/close`, and `LeanIn.Task.Item.ofAction`; LH6 additionally uses public
`Runtime.startCarriers`, `Carriers.join`, `Executor.ownerStop` register/cancel,
`Executor.tryPushPinnedRaw`, `Executor.tryPushInjectRaw`, `Executor.stop`, `Runtime.runCarriers` and
`Executor.snapshot`. `LeanIn/Exe/Controls.lean`
documents the mode and routes it through the existing fall-through to `LeanIn.Test.main`. No production
behavior seam is added for the controls.
