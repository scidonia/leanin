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
