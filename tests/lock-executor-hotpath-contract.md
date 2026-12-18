# Lock/executor hot-path behavior contract

This contract pins the owner-direct and foreign/control fallback behavior of the public executor, scheduler,
task/channel and default-context driver surfaces at the `controls` boundary:

* owner-thread local queue cycles, priority placement, channel round-trips, two-carrier completion and empty
  post-run residue (`LH1`);
* foreign local-queue and shared-route completion waking a parked owner without a lost wake (`LH2`);
* stop/close/admission refusal, typed channel close settlement and post-stop admitted item drain (`LH3`);
* default-context driver lease owner reentrancy and foreign driver serialization (`LH4`).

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
nix develop -c bash tests/lock-executor-hotpath-contract.sh all
```

The shell builds `controls` once with its own build watchdog, runs `PARSER` (and the record-detector
self-test) before the selected case, then invokes `lake exe controls --lock-hotpath <case>` under
`LEANIN_LOCK_HOTPATH_WATCHDOG` (default 300 seconds). `LEANIN_LOCK_HOTPATH_BUILD_WATCHDOG` (default 1800 seconds)
bounds the single build.

## Exit status

| status | meaning |
| --- | --- |
| `0` | the selected scenario's Then and all same-run controls hold |
| `1` | the selected scenario's Then fails on its record fields or relations |
| `2` | setup before the Then: build or executable failure, watchdog expiration, unknown selector, absent, repeated or malformed record/field, or a failed record-detector control |

A missing or malformed record is a setup failure (`2`), never an assertion result; a present, well-formed record
whose values or relations contradict the Then is `1`.

## Record detector and same-run controls

`tests/lock-executor-hotpath-contract.sh` implements a strict record reader (`parse_record_line`): it requires
the exact prefix, `|` delimiters with no empty or repeated token, exactly one `key=value` per token, nonempty
alphanumeric key and value, unique keys, exact key order and exact case ID. The shell validates every value
syntax and then checks the relational assertions on the parsed fields.

Each invocation runs the detector control before the control executable and on the produced record:

* accepts the four canonical LH1–LH4 records embedded in the shell;
* rejects structural near-misses — missing field, extra field, duplicate key, reordered fields, wrong case ID,
  malformed delimiter, trailing delimiter, empty value, extra `=` and whitespace in a value;
* rejects relation near-misses (`ownerCycles=31` against `completed=96`, `heldAfter=1` in LH2);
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
than elapsed time. No private field or test-only production seam is used.

## Base observation and `new surface` classification

The intended boundary of this contract is the combined `controls --lock-hotpath <case>` record surface. At the
nominated base `c4373a601aeeeda8db413209c01520cfdc202e79`, `LeanIn/Test/Control.lean` has no `--lock-hotpath`
dispatcher branch, `LeanIn/Test/Control.lean` and `LeanIn/Exe/Controls.lean` contain no lock-hotpath mode or
record, and `tests/lock-executor-hotpath-contract.{md,sh}` does not exist. Every LH scenario is therefore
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

## Interface boundary

The controls live in `LeanIn/Test/Control.lean` as `--lock-hotpath <LH1|LH2|LH3|LH4>` and use only public
imports and public operations: `Sched.Executor` (`new`, `snapshot`, `tryPushInjectRaw`, `stop`, `ownerStop`,
`ownerStop.register`, `isStopping`, `snapshot.held/parked/stopping`), `Runtime.run`, `Runtime.runCarriers`,
`Runtime.Spawn.spawn`, `Runtime.sharedPush`, `Runtime.Io.takeover/driveOnce/releaseDriver`,
`LeanIn.Task.Async.spawn/await`, `LeanIn.Task.Join.new/resolve`, `LeanIn.Task.Cancel.new`,
`LeanIn.Task.Sync.Channel.new/send/recv/close`, and `LeanIn.Task.Item.ofAction`. `LeanIn/Exe/Controls.lean`
documents the mode and routes it through the existing fall-through to `LeanIn.Test.main`. No production
behavior seam is added for the controls.
