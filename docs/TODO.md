# LeanIn TODO

Open work found while serving lean-routing and LeanIO on LeanIn. Ordered by what blocks production serving, then what the ports exposed as ergonomics or performance, then backend and release work.

## P0 — lifecycle correctness

- [x] **Deadline abort on drain.** `serveUntilStoppedWithDeadline` arms a grace timer when the executor starts stopping, cancels the handles the registry still holds, aborts parked operations and timers, and then awaits the registry, so a handler parked in a long sleep cannot hold shutdown. A drain that finishes first disarms the timer.
  - Evidence: `Runtime.Net.serveUntilStoppedWithDeadline`, `Runtime.stopWithDeadline`, `bash tests/drain-deadline.sh` (one client, 60 s handler sleep, 100 ms grace: the request reports `aborted`, its scope cleanup runs once, and the loop returns in ~101 ms) and `bash tests/stop-deadline.sh` (scope reports `aborted` in ~151 ms).
- [x] **Cancellable parked timers.** Wheel entries carry an `onCancel` and an identity; `Clock.scheduleCancel` returns a retirement action, and `VM.sleep` registers it with the ambient `Scope`. `Scope.cancelNow` retires the wheel entry immediately (or the driver runs `onCancel` if it already took the timer), so a user cancel aborts a parked sleeper without waiting for its deadline. `Io.abortAll`/`Io.stop` retire every timer on shutdown.
  - Evidence: `tests/scope-cancel.sh` (a scoped 60 s sleep aborts in ~50 ms) and `tests/stop-deadline.sh` (loop-wide abort).
- [x] **Request/handler scope.** `Runtime.Scope` carries a token, live timer retirements, child scopes and exit actions. `VM.withScope` creates a request scope (a child when one is active), `VM.runScoped`/`runAsyncScoped` exit it exactly once on value, raise or abort, and `VM.requestScope` reports the machine's `Outcome`. User cancellation and child propagation are exercised by `tests/scope-cancel.sh`.

## P1 — multi-carrier and listener serving

- [x] **Multi-carrier serving.** `runCarriersWait` starts `workers` carriers; binding, accept, and native socket submissions use the listener carrier's context and loop. Each connection is spawned on the shared inject, then captures shared delivery in its body's first step, so asynchronous completions resume on a carrier rather than inline on the loop callback thread. The accept chain stays on the carrier that ran it. The earlier intermittent stall was `waitFinished` parking the caller on the carriers' condition variable: a `notifyOne` from a join resolution could wake the caller (whose predicate is only `finished`) and leave the worker parked. `waitFinished` now polls the flag, leaving the condition variable to the carriers.
  - Evidence: `tests/multi-carrier.sh` (64 shared tasks observed on 3 carriers); the accept placement is checked by `tests/per-carrier-loop-contract.sh SC34` and `tests/per-loop-listener-contract.sh PL1`–`PL3`.

## P2 — socket backend (not planned; retained as experiment notes)

- [ ] **io_uring correctness under load.** The direct-ring loop passed functional scenarios but produced zero-throughput rounds and process exits at C=8/32. Find the race/lifetime bug before any performance claim.
- [ ] **Runtime backend probe/fallback.** Selection is `LEANIN_SHIM=uring` at build time. Add a facade with a startup probe (`io_uring_queue_init`, feature flags, seccomp/sysctl), falling back to libuv. Keep libuv as the default and portable backend.
- [ ] **C=1 latency experiment.** Best observed is ~0.82× libuv at depth 1; depth-16 is 1.2–1.4×. Treat parity at depth 1 as the bar, not a win.

## P3 — compatibility and release

- [x] **Release the lifecycle work.** `main` was fast-forwarded and **`v0.6.0`** tagged at `466a3a0`; the tag message names the deadline, scope, timer cancellation, streaming bound and multi-carrier serving. The package version is `0.6.0`.
- [x] **Performance record.** The v0.20.0 cloud-isolated baseline is recorded on commit `88d4b13` (`88d4b1332c64fe48ab61c18a8dd114c243a4d61e`) with worker/device provenance, load, methods and limits in `docs/PERFORMANCE.md` §12 and raw records in `bench/results/` (campaign metadata in `bench/results/campaign-88d4b13.md`). Drivers: `nix develop -c bash bench/runtime.sh`, `nix develop -c bash bench/workloads.sh`, and `ROUNDS=9 CONNS=8 REQS=10000 PAYLOAD=1024 nix develop -c bash bench/run.sh --client compiled` (paired with Node 24, Tokio 1.54.2 and the client-ceiling control).
  - Evidence: `docs/PERFORMANCE.md` §12, `bench/results/runtime-88d4b13.txt`, `bench/results/workloads-88d4b13.txt`, `bench/results/echo-88d4b13.txt`, `bench/results/profile-*.txt`, and `bench/PROTOCOL.md` for the record grammar and driver options.
- [ ] **Optimization candidates from the baseline.** Evaluate the ranked hypotheses in `docs/PERFORMANCE.md` §12.6 (per-step refcount/allocation churn, cross-carrier waiter wake locking, per-request network syscall overhead, sync/channel closure/object churn, mailbox/home refcount/syscall cost) with controlled paired experiments on `88d4b13` or a later commit; none is an accepted change yet.
