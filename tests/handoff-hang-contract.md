# Handoff hang contract — bounded `handoff-matrix` selections

The behaviour contract for the bounded SPSC `handoff-matrix` selections of `perfDispatch` is
pinned by this page and its adjacent shell fixture, `tests/handoff-hang-contract.sh`. Run one
scenario per invocation from the repository root:

```sh
nix develop -c bash tests/handoff-hang-contract.sh HH1
nix develop -c bash tests/handoff-hang-contract.sh HH2
nix develop -c bash tests/handoff-hang-contract.sh HH3
```

The fixture drives only the external boundary: it invokes the built `perfDispatch` executable
from the repository root and observes its stdout, stderr and exit status. No check calls an
internal Lean entry point, reaches a network service or model, or uses a live clock as evidence.
Timing fields are diagnostic record fields only: every assertion binds parsed key/value structure,
field order, knob values, count identities, percentile ordering (`p50Ns <= p99Ns <= p999Ns`),
exit statuses and stdout/stderr separation. No assertion compares an elapsed duration, `nsPerOp`,
process CPU/wall value or percentile magnitude against a bound, and no assertion claims a ratio
between rows or a reliability guarantee.

Fixture paths: `tests/handoff-hang-contract.md` (this page) and
`tests/handoff-hang-contract.sh`. Implementation surface under check:
`LeanIn/Exe/PerfDispatch.lean` (`handoff-matrix` SPSC handoff and wake path on the `shared-to-pinned`
route, including `SpscConsumer.arm`, `SpscRing.queuedCount`, `SpscConsumer.drain`, `tryTake`,
`SpscProducer.tryOffer`, `SpscConsumer.deliverWake` and `ownerPush`).

## Exit status

| Exit | Meaning |
| --- | --- |
| `0` | Every assertion of the selected scenario holds. |
| `1` | The selected scenario's own `Then` assertion fails: wrong `perfDispatch` exit `0`/`1`, absent/repeated/malformed record, wrong field order or value, count mismatch, percentile misorder, or unexpected stdout/stderr. |
| `2` | Setup or observation failure before or around the assertion: build failure, missing executable, scratch failure, invalid selector or environment, `perfDispatch` exit `2` for bad arguments/setup, or a watchdog expiry. A watchdog bounds a hang only; it is never a scenario pass or an assertion red. |

Any unknown or missing selector is a setup error (exit 2) with usage on stderr.

## Common record grammar

Every successful record invocation prints exactly one `bench|...` line on stdout, ending with one
trailing newline, prints nothing on stderr, and exits 0. The required 19-token prefix is, in exact
order:

```text
bench|protocol=1|repeat=<r>|scenario=handoff-matrix|mode=cps|iterations=<N>|wallNs=<n>|nsPerOp=<n>|processWallMs=<n>|processCpuUserMs=<n>|processCpuSysMs=<n>|processCpuMs=<n>|cores=<n>|pinning=<s>|commit=<s>|kernel=<s>|cpuPlatform=<s>|loadBefore=<s>|loadAfter=<s>
```

The exact optional chain after `loadAfter` is:

```text
workers, streams, capacity, burst, route, handoff, contention, tail, dispatched, completed, samples, p50Ns, p99Ns, p999Ns
```

Parsing and binding rules shared by every positive record assertion:

- The record is split on `|`; the first token is exactly `bench`; every following token is
  `key=value` with a nonempty value, each expected key appearing exactly once in the exact order
  above. Missing, extra, reordered, duplicated or empty fields fail.
- `protocol` is `1`; `scenario` is `handoff-matrix`; `mode` is `cps`; `repeat` and `iterations`
  bind the invocation. Required numeric fields (`protocol`, `repeat`, `iterations`, `wallNs`,
  `nsPerOp`, `processWallMs`, `processCpuUserMs`, `processCpuSysMs`, `processCpuMs`, `cores`) are
  nonnegative decimal digits; `pinning`, `commit`, `kernel`, `cpuPlatform`, `loadBefore` and
  `loadAfter` are nonempty. `commit` is
  `4dd72814632a7da5ac50fe2e0bf93ab411ca4091`, passed explicitly on every invocation. Numeric values
  of timing fields are never otherwise bounded, compared across rows, or used as evidence.
- `workers`, `streams`, `capacity`, `burst`, `route`, `handoff`, `contention` and `tail` bind the
  requested knobs. `contention` is `0` or `1` and equals the requested value. `workers >= 2`.
- `dispatched == completed == iterations * burst` and `samples == iterations`.
- `p50Ns`, `p99Ns` and `p999Ns` are nonnegative decimal digits and ordered
  `p50Ns <= p99Ns <= p999Ns`. Their magnitudes are never compared with a threshold or across rows.
- Absent, repeated, extra or malformed stdout, nonempty stderr, a nonzero exit status, a wrong
  field order or value, a count mismatch or a percentile misorder fails the scenario's own `Then`
  assertion (fixture exit 1). `perfDispatch` exit 2 for bad arguments or setup is a fixture setup
  error (fixture exit 2), not a `Then` failure.

## Watchdogs and cleanliness

- `HH_WATCHDOG` bounds each `perfDispatch` invocation in positive integer seconds (default 30);
  `HH_BUILD_WATCHDOG` bounds the `perfDispatch` build in positive integer seconds (default 1800).
  The accepted form for both variables is positive integer seconds (`^[1-9][0-9]*$`); a
  non-numeric, zero or negative value is a setup error (exit 2) naming the variable and value, and
  a missing GNU `timeout` on `PATH` is likewise a setup error (exit 2). The fixture builds
  `.lake/build/bin/perfDispatch` through `lake build perfDispatch` under the build watchdog before
  running any row. A shorter `HH_WATCHDOG` may be used for a bounded base observation; the default
  applies to the fixed-tree run.
- A GNU `timeout` expiry (status 124 or 137) exits the fixture with status 2, naming the invocation
  row and the bound. It is never accepted as a `Then` pass and never reported as an assertion red.
- The fixture clears inherited `BENCH_DISPATCH_*` environment variables, keeps all captured
  stdout, stderr and logs in a `mktemp -d` scratch directory removed on exit, writes no tracked
  file (build output under `.lake` is ignored), and compares `git status --porcelain` before and
  after invocations in a git work tree; any tracked-path change is a setup error (exit 2).
- Mock/stub shape: none. Every row uses the real built `perfDispatch` executable on the host; no
  network, model or live-clock evidence is used.

## Base observation and classification at `810d7e2`

At base revision `810d7e268a19bede8dc355fa4a9765e617102ab6`, the `handoff-matrix` scenario, its
CLI knobs (`--scenario`, `--mode`, `--iterations`, `--repeat`, `--workers`, `--streams`,
`--capacity`, `--burst`, `--route`, `--handoff`, `--contention`, `--tail`, `--commit`) and the
`bench|...` record boundary all exist and are advertised; the base code exhibits a
non-deterministic lost-wake hang on that existing boundary. The base observation is:

- the exact HH1 knob selection at `--iterations 2000` hung 6/6 under a 2 s bound;
- the exact selection at `--iterations 200` timed out 1/5 when run alone and 1/4 when run in
  parallel;
- a backtrace captured all four carrier threads parked in `LeanIn.Sched.Executor.park` on `e.cv`
  with the main thread in `Executor.waitFinished` and no queued work.

Classification: **non-deterministic pre-fix hang at an existing advertised boundary**. It is not an
assertion-level red (no deterministic `Then` assertion fails), not an absent surface (the route,
knobs and record format exist at base), not a greenfield boundary hang (the boundary exists and
the hang is probabilistic), and not blocked by a prerequisite. The accepted evidence form is a
normal-path contract plus focused source review of the SPSC wake failure branch: the normal-path
contract pins the public record outcome on the fixed tree, focused source review and executable
typecheck cover the protocol failure branch, and bounded runs do not prove the absence of rare
races beyond the exercised invocations.

A base copy of these same fixture bytes may complete a row or exit 2 with a watchdog-bounded hang
observation naming the row and bound, depending on the non-deterministic hang; neither outcome is
an assertion red and a passing base row is not evidence about the fixed tree. No reconstructed cut
is staged and no failure is manufactured. On the fixed tree the same bytes are expected to exit 0
for HH1, HH2 and HH3.

## HH1 — exact selection completes and emits one strict record

- **Actor:** benchmark operator invoking the built `perfDispatch` executable from the repository
  root.
- **Boundary:** `perfDispatch` stdout, stderr and exit status for one `handoff-matrix` invocation.
  No internal Lean entry point is called.
- **Given:** the built `perfDispatch` from the tree under work.
- **When:** the operator runs

  ```sh
  .lake/build/bin/perfDispatch --scenario handoff-matrix --mode cps --iterations 200 --repeat 1 --workers 4 --streams 4 --capacity 64 --burst 8 --route shared-to-pinned --handoff spsc --contention 0 --tail none --commit 4dd72814632a7da5ac50fe2e0bf93ab411ca4091
  ```

- **Then:** the invocation exits 0, prints nothing on stderr, and prints exactly one strict
  `handoff-matrix` record with the required prefix and optional chain, binding `iterations=200`,
  `repeat=1`, `workers=4`, `streams=4`, `capacity=64`, `burst=8`, `route=shared-to-pinned`,
  `handoff=spsc`, `contention=0`, `tail=none`,
  `commit=4dd72814632a7da5ac50fe2e0bf93ab411ca4091`, `dispatched=1600`, `completed=1600`,
  `samples=200`, and ordered percentiles `p50Ns <= p99Ns <= p999Ns`.
- **Why:** pins completion and the public record for the exact `shared-to-pinned` SPSC selection
  that exhibits the lost-wake hang at base.
- **Limits:** no timing magnitude, elapsed duration, `nsPerOp` or cross-row ratio is bounded or
  compared; a single bounded run does not establish race freedom.
- **Base observation:** non-deterministic; at `iterations 200` the base selection timed out 1/5
  single and 1/4 parallel. A base-copy run may pass or exit 2 with a bounded hang; passing at base
  is non-deterministic base behaviour, not fixed-tree evidence, and a watchdog expiry is not red.
- **Focused command:** `nix develop -c bash tests/handoff-hang-contract.sh HH1`.

## HH2 — bounded stress of the HH1 selection repeated eight times

- **Actor:** benchmark operator invoking the built `perfDispatch` executable from the repository
  root.
- **Boundary:** `perfDispatch` stdout, stderr and exit status for eight `handoff-matrix`
  invocations. No internal Lean entry point is called.
- **Given:** the built `perfDispatch` from the tree under work.
- **When:** the operator runs the HH1 selection with `--iterations 2000` and `--repeat k` for
  `k = 1..8` (eight invocations, each with its own 30 s default watchdog bound), all with
  `--scenario handoff-matrix --mode cps --workers 4 --streams 4 --capacity 64 --burst 8 --route
  shared-to-pinned --handoff spsc --contention 0 --tail none --commit
  4dd72814632a7da5ac50fe2e0bf93ab411ca4091`.
- **Then:** every invocation exits 0, prints nothing on stderr, and prints exactly one strict
  record binding `iterations=2000`, `repeat=k`, `workers=4`, `streams=4`, `capacity=64`,
  `burst=8`, `route=shared-to-pinned`, `handoff=spsc`, `contention=0`, `tail=none`,
  `commit=4dd72814632a7da5ac50fe2e0bf93ab411ca4091`, `dispatched=16000`, `completed=16000`,
  `samples=2000`, and ordered percentiles. A watchdog expiry exits the fixture 2 naming `k` and
  the bound; a wrong exit status, malformed record or violated field fails the fixture with
  status 1.
- **Why:** exercises the exact selection repeatedly under the bounded per-invocation watchdog at
  the iteration count where the base selection hung 6/6 under a 2 s bound.
- **Limits:** bounded to eight invocations; timing fields are parsed for form and percentile
  ordering only and never bounded or compared across rows; passing eight invocations does not
  prove absence of rare races.
- **Base observation:** at `iterations 2000` the base selection hung 6/6 under a 2 s bound. In an
  isolated base copy each hung invocation surfaces as fixture exit 2 naming `k` and the watchdog
  bound; this is a bounded hang observation and never an assertion red. No cut is staged.
- **Focused command:** `nix develop -c bash tests/handoff-hang-contract.sh HH2`.

## HH3 — capacity-8 backpressure and drain-tail bounded rows

- **Actor:** benchmark operator invoking the built `perfDispatch` executable from the repository
  root.
- **Boundary:** `perfDispatch` stdout, stderr and exit status for four `handoff-matrix`
  invocations. No internal Lean entry point is called.
- **Given:** the built `perfDispatch` from the tree under work.
- **When:** the operator runs four bounded invocations with `--scenario handoff-matrix --mode cps
  --iterations 200 --repeat 1 --workers 4 --streams 4 --capacity 8 --route shared-to-pinned
  --handoff spsc --contention 0 --commit 4dd72814632a7da5ac50fe2e0bf93ab411ca4091` and,
  per row:

  1. `--burst 8 --tail none`
  2. `--burst 8 --tail drain`
  3. `--burst 64 --tail none`
  4. `--burst 64 --tail drain`

  Each row has its own 30 s default watchdog bound.
- **Then:** each row exits 0, prints nothing on stderr, and prints exactly one strict record bound
  to `capacity=8`, the row's `burst` and `tail`, `iterations=200`, `repeat=1`, `workers=4`,
  `streams=4`, `route=shared-to-pinned`, `handoff=spsc`, `contention=0`,
  `commit=4dd72814632a7da5ac50fe2e0bf93ab411ca4091`, `dispatched == completed == 200 * burst`
  (`1600` for burst 8 and `12800` for burst 64), `samples=200`, and ordered percentiles. A failing
  row names its row label and fails the fixture with status 1; a watchdog expiry names the row and
  bound and exits the fixture 2.
- **Why:** the changed `.full` branch, `passCount` load/retry and `passAcks` wait are materially
  reached when `burst > capacity`, so capacity 8 with burst 64 forces sustained full backpressure,
  and `tail=drain` reaches the drain-mode branch and drain wake/ack; the burst-8 rows guard the
  drain-mode path when capacity equals burst.
- **Limits:** bounded to four invocations; timing fields are parsed for form and percentile
  ordering only; passing these rows does not prove absence of rare races.
- **Base observation:** the same non-deterministic pre-fix hang on the existing boundary; an
  isolated base copy may complete a row or exit 2 with a watchdog-bounded hang naming the row and
  bound, and neither is an assertion red. No cut is staged.
- **Focused command:** `nix develop -c bash tests/handoff-hang-contract.sh HH3`.
