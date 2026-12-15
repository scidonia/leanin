# Pinned-lane retention instrument scenarios

Behaviour checks for the pinned-lane end-to-end retention instrument in `LeanIn/Exe/PinnedLaneBench.lean`
and its paired runner `tests/pinned-lane-bench.sh`, driven at the public `controls` executable.

```
nix develop -c lake build controls
nix develop -c ./.lake/build/bin/controls --pinned-lane-bench --owner-work 4096 --items 2 --trace-ack
```

Records are pipe-delimited; assertions bind the parsed fields named below, never the presence or order of
tokens in the printed line. Exit 0 is a completed batch or scenario; exit 1 is a runtime failure; exit 2 is a
setup failure and never a measurement.

## Producer staging

The owner-work cycle brackets each delivery with a structural staging protocol:

- The producer signals readiness under the gate mutex (`producerReady`, `readyFor = 1`) before the warm-up and
  measured timers start. The owner waits for that handshake under the gate mutex before `warmupStart`.
- The producer spins at the gate, acquiring and releasing the gate mutex in a tight loop with no condvar
  wait, sleep or clock read. Each accepted attempt pushes the exact item ID while holding the mutex with that
  item's window open and advances `readyFor` to the next item in the same critical section.
- `openWindow` refuses an item the producer is not committed to (`kind=producerNotReady`) before the window
  is advertised. `closeWindow` waits for the accept or a terminal producer defect, so a healthy run cannot
  close an unaccepted window: `kind=windowMissed` cannot be produced by the healthy path.
- `--gate-only` uses the identical ready handshake, spin, open assert and close wait, with the entry itself
  as its one accepted action and its owner ready wait before its timer. `--work-only` has no producer and is
  unchanged. Owner-work and gate-only records carry `staging=producerSpinReady`.

The driver's affirmative control is the staged-break seam `PINNED_LANE_BENCH_STAGE_BREAK`, read only in
owner-work mode: `no-ready` withholds the ready handshake, `drop-push-at=<k>` withholds item `k`'s push, and
any other value is refused naming the variable. Both staged breaks must be classified as setup failures,
never as measurement rows.

## Scenarios

### PB1 — trace acknowledgement order

**Actor.** A developer or runbook operator invoking the public `controls` executable.
**Boundary.** The executable's stdout and exit status.
**Outcome.** Exit 0 and a `pinnedbenchtrace` record whose parsed `observed` field equals
`push1>take1>ack1>push2>take2>ack2`.

```
nix develop -c ./.lake/build/bin/controls --pinned-lane-bench --owner-work 4096 --items 2 --trace-ack
```

### PB2 — owner-work measured phase counts

**Actor.** A developer or runbook operator invoking the public `controls` executable.
**Boundary.** The executable's stdout and exit status.
**Outcome.** Exit 0 and exactly one `pinnedbench|load=owner-work` record whose parsed fields bind both phases:
`warmupWindows=500`, `warmupEntries=500`, `measuredWindows=3000`, `measuredEntries=3000`,
`totalWindows=3500`, `totalEntries=3500`, `staging=producerSpinReady`, and a positive `nsPerDelivery` equal
to `elapsedNs / items`.

```
nix develop -c ./.lake/build/bin/controls --pinned-lane-bench --owner-work 4096 --warmup-items 500 --items 3000 --warmup-seconds 1 --sample-seconds 3
```

### PB3 — staged missing-ready is classified as setup

**Actor.** A developer or runbook operator invoking the public `controls` executable with the staged break.
**Boundary.** The executable's stdout and exit status.
**Outcome.** Exit 2 and a `pinnedbenchpairingerror` record whose parsed `load` is `owner-work` and parsed
`kind` is `producerNotReady`; no `pinnedbench|load=` measurement row.

```
PINNED_LANE_BENCH_STAGE_BREAK=no-ready nix develop -c ./.lake/build/bin/controls --pinned-lane-bench --owner-work 4096 --items 2
```

### PB4 — staged withheld push is classified as setup

**Actor.** A developer or runbook operator invoking the public `controls` executable with the staged break.
**Boundary.** The executable's stdout and exit status.
**Outcome.** Exit 2 and a `pinnedbenchpairingerror` record whose parsed `load` is `owner-work`, parsed
`kind` is `stagedProducerDrop` and parsed `itemId` is `2`; no `pinnedbench|load=` measurement row.

```
PINNED_LANE_BENCH_STAGE_BREAK=drop-push-at=2 nix develop -c ./.lake/build/bin/controls --pinned-lane-bench --owner-work 4096 --warmup-items 1 --items 2
```

### PB5 — an unknown staging value is refused

**Actor.** A developer or runbook operator invoking the public `controls` executable with a mistyped
staging value.
**Boundary.** The executable's stdout, stderr and exit status.
**Outcome.** A nonzero exit whose diagnostic names `PINNED_LANE_BENCH_STAGE_BREAK`; no measurement row.

```
PINNED_LANE_BENCH_STAGE_BREAK=bogus nix develop -c ./.lake/build/bin/controls --pinned-lane-bench --owner-work 4096 --items 2
```

The runner self-test exercises the healthy cycle, PB3, PB4 and PB5 in one invocation:

```
nix develop -c env PINNED_LANE_BENCH_STAGE_TEST=1 bash tests/pinned-lane-bench.sh
```

## Pool-mutex modes

### Pool step — `--pool-step [--workers N]`

`--pool-step --iterations N` runs one executor with `N` spawn+await tasks through `Runtime.run` (default
`N = 10 000`), timed by one monotonic span, and develops its instruction attribution from callgrind over that
same production path: the driver runs the executable as a child under `valgrind --tool=callgrind` at `N` and
at `0` steps, annotates both profiles with `callgrind_annotate --auto=no --threshold=100`, and prints the
startup-cancelled self-cost sum per production symbol bucket (pool owner verbs, tick, steal/flush, inject
sections, Join/Cancel/spawn-counter, item alloc/apply, plus mutex primitives and the remainder), with the
total and the steps count. `--warmup-items`, `--warmup-seconds` and `--sample-seconds` cap the wall phases and
never the profiled children; a phase overrun is a setup failure. Running the mode under an enclosing
callgrind profile takes the no-nested-profiler branch and prints the wall record with
`instructionSource=externalCallgrind`.

`--workers N` (with `N >= 2`) selects the multi-worker variant. Its step drives a multi-worker executor's
victim worker `0` and thief worker `1`: a producer places two items into the victim's ring, the thief calls
`Executor.stealInto 1 0` and takes the ring item, and four owner `Executor.takeReport`s alternate
`Executor.spawnInto` slot items so the fourth take flushes the spent slot to the shared list; the flushed
item is drained from the inject before the next step. Every step therefore records one real steal and one
real flush, and the run reports its `steals` and `flushes` counts. A positive step count that records zero
steals, or zero flushes, is a setup defect (exit 2) rather than a measurement, so a blind zero-bucket workload
cannot recur. The multi-worker callgrind child runs with `--separate-callers=1`, and the record's
`victimCellMutexPerStep` bucket explicitly attributes the victim cell's mutex path — `OwnerCell` mutex/state
verbs and the `BaseMutex` lock/unlock and state references called from the steal/flush/owner-take victim-cell
paths — rather than leaving them in the unassigned shared-primitive bucket; `stealFlushPerStep` keeps the
steal/flush wrapper symbols themselves.

```
nix develop -c lake exe controls --pinned-lane-bench --pool-step --iterations 200
nix develop -c lake exe controls --pinned-lane-bench --pool-step --workers 2 --iterations 200
```

Exit 0 with one `pinnedbench|load=pool-step` record carrying `steps=N`, `items=N`, `totalInstructions`,
`totalPerStep`, every bucket `...PerStep` field, `instructionSource=callgrindSlope` and
`bucketBasis=callgrindSelfCostSymbolBuckets`. The multi-worker record additionally carries `workers=N`,
nonzero `steals` and `flushes`, `callerAttribution=separateCallers1`, and `victimCellMutexPerStep`. A missing
`valgrind` or `callgrind_annotate`, a failing child, a zero steal or flush count in the multi-worker variant,
or a non-positive `--iterations` is a refusal or a setup failure, never a measurement row.

### Pool pair — `--pool-pair`

`--pool-pair` runs four interleaved arms in ONE invocation: the production owner cell pair
(`OwnerCell.lockOwner`/`getOwner`/`setOwner`/`unlockOwner` around `Pool.submit` and `Pool.take`), a bare
`Std.BaseMutex` lock/unlock calibration (two lock/unlock pairs per owner pair), a private `IO.Ref`
calibration carrying the same pool submit/take pair, and a thief arm that prefills a victim cell's ring
outside the timed span and performs one `Executor.stealInto` per op against that populated victim cell. The
arm order alternates forward and reverse across the `--pairs` interleaved pairs (default 9) and each arm
times `--iterations` ops per span (default 20 000) with one monotonic span. The record prints each arm's
minimum and median elapsed and per-pair (per-steal for the thief arm) values, and ratios computed only from
this invocation's own minima and medians, including the thief arm's ratios against the production owner
pair; the two calibration arms are instrument constants, not production claims.

```
nix develop -c lake exe controls --pinned-lane-bench --pool-pair --iterations 2000 --pairs 3
```

Exit 0 with one `pinnedbench|load=pool-pair` record carrying `arms=4`, `order=alternatingForwardReverse`,
the per-arm `...MinElapsedNs`, `...MedianElapsedNs`, `...MinNsPerPair` and `...MedianNsPerPair` fields for
the three owner/calibration arms, the thief arm's `thiefMinNsPerSteal` and `thiefMedianNsPerSteal` fields,
and the same-run ratio fields including `minRatioThiefOverProduction`, `medianRatioThiefOverProduction`,
`minRatioProductionOverThief` and `medianRatioProductionOverThief`. A production, private-ref or thief-victim
pool left non-empty is a setup failure.

### Mode separation

`--pool-step`, `--pool-pair`, `--component-take` and `--owner-work` are separate modes: combining any two,
adding another mode's option (such as `--pairs` on `--pool-step`, or `--workers` outside `--pool-step`), an
unknown flag, or `--work-only` / `--gate-only` / `--trace-ack` outside `--owner-work` is refused rather than
ignored.

## Falsify versus establish

The instrument **falsifies** a candidate whose pinned-lane delivery path regresses relative to a baseline
binary under the same harness, the same host conditions and the frozen protocol (eight of nine positive
pairs and `median(delta) > IQR(delta)`).

The instrument **does not establish** an absolute uncontended gate or delivery cost. The producer's staging
spin adds mutex contention to the owner's gate acquisitions; the timing includes that staging cost common to
both arms. `gateOnlyNsPerCycle - workOnlyNsPerCycle` estimates the gate overhead including staging, and
`deliveryShareNsPerDelivery = phaseNsPerDelivery - gateOnlyNsPerCycle` is context, never a gate. A starved
host either exceeds a phase cap (setup exit 2) or measures the handoff inside the window honestly. A direct
invocation without the runner's external watchdog has no other bound: if the producer task never runs, the
owner blocks indefinitely at the ready wait or at the close.

A green run establishes only that the placement held on that host under that load; it is not a proof of the
placement on all hosts. The record's `staging=producerSpinReady`, binary SHA-256 values, `harnessSha256` and
`gitHead`/commit fields are the provenance that pins what was measured.

The pool-step attribution measures instructions of the production code path under callgrind; callgrind
serialises threads, so it attributes instructions, not live contention. In single-worker mode its buckets are
self-cost symbol sums, so a shared primitive called by several sites (the mutex primitives) is reported in
its own bucket rather than assigned to one site. The multi-worker mode is the explicit exception for the pool
cell: its callgrind child separates callers (`--separate-callers=1`), and `victimCellMutexPerStep` attributes
the steal/flush/owner-take path's victim cell mutex (its `OwnerCell` mutex/state verbs and the `BaseMutex`
lock/unlock and state references called from those paths) rather than folding that mutex share into the
shared-primitive bucket, while `stealFlushPerStep` keeps the steal/flush wrapper symbols. The pool-pair
calibration arms bound what a lock-free owner path could save; the thief arm prices one `Executor.stealInto`
against a populated victim cell; neither measures a production claim, and their ratios are meaningful only
within the invocation that printed them.
