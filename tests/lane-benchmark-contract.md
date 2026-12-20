# Lane benchmark contract — behaviour checks

The benchmark scenario contract for `perfDispatch`, `bench/dispatch.sh` and the native-sync C-direct
helper is pinned by this page and its adjacent shell fixture, `tests/lane-benchmark-contract.sh`.
Run one scenario per invocation from the repository root:

```sh
nix develop -c bash tests/lane-benchmark-contract.sh LB1
nix develop -c bash tests/lane-benchmark-contract.sh LB2
nix develop -c bash tests/lane-benchmark-contract.sh LB3
nix develop -c bash tests/lane-benchmark-contract.sh LB4
nix develop -c bash tests/lane-benchmark-contract.sh LB5
nix develop -c bash tests/lane-benchmark-contract.sh LB6
nix develop -c bash tests/lane-benchmark-contract.sh LB7
nix develop -c bash tests/lane-benchmark-contract.sh LB8
```

The fixture drives only external boundaries: the built `perfDispatch` executable, `bench/dispatch.sh`
and the helper built from `tests/lane-benchmark/native-sync-direct.lean`, observing their stdout,
stderr and exit status. No check calls an internal Lean entry point, reaches a network service or model,
or reads a live clock as evidence. Timing fields are diagnostic record fields only: every assertion
binds parsed key/value structure, field order, knob values, count identities, percentile ordering
(`p50Ns <= p99Ns <= p999Ns`), exit statuses and stdout/stderr separation. No assertion compares an
elapsed duration, `nsPerOp`, process CPU/wall value or percentile magnitude against a bound, and no
assertion claims a ratio between rows.

Fixture paths: `tests/lane-benchmark-contract.md` (this page) and
`tests/lane-benchmark-contract.sh`. Implementation surfaces under check: `LeanIn/Exe/PerfDispatch.lean`,
`bench/dispatch.sh`, and the native-sync helper source `tests/lane-benchmark/native-sync-direct.lean`.

## Exit status

| Exit | Meaning |
| --- | --- |
| `0` | Every assertion of the selected scenario holds. |
| `1` | The selected scenario's own `Then` assertion fails (record contract, knob binding, count identity, percentile ordering, refusal class or affirmative control). |
| `2` | Setup failure before or around the assertion: build failure, missing executable or helper, scratch failure, or a watchdog timeout. A watchdog bounds a hang only; it is never a scenario pass or an assertion red. |
| `3` | Base observation established: the three base roles of a `base-LB1`…`base-LB8` selector each hold (`base-LB1`…`base-LB6` at `c893760`; `base-LB7` at `2e95c3a`; `base-LB8` at `93e6b96`). |

Any unknown or missing selector is a setup error (exit 2) with usage on stderr.

## Common record grammar

Every successful record invocation prints one `bench|...` line on stdout and exits 0; multi-selection
driver invocations print one line per selection in selection order and nothing else on stdout (build and
skip diagnostics go to stderr). The required 19-token prefix is, in exact order:

```text
bench|protocol=1|repeat=<r>|scenario=<name>|mode=<m>|iterations=<N>|wallNs=<n>|nsPerOp=<n>|processWallMs=<n>|processCpuUserMs=<n>|processCpuSysMs=<n>|processCpuMs=<n>|cores=<n>|pinning=<s>|commit=<s>|kernel=<s>|cpuPlatform=<s>|loadBefore=<s>|loadAfter=<s>
```

Scenario-specific optional fields follow `loadAfter` in these exact orders:

| scenario | optional fields in exact order |
| --- | --- |
| `dispatch` | `workers, streams, variant, outcomeCell, dispatched, completed, samples, p50Ns, p99Ns, p999Ns` |
| `lifecycle-join`, `lifecycle-rawcell`, `lifecycle-outcome`, `lifecycle-spawn-cancel` | `workers, streams, completed, samples, p50Ns, p99Ns, p999Ns` |
| `handoff-dispatch` | `workers, streams, capacity, burst, arm, path, wakeMode, tail, dispatched, completed, samples, p50Ns, p99Ns, p999Ns` |
| `handoff-matrix` | `workers, streams, capacity, burst, route, handoff, contention, tail, dispatched, completed, samples, p50Ns, p99Ns, p999Ns` |
| `native-sync` | `family, path, case, waiters, completed, samples, p50Ns, p99Ns, p999Ns` |
| `machine-fastpath` | `operator, completed, samples, p50Ns, p99Ns, p999Ns` |

Parsing and binding rules shared by every positive record assertion:

- The record is split on `|`; the first token is exactly `bench`; every following token is
  `key=value` with a nonempty value, each expected key appearing exactly once in the exact order
  above. Missing, extra, reordered, duplicated or empty fields fail.
- `protocol` is `1`; `scenario`, `mode`, `repeat` and `iterations` bind the invoked selection.
  Required numeric fields (`wallNs`, `nsPerOp`, `processWallMs`, `processCpuUserMs`,
  `processCpuSysMs`, `processCpuMs`, `cores`) are nonnegative decimal digits; `pinning`, `commit`,
  `kernel`, `cpuPlatform`, `loadBefore` and `loadAfter` are nonempty. The numeric values of timing
  fields are never otherwise bounded or compared.
- `p50Ns`, `p99Ns` and `p999Ns` are nonnegative decimal digits and ordered `p50Ns <= p99Ns <= p999Ns`.
  Their magnitudes are never compared with a threshold or across rows.
- Count identities and knob bindings per scenario:
  - `handoff-dispatch`: `dispatched == completed == iterations * burst`, `samples == iterations`;
    `workers, streams, capacity, burst, arm, path, wakeMode, tail` bind the requested knobs; `path=ffi`
    requires `workers=1`, `streams=1`, `wakeMode=none`; public rows record the selected wake
    (`scheduler`, `native-poll` or `external`).
  - `handoff-matrix`: `dispatched == completed == iterations * burst`, `samples == iterations`;
    `workers, streams, capacity, burst, route, handoff, contention, tail` bind the requested knobs;
    `contention` is `0` or `1` (`off` → `0`, `on` → `1`); `workers >= 2`.
  - `native-sync`: `completed == iterations`, `samples == iterations`; `family, path, case, waiters`
    bind the requested knobs; `path=public` from `perfDispatch`, `path=c-direct` from the helper;
    `mode` is the requested `async` or `cps`.
  - `dispatch`: `dispatched == completed == samples == iterations`; `workers, streams, variant,
    outcomeCell` bind the requested knobs.
  - lifecycle scenarios: `completed == samples == iterations`; `workers, streams` bind the requested
    knobs.
  - `machine-fastpath`: `completed == iterations`, `samples == iterations`; `mode` is the requested
    `async`, `cps` or `direct`; `operator` binds `spawn`, `select`, `channel` or `timer`.
- Refusal invocations exit 2, print no `bench|` line or other byte on stdout, and print a nonempty
  stderr diagnostic naming the rejected option, pair or value. Executable verification failure exits 1
  with empty stdout; positive scenarios verify values through exit 0 and the returned record, and do not
  induce timing conditions.

## Base observation at `c893760` (`base-LB1`…`base-LB6`)

LB1–LB6 are classified `new surface` at revision `c893760`: the external boundaries they drive (the
three new `perfDispatch` scenarios, their driver options, the helper and its `path=c-direct` records)
are genuinely absent at that revision under any name. `base-LB7` is a separate `new surface`
observation at commit `2e95c3a` for the campaign artifact boundary; its selector emits
`lb|role=...|scenario=LB7|baseCommit=2e95c3a|baseCommitFull=2e95c3a8859c3ba7c62f70b6897ef8422eeb8346|...`
role records and needs no `perfDispatch` build. `base-LB8` is a separate `new surface` observation at
commit `93e6b96` for the `docs/PERFORMANCE.md` §14 boundary; its selector emits
`lb|role=...|scenario=LB8|baseCommit=93e6b96|...` role records and needs no `perfDispatch` build.
The base-LB1–base-LB6 selectors are run in an isolated throwaway checkout extracted with
`git archive c893760 | tar -x -C <mktemp dir>`, base-LB7 in one extracted with
`git archive 2e95c3a | tar -x -C <mktemp dir>`, and base-LB8 in one extracted with
`git archive 93e6b96 | tar -x -C <mktemp dir>`, each with these two fixture files copied into its
`tests/` directory and no implementation change. No reconstructed cut is staged and no failure is
manufactured; the approved contract is pinned green on the final bytes and the base observation
establishes the absent boundary.

Each base selector prints exactly three single-line role records with prefix:

```text
lb|role=<role>|scenario=<LBn>|baseCommit=<base short sha>|<observed key=value fields>
```

and exits 3 when all three roles hold. base-LB1–base-LB6 build `perfDispatch` in the extracted tree
(build failure is setup error exit 2) and use `baseCommit=c893760`; base-LB7 needs no build and uses
`baseCommit=2e95c3a` with `baseCommitFull=2e95c3a8859c3ba7c62f70b6897ef8422eeb8346`; base-LB8 needs
no build and uses `baseCommit=93e6b96`. A role's own assertion failure exits 1; a build or tooling
setup failure exits 2.

The three roles are separate and named:

- **absence-evidence**: the observed base refusal or absent artifact for the intended boundary (unknown
  scenario/option status, empty stdout, named stderr reason, absent list line, absent helper file,
  zero record string), each value bound from the same detector the final scenario uses.
- **detector-validity-control**: the same detector shown green on an existing operation at the same
  revision — the shared record parser accepting an existing `dispatch` record (and lifecycle record
  where named), the list detector finding `scenario|dispatch|modes=cps`, the option detector accepting
  existing driver options, the file-presence detector finding `tests/spsc-handoff/SpscBench.lean`, the
  same `lake env lean --stdin -c`/`lake env leanc` compile/link family building and running a control
  caller, and the merged adapters `SharedWake`, `ExternalWorker`, `WakeRegistration` present in
  `LeanIn/Runtime/Net.lean`. This control cannot stand in for absence evidence.
- **equivalent-exposure-check**: a search over the base implementation surfaces
  (`LeanIn/Exe/PerfDispatch.lean`, `bench/dispatch.sh`, `bench/PROTOCOL.md`, `docs/PERFORMANCE.md`,
  `tests/` excluding these two copied fixture files) for the new scenario names and options, recording
  observed occurrence counts, plus explicit recording of pre-existing non-equivalent surfaces:
  `tests/spsc-handoff/SpscBench.lean` (`spsc-bench|` protocol), `tests/mpsc-handoff/bench.sh`,
  `tests/native-sync*` (native core fixture), `perfBench`'s uncontended `channel`/`mutex`/`semaphore`
  scenarios and the five existing `perfDispatch`/`dispatch.sh` scenarios. Pre-existing legitimate uses
  of `--waiters` by `perfBench` documentation and of `native-sync` in `tests/native-sync*` are recorded
  as non-equivalent exposure, not as the benchmark boundary; the implementation surfaces for
  `perfDispatch` and `bench/dispatch.sh` contain zero new scenario/option occurrences.

## LB1 — handoff-dispatch grammar, axes and values

- **Actor:** benchmark operator invoking the built `perfDispatch` executable and `bench/dispatch.sh`
  from the repository root.
- **Boundary:** executable stdout/stderr/exit status and driver stdout/stderr/exit status for
  `handoff-dispatch` invocations. No internal Lean entry point is called.
- **Given:** the built `perfDispatch` from the tree under work and the driver `bench/dispatch.sh`.
- **When:** the operator runs direct `perfDispatch --scenario handoff-dispatch` rows across arms, paths,
  wake modes, capacities, bursts, workers, streams and tails, and driver selections with `--arm`,
  `--lane-path`, `--wake`, `--capacity`, `--burst`, `--tail` and `--commit`.
- **Then:** each successful row exits 0 and prints exactly one record with the required prefix and
  exact optional chain `workers, streams, capacity, burst, arm, path, wakeMode, tail, dispatched,
  completed, samples, p50Ns, p99Ns, p999Ns`, binding the requested knobs:
  - public `scheduler` arms `spsc, mpsc, channel, home`; `native-poll` arms `spsc, mpsc, channel`;
    `external` arms `spsc, mpsc, channel` (MPSC through the `Mpsc.attachOwner` registration target,
    SPSC through the explicit `SpscConsumer.deliverWake` pump on the external thread, channel through
    an `ExternalWorker` receiver task); FFI `--path ffi` arms `spsc, mpsc, channel` at workers 1,
    streams 1, `wakeMode=none` with no `--wake` flag and no explicit `--wake`;
  - representative capacities 1, 8, 64, 256 (power of two for `spsc`), bursts 1 and 8, workers 1 and
    2, streams 1 and 2, and tails `none, close, drain, cancel` where the arm supports them;
  - `dispatched == completed == iterations * burst` and `samples == iterations`; ordered nonnegative
    percentiles; `path=ffi` implies `workers=1, streams=1, wakeMode=none`; public rows record the
    requested wake mode; `external` rows complete with exit 0 (value verification and clean worker
    teardown);
  - driver selections emit validated records in documented selection order (arms, lane paths with
    public before ffi, capacities, bursts, wake modes, tails, workers, streams, repeats), with `--wake
    all`, `--lane-path all` and `--tail` combinations covering the applicable pairs; `--commit <sha>`
    binds every record's `commit` field.
- **Refusals:** each exits 2 with empty stdout and a stderr diagnostic naming the rejected option or
  pair:
  - executable: `--arm spsc --capacity 3` (non-power-of-two); `--path ffi --arm home`;
    `--path ffi --workers 2`; `--path ffi --streams 2`; `--path ffi --wake scheduler`;
    `--wake native-poll --arm home`; `--wake external --arm home`; `--tail drain --arm home`;
    `--tail cancel --arm mpsc`; `--tail cancel --arm channel`; `--wake external --path ffi`;
  - driver single-explicit invalid pair: `--arm home --lane-path ffi`,
    `--arm home --wake external`, `--arm channel --tail cancel`, `--arm spsc --capacity 3`.
  Driver multi-value/`all` selections filter unsupported combinations with stderr skip notes and emit
  only valid records, failing only if nothing applicable remains.
- **Why:** pins the observable contract of the handoff-dispatch records and refusals before its rows
  are advertised as benchmark evidence.
- **Limits:** timing values (`wallNs`, `nsPerOp`, `process*Ms`, percentile magnitudes) are recorded but
  never bounded or compared; external SPSC is an explicit pump shape, not an autonomous blocking
  consumer; FFI is a single-thread baseline; no network or live clock is used as evidence.
- **Base observation at `c893760` (`base-LB1`):**
  - *absence-evidence:* in the extracted base tree, built `perfDispatch --scenario handoff-dispatch
    --mode cps` exits 2 with empty stdout and stderr naming `unknown scenario 'handoff-dispatch'`;
    base executable flags `--arm spsc`, `--path ffi`, `--capacity 8`, `--burst 1`, `--wake external`
    and `--tail close` each exit 2 as unknown/incomplete arguments; `perfDispatch --list-scenarios`
    prints the five existing scenario lines and no `handoff-dispatch`/`handoff-matrix`/`native-sync`
    line; base `bench/dispatch.sh --scenario handoff-dispatch` exits 2 `unknown scenario`; base driver
    flags `--arm spsc`, `--lane-path ffi`, `--wake external`, `--capacity 1`, `--burst 1` and
    `--tail close` each exit 2 as unknown/incomplete arguments.
  - *detector-validity-control (separate, same detectors):* base `perfDispatch --scenario dispatch
    --mode cps --iterations 20 --commit base` exits 0 and its single record passes the same strict
    parser with `commit=base`; base `bench/dispatch.sh --scenario dispatch --variant inline
    --outcome-cell join --workers 1 --streams 1 --iterations 20` exits 0 with one record passing the
    same parser; the list detector finds `scenario|dispatch|modes=cps|` in both base list outputs; the
    merged adapters `SharedWake`, `ExternalWorker` and `WakeRegistration` are present in
    `LeanIn/Runtime/Net.lean` at base (prerequisite presence control, distinct from new-option absence).
  - *equivalent-exposure-check:* the base `perfDispatch` implementation and driver contain zero
    occurrences of `handoff-dispatch`, `handoff-matrix`, `native-sync`, `--arm`, `--lane-path`,
    `--native-path`, `--family`, `--case` and `--waiters`; base documentation and tests contain zero of
    the two new handoff scenario names and new flags except pre-existing `perfBench` `--waiters`
    documentation and the pre-existing `tests/native-sync*` core fixture; the existing
    `tests/spsc-handoff/SpscBench.lean` (`spsc-bench|`) and `tests/mpsc-handoff/bench.sh` are separate
    fixtures with different protocols and no `perfDispatch`/driver exposure; the five existing
    scenarios cover request/reply and lifecycle shapes only, with no capacity/burst/wake/tail/arm axes.
- **Mock/stub shape:** none. All rows use the real built `perfDispatch` and driver on the host with
  small iteration counts; base probes use the base-built executable and driver.
- **Focused command:** `nix develop -c bash tests/lane-benchmark-contract.sh LB1`
  (base: `nix develop -c bash tests/lane-benchmark-contract.sh base-LB1` in the extracted base tree).
- **Fixture paths:** `tests/lane-benchmark-contract.md`, `tests/lane-benchmark-contract.sh`; sources
  `LeanIn/Exe/PerfDispatch.lean`, `bench/dispatch.sh`.

## LB2 — handoff-matrix grammar, routes, handoffs, contention and tails

- **Actor:** benchmark operator invoking built `perfDispatch` and `bench/dispatch.sh`.
- **Boundary:** executable stdout/stderr/exit and driver stdout/stderr/exit for `handoff-matrix`
  invocations.
- **Given:** the built `perfDispatch` and driver from the tree under work.
- **When:** the operator runs direct valid route × handoff rows across capacities, bursts, workers,
  streams, contention `0`/`1` and applicable tails, and driver selections with `--route`, `--handoff`,
  `--contention off,on`, `--capacity`, `--burst`, `--workers`, `--streams` and `--tail`.
- **Then:** each successful row exits 0 and prints exactly one record with required prefix and exact
  optional chain `workers, streams, capacity, burst, route, handoff, contention, tail, dispatched,
  completed, samples, p50Ns, p99Ns, p999Ns`, binding requested knobs:
  - valid pairs `pinned-to-shared` × `{inline, shared}`, `shared-to-pinned` × `{mailbox, spsc, mpsc}`
    and `external` × `{inline, spsc, mpsc}`, across representative capacities (power-of-two for spsc),
    bursts 1 and 8, workers 2 and 4, streams 1 and 2, contention `0` and `1`, and applicable tails
    (`inline`/`shared`: `none`; `mailbox`: `none, close`; `spsc`: `none, close, drain, cancel`; `mpsc`:
    `none, close, drain`);
  - `dispatched == completed == iterations * burst`, `samples == iterations`, `workers >= 2`,
    `contention` equals `0` for `off` and `1` for `on`, ordered nonnegative percentiles; external route
    rows exit 0 with values verified and worker teardown complete;
  - driver selections emit validated records in documented selection order (routes, handoffs,
    capacities, bursts, contention, tails, workers, streams, repeats), with default workers 2 for
    `handoff-matrix`; `--contention off,on` yields `contention=0` then `contention=1` for each pair;
    `--route all` and `--handoff all` emit only valid pairs with stderr skip notes.
- **Refusals:** each exits 2 with empty stdout and a stderr diagnostic naming the rejected option,
  pair or value:
  - executable invalid route × handoff pairs: `pinned-to-shared` × `spsc`, `shared-to-pinned` ×
    `{inline, shared}`, `external` × `{mailbox, shared}`; invalid `--workers 1`;
  - executable unsupported tails: `inline`/`shared` with `close`, `drain` or `cancel`; `mailbox` with
    `drain` or `cancel`; `mpsc` with `cancel`; unknown tail value; unknown route/handoff values;
    invalid contention value; `spsc` non-power-of-two capacity;
  - driver single-explicit invalid pair, unsupported tail, workers below 2, or spsc non-power-of-two
    capacity; multi-value/`all` selections filter with stderr notes and fail only when nothing
    applicable remains.
- **Why:** pins the matrix axes, field order, count/contention binding and refusal classes at the
  executable and driver boundary.
- **Limits:** no timing magnitude or ratio is asserted; external route worker teardown happens outside
  the measured span; contention is a bounded spin arm (not a threshold test); no network.
- **Base observation at `c893760` (`base-LB2`):**
  - *absence-evidence:* base built `perfDispatch --scenario handoff-matrix --mode cps` exits 2 with
    empty stdout and stderr naming `unknown scenario 'handoff-matrix'`; `--route pinned-to-shared`,
    `--handoff inline` and `--contention 0` each exit 2 as unknown/incomplete arguments;
    `--list-scenarios` has no `handoff-matrix` line; base driver `--scenario handoff-matrix` exits 2
    unknown scenario; driver `--route`, `--handoff` and `--contention` each exit 2 as
    unknown/incomplete arguments.
  - *detector-validity-control:* the same base executable and driver detectors accept an existing
    `dispatch` record (exit 0, strict parse) and find `scenario|dispatch|modes=cps` in both lists; the
    merged adapters `SharedWake`, `ExternalWorker` and `WakeRegistration` are present in
    `LeanIn/Runtime/Net.lean` at base.
  - *equivalent-exposure-check:* base surfaces contain zero occurrences of `handoff-matrix`,
    `--route`, `--handoff`, `--contention` and `--lane-path`; existing `dispatch` variants
    `inline/shared/mailbox` exist with no origin→destination route axis, no contention spin arm, no
    tails and no external-worker route, so they are not equivalent exposure.
- **Mock/stub shape:** none; real built executable and driver with small iteration counts; no network.
- **Focused command:** `nix develop -c bash tests/lane-benchmark-contract.sh LB2`
  (base: `nix develop -c bash tests/lane-benchmark-contract.sh base-LB2`).
- **Fixture paths:** `tests/lane-benchmark-contract.md`, `tests/lane-benchmark-contract.sh`;
  sources `LeanIn/Exe/PerfDispatch.lean`, `bench/dispatch.sh`.

## LB3 — native-sync public grammar, cases, waiters and modes

- **Actor:** benchmark operator invoking built `perfDispatch --scenario native-sync` and
  `bench/dispatch.sh --scenario native-sync`.
- **Boundary:** executable stdout/stderr/exit and driver stdout/stderr/exit for public native-sync rows
  (`--native-path public`).
- **Given:** built `perfDispatch` and driver from the tree under work.
- **When:** the operator invokes `perfDispatch --scenario native-sync --mode async|cps` across families
  `channel, mutex, semaphore`, cases `contention, parked, cancel, close` (`close` channel only), waiters
  1, 2 and 8 and small iterations, and driver selections across modes, families, cases and waiters.
- **Then:** each successful row exits 0 and prints exactly one record with required prefix and exact
  optional chain `family, path, case, waiters, completed, samples, p50Ns, p99Ns, p999Ns`, with
  `path=public`, `completed == iterations`, `samples == iterations`, ordered nonnegative percentiles,
  and `family`, `case`, `waiters` and `mode` equal to the requested knobs. Compiled async cancel rows
  and cps rows verify values through exit 0; the scenario asserts record/exit grammar, not timing.
  Driver selections emit records in documented selection order (native path, family, case, waiters,
  repeat) with matching knobs.
- **Refusals:** each exits 2 with empty stdout and a stderr diagnostic naming the rejected option or
  value:
  - executable `--family mutex --case close`, `--family semaphore --case close`; explicit `--workers`
    or `--streams` with `native-sync`; invalid mode `vm` and unknown mode; unknown flag; `--mode async`
    with a scenario other than `native-sync` or `machine-fastpath` (`dispatch`, `handoff-dispatch`);
  - driver single `--family mutex --case close` and `--family semaphore --case close`;
    driver `--mode async` with `--scenario dispatch` or `--scenario all` (diagnostic naming
    `native-sync` and `machine-fastpath`);
  - driver multi-family/all-case selection filters close × mutex/semaphore with stderr notes and emits
    channel close; a multi-value selection with nothing applicable exits 2 with notes and empty stdout.
- **Why:** pins the public native-sync record shape, case/family/waiters/mode binding and refusal
  classes at both executable and driver boundaries.
- **Limits:** no timing magnitude or ratio is asserted; `async` is supported only for `native-sync`
  and `machine-fastpath` and is a mode label on the executable; no network or live clock evidence.
- **Base observation at `c893760` (`base-LB3`):**
  - *absence-evidence:* base `perfDispatch --scenario native-sync --mode cps` exits 2 with empty
    stdout and stderr naming `unknown scenario 'native-sync'`; `--family channel`, `--case parked` and
    `--waiters 1` each exit 2 as unknown/incomplete arguments; `--list-scenarios` has no `native-sync`
    line; base driver `--scenario native-sync` exits 2 unknown scenario and driver `--family`,
    `--case`, `--waiters` and `--native-path` each exit 2 as unknown/incomplete arguments; base driver
    mode validation rejects non-cps mode for existing scenarios (`--mode async` exits 2 naming
    `must be cps`).
  - *detector-validity-control:* the same base executable and driver detectors accept an existing
    `dispatch` cps record (`--commit base`) and a driver `dispatch` invocation accepted with known
    `--variant`/`--outcome-cell` options; the list detector finds `scenario|dispatch|modes=cps`;
    `LeanIn/Task/Sync.lean` at base declares the `np_sync_*` native core externs (verified by the same
    occurrence detector); merged adapters `SharedWake`, `ExternalWorker`, `WakeRegistration` are
    present in `LeanIn/Runtime/Net.lean`.
  - *equivalent-exposure-check:* base `perfDispatch`/driver contain zero occurrences of `native-sync`,
    `--family`, `--case`, `--waiters` and `--native-path`; base docs have pre-existing `perfBench`
    `--waiters` only; `native-sync` appears in base tests only in the pre-existing `tests/native-sync*`
    native-core fixture; `perfBench` (`bench/runtime.sh`) exposes uncontended async/cps
    `channel`/`mutex`/`semaphore` scenarios through a different executable/driver with no
    contention/parked/cancel/close cases, no waiters axis and no path attribution; `tests/mpsc-handoff`
    and `tests/spsc-handoff` are separate fixtures. None is equivalent exposure.
- **Mock/stub shape:** none; real built executable and driver with small iteration counts; no network.
- **Focused command:** `nix develop -c bash tests/lane-benchmark-contract.sh LB3`
  (base: `nix develop -c bash tests/lane-benchmark-contract.sh base-LB3`).
- **Fixture paths:** `tests/lane-benchmark-contract.md`, `tests/lane-benchmark-contract.sh`;
  sources `LeanIn/Exe/PerfDispatch.lean`, `bench/dispatch.sh`.

## LB4 — existing-scenario acceptance, option scoping and adapter applicability

- **Actor:** benchmark operator invoking `bench/dispatch.sh` and built `perfDispatch`.
- **Boundary:** driver stdout/stderr/exit, executable stdout/stderr/exit, and `--list` /
  `--list-scenarios` output.
- **Given:** built `perfDispatch` and driver from the tree under work.
- **When:** the operator runs existing `dispatch`/lifecycle selections, defaults, `--scenario all`,
  explicit new options against non-owning scenarios, external adapter rows, and both list commands.
- **Then:**
  - existing scenarios remain accepted with unchanged optional field orders and values:
    `dispatch` emits `workers, streams, variant, outcomeCell, dispatched, completed, samples, p50Ns,
    p99Ns, p999Ns` with `dispatched == completed == samples == iterations`; `--variant all
    --outcome-cell all` emits six records in variant/outcome order; each lifecycle scenario emits
    `workers, streams, completed, samples, p50Ns, p99Ns, p999Ns` with `completed == samples ==
    iterations`; `--scenario dispatch` and lifecycle-only defaults succeed;
  - `--scenario all` emits the existing scenarios (six dispatch plus four lifecycle records in their
    original relative order) before `handoff-dispatch` (default scheduler path, arms
    `spsc, mpsc, channel, home`, public, capacity 8, burst 1, tail none, workers 1, streams 1),
    `handoff-matrix` (default routes all valid pairs, capacity 8, burst 1, contention 0, tail none,
    workers 2, streams 1), `native-sync` (public channel parked waiters 1, mode cps) and
    `machine-fastpath` (operators `spawn, select, channel, timer`, mode cps): 27 records total, the
    four machine-fastpath rows following native-sync in operator order;
  - option scoping: explicit new flags used with a non-owning scenario exit 2 with empty stdout and a
    stderr diagnostic — `--capacity`/`--burst` with `dispatch` or `native-sync`; `--arm`/`--lane-path`/
    `--wake` with `dispatch` or `handoff-matrix`; `--route`/`--handoff`/`--contention` with
    `handoff-dispatch` or `native-sync`; `--tail` with `dispatch` or `native-sync`; `--family`/`--case`/
    `--waiters`/`--native-path` with `dispatch`; `--operator` with `dispatch`; `--operator` unknown
    value; `--workers`/`--streams` with `native-sync` or `machine-fastpath`; driver `--path` unknown;
    `--mode async` with `dispatch`/`all` exits 2 while `--mode async` with `native-sync` or
    `machine-fastpath` succeeds; `--mode direct` with `native-sync`, `dispatch` or `all` exits 2 while
    `--mode direct` with `machine-fastpath` succeeds; unknown mode; `--lane-path ffi` explicit with
    `--wake`, workers≠1 or streams≠1 exits 2; executable equivalents of new options outside their
    owning scenario exit 2;
  - machine-fastpath driver selections: `--operator spawn,select` in direct mode emits two records in
    the requested operator order with mode `direct`; `--operator timer` in async mode emits one mode
    `async` record; `--operator channel,timer` in the default cps mode emits two mode `cps` records;
    each binds `operator`, `completed == samples == iterations` and ordered percentiles;
  - adapter applicability: `--wake external` rows and `--route external` rows exit 0 with records
    binding `wakeMode=external` and `route=external`; explicit invalid adapter pairs (`--wake
    native-poll --arm home`, `--wake external --arm home`, `--route external --handoff mailbox`,
    `--route external --handoff shared`, `--route pinned-to-shared --handoff spsc`, `--route
    shared-to-pinned --handoff inline`) exit 2 with stderr diagnostics; `--wake all` with all arms and
    `--route all` with all handoffs emit every applicable row with stderr skip notes for filtered
    pairs and no invalid record;
  - list agreement: `perfDispatch --list-scenarios` and `bench/dispatch.sh --list` are identical and
    print exactly the nine canonical scenario lines in order `dispatch`, `lifecycle-join`,
    `lifecycle-rawcell`, `lifecycle-outcome`, `lifecycle-spawn-cancel`, `handoff-dispatch`,
    `handoff-matrix`, `native-sync`, `machine-fastpath`, with `modes=cps` for the first seven,
    `modes=async,cps` for `native-sync` and `modes=async,cps,direct` for `machine-fastpath`, each with
    a nonempty description; external worker teardown completes within the watchdog and values are
    verified by exit 0.
- **Why:** pins existing benchmark compatibility, option scoping and the external adapter routes at
  the public benchmark boundary.
- **Limits:** no timing magnitude or ratio is asserted; existing record fields are checked for order,
  binding and count identities only; small iteration counts keep positive rows short.
- **Base observation at `c893760` (`base-LB4`):**
  - *absence-evidence:* base driver and executable have no new scenario or option names; base
    executable `--wake external` and `--route external` exit 2 as unknown/incomplete arguments; base
    driver `--list` and executable `--list-scenarios` list only the five existing scenarios (no new
    lines); new flags are absent, so their scoping does not exist at base; the merged
    `ExternalWorker`/`SharedWake` names exist as library surface in `LeanIn/Runtime/Net.lean` but are
    not exposed by `perfDispatch`/driver options or records.
  - *detector-validity-control:* in the same base tree and with the same option/parser/list detectors,
    `perfDispatch --scenario dispatch --mode cps --iterations 10 --commit base` exits 0 with a parsed
    record; driver `dispatch` and `lifecycle-join` invocations exit 0 with their unchanged optional
    chains; driver `--variant inline` with lifecycle-only selection exits 2 as the same scoping class;
    the two list commands agree on the five existing scenario lines in order; merged adapters are
    present at base as a prerequisite presence control.
  - *equivalent-exposure-check:* base `perfDispatch`/driver surfaces contain zero occurrences of new
    scenario names and new options (`--arm`, `--lane-path`, `--native-path`, `--family`, `--case`);
    docs/tests contain zero new scenario names and new flags except pre-existing `perfBench` `--waiters`
    and the pre-existing `tests/native-sync*` core fixture; the existing list/driver canonical order
    has five scenarios; existing option-scoping rejection (`--variant` with lifecycle only and
    non-cps mode) is the same rejection class used for new scoping assertions; no equivalent
    external-wake or external-route record or option exists under another name in `perfDispatch` or
    `bench/dispatch.sh`.
- **Mock/stub shape:** none; real rows only. Small iterations (10 for existing scenarios, 4 for
  `--scenario all`).
- **Focused command:** `nix develop -c bash tests/lane-benchmark-contract.sh LB4`
  (base: `nix develop -c bash tests/lane-benchmark-contract.sh base-LB4`).
- **Fixture paths:** `tests/lane-benchmark-contract.md`, `tests/lane-benchmark-contract.sh`;
  sources `LeanIn/Exe/PerfDispatch.lean`, `bench/dispatch.sh`.

## LB5 — driver verification-branch failure classes (stub binary)

- **Actor:** benchmark operator invoking `bench/dispatch.sh --binary <stub>` with a local stub
  executable.
- **Boundary:** driver stdout/stderr/exit status and record forwarding. The stub prints crafted record
  text; no real `perfDispatch` invocation is needed because `--binary` points at an executable stub
  and bypasses build-on-demand.
- **Given:** a scratch executable shell script written under `mktemp -d` that prints `$STUB_RECORD`
  (exact bytes) to stdout and exits `${STUB_STATUS:-0}`, optionally writing a marker file when invoked;
  the driver runs it through the normal `--binary` path.
- **When:** the operator runs driver selections for `dispatch`, `handoff-dispatch`, `handoff-matrix`
  and `native-sync` with a valid record, `--commit <sha>` controls, and one-at-a-time record mutations.
- **Then:**
  - positive controls: valid existing `dispatch` record, valid `handoff-dispatch`, `handoff-matrix`
    and `native-sync` records matching the selected knobs, and a record whose `commit` matches
    `--commit <sha>` each cause driver exit 0 and forward exactly that record line to stdout (marker
    confirms stub invocation); a stub record whose `commit` differs from `--commit <sha>` is rejected
    exit 1;
  - negative mutations, each one at a time against an otherwise valid selection with stub exit 0,
    each cause driver exit 1, empty stdout, and stderr naming the scenario and the specific defect:
    missing optional key; extra field after the optional chain; swapped optional keys; duplicate key;
    empty value; non-numeric required/optional/percentile field; invalid enum token for `arm`, `path`,
    `wakeMode`, `tail`, `route`, `handoff`, `family`, `case`, `variant` and `outcomeCell`; wrong knob
    value for `workers`, `streams`, `capacity`, `burst`, `contention`, `waiters`, `family`, `path`,
    `case`; wrong `dispatched` (including a value other than `iterations * burst`) or wrong
    `completed`; `samples != iterations`; `completed != iterations` for native-sync; `p50Ns > p99Ns`
    and `p99Ns > p999Ns`;
  - zero stdout lines and two stdout lines from the stub each cause driver exit 1 with empty stdout and
    a stderr diagnostic naming the expected line count; a stub exiting nonzero causes driver exit 1
    with empty stdout and a stderr diagnostic naming the executable failure and status; driver
    argument failures (unknown scenario, bad iteration count, option scoping) exit 2 with empty stdout
    and do not invoke the stub (marker absent).
- **Why:** pins the driver's verification branch and failure classes, including near-miss records that
  preserve tokens but break the relation.
- **Limits:** no timing magnitude or ratio is asserted; assertions bind parsed key/value structure,
  exact field order, knob values, count identities, percentile ordering and refusal classes only.
- **Base observation at `c893760` (`base-LB5`):**
  - *absence-evidence:* base driver knows only the five existing scenarios; invoking it with
    `--scenario handoff-dispatch`, `handoff-matrix` or `native-sync` (with an executable stub binary
    and a valid-looking new record) exits 2 as `unknown scenario` before validation, with empty stdout
    and the stub not invoked; each new driver flag (`--capacity`, `--burst`, `--arm`, `--lane-path`,
    `--wake`, `--route`, `--handoff`, `--contention`, `--tail`, `--family`, `--case`, `--waiters`,
    `--native-path`, `--commit`) exits 2 as an unknown/incomplete argument without invoking the stub;
    source inspection of the base `validate_record`/`emit_invocation` shows only dispatch and lifecycle
    optional lists and no enum/value checks for the new keys (`arm`, `path`, `wakeMode`, `tail`,
    `route`, `handoff`, `family`, `case`, `contention`).
  - *detector-validity-control:* the same stub-binary harness and base driver/awk validator accept a
    valid existing `dispatch` record (exit 0, forwarded byte-exact with marker present), reject an
    existing near-miss missing `outcomeCell` (exit 1, empty stdout, malformed-record diagnostic), reject
    a duplicate-key record (exit 1, empty stdout), and reject `--workers 0` as an argument error
    (exit 2, empty stdout, stub not invoked).
  - *equivalent-exposure-check:* base validator checks required v1 fields, existing scenario optional
    order, knob values, counts and percentile ordering for existing scenarios only; source search
    finds no new scenario names or new enum/value checks in base `bench/dispatch.sh`; the new grammar
    has no equivalent validation under another name; `tests/lane-benchmark/` is absent at base.
- **Mock/stub shape:** local executable shell stub under `mktemp -d`; it prints `$STUB_RECORD`,
  exits `$STUB_STATUS`, and appends to `$STUB_MARKER` when invoked; removed with the scratch directory
  on exit. No network or external process beyond the driver's normal `--binary` invocation.
- **Focused command:** `nix develop -c bash tests/lane-benchmark-contract.sh LB5`
  (base: `nix develop -c bash tests/lane-benchmark-contract.sh base-LB5`).
- **Fixture paths:** `tests/lane-benchmark-contract.md`, `tests/lane-benchmark-contract.sh`;
  source `bench/dispatch.sh`.

## LB6 — native-sync C-direct helper, attribution pairing and refusals

- **Actor:** benchmark operator invoking `bench/dispatch.sh --scenario native-sync --native-path
  c-direct|both|public,c-direct` and directly invoking the built C-direct helper.
- **Boundary:** driver stdout/stderr/exit and helper stdout/stderr/exit; helper built from
  `tests/lane-benchmark/native-sync-direct.lean` by the documented compile/link commands
  (`lake build LeanIn:static netuv sync_core @leanin-core/LeanInCore:static.export`; `lake env lean --stdin -c`; `lake env leanc ... -L
  .lake/build/lib -L leanin-core/.lake/build/lib .lake/build/lib/libleanin_LeanIn.a leanin-core/.lake/build/lib/libleanin_x2dcore_LeanInCore.a.export leanin-core/.lake/build/lib/libsync_core.a .lake/build/lib/libnetuv.a -luv -pthread`).
- **Given:** built `perfDispatch`, driver, and the helper built into scratch.
- **When:** the operator builds and runs the helper across families/cases/waiters/modes, runs driver
  `--native-path c-direct`, `both` and comma-list selections, and exercises helper and driver refusals.
- **Then:**
  - helper build succeeds and produces an executable; build failure is setup error 2; the helper emits
    one valid record with required prefix and exact optional chain `family, path, case, waiters,
    completed, samples, p50Ns, p99Ns, p999Ns`, `path=c-direct`, `completed == samples == iterations`,
    requested `family`, `case`, `waiters`, `mode` (async/cps) and ordered nonnegative percentiles across
    channel/mutex/semaphore × contention/parked/cancel and channel close over waiters 1/2/8 and both
    modes; positive values are verified by helper exit 0;
  - driver `--native-path c-direct` emits validated `path=c-direct` records; `--native-path both` and
    `--native-path public,c-direct` emit, for each selection, public then c-direct adjacent records
    with matching `scenario=native-sync`, `family`, `case`, `waiters`, `iterations`, `repeat` and
    `mode`; both records validate and attribution is represented by the paired path rows with no ratio
    assertion;
  - refusals: helper `--case close --family mutex` and `--family semaphore` exit 2 with empty stdout
    and stderr naming close/channel only; helper invalid flag, unknown family/case/mode, zero
    iterations, invalid waiters and missing value exit 2 with empty stdout and nonempty diagnostic;
    helper `--help` exits 0, prints usage and prints no `bench|` line; driver `--family mutex --case
    close` and `--family semaphore --case close` exit 2 with empty stdout and stderr naming close/
    channel; driver multi-family/case selection filters close × mutex/semaphore with stderr notes and
    emits channel close; driver `--native-path` unknown values exit 2.
  - the shared strict record detector rejects near-miss mutated c-direct records (wrong path, swapped
    keys, missing key, wrong completed, unordered percentiles) as an affirmative control.
- **Why:** pins the C-direct helper build/invocation boundary, paired attribution records and refusals.
- **Limits:** no timing magnitude or ratio is asserted; the helper's C calls are synchronous (mode is a
  recorded label for pairing); the helper re-declares native core symbols and does not import
  `LeanIn.Task.Sync` internals; no network or live clock evidence.
- **Base observation at `c893760` (`base-LB6`):**
  - *absence-evidence:* base file detector shows `tests/lane-benchmark/native-sync-direct.lean` and
    `tests/lane-benchmark/` absent at `c893760`; base driver has no `--native-path` option (exits 2
    unknown/incomplete argument) and no helper build/invocation path; base `perfDispatch` has no
    `native-sync` scenario (exits 2 unknown scenario); search of base `perfDispatch`/driver finds no
    `path=c-direct` record string.
  - *detector-validity-control:* the same file-presence detector finds the existing fixture source
    `tests/spsc-handoff/SpscBench.lean` present; the same `lake env lean --stdin -c` / `lake env leanc`
    compile/link family (after `lake build LeanIn:static netuv sync_core`) builds and runs a minimal
    Lean control caller (`probe-ok`); the same driver record parser accepts an existing `dispatch`
    record from the base driver; the same option detector accepts `--scenario`, `--workers` and
    `--iterations` on the base driver.
  - *equivalent-exposure-check:* base `perfDispatch`/driver/docs contain zero occurrences of
    `native-sync-direct`, `path=c-direct` and `np_sync_chan_try_send`; at base `LeanIn/Task/Sync.lean`
    declares `np_sync_chan_try_send` as a private extern, and the same symbol appears in the
    pre-existing `tests/native-sync*` native-core fixture (different fixture, no BENCH-RECORD helper,
    no driver path); `tests/spsc-handoff/SpscBench.lean` (`spsc-bench|`) and
    `tests/mpsc-handoff/bench.sh` are separate protocol/fixture benchmarks, not `perfDispatch`
    BENCH-RECORD native-sync rows and not paired public/c-direct with `path=` fields; no equivalent
    exposure exists under another name.
- **Mock/stub shape:** none; the helper is real Lean/C built from the tree with small iterations; base
  probes use real tree files and the real compile/link toolchain; no network.
- **Focused command:** `nix develop -c bash tests/lane-benchmark-contract.sh LB6`
  (base: `nix develop -c bash tests/lane-benchmark-contract.sh base-LB6`).
- **Fixture paths:** `tests/lane-benchmark-contract.md`, `tests/lane-benchmark-contract.sh`; helper
  source `tests/lane-benchmark/native-sync-direct.lean`; driver `bench/dispatch.sh`.

## LB7 — campaign raw records and metadata sidecar

- **Actor:** benchmark operator and repository artifact reader checking the committed clean-commit
  campaign artifacts under `bench/results/`; no benchmark executable is invoked.
- **Boundary:** committed artifact files and their parsed lines:
  `bench/results/handoff-dispatch-2e95c3a.txt`, `bench/results/handoff-matrix-2e95c3a.txt`,
  `bench/results/native-sync-2e95c3a.txt`, and `bench/results/campaign-2e95c3a.md`. The reader observes
  file presence, nonblank line counts, parsed `BENCH-RECORD` fields/order/values, sidecar headings and
  statements, and commit/sidecar/device/load/commands/limits/attribution coverage.
- **Given:** the slice-2 artifacts at measured commit `M`, full
  `2e95c3a8859c3ba7c62f70b6897ef8422eeb8346` and short `2e95c3a`: `handoff-dispatch-2e95c3a.txt`
  (144 `BENCH-RECORD` lines), `handoff-matrix-2e95c3a.txt` (275 lines), `native-sync-2e95c3a.txt`
  (120 lines), and `campaign-2e95c3a.md`.
- **When:** the fixture parses every nonblank line of all three raw files with the shared strict
  record parser, checks their coverage and pairing, and reads the sidecar sections.
- **Then:**
  - Line counts bind exactly: 144 handoff-dispatch, 275 handoff-matrix, 120 native-sync. Every line
    parses as the 19-token v1 required prefix plus the exact scenario optional chain, with
    `commit=2e95c3a8859c3ba7c62f70b6897ef8422eeb8346`, matching `scenario`/`mode`/`repeat`/
    `iterations` form, count identities (`dispatched == completed == iterations * burst` for handoff
    rows; `completed == samples == iterations` for native-sync), ordered nonnegative percentiles,
    valid enum and range knobs, and present `cores`/`pinning`/kernel/cpuPlatform/load fields.
    `path=ffi` handoff-dispatch rows require `workers=1, streams=1, wakeMode=none`; handoff-matrix
    rows require `workers >= 2`; native-sync rows have `path` in `public|c-direct`. Unsupported
    combinations (external/native-poll `home`, `cancel` for mpsc/channel/home, `close` for
    mutex/semaphore, invalid route × handoff, unsupported tails) are rejected per row.
  - Coverage sets bind: handoff-dispatch arms `spsc,mpsc,channel,home`, paths `public,ffi`, wake modes
    `scheduler,native-poll,external,none`, capacities `1,8,64,256`, bursts `1,8`, workers `1,2,4`,
    streams `1,4,16`, tails `none,close,drain,cancel`; handoff-matrix routes
    `pinned-to-shared,shared-to-pinned,external`, handoffs `inline,shared,mailbox,spsc,mpsc`,
    contention `0,1`, capacities `8,64`, bursts `1,8`, workers `2,4`, streams `1,4`, tails
    `none,close,drain,cancel`; native-sync modes `async,cps`, families `channel,mutex,semaphore`,
    cases `contention,parked,cancel,close`, waiters `1,2,8`, paths `public,c-direct`, with each
    public line immediately followed by a c-direct line matching `family`, `case`, `waiters`, `mode`
    and `iterations`. Every row carries p50/p99/p999 fields.
  - Sidecar `campaign-2e95c3a.md` names measured commit full and short and prerequisite
    `bec0b2a`/merge `c893760`; names host `guanyin`, CPU `AMD Ryzen 9 7950X3D 16-Core Processor`,
    32 CPUs, kernel `6.18.67`, `NixOS 27.05`, and `pinning=0-31`; records load ranges computed from
    the raw records — overall 1-minute `1.19–4.38`, 5-minute `2.47–3.23`, 15-minute `2.78–3.03`, and
    each per-file range line matched to the raw file's computed range; contains `## Commands` with
    the exact `bench/dispatch.sh` commands for handoff-dispatch, handoff-matrix and native-sync with
    `--commit` and knob options; contains `## Coverage` knob summary; contains `## Limits` covering
    local host/not fixed-worker, single repeat/iterations, no perfstat, `SharedWake`
    scheduler/native-poll and `ExternalWorker` external scopes, tails, C-direct synchronous and
    bare-node attribution scope, compiled async cancel, FFI baselines and "Timing rows are printed
    evidence"; contains 60 public-versus-c-direct attribution rows with four numeric fields per cell
    and ordered p50/p99/p999 values; and contains file index rows binding all four artifact files
    (with raw counts 144/275/120).
  - No assertion compares elapsed durations, percentiles or ratios against a bound or asserts a
    speedup ratio; timing magnitudes are read only as decimal/ordering form.
- **Why:** pins the committed clean-commit campaign artifact boundary and its metadata sidecar so
  reported benchmark evidence is traceable to raw records, commit, device, load, commands and limits.
- **Limits:** artifact reader only; no executable, network, model or live clock is reached; no timing
  threshold or cross-row ratio assertion.
- **Base observation at `2e95c3a` (`base-LB7`):** classified `new surface` at measured code commit
  `2e95c3a8859c3ba7c62f70b6897ef8422eeb8346`: the four campaign artifact paths are absent at that
  revision and the raw outputs were captured clean at commit 1 and copied into the worktree for
  commit 2, so the artifact boundary has no pre-change observation at commit 1.
  - *absence-evidence:* in an isolated `git archive 2e95c3a` tree with the current fixture copied
    in, the file-presence detector reports all four candidate paths absent; content search over
    `bench/results/` finds zero occurrences of the four candidate filenames, zero occurrences of the
    measured commit full/short and zero raw records naming that commit.
  - *detector-validity-control (separate, same detectors):* the same file-presence detector finds
    `bench/results/runtime-b4c4a0a.txt`, `bench/results/dispatch-b4c4a0a.txt` and
    `bench/results/campaign-b4c4a0a.md`; the same shared record parser accepts a nonblank
    `BENCH-RECORD` line from `dispatch-b4c4a0a.txt` with its dispatch/lifecycle optional chain and a
    `b4c4a0a` commit; the same count detector counts its nonblank lines; the same sidecar section
    detector finds `Measured commit`, `Commands`, `Load ranges`, `File index` and the `b4c4a0a`
    reference in `campaign-b4c4a0a.md`.
  - *equivalent-exposure-check:* prior campaign files (`campaign-88d4b13.md`,
    `campaign-smoke-2780314.md`, `campaign-b4c4a0a.md`) and their runtime/dispatch/echo/perfstat raw
    files are present at commit 1 and recorded as non-equivalent: they name different measured
    commits (`88d4b13`, `2780314`, `b4c4a0a`), cover pre-B218 scenarios and contain no
    `handoff-dispatch`/`handoff-matrix`/`native-sync` raw records or `2e95c3a` commit rows. Search
    over `bench/results/` finds zero candidate filenames, zero `2e95c3a` rows and zero B218 scenario
    names; the slice-1 instrumentation and helper source exist in code at commit 1, so the committed
    campaign artifact boundary is absent under any name.
- **Mock/stub shape:** none; file reader over committed artifacts using the shared strict record
  parser and section detectors; no executable, network, model or live clock.
- **Focused command:** `nix develop -c bash tests/lane-benchmark-contract.sh LB7`
  (base: `nix develop -c bash tests/lane-benchmark-contract.sh base-LB7` in the extracted
  `2e95c3a` tree).
- **Fixture paths:** `tests/lane-benchmark-contract.md`, `tests/lane-benchmark-contract.sh`; artifacts
  `bench/results/handoff-dispatch-2e95c3a.txt`, `bench/results/handoff-matrix-2e95c3a.txt`,
  `bench/results/native-sync-2e95c3a.txt`, `bench/results/campaign-2e95c3a.md`.

## LB8 — `docs/PERFORMANCE.md` measured commit and attribution limits

- **Actor:** repository documentation reader checking `docs/PERFORMANCE.md` (intro pointer and new
  §14) and its linked campaign artifacts; no benchmark executable is invoked.
- **Boundary:** `docs/PERFORMANCE.md` file text (intro paragraph, §1–§13 preservation, new §14
  heading/body/tables/limits) and the link targets it names
  (`bench/results/handoff-dispatch-2e95c3a.txt`, `bench/results/handoff-matrix-2e95c3a.txt`,
  `bench/results/native-sync-2e95c3a.txt`, `bench/results/campaign-2e95c3a.md`).
- **Given:** slice-3 documentation on base commit `93e6b96`, measured code commit
  `2e95c3a8859c3ba7c62f70b6897ef8422eeb8346` (`2e95c3a`), prerequisite `bec0b2a` merged at
  `c893760`, device `guanyin` / AMD Ryzen 9 7950X3D 16-Core Processor / 32 online logical CPUs /
  kernel `6.18.67` / NixOS 27.05, loads `1.19-4.38 / 2.47-3.23 / 2.78-3.03`, `pinning=0-31`;
  campaign raw and sidecar files present in the tree.
- **When:** the fixture reads `docs/PERFORMANCE.md` and checks the intro pointer, section headings
  and order, §14 provenance/commands/coverage/tables/links/limits, and preservation of prior
  sections.
- **Then:**
  - The intro paragraph contains the §14 pointer naming the handoff and native-sync instrumentation
    campaign measured on `2e95c3a`, with the raw-records directory link and provenance sidecar link
    `../bench/results/campaign-2e95c3a.md`; prior §12 (`88d4b13`), §13 (`b4c4a0a`/`2780314`),
    §10 and §11 pointers remain present.
  - Numbered headings 1 through 13 remain in order, and heading 14 is
    `## 14. Indicative handoff and native-sync instrumentation campaign (measured on 2e95c3a)` after
    section 13; prior measured-commit/history references (`88d4b13`, `b4c4a0a`, `2780314`) remain;
    prior §12/§13 headings remain unchanged.
  - §14 names the full measured commit `2e95c3a8859c3ba7c62f70b6897ef8422eeb8346` and short `2e95c3a`,
    prerequisite `bec0b2a` and merge `c893760`, date `2026-12-17`, host `guanyin`, CPU
    `AMD Ryzen 9 7950X3D 16-Core Processor`, 32 online logical CPUs, kernel `6.18.67`, `NixOS 27.05`,
    `cores=32`, `pinning=0-31`, overall load ranges `1.19-4.38 / 2.47-3.23 / 2.78-3.03` and the
    per-file ranges for handoff-dispatch, handoff-matrix and native-sync; links to all three raw
    files and the sidecar exist as relative paths resolving to files in the tree.
  - §14 contains exact commands for `bench/dispatch.sh --scenario handoff-dispatch`, `handoff-matrix`
    and `native-sync` with `--commit` and knob options; coverage counts 144/275/120 with axis labels
    and values; observed p50/p99/p999 tables for handoff-dispatch (minimum per path/wake/arm,
    capacity sweep 1/8/64/256, external wake tails), handoff-matrix (route/handoff pairs, contention
    0/1, tails none/close/drain/cancel) and 60 public-versus-c-direct attribution rows, each row
    naming `measured on` `2e95c3a` and carrying numeric/ordered percentile values.
  - §14.5 attribution limits state local host/not fixed-worker, single repeat and iterations (200
    public/matrix/native-sync, 1000 FFI), no perfstat counters/profiles, SharedWake
    scheduler/native-poll and ExternalWorker external scopes (MPSC `attachOwner`, SPSC explicit
    `deliverWake` pump not autonomous blocking consumer, channel external task, ExternalWorker
    lock/shutdown/unavailable home/mailbox), tails (fresh construction outside the timed span,
    mpsc close sealing data/control before `Mpsc.finish`, unsupported cancel), native-sync public
    wrapper/machine versus C-direct synchronous helper/bare waiter node attribution scope (not
    equivalent implementations, no speedup ratio), compiled async cancel settlement/cleanup without
    timing threshold, FFI single-thread baselines, and "Timing rows are printed evidence" with no
    duration or ratio bounds.
  - No assertion compares elapsed durations, percentiles or ratios against a bound or asserts a
    speedup ratio; timing magnitudes are read only as decimal/ordering form.
- **Why:** pins the documentation boundary that reports the campaign at its measured commit with
  linked raw records, attribution rows and stated limits, while preserving prior performance
  history.
- **Limits:** deterministic text/section/link file reader only; no executable, network, model or live
  clock; no timing threshold or cross-row ratio assertion.
- **Base observation at `93e6b96` (`base-LB8`):** classified `new surface` at commit 2 `93e6b96`:
  `docs/PERFORMANCE.md` has §1–§13 only and no §14/intro §14 pointer, while the campaign artifacts
  already exist in `bench/results/`.
  - *absence-evidence:* in an isolated `git archive 93e6b96` tree with the current fixture copied
    in, the heading/text detector finds zero occurrences of `## 14.`, `Indicative handoff and
    native-sync instrumentation campaign`, `§14 records`, `campaign-2e95c3a.md`,
    `handoff-dispatch-2e95c3a.txt`, `handoff-matrix-2e95c3a.txt`, `native-sync-2e95c3a.txt` and
    `2e95c3a`; the intro ends with the §12/§13/§10/§11 pointers and no §14 pointer; the heading
    sequence has §1–§13 and no §14.
  - *detector-validity-control (separate, same detectors):* the same heading/measured-on detector
    finds the base §12 and §13 headings and the refs `88d4b13`, `b4c4a0a`, `2780314`; the same link
    detector finds existing relative links to `campaign-88d4b13.md`/`campaign-b4c4a0a.md` and raw
    files whose targets exist; the same p50/p99/p999 table-row and measured-on detector validates
    existing §13 result rows (`b4c4a0a` measured-on cells, p50/p99/p999 cells); a file-presence
    control confirms the slice-2 campaign artifacts (`campaign-2e95c3a.md`, three raw files) already
    exist at `93e6b96`.
  - *equivalent-exposure-check:* prior §10–§13 historical sections and their own campaign links
    (`88d4b13`, `b4c4a0a`, `2780314`) are present and recorded as non-equivalent historical
    exposure (different instruments/commits/scenarios, no handoff-dispatch/handoff-matrix/native-sync
    tables, no public-versus-C-direct attribution rows, no `2e95c3a` wording or §14 pointer). Search
    of `docs/PERFORMANCE.md` finds zero B218 campaign wording and zero §14/campaign-2e95c3a links;
    the campaign artifacts exist in `bench/results/` but are not documented in the page, so the §14
    documentation boundary is absent under any name.
- **Mock/stub shape:** none; deterministic text/section/link file reader over
  `docs/PERFORMANCE.md` and the committed artifact files; no executable, network, model or live clock.
- **Focused command:** `nix develop -c bash tests/lane-benchmark-contract.sh LB8`
  (base: `nix develop -c bash tests/lane-benchmark-contract.sh base-LB8` in the extracted
  `93e6b96` tree).
- **Fixture paths:** `tests/lane-benchmark-contract.md`, `tests/lane-benchmark-contract.sh`;
  `docs/PERFORMANCE.md`; `bench/results/handoff-dispatch-2e95c3a.txt`,
  `bench/results/handoff-matrix-2e95c3a.txt`, `bench/results/native-sync-2e95c3a.txt`,
  `bench/results/campaign-2e95c3a.md`.
