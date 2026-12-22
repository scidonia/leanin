<p align="center">
  <img src="docs/assets/LeanIn.png" alt="leanin" width="720">
</p>

# `LeanIn`

[![CI](https://github.com/scidonia/leanin/actions/workflows/ci.yml/badge.svg)](https://github.com/scidonia/leanin/actions/workflows/ci.yml)

LeanIn is a concurrency runtime with a work-stealing scheduler for **Lean 4**. The basic thrust is that we can use techniques found in tokio and node to get a runtime for concurrency that is on par with other highly concurrent languages but which lives in a proof assistant. The basic trick is to use **data, not closures** — i.e. defunctionalisation rather than vanilla `do`.

The default `LeanIn` library is the concurrency toolkit: `import LeanIn` brings in the runtime, scheduler, task and async interfaces, data structures and their model. It carries no HTTP layer: **0.11.0 removes LeanIn's HTTP/1.1 codec, server, handler layer and compatibility shims, and the optional `LeanIn.Http` Lake target they were built as**; downstream protocols own that surface.

A first-time reader should start with [`docs/introduction.md`](docs/introduction.md): the first-principles introduction and design series builds the shared vocabulary and a mental model first, and the rest of this README assumes them.

The runtime exposes exact per-worker ownership binding (`LeanIn.Runtime.WorkerBinding`, including `WorkerBinding.current` for the accepting carrier of a carrier-group or `PinnedConn` handler), owner-lane client actor/session state (`LeanIn.Runtime.OwnerSession`) and explicitly chosen worker stream-job placement (`LeanIn.Runtime.StreamJobOwner`) over the existing home-lane and `StreamMailbox` machinery; it adds no direct proxy route, no HTTP/SSE layer and no timing or throughput guarantee.

The table below is the record of the last run measured through that server — requests to `/bench`, both sides pinned to distinct P-cores — kept because it prices the runtime the server drove:

| shape       | server                    | C=1         | C=8         | C=32        |
| ----------- | ------------------------- | ----------- | ----------- | ----------- |
| depth 1     | Node 22                   | 64 100      | 140 011     | 144 473     |
| depth 1     | **leanin**                | **62 568**  | **147 791** | **126 481** |
| depth 1     | shipped `Std.Http.Server` | 5 323       | 5 584       | 7 626       |
| pipe 16     | Node 22                   | 164 090     | 168 179     | 177 930     |
| pipe 16     | **leanin**                | **424 573** | **512 451** | **411 417** |
| pipe 16     | shipped `Std.Http.Server` | 7 472       | 11 436      | 12 462      |
| churn       | Node 22                   | 26 067      | 46 106      | 48 686      |
| churn       | **leanin**                | 16 128      | 42 115      | 39 992      |
| churn       | shipped `Std.Http.Server` | 2 815       | 1 923       | 1 438       |
| **depth 1** | **leanin / Node**         | **0.98×**   | **1.06×**   | **0.88×**   |
| **pipe 16** | **leanin / Node**         | **2.59×**   | **3.05×**   | **2.31×**   |
| **churn**   | **leanin / Node**         | **0.62×**   | **0.91×**   | **0.82×**   |

`C` is the number of concurrent connections; values are requests per second. Shapes: **depth 1** keeps one request in flight per connection, **pipe 16** keeps sixteen in flight, **churn** opens one connection per request. Measured on commit `554e3b0` with one invocation of `bench/screen.sh` — one of the harnesses removed with the server in 0.11.0, so these rows are the run's record and not a reproduction. Host load rose from ~2.5 to 8.1 during the run after Node's rows were taken, so the single readings and ratios are an illustration — the paired instrument was `bench/paired.sh`. Method and ranges: [`docs/PERFORMANCE.md`](docs/PERFORMANCE.md).

LeanIO — the router and HTTP framework — lives in its own fork at [`scidonia/leanio`](https://github.com/scidonia/leanio), with LeanIn as a Lake dependency. It is no longer part of this repository.

## Design

Our current focus is a single threaded carrier with high concurrency. In order to achieve that we borrow liberally from the following:

- **Tokio** — the scheduler architecture, taken component by component from the Rust source. The reference copy is `Vendor/tokio/`, and [`docs/tokio-map.md`](docs/tokio-map.md) anchors every borrowing to a line in it: the multi-thread work-stealing flavour (per-worker local queue, shared inject queue, stealing), the LIFO slot, the current-thread flavour, the blocking pool, `defer`, `block_in_place`.
- **Node** — the I/O completion model. Our socket layer is a libuv loop of our own (`c/netuv.c`) but has Node's shape.

## State machines for async

Our client code reads like a monadic async similar to what ships with Lean — `do`, with `←` for a suspension — but our version is **compiled** and not threaded through closures with `bind`.

`async` (`LeanIn/Async.lean`) lowers a `do` block to a **flat state machine**: one constructor per suspension point, carrying the variables which live across invocations as *data* (after a liveness analysis); a `step` function the driver matches on; pure code inlined into the current state; and `if`, `while`, `for`, `break` and `continue` lowered to transitions between states. Suspensions are marked `await`. Parameters are **threaded fields of state 0**: a parameter the body does not rebind keeps its value across `recurse` (the clock, the handler), and one it rebinds advances. The connection is the `step` function's own argument.

The lowering changes what a suspension is: control state becomes data the driver matches on rather than a chain of closures. [01 — Mental model](docs/design/01-mental-model.md) works that distinction through, [07 — Compiled machines](docs/design/07-compiled-machines.md) follows the transformation itself, and [06 — I/O and timers](docs/design/06-io-and-timers.md) covers how a completion reaches the loop and resumes a step.

Details are in [`docs/async-vm.md`](docs/async-vm.md).

## Install

The toolchain uses both lake and nix.

| File             | For          | Toolchain                             |
| ---------------- | ------------ | ------------------------------------- |
| `lean-toolchain` | `elan` users | `leanprover/lean4:v4.35.0`            |
| `flake.nix`      | `nix` users  | the official `v4.35.0` binary release |

The nix path builds that release from nixpkgs' own derivation rather than installing through `elan`, because `elan` resolves `lean-toolchain` by downloading from the network, which an offline run may not do. nixpkgs tracks `nixos-unstable` with no revision written in the flake: `flake.lock` records the revision actually resolved, and `nix flake update` advances it.

```sh
nix develop -c lake build              # the library and its sync-core dependency (not the proof package)
```

The library needs nothing but the Lean toolchain. The executables are built on demand — `lake exe controls`, `lake exe defuncEcho`, `lake exe tcpClient` — and **those** need one thing more: `c/netuv.c`, the socket shim, is an `extern_lib`, so Lake compiles it, archives it and links it into every executable of this package, which needs **libuv** (`uv.h` to compile, `-luv` to link). It is the only dependency outside the toolchain; the dev shell provides it, and a build without it still gets the library.

### Packages and build separation

The repository is a Lake workspace of three packages. The root package `leanin` requires only the sibling path package `«leanin-core»` (`leanin-core/`). `«leanin-core»` has no Lake dependencies beyond Lean (`Std`/`Init`) and holds the low-level native seam, generic core bindings and primitive contracts: `leanin-core/c/sync_core.c` (built by `extern_lib sync_core`), `LeanInCore.Model.RuntimeContract` (abstract protocol contract and assumption register), `LeanInCore.Native.SyncCore` (opaque `ChanCore`/`SemCore`/`WaitNode` handles, result types and generic `@[extern]` bindings) and `LeanInCore.Sync.Ops` (`CancelPort`, `ParkOutcome` and `watchOr`). The separate `«leanin-core-proofs»` package (`leanin-core-proofs/`) requires `«leanin-core»` and holds the concrete models, refinement proofs, Sealean integration surface and C trace harnesses: `LeanInCoreProofs.Model.SyncCoreConcrete` for the concrete `sync_core` channel/semaphore/mutex/waiter model and `leanin-core-proofs/C/` for the C trace drivers.

A normal `lake build` or `lake build LeanIn` from the root resolves and builds `«leanin-core»` only; it never resolves or builds `«leanin-core-proofs»`, a Sealean dependency or proof-package modules. Build the packages separately when needed:

```sh
nix develop -c bash -c 'cd leanin-core && lake build'          # the core package standalone
nix develop -c bash -c 'cd leanin-core-proofs && lake build'   # concrete models, proofs and trace harnesses
```

`LeanIn.Task.Sync` remains the public module and namespace with its existing types, signatures, typed outcomes, awaitability and route/cancellation/owner-stop/close/drain policy; `WaitGroup` and all scheduler, task, net, pinned and serve policy stay in LeanIn. The old `LeanIn/Model/RuntimeContract.lean`, root `c/sync_core.c` and old trace-driver paths are removed with no alias modules or re-export shims. The package boundary does not isolate Lean's ABI, GC, reference counting or `lean_mark_mt`: those remain explicit contracts and trusted assumptions. No C-source proof, weak-memory proof, concurrency/linearizability/progress/fairness proof or Lean/native ABI and compiler/FFI correspondence is claimed; the concrete models remain pure Lean under their single-mutex serialization premise and CCT/SWT are bounded empirical trace-conformance checks with all eight obligations undischarged. The #263 trust-boundary work and #278 sequential `sync_core` helper route now target `leanin-core-proofs` for formal artifacts and `leanin-core` for the runtime seam.

4.35 rather than 4.34 is deliberate: `Std.WP`, the weakest-precondition framework the proof strategy leans on, does not exist before 4.35.

One gotcha, because it looks like a code failure when it happens: the flake's `lean4` is an `overrideAttrs` of nixpkgs' derivation, which no binary cache serves, so a store that lacks it compiles Lean from source — an hour or more. Until the store has it, the same commands can run through the toolchain `lean-toolchain` names, which `elan` provides at the same version; say which of the two ran.

`lake build` also prints the `#print axioms` audit from `LeanIn/Theory/Bridge.lean`, reporting what the model's theorems rest on: the pure-model theorems rest on Lean's `propext`, `Quot.sound` and `Classical.choice`, and the bridge theorems additionally name the primitive specifications they consume as axioms (`clock_spec`, `lock_spec`, `unlock_spec`, `wait_spec`, `notifyOne_spec`, `notifyAll_spec`) — the trusted base that [`docs/proof-strategy.md`](docs/proof-strategy.md) describes.

## Interpreter loading

The Lean interpreter runs `@[extern]` declarations through a shared library. Build LeanIn's self-contained interpreter entry once, then run a Lean file with one `--load-dynlib` argument; no per-library list or load order is needed:

```sh
nix develop -c lake build LeanIn:shared
nix develop -c lake env lean --load-dynlib=.lake/build/lib/libleanin_LeanIn.so --run <file.lean>
```

`libleanin_LeanIn.so` folds the root package's production native archives (`netuv`, `pinned_cell`, `lane_handoff_common`, `lane_handoff_mpsc`, `lane_handoff_spsc`, `stream_job`), the dependency `«leanin-core»` package's `libsync_core.a`, and the compiled `LeanInCore` Lean objects into one library, with no LeanIn native-library or dependency shared-library `NEEDED` entries; the root static archive stays flat, and a manual static consumer adds the core exported archive. A downstream Lake package builds it with `lake build @leanin/LeanIn:shared` and passes that package's `.lake/build/lib/libleanin_LeanIn.so` to `lake env lean --load-dynlib=... --run ...`; a copied closure holding only `libleanin_LeanIn.so` and the merged root and `LeanInCore` `.olean` tree runs without sibling native libraries, and a missing or unreadable loader path fails the run loudly. The contract is [`tests/interpreter-loader-contract.md`](tests/interpreter-loader-contract.md) (`NL1`–`NL4`; run one with `nix develop -c bash tests/interpreter-loader-contract.sh NL1`).

## Run

Each executable builds on demand. No LeanIn executable serves HTTP: the `server`, `stdServer`, `hello`, `h1bench`, `stdEcho`, `streamEcho`, `dispatchBench`, `stdBench`, `compatProbe` and `h1Target` programs were removed in 0.11.0 with the library target, handler layer and benchmark harness they were built for.

```sh
nix develop -c lake exe controls        # runtime controls: the primitive bridge and the executor scenarios
nix develop -c lake exe dynamics        # the model probe: is each contract's hypothesis reachable?
nix develop -c lake exe defuncEcho      # the same echo: CPS closures against the compiled state machine
nix develop -c lake build tcpClient     # the native TCP client, built for its fixture-backed contract
nix develop -c lake build capabilityTest  # the listener/connector capability fixture: CAP1 binds/accepts, CAP2 uses the stream-only surface

nix develop -c bash tests/executor-contract.sh SC1    # one scenario (SC1–SC18, SC21–SC27)
nix develop -c bash tests/bridge-contract.sh BT1      # one native trace scenario (BT1..BT3)
nix develop -c bash tests/tcp-client-contract.sh TC1  # the TCP client's fixture-backed exchange (TC1–TC9)
nix develop -c bash tests/signal-contract.sh SG1      # the per-delivery signal watcher and channel wrapper (SG1–SG7)

nix develop -c bash tests/machine-bracket-contract.sh MB1   # finalizer brackets and compiled finalizers (MB1–MB17)
nix develop -c bash tests/machine-await-contract.sh MA1     # pinned-body machine-await, spawned bracket-task settlement and machine-awaitable pinned sends (MA1–MA17)
nix develop -c bash tests/compiled-item-guard-contract.sh CIG1  # compiled awaited-item guard for raw IO step throws from awaited caller-supplied Task.Async ops (CIG1–CIG4)
nix develop -c bash tests/worker-observation-contract.sh WO1  # task-op worker and owner-lane observations (WO1–WO6)
nix develop -c bash tests/owner-lane-arms-contract.sh OA1     # owner-lane wait-any-of arms over retained submissions, deadlines and mailbox wakes (OA1–OA9)
nix develop -c bash tests/stream-job-queue-contract.sh SJ1    # bounded native stream-job queue for one producer feeding one owner lane (SJ1–SJ6, BASE, MEASURE; tests/stream-job-queue-contract.md)
nix develop -c bash tests/native-sync-contract.sh NS1       # native sync cores and public Task.Sync boundary (NS1–NS4, NS6, stress)
nix develop -c bash tests/interpreter-loader-contract.sh NL1  # self-contained interpreter loader and downstream/copied-closure runs (NL1–NL4)
nix develop -c bash tests/sync-core-channel-trace-contract.sh CCT1  # sync_core channel C trace driver vs concrete model (CCT1–CCT6)
nix develop -c bash tests/pinned-cell-core-refinement-contract.sh PCC1  # pinned-cell owner/foreign queue C trace driver vs concrete model (PCC1–PCC7)
nix develop -c bash tests/spsc-core-refinement-contract.sh SPR1  # lane-handoff SPSC arm/doorbell C trace driver vs concrete model (SPR1–SPR6)
nix develop -c bash tests/sync-core-semaphore-waiter-trace-contract.sh SWT1  # sync_core semaphore/mutex/waiter C trace driver vs concrete model (SWT1–SWT6)
nix develop -c bash tests/public-wake-contract.sh PWC1      # public wake/waiter contract and controls --public-wake (PARSER, PWC1–PWC8)
nix develop -c bash tests/lane-handoff-core-contract.sh C1  # lane-handoff common core (C1–C5)
nix develop -c bash tests/spsc-handoff-contract.sh H1       # single-producer/single-consumer handoff (H1–H11)
nix develop -c bash tests/mpsc-handoff-contract.sh MH1      # bounded MPSC data queue (MH1–MH6, MHB1)
nix develop -c bash tests/mpsc-control-contract.sh MH7      # MPSC control-priority layer (MH7, MC1–MC5)
nix develop -c bash tests/pinned-recv-contract.sh PR-a      # pinned receives (PR-a–PR-i)
nix develop -c bash tests/teardown-order-contract.sh TO1    # pinned-group teardown order (TO1)
nix develop -c bash tests/pinned-conn-contract.sh SC1       # accepted connection contract (SC1–SC7)
nix develop -c bash tests/pinned-placement-entry-contract.sh PE1  # public pinned-lane placement entry from unpinned steps (PE1–PE13)
nix develop -c bash tests/pinned-owner-lane-contract.sh OWN1a  # pinned owner-lane IO lift, direct receive/send, eager single/vector send fast path, no-controls eager buffered receive fast path (direct and carried compiled awaits) and documentation/measurement checks (OWN1a–OWN1f, OWN2a–OWN2c, OWN3a–OWN3c, OWN4a–OWN4b, OWN5–OWN7, OWN8, OWN9, OWN10, OWN11, OWN12, OWN13, OWN14)
nix develop -c bash tests/pinned-owner-cell-contract.sh OC1  # owner-lane non-multi-threaded mutable cell (OC1–OC3, base, OC4)
nix develop -c bash tests/lane-integration-contract.sh LI1  # wake adapters and controls --lane-handoff (LI1–LI5, LI8, base)
nix develop -c bash tests/lane-benchmark-contract.sh LB1  # handoff/native-sync benchmark grammar and campaign records (LB1–LB8)
nix develop -c bash tests/handoff-hang-contract.sh HH1    # handoff-matrix SPSC hang contract (HH1–HH3)
nix develop -c bash tests/connected-stream-finish-contract.sh CF1  # connected-stream directional finish: BufferedWriter/Pinned/TCP/Pipe/Unix/Process/self-stdio, released-loop failed finish/retained shutdown (CF1–CF13)
nix develop -c bash tests/proxy-owner-readiness-contract.sh POR1  # owner-lane readiness over PinnedConn.readEvent/state and selectOwner (POR1–POR9)
nix develop -c bash tests/pinned-client-streaming-contract.sh PCS1  # pinned owner-lane client streaming exchange over PinnedClient: body sources, carrier-group route, backpressure, cancel/close (PCS1–PCS8)
nix develop -c bash tests/pollable-fd-contract.sh PF1  # generic pollable descriptor source: owned/borrowed adoption, readiness, read/write, close, CPS withdrawal, docs/limits and no-FUSE absence pins (PF1–PF10, PARSER, BASE; tests/pollable-fd-contract.md)

nix develop -c bash tests/owner-lane-readiness-contract.sh OLR1  # owner-lane non-consuming readiness observation: snapshot, lookahead preservation and composition (OLR1–OLR13; tests/owner-lane-readiness-contract.md)
nix fmt                                 # treefmt over nix, shell, markdown and TOML
```

`nix fmt` runs treefmt: `nixfmt`, `deadnix` and `statix` on Nix, `shfmt` and `shellcheck` on shell, `mdformat` on Markdown and `taplo` on TOML. Lean sources are the one file type it does not cover — neither treefmt-nix nor nixpkgs ships a Lean formatter.

The shell runs `lake` and `lean` under `nice -n 19` by default, so elaborating `Std` yields to anything interactive; `LEANIN_LEAN_NICE=0 nix develop` opts out.

Scenarios name an actor, an external boundary and an observable outcome, and live with their executable checks in `tests/*.md` and the adjacent shell fixture. `tests/ModelOracle.lean` computes the pure-model side of the executor scenarios independently.

`Task.Sync.Channel`, `Semaphore` and `Mutex` are backed by the native core [`leanin-core/c/sync_core.c`](leanin-core/c/sync_core.c) behind the generic bindings in `LeanInCore.Native.SyncCore` (`leanin-core/LeanInCore/Native/SyncCore.lean`) and the `CancelPort`/`ParkOutcome` callback contract in `LeanInCore.Sync.Ops` (`leanin-core/LeanInCore/Sync/Ops.lean`), with their contract, limits and trusted-base record in [03 — Synchronization](docs/design/03-synchronization.md), [D36](docs/decisions.md#L663-L684) and [`tests/native-sync-contract.md`](tests/native-sync-contract.md); the concrete channel/semaphore/mutex/waiter model is `LeanInCoreProofs.Model.SyncCoreConcrete` in `leanin-core-proofs/LeanInCoreProofs/Model/SyncCoreConcrete.lean`, the test-only C trace drivers live in `leanin-core-proofs/C/`, and the test-only C trace driver and differential conformance harness over the concrete channel model are in [`tests/sync-core-channel-trace-contract.md`](tests/sync-core-channel-trace-contract.md) (CCT1–CCT6), recording empirical C-to-concrete-model trace conformance evidence only under single-threaded, serialized `pthread_mutex_t` and pinned Lean C ABI assumptions on Linux x86_64 — not a C-source proof, not a refinement, not a weak-memory, linearizability or progress/fairness proof, and no obligation discharge (all eight obligations remain undischarged). The issue #266 concrete semaphore, one-permit mutex and waiter-node model in `LeanInCoreProofs.Model.SyncCoreConcrete` in `leanin-core-proofs/LeanInCoreProofs/Model/SyncCoreConcrete.lean` (with the abstract contract in `LeanInCore.Model.RuntimeContract`) (`CSemState`, `CSemInv`, `cSemProject`) and its test-only C trace driver and temporary Lean differential harness in [`tests/sync-core-semaphore-waiter-trace-contract.md`](tests/sync-core-semaphore-waiter-trace-contract.md) (SWT1–SWT6) add empirical C-to-concrete-model conformance evidence only on bounded scripted and deterministic generated traces under the same single-threaded, serialized `pthread_mutex_t` and pinned Lean C ABI assumptions on Linux x86_64 (scalar Lean Nat waiter descriptors, `-DNATIVE_SYNC_TEST` probe-only build); that evidence is not a C-source proof, not a refinement, not a weak-memory proof, not a global ABI or compiler/FFI correspondence claim, and not a linearizability, progress or fairness proof, and both the model and trace evidence discharge no obligation (all eight obligations remain undischarged); `WaitGroup` stays Lean. The public wake/waiter boundary contract for those primitives, `Cancel`/`Join`, `Sched.Executor` and the `Runtime.Net` wake adapters is [`tests/public-wake-contract.md`](tests/public-wake-contract.md) with [`tests/public-wake-contract.sh`](tests/public-wake-contract.sh) (`controls --public-wake <case>`; `PARSER` and PWC1–PWC8, canonical records under `tests/public-wake/`). The separate lane-handoff modules `LeanIn.Runtime.LaneHandoff.Core`, `Spsc`, `Mpsc` and `MpscControl` live under [`LeanIn/Runtime/LaneHandoff/`](LeanIn/Runtime/LaneHandoff/Core.lean), with contracts in [`tests/lane-handoff-core-contract.md`](tests/lane-handoff-core-contract.md), [`tests/spsc-handoff-contract.md`](tests/spsc-handoff-contract.md), [`tests/mpsc-handoff-contract.md`](tests/mpsc-handoff-contract.md) and [`tests/mpsc-control-contract.md`](tests/mpsc-control-contract.md).

`LeanIn/Runtime/Net.lean` re-exports the lane-handoff family and exposes the public wake adapters `PinnedConn.attachWake` (with `WakeRegistration`/`WakeAttachResult`), `SharedWake` and `ExternalWorker`; the adapter/controls contract is [`tests/lane-integration-contract.md`](tests/lane-integration-contract.md) with [`tests/lane-integration-contract.sh`](tests/lane-integration-contract.sh) (LI1–LI5, LI8, `base`), and the benchmark grammar and campaign-artifact contract is [`tests/lane-benchmark-contract.md`](tests/lane-benchmark-contract.md) with [`tests/lane-benchmark-contract.sh`](tests/lane-benchmark-contract.sh) (LB1–LB8). `lake exe controls --lane-handoff` runs the 13 public adapter/handoff control cases and `--lane-handoff list` prints them; semantics and limits are in [03 — Synchronization](docs/design/03-synchronization.md#lane-handoff-primitives) and [PinnedConn](docs/pinned-conn.md#the-owner-lane-wake-adapter-pinnedconnattachwake).

## Benchmark

The current baseline is the cloud-isolated campaign measured on `88d4b13` (2026-12-17; worker `bench-01a27fa0`, zone `europe-west4-a`, `n4d-standard-8` 8 vCPU / 32 GB, AMD EPYC 9B45, kernel 6.18.64, NixOS). Method, full tables, profile evidence, limits and ranked optimization hypotheses are in [`docs/PERFORMANCE.md`](docs/PERFORMANCE.md) §12; the raw records are in [`bench/results/`](bench/results/) with campaign metadata in [`bench/results/campaign-88d4b13.md`](bench/results/campaign-88d4b13.md); the record grammar and driver options are in [`bench/PROTOCOL.md`](bench/PROTOCOL.md). The 0.21.0 benchmark coverage expansion is recorded in [`docs/PERFORMANCE.md`](docs/PERFORMANCE.md) §13: a fixed-worker campaign measured on `b4c4a0a` (2026-12-17; worker `bench-01a27fa0`, zone `europe-west4-a`, `n4d-standard-8` 8 vCPU / 32 GB, AMD EPYC 9B45, kernel 6.18.64, NixOS) covers the added runtime/scaling/contention/wake, dispatch/lifecycle and executor-peer rows, with raw records in `bench/results/runtime-b4c4a0a.txt`, `bench/results/dispatch-b4c4a0a.txt`, `bench/results/echo-b4c4a0a.txt` and `bench/results/perfstat-b4c4a0a.txt` and provenance in [`bench/results/campaign-b4c4a0a.md`](bench/results/campaign-b4c4a0a.md); the same section keeps the local shared-host smoke on `2780314` with raw records in `bench/results/smoke-*-2780314.txt` and provenance in [`bench/results/campaign-smoke-2780314.md`](bench/results/campaign-smoke-2780314.md). The fixed-worker campaign's limits are recorded there: true separate-host echo was not run (needs a second host or worker; the two-worker cycle is same-host serve/server-host over loopback), and fixed-worker perf counters are unavailable on `bench-01a27fa0` (no supported `cycles`/`instructions` PMU events, so all 16 `perfstat|` lines are `status=unavailable|reason=perf-failed`; the local smoke's 3 `status=ok` lines remain instrument-only).

```sh
nix develop -c lake build perfBench perfWorkloads perfDispatch
nix develop -c bash bench/runtime.sh        # perfBench: 30 scenario/mode pairs (including scaling, contention and wake decomposition)
nix develop -c bash bench/workloads.sh      # perfWorkloads: pinned-serve, mailbox-loop, tcp-framed
nix develop -c bash bench/dispatch.sh       # perfDispatch: dispatch variants and lifecycle microbenchmarks
nix develop -c bash bench/dispatch.sh --scenario handoff-dispatch --mode cps --arm all --lane-path public --wake all --capacity 8 --burst 1 --workers 2 --streams 4 --tail none --iterations 200 --repeats 1 --pin-cpus none
nix develop -c bash bench/dispatch.sh --scenario handoff-matrix --mode cps --route pinned-to-shared,shared-to-pinned,external --handoff all --capacity 8,64 --burst 1,8 --workers 2,4 --streams 1,4 --contention off,on --tail none --iterations 200 --repeats 1 --pin-cpus none
nix develop -c bash bench/dispatch.sh --scenario native-sync --mode cps --native-path public,c-direct --family channel,mutex,semaphore --case contention,parked,cancel,close --waiters 1,2,8 --iterations 200 --repeats 1 --pin-cpus none
nix develop -c bash bench/run.sh --client compiled  # echo calibration: LeanIn async/cps/vm vs Node 24, Tokio 1.54.2 and client-ceiling control
nix develop -c bash bench/run.sh --suite executor   # matched-worker executor suite: LeanIn vs Tokio (current_thread/multi_thread) and Node
nix develop -c bash tests/spsc-handoff/run-bench.sh  # paired interleaved Spsc/Channel/Home mailbox bench (records printed, not asserted)
nix develop -c bash tests/mpsc-handoff/bench.sh      # six paired mpsc/channel/home hot and park arms (records printed, not asserted)
```

`bench/runtime.sh` accepts `--scenario <name|all>`, `--mode <async|cps|vm|all>` or `--modes <csv>`, `--iterations`, `--repeats`, `--pin-cpus`, `--binary`, `--build`, `--carriers`, `--waiters`, `--stage`, `--saturator`, `--saturator-spins`, `--latency`, `--perf-stat`/`--perf-stat-mode`/`--perf-stat-out`, `--list` and `--help`; `bench/workloads.sh` accepts `--scenario <pinned-serve|mailbox-loop|tcp-framed|all>`, `--mode cps`, `--iterations`, `--repeats`, `--pin-cpus`, `--binary`, `--build`, `--list`, `--help` and the shape knobs `--serve-workers`, `--serve-connections`, `--serve-refused`, `--mailbox-capacity`, `--tcp-connections` and `--tcp-frame-bytes`; `bench/dispatch.sh` accepts `--scenario` among `dispatch`, the four `lifecycle-*` scenarios (`lifecycle-join`/`lifecycle-rawcell`/`lifecycle-outcome`/`lifecycle-spawn-cancel`), `handoff-dispatch`, `handoff-matrix` and `native-sync`, `--mode async|cps` (`async` only for `native-sync`), `--iterations`, `--repeats`, `--pin-cpus`, `--binary`, `--build`, `--workers`, `--streams`, `--variant <inline|shared|mailbox|all>`, `--outcome-cell <join|cell|all>`, `--perf-stat`/`--perf-stat-mode`/`--perf-stat-out`, `--commit`, `--capacity`, `--burst`, `--arm`, `--lane-path`, `--wake`, `--route`, `--handoff`, `--contention`, `--tail`, `--family`, `--case`, `--waiters`, `--native-path`, `--list` and `--help`; `--lane-path ffi` forces workers=1/streams=1 and wake `none`, refuses an explicit `--wake`, and does not define the `home` arm (a single-arm `home` selection is an argument error; mixed selections skip it with a stderr note), `handoff-matrix` requires workers>=2, `--case close` is only family `channel`, and `native-sync` rejects `--workers`/`--streams` (full grammar in `bench/PROTOCOL.md` and the lane-benchmark contract); `bench/run.sh` accepts `--suite echo|executor`, `--client compiled|python`, `--server-host`, `--serve`, `--bind-host`, `--lean-workers`, `--tokio-flavor`, `--tokio-workers`, `--peer-carriers`, `--iterations` and `--help`.

The handoff and native-sync benchmarks are discovery records, printed and never asserted. `bash tests/spsc-handoff/run-bench.sh` (paired Spsc/Channel/Home mailbox bench), `bash tests/mpsc-handoff/bench.sh` (six paired mpsc/channel/home arms) and the separate paired channel/mutex/semaphore record in [`tests/native-sync-contract.md`](tests/native-sync-contract.md) (candidate `2d81fcf7e62416548c4af35c6ac64aea95c660fd` against baseline archive `b4c4a0a4b369ee7bf27545e5ef30a5092698b1f4` on local host `guanyin`, three interleaved rounds, pinned CPUs 2-3, decision keep) are printed discovery records, with the guanyin native-sync record also local/indicative rather than a cloud-worker campaign. B218 is the local campaign on shared host `guanyin` measured on `2e95c3a` (144 handoff-dispatch / 275 handoff-matrix / 120 native-sync records; 32 logical CPUs, kernel 6.18.67, NixOS 27.05, load 1.19–4.38 / 2.47–3.23 / 2.78–3.03; `--pin-cpus none`); it remains the indicative/local record in [`docs/PERFORMANCE.md`](docs/PERFORMANCE.md) §14.1–§14.5 with raw files `bench/results/handoff-dispatch-2e95c3a.txt`, `bench/results/handoff-matrix-2e95c3a.txt`, `bench/results/native-sync-2e95c3a.txt` and sidecar `bench/results/campaign-2e95c3a.md`. B219 is the fixed-worker rerun measured on `0ec0edb` on cloud worker `bench2-01a27fa0` (zone `europe-west4-a`, `n4d-standard-8`, 8 vCPU / 32 GB, AMD EPYC 9B45, kernel 6.18.64, NixOS 26.05, 8 online CPUs 0-7, `--pin-cpus none`, 2026-12-17), recorded in [`docs/PERFORMANCE.md`](docs/PERFORMANCE.md) §14.6 with raw files `bench/results/handoff-dispatch-0ec0edb.txt` (144), `bench/results/handoff-matrix-0ec0edb.txt` (275), `bench/results/native-sync-0ec0edb.txt` (120) and sidecar `bench/results/campaign-0ec0edb.md`; repeats=1, iterations=200 (ffi 1000), load 0.66–1.05 / 0.61–0.70 / 0.33–0.37; no perfstat, PMU or profile claim (perf absent, `/proc/sys/kernel/perf_event_paranoid=2`, `--perf-stat` not used); the worker was deleted after the campaign so raw streams and sidecar are the record; B219 covers the same 144/275/120 records as B218, with no cross-machine ratio or speedup and no ratio between public and C-direct attribution scopes. The local paired public-wake/waiter wrapper pass measured on `e9f9af5` against `d881a86` on local shared host `guanyin` (32 logical CPUs, kernel 6.18.67, NixOS 27.05; `--pin-cpus none`; paired medians of four interleaved records per side; load ranges and limits in §14.7) is recorded in [`docs/PERFORMANCE.md`](docs/PERFORMANCE.md) §14.7 with raw files `bench/results/native-sync-e9f9af5.txt`, `bench/results/native-sync-d881a86.txt`, `bench/results/w219-paired-e9f9af5.txt`, `bench/results/w219-paired-handoff-e9f9af5.txt`, `bench/results/w219-paired-dispatch-e9f9af5.txt` and sidecar `bench/results/campaign-e9f9af5.md`; it claims no cross-machine ratio against §14.6 (`0ec0edb`) and no reduction for contention or handoff rows.

Selected printed evidence from the fixed-worker campaign (`0ec0edb`, single repeat, not a paired ratio; full tables in [`docs/PERFORMANCE.md`](docs/PERFORMANCE.md) §14.6):

| scenario           | row                                   | workers/streams/capacity/burst (or waiters) | ns/op                       | p50/p99/p999                                   | measured on |
| ---                | ---                                   | ---                                         | ---                         | ---                                            | ---         |
| `handoff-dispatch` | ffi/none/spsc                         | 1/1/1/1                                     | 139                         | 80/120/381                                     | `0ec0edb`   |
| `handoff-dispatch` | public/scheduler/spsc                 | 4/4/64/1                                    | 5151                        | 16975/42813/57235                              | `0ec0edb`   |
| `handoff-dispatch` | public/external/channel               | 2/4/8/1                                     | 4865                        | 16314/36985/40751                              | `0ec0edb`   |
| `handoff-matrix`   | pinned-to-shared/inline, contention 0 | 4/4/8/1                                     | 1212                        | 180/1202/6469                                  | `0ec0edb`   |
| `handoff-matrix`   | external/inline, contention 0         | 2/1/64/1                                    | 5091                        | 4407/15614/42204                               | `0ec0edb`   |
| `native-sync`      | async/channel/parked, waiters 1       | public / C-direct                           | public 14337 / C-direct 832 | public 6170/9645/33111 / C-direct 180/271/1593 | `0ec0edb`   |

The native-sync public and C-direct columns are different attribution scopes, not equivalent implementations; no speedup ratio is claimed.

Echo calibration, measured on `88d4b13` (`ROUNDS=9 CONNS=8 REQS=10000 PAYLOAD=1024 bash bench/run.sh --client compiled`, compiled client, 8 connections × 10 000 round trips × 1024-byte payload, Node v24.22.3, Tokio 1.54.2, loopback `127.0.0.1`). Each row is the per-arm minimum over that mode's 3 paired cycles; the ratio columns are the ranges of the same-invocation `pair|` ratios (peer/LeanIn; above 1 means LeanIn is slower), not ratios computed across invocations. The client-ceiling arm is the compiled client against itself as a control. Every row names its commit:

| mode    | LeanIn min rps | Node min rps | Tokio min rps | ceiling min rps | node/LeanIn (pairs) | tokio/LeanIn (pairs) | ceiling/LeanIn (pairs) | measured on |
| ------- | -------------- | ------------ | ------------- | --------------- | ------------------- | -------------------- | ---------------------- | ----------- |
| `async` | 139 530.5      | 160 604.2    | 333 686.7     | 787 976.8       | 1.036–1.151         | 2.022–2.392          | 4.775–5.702            | `88d4b13`   |
| `cps`   | 52 662.7       | 159 231.6    | 324 350.2     | 794 819.7       | 2.710–3.058         | 5.849–6.356          | 13.528–15.224          | `88d4b13`   |
| `vm`    | 132 821.1      | 164 945.1    | 327 753.2     | 786 930.2       | 1.242–1.286         | 2.451–2.468          | 5.787–6.029            | `88d4b13`   |

Runtime suite rows, measured on `88d4b13` (`nix develop -c bash bench/runtime.sh --iterations 1000 --repeats 3 --pin-cpus first`; minimum of 3 repeats, ns/op; `calibration` is a host control, not a target):

| scenario           | mode   | min ns/op | measured on |
| ------------------ | ------ | --------- | ----------- |
| `spawn-join`       | `async` | 1750     | `88d4b13`   |
| `spawn-join`       | `cps`   | 4628     | `88d4b13`   |
| `cross-worker-wake` | `cps`  | 25557    | `88d4b13`   |
| `channel`          | `cps`   | 653      | `88d4b13`   |
| `mailbox`          | `cps`   | 20313    | `88d4b13`   |
| `owner-lane`       | `cps`   | 30616    | `88d4b13`   |
| `mutex`            | `cps`   | 383      | `88d4b13`   |
| `semaphore`        | `cps`   | 377      | `88d4b13`   |

The displayed echo rows were measured at host load 0.67–0.89 / 0.46–0.52 / 0.23–0.26 and the runtime rows at 0.22–0.28 / 0.34–0.35 / 0.18–0.19 (1/5/15-minute load averages), on device `bench-01a27fa0` / `n4d-standard-8` / AMD EPYC 9B45 (kernel 6.18.64); every row names its commit. The fixed-worker campaign on `b4c4a0a` in [§13](docs/PERFORMANCE.md#13-the-0210-benchmark-coverage-expansion-fixed-worker-campaign-on-b4c4a0a-and-local-smoke-on-2780314) records the added runtime/scaling/contention/wake, dispatch/lifecycle and executor-peer rows with the limits named there: true separate-host echo was not run (needs a second host or worker) and fixed-worker perf counters are unavailable because `perf` reports no supported `cycles`/`instructions` PMU events (the local smoke `status=ok` rows are instrument-only).

### Wake handshake, event-ready loop iteration and write-request allocation (measured on `02b4c9c` against `0ced2e6`)

Measured on `0ced2e6 → 02b4c9c` with `bench/wake-handshake.sh`; method, ranges, host load and limits are in [`docs/PERFORMANCE.md`](docs/PERFORMANCE.md) §22. Deterministic observer counts are the primary evidence; the paired echo matrix is noisy.

| experiment | observed (base `0ced2e6` → head `02b4c9c`) | decision | measured on |
| --- | --- | --- | --- |
| deterministic wake/mode/allocation counts | owner-unparked writev async sends 1 → 0 and next `uv_run` ONCE/NOWAIT 1/0 → 0/1; parked-foreign control 1 send and exact 16 B both; owner wheel-wake sends 1 → 0; full try-write `pre_try_alloc_count` 1 → 0, `uv_write` 0, exact 40 B | keep; deterministic counts | `0ced2e6 → 02b4c9c` |
| paired queued-apply latency (100 iterations × 6 cycles) | base p50/max 100.11–100.12 ms / 100.12–100.13 ms with 100/100 samples over 50 ms; head p50 421–471 ns and max 641–851 ns with 0 over 50 ms | observed; event-ready return shape only | `0ced2e6 → 02b4c9c` |
| paired echo throughput (workers 1/2/4/8 × connections 1/8 × 6 cycles) | per-cycle multipliers cross 1 across the matrix (for example 0.5118 and 2.7142) | inconclusive; no throughput claim | `0ced2e6 → 02b4c9c` |
| borrowed-write copy cost (WH7) | one contiguous block copy per non-empty request at submission and zero copies on the apply/remainder path | keep copy, reject borrow (conditional on native pinned-buffer lifetime) | `0ced2e6 → 02b4c9c` |

The earlier `6b7e53a` headline (`defuncEcho async` 130 455 rps vs Node 138 505, ratio 1.062, Python client, A/B only) is **superseded** by this compiled-client campaign and remains a historical measurement of the earlier instrument in [`docs/PERFORMANCE.md`](docs/PERFORMANCE.md) §10, which also keeps the `d776e9b` rows. Re-measure at each release commit by re-running the drivers above; profile summaries and their limits are in §12.4–§12.5 and `bench/results/profile-*.txt`.

There is no HTTP request benchmark in this tree. The request benchmarks measured LeanIn's HTTP server against Node and the shipped `Std.Http.Server`, and the server, the arms it drove (`server`, `hello keep`, `stdServer`) and the `bench/` harness were removed in 0.11.0, so those rows cannot be re-run from this repository. They are kept in [`docs/PERFORMANCE.md`](docs/PERFORMANCE.md) as the run records they are, each with the commit it was measured on; that page's §1 states which of its sections are such a record.

What this tree does measure is the runtime itself, through the printed diagnostics in `LeanIn/Test/Control.lean`:

```sh
nix develop -c lake exe controls --runtime-bench   # the two server shapes, and the thread count
nix develop -c lake exe controls --runtime-sync    # the sync primitives, against Std.Sync
```

Every row is printed, never asserted, and `docs/PERFORMANCE.md` §1 states the drift band that governs how much a single reading attributes.

The owner-lane no-controls eager receive/settlement fast path is implemented on the existing direct pinned receive APIs (`PinnedConn.recvOnDeliverRoute`, `recv?`, `recvWithPinned` default controls, `recvWith?` default controls, `recvAsync`, `recvTimeout`, `recvTimeoutAfterSubmit`) and the compiled pinned-body awaited `PinnedConn.recvWith?`/`PinnedConn.recvAsync` shape on the carried connection: every `PinnedConn` receive surface first drains any pending connection-private lookahead (`takeLookahead`) in stream order when the eager gate admits the path; the owner-lane eager buffered take (`Io.ownerBufferedRead`, the internal `np_ctx_owner_read_buffered` export) is then attempted only by the surfaces that use it (`recv?`, `recvOnDeliverRoute`, `recvAsync`, `recvTimeout`, `recvTimeoutAfterSubmit`, the default no-deadline direct `recvWithPinned`/`recvWith?` path, and the compiled eager await helpers), while `recv` and `recvOnRegistered` drain lookahead and settle it inline without the owner-buffered take, otherwise running their existing read paths; on those owner-buffered surfaces, already-buffered bytes or observed EOF settle inline on the owner lane through the internal `np_ctx_owner_read_buffered` export with no per-request `OwnerStop` registration/commit, `Leaf.watchCancel`, `Task.Cancel.new`, `Task.Join`/pinned-lane item, or native read registration, while declines, controls-present, parked buffers, first EOF before EOF observation, closed/cancelled/error state and aliased/stored/ascribed/different-`PinnedConn` operands keep the existing typed fallback. The paired deterministic record is [`bench/results/callgrind-p300-df0a20b.txt`](bench/results/callgrind-p300-df0a20b.txt) with sidecar [`bench/results/campaign-p300-df0a20b.md`](bench/results/campaign-p300-df0a20b.md), summarized with its limits in [`docs/PERFORMANCE.md`](docs/PERFORMANCE.md#p300-owner-lane-no-controls-eager-receivesettlement-fast-path-measured-on-df0a20b-against-f9f2456); it states shared-host callgrind instruction and call counts only, with no wall-time, throughput, ratio or threshold claim.

## Documentation

| Document                                                           | Contents                                                                                                                             |
| ------------------------------------------------------------------ | ------------------------------------------------------------------------------------------------------------------------------------ |
| [`PLAN.md`](docs/PLAN.md#012-roadmap)                              | The plan, the 0.12 roadmap that shipped, and the status                                                                              |
| [`ROADMAP.md`](ROADMAP.md)                                         | The 0.29.0 roadmap: downstream performance follow-ups, leanin-core split and deferred formalization                                                |
| [`docs/releases/0.14.0.md`](docs/releases/0.14.0.md)               | The 0.14.0 release record: the stream abstraction and the pinning work                                                               |
| [`docs/releases/0.14.1.md`](docs/releases/0.14.1.md)               | The 0.14.1 release record: fixture repairs, rehome robustness, listener close, and the pinned-cell wake fixes                                  |
| [`docs/releases/0.15.0.md`](docs/releases/0.15.0.md)               | The 0.15.0 release record: async-def awaitability, the stream seam's next half, and runtime robustness                              |
| [`docs/releases/0.15.1.md`](docs/releases/0.15.1.md)               | The 0.15.1 release record: stop-deadline abort, CF1 disposition, and the CI flake recipe                              |
| [`docs/releases/0.16.0.md`](docs/releases/0.16.0.md)               | The 0.16.0 release record: scoped spawn brackets, the select! sugar, the deadline race, and the registry cancellation arm        |
| [`docs/releases/0.17.0.md`](docs/releases/0.17.0.md)               | The 0.17.0 release record: CPU affinity, wake hardening, inherited-fd stdio, signals as executor events, shared + pinned UDP          |
| [`docs/releases/0.18.0.md`](docs/releases/0.18.0.md)               | The 0.18.0 release record: typed error channel for `async def`, async self-stdio, `recvUntil` framing, the outbound pinned story |
| [`docs/releases/0.19.0.md`](docs/releases/0.19.0.md)               | The 0.19.0 release record: machine effects, the naming convention, the standing benchmark, the entry-form table |
| [`docs/releases/0.20.0.md`](docs/releases/0.20.0.md)               | The 0.20.0 release record: the machine target, the migrated-surface cutover, and the runtime line |
| [`docs/releases/0.21.0.md`](docs/releases/0.21.0.md)               | The 0.21.0 release record: the benchmark map, native handoffs, and runtime fixes |
| [`docs/releases/0.22.0.md`](docs/releases/0.22.0.md)               | The 0.22.0 release record: the lower-layer contract, wrapper pass, and machine fast paths |
| [`docs/releases/0.22.1.md`](docs/releases/0.22.1.md)               | The 0.22.1 release record: the serveShared non-pinned published-route fix for capability-less awaits |
| [`docs/releases/0.23.0.md`](docs/releases/0.23.0.md)               | The 0.23.0 release record: machine-awaitable pinned send and the M4 socket-effects scope |
| [`docs/releases/0.24.0.md`](docs/releases/0.24.0.md)               | The 0.24.0 release record: true separate-host echo, controlled UDP receive and the raw-registration hot-path fix |
| [`docs/releases/0.25.0.md`](docs/releases/0.25.0.md)               | The 0.25.0 release record: echo-profile allocation/lock follow-ups, machine-direct fast paths and pinned-lane entry |
| [`docs/releases/0.26.0.md`](docs/releases/0.26.0.md)               | The 0.26.0 release record: ordinary direct delivery, allocation/lock follow-ups, native-registration triage and pinned caller-owned serving |
| [`docs/releases/0.26.1.md`](docs/releases/0.26.1.md)               | The 0.26.1 patch record: raw-registry overflow fast-out and settled withdrawal skip (#261 slice A) |
| [`docs/releases/0.27.0.md`](docs/releases/0.27.0.md)               | The 0.27.0 release record: bounded formal freeze, native-verification spikes, capacity profile, dispatch/wake optimization and stop-drain fix |
| [`docs/releases/0.27.1.md`](docs/releases/0.27.1.md)               | The 0.27.1 patch record: self-contained interpreter loader and shared-executor inject-cell optimization |
| [`docs/releases/0.29.0.md`](docs/releases/0.29.0.md) | The 0.29.0 release record: downstream performance follow-ups (netuv wake, owner-origin, pinned owner-lane, placement/rehome, async/executor primitives), leanin-core split and carried 0.28.1 patch |
| [`docs/releases/0.29.1.md`](docs/releases/0.29.1.md) | The 0.29.1 patch record: owner-lane eager pinned send fast path (#295) |
| [`docs/releases/0.29.2.md`](docs/releases/0.29.2.md) | The 0.29.2 patch record: owner-lane eager pinned receive fast path (#297) |
| [`docs/releases/0.29.3.md`](docs/releases/0.29.3.md) | The 0.29.3 patch record: owner-lane eager receive/settlement fast path (#300) |
| [`docs/releases/0.30.0.md`](docs/releases/0.30.0.md) | The 0.30.0 release record: proxy/streaming primitives, client streaming exchange, per-carrier stream jobs and bounded native stream-job queue |
| [`docs/releases/0.31.0.md`](docs/releases/0.31.0.md) | The 0.31.0 release record: generic pollable fd / IoSource primitive and Pinned.finally owner-stop teardown fix |
| [`docs/releases/0.28.0.md`](docs/releases/0.28.0.md) | The 0.28.0 release record: owner-lane wait-any-of arms, directional finish, sync_core/SPSC/pinned-cell/runtime-boundary/event-loop-seam refinement and the v0.27.1 patch |
| [`docs/releases/0.28.1.md`](docs/releases/0.28.1.md) | The 0.28.1 patch record: raw callback MT marking (#286) and carrier-loop raw/direct shutdown drain (#287) |
| [`ROADMAP-0.14.md`](ROADMAP-0.14.md)                               | The 0.14.0 plan: the stream abstraction, pipes and subprocess stdio, and the accept-time pinning work                               |
| [`docs/decisions.md`](docs/decisions.md)                           | D0–D42 plus the R1 rider, all closed, each with its evidence — including the `«leanin-core»`/`«leanin-core-proofs»` package split in D40, the owner-lane readiness decision in D41 and the ownership/stream-job decision in D42 — and the limits each entry leaves open                                |
| [`docs/channels.md`](docs/channels.md)                             | The bounded channel mailbox pattern, its native core, owner-route wake and sibling handoffs                                          |
| [`docs/pinned-conn.md`](docs/pinned-conn.md)                       | The accepted `PinnedConn` handler contract, including the owner-lane wake adapter, the controlled and plain machine-awaitable receives, the machine-awaitable pinned sends and the owner-lane readiness observation |
| [`docs/design/03-synchronization.md`](docs/design/03-synchronization.md) | Synchronization primitives, the native sync core, the lane-handoff families and the lane-handoff wake adapters                 |
| [`docs/design/04-pinning.md`](docs/design/04-pinning.md)           | Pinning: the owner-only lane, pinned connections and clients, and teardown order                                                    |
| [`docs/design/06-io-and-timers.md`](docs/design/06-io-and-timers.md) | I/O, timers, child processes, deadlines, loop release and delivery invariants                                                     |
| [`docs/design/13-runtime-contract.md`](docs/design/13-runtime-contract.md) | The backend-neutral lower-layer runtime contract, pure Lean protocol model and trusted-base/refinement-obligation register   |
| [`docs/design/14-direct-machine-fast-path.md`](docs/design/14-direct-machine-fast-path.md) | The direct-machine fast-path design and evaluation: synchronous spawn/select/channel/timer lowering, M227 measurement and limits |
| [`docs/design/15-native-verification-spike.md`](docs/design/15-native-verification-spike.md) | The native verification spike: Sealean as a C-source proof route, observed gaps and bounded no-go |
| [`docs/design/16-machine-entry-spike.md`](docs/design/16-machine-entry-spike.md) | The machine-entry and native-driver spike: cost fit, GC/ownership/continuation boundaries, model and bounded no-go |
| [`docs/design/17-spsc-refinement.md`](docs/design/17-spsc-refinement.md) | The lane-handoff SPSC arm/doorbell concrete model and its bounded empirical C trace conformance (SPR1–SPR6), with explicit single-thread and ordered-atomic limits |
| [`docs/design/18-pinned-cell-refinement.md`](docs/design/18-pinned-cell-refinement.md) | The pinned-cell owner/foreign queue concrete model and its bounded empirical C trace conformance (PCC1–PCC7), with explicit single-threaded and Lean C ABI limits |
| [`docs/design/19-runtime-boundary.md`](docs/design/19-runtime-boundary.md) | The bounded Lean runtime ABI, GC/refcount, mark-MT and external-class boundary model, its named assumption/limit registers and non-proof limits |
| [`docs/design/20-event-loop-seam.md`](docs/design/20-event-loop-seam.md) | The event-loop capability seam: concrete Lean loop model, twelve-entry assumption register and bounded retain-libuv decision note |
| [`tests/lower-layer-contract.md`](tests/lower-layer-contract.md)   | The lower-layer contract and Lean model fixture (LL1–LL6 and the base-absence observation)                                           |
| [`tests/event-loop-seam-contract.md`](tests/event-loop-seam-contract.md) | The event-loop capability seam contract and fixture (EL1–EL8 and the base-absence observation) |
| [`tests/owner-lane-arms-contract.md`](tests/owner-lane-arms-contract.md) | Owner-lane wait-any-of arms: retained `Submitted` ops, absolute deadlines and `selectOwner` typed refusals, first-ready outcomes, claim-before-pendingWin shared atomic consumption (a committed submitted winner cannot lose later; a plain-select lost claim leaves the outcome pending and keeps registered/later arms eligible), losing-arm Lean-only withdrawal and no-loss settlement (OA1–OA9) |
| [`tests/sync-core-channel-trace-contract.md`](tests/sync-core-channel-trace-contract.md) | The test-only C trace driver and differential conformance harness for the sync_core channel concrete model (CCT1–CCT6) |
| [`tests/spsc-core-refinement-contract.md`](tests/spsc-core-refinement-contract.md) | The test-only C trace driver and differential conformance harness for the lane-handoff SPSC concrete model (SPR1–SPR6) |
| [`tests/pinned-cell-core-refinement-contract.md`](tests/pinned-cell-core-refinement-contract.md) | The test-only C trace driver and differential conformance harness for the pinned-cell owner/foreign queue concrete model (PCC1–PCC7 and base) |
| [`tests/sync-core-semaphore-waiter-trace-contract.md`](tests/sync-core-semaphore-waiter-trace-contract.md) | The test-only C trace driver and differential conformance harness for the sync_core concrete semaphore, one-permit mutex and waiter model (SWT1–SWT6) |
| [`tests/formal-impact-contract.md`](tests/formal-impact-contract.md) | Native-seam formal-impact coverage map and disposition checks (FI1–FI2)                                                           |
| [`tests/interpreter-loader-contract.md`](tests/interpreter-loader-contract.md) | Self-contained `libleanin_LeanIn.so` interpreter loading, downstream/benchmark directories, copied closures and the missing-loader failure (NL1–NL4) |
| [`tests/compiled-item-guard-contract.md`](tests/compiled-item-guard-contract.md) | Compiled awaited-item guard for raw IO step throws (CIG1–CIG4)                                                              |
| [`tests/stream-job-ownership-contract.md`](tests/stream-job-ownership-contract.md) | Per-worker `WorkerBinding`, owner-lane `OwnerSession` and chosen worker `StreamJobOwner` placement, typed refusals, close/cancel/stop limits and the documentation/pin consistency check (SJ1–SJ6) |
| [`tests/connected-stream-finish-contract.md`](tests/connected-stream-finish-contract.md) | Connected-stream directional finish (write-side half-close) contract and limits (CF1–CF13; CF13 released-loop failed finish/retained shutdown) |
| [`tests/worker-observation-contract.md`](tests/worker-observation-contract.md) | Public `Task.Async` worker and owner-lane observations: live carrier identity, unbound/synthetic `none`, rebound continuation, pinned monadic/compiled parity and the non-pinned compiled limit (WO1–WO6) |
| [`tests/pinned-placement-entry-contract.md`](tests/pinned-placement-entry-contract.md) | Public pinned-lane placement entry from unpinned `Task.EAsync` and `Shared` steps: current/explicit start, typed refusals, owner-lane body invariants, settlement and cancel/drop/stop semantics, and no connection (PE1–PE13) |
| [`tests/proxy-owner-readiness-contract.md`](tests/proxy-owner-readiness-contract.md) | Owner-lane readiness over `PinnedConn.readEvent` typed socket events and `PinnedConn.state` flags composed with `selectOwner`, `Submitted`, `Mpsc` and `Task.Join` (POR1–POR9) |
| [`tests/pinned-owner-lane-contract.md`](tests/pinned-owner-lane-contract.md) | Pinned owner-lane synchronous `IO` lift, direct pinned receive (deadlines, stop, cancellation, close), direct pinned send/sendAll, owner-lane eager single/vector send fast path with lock-free gate and fallback/no-recall limits, owner-lane no-controls eager buffered receive fast path (direct APIs and carried compiled pinned-body `recvWith?`/`recvAsync` awaits, with first-EOF/controls/parked/alias fallback), deterministic callgrind/lock/registration/wake measurement selector (OWN14), remaining-lock limits and fallback/no-recall limits, and the reader-facing documentation detector (OWN1a–OWN1f, OWN2a–OWN2c, OWN3a–OWN3c, OWN4a–OWN4b, OWN5–OWN7, OWN8, OWN9, OWN10, OWN11, OWN12, OWN13, OWN14) |
| [`tests/pinned-owner-cell-contract.md`](tests/pinned-owner-cell-contract.md) | Owner-lane non-multi-threaded mutable cell `LeanIn.Runtime.OwnerLaneCell`: roundtrip ownership and idempotent destroy, unpublished marking rule and mark-on-publish, symbol boundary and the reader-facing documentation detector (OC1–OC3, base, OC4) |
| [`tests/pollable-fd-contract.md`](tests/pollable-fd-contract.md) | Generic pollable descriptor source `LeanIn.Runtime.Io.IoSource`: owned/borrowed adoption, readiness, one-shot read/write, close settlement, CPS withdrawal, local refusals and limits, the `docs/interface.md` `IoSource` awaitability-row/API-limit text pin (PF9) and the no-FUSE/no-device-protocol absence and preservation pin over `LeanIn/` and `c/netuv.c` (PF10) (PF1–PF10, PARSER, BASE) |
| [`tests/owner-lane-readiness-contract.md`](tests/owner-lane-readiness-contract.md) | Owner-lane non-consuming readiness: `PinnedConnReadiness`/`PinnedConn.observeReadiness`/`PinnedConn.readinessAsync`, lookahead preservation across pinned receives, receive-surface half-close/reset recording, select/StreamJob composition, stop/cancel/close first-wins and docs/pins (OLR1–OLR13) |
| [`docs/interface.md`](docs/interface.md)                           | The fixed interface: one spec, two implementations                                                                                   |
| [`docs/tokio-workplan.md`](docs/tokio-workplan.md)                 | The eighteen deliverables of the current milestone, with the evidence each requires                                                  |
| [`docs/nats-transport-plan.md`](docs/nats-transport-plan.md)       | The NATS transport workplan: deliverables, start gates, and the order each unblocks the next                                         |
| [`docs/transport.md`](docs/transport.md)                           | The TCP and pinned carriers' cancellation and close semantics, the datagram surface (`LeanIn.Net.Udp`, shared and pinned), with the limits and non-goals                                         |
| [`docs/proof-strategy.md`](docs/proof-strategy.md)                 | Property ladder, three-layer architecture, trusted base, the hard parts                                                              |
| [`docs/primitive-theory.md`](docs/primitive-theory.md)             | What the externs guarantee: axioms, discharge, control tests                                                                         |
| [`docs/tokio-map.md`](docs/tokio-map.md)                           | What we are taking from Tokio, component by component, with line anchors                                                             |
| [`docs/async-vm.md`](docs/async-vm.md)                             | The defunctionalisation approach: raw delivery, `VM`, `async`                                                                        |
| [`docs/async-guide.md`](docs/async-guide.md)                       | Writing a server with `async`: result-bearing declarations, the callback integration form, the effect set, the rules, and the limits |
| [`docs/lean-scheduler.md`](docs/lean-scheduler.md)                 | The scheduler Lean actually uses today, read out of the runtime source                                                               |
| [`docs/lean-concurrency-today.md`](docs/lean-concurrency-today.md) | What Lean 4.35 already gives you, and the measured gaps                                                                              |
| [`docs/reading-list.md`](docs/reading-list.md)                     | Annotated primary sources for proving scheduler facts, with verification status                                                      |
| [`docs/evidence.md`](docs/evidence.md)                             | Every measured and read-first-hand fact, with commands and anchors                                                                   |
| [`docs/PERFORMANCE.md`](docs/PERFORMANCE.md)                       | Measured performance, its instruments, and the shapes where we are worse                                                             |
| [`docs/introduction.md`](docs/introduction.md)                     | The first-principles introduction and design series, from mental model to signals                                                      |

## Reference material

`Vendor/tokio/` is a read-only copy of the Tokio source, kept so that "this algorithm came from Tokio" is checkable line by line. It is outside the build and carries Tokio's own licence.

## Licence

Apache License 2.0 — the full text is [`LICENSE`](LICENSE), and the attribution it asks for is in [`NOTICE`](NOTICE).

Copyright 2026 Scidonia Limited.

## Releases

- **0.10.0** - the runtime and pinned-transport release: the owner-only `PinnedClient` with a stable executor token and lossless `Transport.recv?` stop/deadline, owner-route cancellation and handler affinity, and the mailbox pattern. Breaking: the WebSocket client is removed.
- **0.10.1** - group serving now returns handler errors instead of reporting success.
- **0.11.0** - removal and the non-Windows runtime backlog: TLS and HTTP leave this repository, so downstream protocols own both, alongside the per-loop accept seam, IPv6, and the correctness and contract completions. Released as `v0.11.0` ([`docs/releases/0.11.0.md`](docs/releases/0.11.0.md)).
- **0.12.0** - the dependent-unblocking runtime and ownership work: owner atomics, the broader cross-executor cancellation, the multi-carrier caller-owned serve, the service placement answer, and the contract and test gaps downstream pins depend on. Released as `v0.12.0` ([`docs/releases/0.12.0.md`](docs/releases/0.12.0.md)).
- **0.13** - the quality-work cycle: the first-principles documentation and the proof-side statements, closed without a version of its own. No runtime or API behaviour changed, so it landed on `main` as a docs merge and downstreams did not bump pins ([`ROADMAP.md`](ROADMAP.md)).
- **0.13.0** - the lock slate: the private pinned lane, the lean owner cell, the owner ring without its capacity-scaled copy, the failure-carrying `Join` fast path and checked task ids, the narrowed pinned order promise, and the stop and teardown repairs, with the rewritten design series including the `async def` chapter. Breaking: `Join` is opaque, so the undocumented `lock` field is gone. Released as `v0.13.0` ([`docs/releases/0.13.0.md`](docs/releases/0.13.0.md)).
- **0.14.0** - the stream abstraction and pinning: one connected-stream interface over five carriers (TCP, pinned TCP, pipes, Unix-domain sockets, child stdio), buffered read and write wrappers, listener and connector capabilities, subprocess spawning, the accept-time pinning work (pin, rehome, pinned hostname connects, pinned Unix-domain connect and serve, pinned spawn with born-pinned stdio ends), and the timer-wheel wake fix. Additive over 0.13.0; no surface removed or reshaped. Released as `v0.14.0` ([`docs/releases/0.14.0.md`](docs/releases/0.14.0.md)).
- **0.14.1** - patch fixes over 0.14.0: fixture and setup-gate repairs (#158, #147, #89, #165), rehome close-refusal and pump-failure settlement (#148/#149), listener close failing loudly (#161), the PinnedCell teardown panic and same-loop pool wake fixes (#162), and the pinned `Transport.recvSized?` dictionary entry. Additive over 0.14.0; no surface removed or reshaped. Released as `v0.14.1` ([`docs/releases/0.14.1.md`](docs/releases/0.14.1.md)).

- **0.15.0** - async-def awaitability: channels, mailboxes, heterogeneous select and nested `async def` awaits with stated cancellation and affinity (#140); the stream seam's next half: cancelable reads, the `Net.Error` error channel, and the pinned twin record (#156); spawn ownership linearization (#150); UDS pathname lifecycle with conditional unlink (#146); the `Runtime.Pinned.placeOn` verb (#157); the mutex census with its measured keep decision (#126/#137); RV2-RV4 public seams (#110); and the retention instrument repair (#136). Released as `v0.15.0` ([`docs/releases/0.15.0.md`](docs/releases/0.15.0.md)).
- **0.15.1** - patch fixes over 0.15.0: the stop-deadline abort now covers every registered carrier loop, with the fixture in CI for the first time (#163); the CF1 base contradiction dispositioned as a fixture sequencing artifact (#164); and the CI flake recipe — a red names every compared field, one bounded rerun that never masks a genuine red (#166). The sc-http-lean c5 report (#162) was investigated and closed without change after the reporter retracted the attribution. Released as `v0.15.1` ([`docs/releases/0.15.1.md`](docs/releases/0.15.1.md)).
- **0.17.0** - general utility release: per-carrier CPU affinity (#122); executor wake hardening — the foreign pinned push wakes its carrier and an unregistered maker is refused loudly (#175); inherited-fd stdio so first-class PTY dissolves downstream (#145); signals as executor events — re-armable awaitable + documented-lossy channel wrapper, graceful-shutdown settlement on the stop path (#177); shared + pinned UDP datagram clients (#128). Released as `v0.17.0` ([`docs/releases/0.17.0.md`](docs/releases/0.17.0.md)).
- **0.18.0** - the typed error channel for `async def` (`VMOf ε α`, `raises E`, compiled `try`/`catch`; #183) with the match-count collapse pinned by contract; async self-stdio — fd 0/1/2 adopted as ordered async `ConnectedStream`s (#182); `BufReader.recvUntil` — delimiter-delimited reads with a mandatory cap (#184); the outbound pinned story per the consumer's binding requirements (#179). Released as `v0.18.0` ([`docs/releases/0.18.0.md`](docs/releases/0.18.0.md)).
- **0.19.0** - machine effects and the naming convention: machines gain `spawnAwait`, executor-delivered timers, and channel wakes as machine effects (#185), closing the cps 2.08× gap against Node on the echo benchmark (#187); the effect surface named by awaitability with the EN1/EN2 guardrail contracts (#194); the dogfood pass porting internal programs onto machine form with byte-identical trace pairing (#186); the self-stdio line protocol (#192); the carrier-loop boundary docs (#193) with the Join one-shot paragraph (#200); and the PHC contract family pinning the pinned host-connect resolver order and DNS-inclusive budget (#202). Released as `v0.19.0` ([`docs/releases/0.19.0.md`](docs/releases/0.19.0.md)).
- **0.20.0** — the machine target lands: milestones M1–M5 implement the machine spec (reference-CPS pairing oracle, typed raises and the internal abort route, completion callbacks as machine entries, the native compiled abort case, computed inlining, pinned-body machine awaits and the migrated-surface cutover); the runtime line adds parked-lane attach (#195), general handler cancellation (#189), guaranteed-lossless segment drain (#197), native heterogeneous select with the persistent-read probe (#170), the refusal-message audit (#198), the `async def` visibility-modifier fix, and the delivery documentation. Released as `v0.20.0` ([`docs/releases/0.20.0.md`](docs/releases/0.20.0.md)).
- **0.21.0** — benchmark map and native handoff/runtime line: v0.20.0 fixed-worker baseline and expanded benchmark/native-sync campaigns (#213); native lane-handoff common core, SPSC and bounded MPSC with wake adapters and controls (#214/#215); native Channel/Mutex/Semaphore cores (#216); compiled `finally`/bracket finalization and `Process.reap` migration (#205); pinned awaited-waiter owner-lane routing (#217); machine-form `PinnedConn.recvWith?` (#209); listener abort, teardown-ordering, carrier-snapshot, select-idiom and reader-page fixes (#207/#208/#211/#212). Released as `v0.21.0` ([`docs/releases/0.21.0.md`](docs/releases/0.21.0.md)).
- **0.22.0** — performance map, lower-layer contract, and machine fast paths: backend-neutral runtime contract and Lean model with categorized trusted-base register and explicit refinement obligations (#218/#228); pure-Lean wake/waiter wrapper pass and pinned-lane foreign batch detach (#219/#125); direct-machine ready select/channel/sync lowering and spawn+join collapse (#220/#227); compiled item guard, plain `PinnedConn.recvAsync`, bracket settlement and machine-typed callback guidance (#223-#226); fixed-worker 0.22-vs-0.21 and Node/Tokio comparisons, software-only perfstat mode, SPSC benchmark hang fix, and separate-host IAP-tunnel limit (#222/#230/#213/#229). Released as `v0.22.0` ([`docs/releases/0.22.0.md`](docs/releases/0.22.0.md)).
- **0.22.1** — patch fix for the `serveShared` handler-entry placement regression exposed by the guarded compiled-await path (#233): capability-less awaits on a non-pinned, non-default connection now follow the connection's published serving route instead of falling back to the awaiting context's shared route; pinned/owner-stop and default-context behavior unchanged; adds the compiled-body `CMS2` regression. Released as `v0.22.1` ([`docs/releases/0.22.1.md`](docs/releases/0.22.1.md)).
- **0.23.0** — machine-awaitable pinned send (`PinnedConn.sendAsync` / `sendAllAsync`, typed `LeanIn.Net.Error`, full-write and explicit empty-no-op semantics, owner-lane/stop/cancel/abort contracts, MA14-MA17) and the M4 socket-effects scope pin (#232 S1, #185 S0). Existing `PinnedConn.send`/`sendAll` unchanged; #232 S2 and downstream W14 measurement deferred. Released as `v0.23.0` ([`docs/releases/0.23.0.md`](docs/releases/0.23.0.md)).
- **0.24.0** — true VPC-internal separate-host echo benchmark (#213), controlled no-loss UDP receive with private retained reader and capacity-one slot (#238), and the cached `NETUV_RAW_CHECK` hot-path fix (#242). The C218 formal-contract track and #232 S2 remain outside this release. Released as `v0.24.0` ([`docs/releases/0.24.0.md`](docs/releases/0.24.0.md)).
- **0.25.0** — echo-profile performance follow-ups: Task allocation/refcount reductions (#243), runtime lock and waiter-registration reductions (#244), public worker/owner-lane observations (#249), single-owner machine-direct connection and VM fast paths (#246/#251), and the public pinned-lane entry/awaitable settlement from unpinned tasks (#252). Released as `v0.25.0` ([`docs/releases/0.25.0.md`](docs/releases/0.25.0.md)).
- **0.26.0** — echo profile follow-ups and pinned caller-owned serving: ordinary `serveShared` direct delivery and the #232 S2 non-material decision (#254), compiled async allocation/refcount reductions (#255), lock/syscall and executor hot-path occupancy mirrors (#256), native-registration expectation triage (#248), and the public `Runtime.servePinned` caller-owned serve entry for `PinnedConn` bodies (#259). Released as `v0.26.0` ([`docs/releases/0.26.0.md`](docs/releases/0.26.0.md)).
- **0.26.1** — raw-registry overflow fast-out and settled withdrawal skip (#261 slice A): `np_ctx_raw_take_t` fast-outs on an empty overflow pool with occupancy accounting/check, and withdrawable raw actions skip the exact-ticket native take after a synchronous settled marker. Patch release; no public API change. Released as `v0.26.1` ([`docs/releases/0.26.1.md`](docs/releases/0.26.1.md)).
- **0.27.0** — bounded abstract lower-layer freeze with concrete `sync_core` channel model and C trace conformance (#264/#265), formal-impact map (#274), Sealean and machine-entry NO-GO spikes (#273/#188), 64-connection capacity profile (#275), shared-executor dispatch/wake reduction (#276), stop-drain fix (#247), and the v0.26.1 raw-registry patch. Released as `v0.27.0` ([`docs/releases/0.27.0.md`](docs/releases/0.27.0.md)).
- **0.27.1** — patch: self-contained `libleanin_LeanIn.so` interpreter loading (#279) and post-E276 shared-executor inject-cell optimization with 64-connection evidence (#280). Patch-class only; no public API/semantic change. Released as `v0.27.1` ([`docs/releases/0.27.1.md`](docs/releases/0.27.1.md)).
- **0.28.0** — owner-lane wait-any-of arms (#283), directional finish/write half-close (#284), pure-Lean concrete refinement and C conformance for sync_core semaphore/mutex/waiter (#266), SPSC (#268), pinned-cell (#270), runtime ABI/GC boundary (#271) and event-loop seam (#272), with the v0.27.1 patch lane carried in. Released as `v0.28.0` ([`docs/releases/0.28.0.md`](docs/releases/0.28.0.md)).
- **0.28.1** — patch: raw callback MT marking (#286) and carrier-loop raw/direct shutdown drain (#287). Native/runtime correctness and lifecycle repair only; no public API or contract-shape change. Released as `v0.28.1` ([`docs/releases/0.28.1.md`](docs/releases/0.28.1.md)).
- **0.29.0** — downstream performance follow-ups: netuv event-ready/parked wake handshake (#291), owner-origin commit/TLS lane/targeted wake (#290), pinned owner-lane primitives (#292), chosen-worker placement/rehome/direct-slot lanes (#293), async/executor primitives (#294), plus the `leanin-core`/`leanin-core-proofs` package split (#285) and carried 0.28.1 patch; #278 formalization deferred. Released as `v0.29.0` ([`docs/releases/0.29.0.md`](docs/releases/0.29.0.md)).
- **0.29.1** — patch: owner-lane eager pinned send fast path (#295) on the existing send APIs, with no public API/signature/typed-outcome change. Released as `v0.29.1` ([`docs/releases/0.29.1.md`](docs/releases/0.29.1.md)).
- **0.29.2** — patch: owner-lane eager pinned receive fast path (#297) on the existing receive APIs, with no public API/signature/typed-outcome change. Released as `v0.29.2` ([`docs/releases/0.29.2.md`](docs/releases/0.29.2.md)).
- **0.31.0** — generic pollable fd / `IoSource` primitive (#308) and `Pinned.finally` cleanup under owner-executor stop (#315), plus the CW7/RR8 README-history fixture maintenance. Released as `v0.31.0` ([`docs/releases/0.31.0.md`](docs/releases/0.31.0.md)).
- **0.30.0** — proxy and streaming primitives: owner-lane non-blocking readiness/select over socket events and stream queues (#303), public Pinned owner-lane client streaming exchange (#304), per-carrier client actor/session ownership and chosen-worker stream jobs (#305), bounded native stream-job queue (#298), plus the v0.29.3 eager receive/settlement patch (#300). Released as `v0.30.0` ([`docs/releases/0.30.0.md`](docs/releases/0.30.0.md)).
- **0.29.3** — patch: owner-lane eager receive/settlement fast path (#300), removing per-request OwnerStop/watchCancel/Task.Cancel/ProcessWaits on the no-controls receive/await shape across direct and compiled pinned-body paths, with typed fallback preserved and no public API/signature/awaitability-row change. Released as `v0.29.3` ([`docs/releases/0.29.3.md`](docs/releases/0.29.3.md)).
- **0.16.0** - scoped spawn: `Process.withSpawn`/`withSpawnPinned` brackets guarantee kill-then-await on every exit path, making the live-child release refusal structurally impossible for scoped spawns (#171); the `select!` sugar desugars heterogeneous branches onto the homogeneous select (#167); `Runtime.withDeadline` races a deadline with full-protocol loser cancellation (#168); and `Registry.cancelAll` cancels all members with exactly-once cleanup held under a two-carrier race (#169). Released as `v0.16.0` ([`docs/releases/0.16.0.md`](docs/releases/0.16.0.md)).
