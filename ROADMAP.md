# Roadmap: 0.21.0 follow-ups

The 0.21.0 branch carries the v0.20.0 benchmark baseline already; this roadmap carries the follow-up work that landed in the next-release draft PR #206. The base is `21fcda4` (benchmark baseline); accepted items merge here and are pushed to `release/0.21.0` for the draft pull request.

The compiled bracket/finalizer item (#205) is already under development on `wi/205-bracket` from main; it is the first roadmap item and should not be dispatched a second time. The pinned-serve fixture flake (#207), the teardown-ordering/remedy issue (#208), the heterogeneous-select documentation (#211) and the plain-executor carrier snapshot (#212) follow with their stated ownership and overlap order. Benchmark coverage expansion (#213) adds the matched-worker peer suite, carrier scaling, contention, per-stream dispatch, wake decomposition, latency/counters, separate-host echo and stream-lifecycle shapes. The single-producer/single-consumer lane handoff (#214) and bounded MPSC connection-dispatch (#215) work are split so they can run in parallel: a small common core (#HCORE) supplies shared wake/result/close conventions and native atomic slot support; SPSC owns its own module/tests, MPSC owns its own data/control modules/tests, and shared PinnedConn/shared/external wake adapters, controls and docs land in the integration item I217 after both. Issue #209 (machine-form cancelable receive over PinnedConn) is included as a roadmap item without waiting on the downstream W2 migration report: its first shape can be decided from the current `PinnedConn.recv?`, `recvTimeout`/`recvTimeoutAfterSubmit` and `Runtime.select`/`awaitOp` primitives, with W2's call-site report able to confirm or amend the control/result shape by comment.

Benchmark and diagnostic records remain printed and compared, not asserted; every recorded row names its commit, shape, load and device. The gate is `nix develop -c lake build`. The release shipped as `v0.21.0`; the provenance ledger is PR #206, with its limits and follow-ups recorded in [`docs/releases/0.21.0.md`](docs/releases/0.21.0.md).

```json
{
  "version": 2,
  "amendments": [
    {
      "revision": 2,
      "source": "#steering",
      "reason": "User clarified H214 is specifically the lock-free hot path; keep slow-path lifecycle explicit rather than claiming full lock-free end-to-end.",
      "changes": [
        {
          "item": "H214",
          "field": "evidence",
          "kind": "criterion",
          "from": [
            "focused contracts for single-producer/single-consumer misuse refusal, bounded capacity, no lost wakeup and owner-lane delivery",
            "close/cancel/drain settlement and accepted-item observation pinned with the same guarantees as Home",
            "bench comparison against ParkedLane.Home/Channel on per-stream dispatch and mailbox shapes",
            "ParkedLane.Home MPMC behavior and existing tests unchanged"
          ],
          "to": [
            "focused contracts for single-producer/single-consumer misuse refusal, bounded capacity, atomic publication ordering, no lost wakeup and owner-lane delivery",
            "hot-path tryOffer/tryTake contain no mutex/lock in steady state and the slow path boundaries (full, close, cancel, drain, ticket) are stated and pinned",
            "close/cancel/drain settlement and accepted-item observation pinned with the same guarantees as Home",
            "bench comparison against ParkedLane.Home/Channel on per-stream dispatch and mailbox shapes, separating lock-free hot-path throughput from full handoff",
            "ParkedLane.Home MPMC behavior and existing tests unchanged"
          ]
        },
        {
          "item": "H214",
          "field": "outcome",
          "kind": "criterion",
          "from": "A distinct single-producer/single-consumer lane handoff primitive serves the h2/nats dispatcher topology with bounded backpressure, close/cancel/drain settlement, owner-lane wake delivery and no-lost-wakeup while keeping ParkedLane.Home's general MPMC semantics unchanged; benchmarks compare it with Home/Channel on the same shapes and focused contracts pin misuse refusal and lifecycle guarantees.",
          "to": "A distinct single-producer/single-consumer lane handoff primitive provides a lock-free hot path: a bounded SPSC ring with wait-free tryOffer/tryTake using atomic publication and readiness, no mutex in its steady-state enqueue/dequeue path, explicit single-producer/single-consumer ownership and misuse refusal, and a separately stated slow path for full-queue parking, close/cancel/drain and ticket/outcome settlement; ParkedLane.Home MPMC semantics stay unchanged and benchmarks compare the hot path and full handoff with Home/Channel on the same shapes."
        }
      ]
    },
    {
      "revision": 3,
      "source": "#proposal",
      "reason": "Narrow F207 to the pinned-serve workload/runtime setup surfaces so it can run alongside the in-progress F205 compiler item without broad tests/ or Runtime/Net overlap.",
      "changes": [
        {
          "item": "F207",
          "field": "ownedPaths",
          "kind": "ownership",
          "from": [
            "LeanIn/Exe/PerfWorkloads.lean",
            "LeanIn/Runtime/Io.lean",
            "LeanIn/Runtime/Net.lean",
            "bench/workloads.sh",
            "tests"
          ],
          "to": [
            "LeanIn/Exe/PerfWorkloads.lean",
            "LeanIn/Runtime/Io.lean",
            "bench/workloads.sh"
          ],
          "basis": "boundary"
        }
      ]
    },
    {
      "revision": 4,
      "source": "#proposal",
      "reason": "Use exact F205 plan paths and give B213 its own PerfDispatch/dispatch files so benchmark expansion can run alongside F205/F207 without broad tests/ or PerfWorkloads/bench work overlap.",
      "changes": [
        {
          "item": "F205",
          "field": "ownedPaths",
          "kind": "ownership",
          "from": [
            "LeanIn/Async.lean",
            "LeanIn/Task/Basic.lean",
            "LeanIn/Net/Process.lean",
            "LeanIn/Test/Control.lean",
            "LeanIn/Exe/Controls.lean",
            "tests",
            "docs/interface.md",
            "docs/async-guide.md",
            "docs/design/07-compiled-machines.md",
            "docs/design/12-machine-spec.md",
            "docs/decisions.md"
          ],
          "to": [
            "LeanIn/Async.lean",
            "LeanIn/Async/Machine.lean",
            "LeanIn/Task/Basic.lean",
            "LeanIn/Runtime/Net.lean",
            "LeanIn/Net/Process.lean",
            "LeanIn/Test/Control.lean",
            "LeanIn/Test/TracePairing.lean",
            "LeanIn/Exe/Controls.lean",
            "tests/machine-bracket-contract.md",
            "tests/machine-bracket-contract.sh",
            "tests/machine-bracket",
            "tests/trace-harness-contract.md",
            "tests/dogfood-census-contract.md",
            "tests/dogfood-census-contract.sh",
            "docs/design/12-machine-spec.md",
            "docs/design/07-compiled-machines.md",
            "docs/interface.md",
            "docs/async-guide.md",
            "docs/decisions.md",
            "docs/releases"
          ],
          "basis": "boundary"
        },
        {
          "item": "B213",
          "field": "ownedPaths",
          "kind": "ownership",
          "from": [
            "bench",
            "LeanIn/Exe/PerfBench.lean",
            "LeanIn/Exe/PerfWorkloads.lean",
            "LeanIn/Exe/DefuncEcho.lean",
            "lakefile.lean",
            "docs/PERFORMANCE.md",
            "tests"
          ],
          "to": [
            "bench/PROTOCOL.md",
            "bench/runtime.sh",
            "bench/run.sh",
            "bench/echo-client.py",
            "bench/echo-client.rs",
            "bench/echo-lean",
            "bench/echo-node.js",
            "bench/echo-tokio",
            "bench/dispatch.sh",
            "bench/results",
            "LeanIn/Exe/PerfBench.lean",
            "LeanIn/Exe/PerfDispatch.lean",
            "LeanIn/Exe/DefuncEcho.lean",
            "lakefile.lean",
            "docs/PERFORMANCE.md"
          ],
          "basis": "boundary"
        }
      ]
    },
    {
      "revision": 5,
      "source": "#steering",
      "reason": "Record sc-http-lean W2 must-haves for #209: per-call deadline (stall vs typed handshake expiry), caller-owned stop racing arm with settle-before-return, and three-way data/EOF/stall result typing with typed errors preserved.",
      "changes": [
        {
          "item": "R209",
          "field": "evidence",
          "kind": "criterion",
          "from": [
            "focused contracts for data, EOF, error, timeout, owner-close/stop and cancellation outcomes on the machine-awaitable PinnedConn receive",
            "owner-lane delivery and cleanup/settlement pinned across ready and parked paths; abandonment/withdrawal limits stated",
            "existing PinnedConn recv?/recvTimeout/recvTimeoutAfterSubmit tests stay green",
            "docs/interface and async-guide record the awaitability row and retained raw/pinned operations"
          ],
          "to": [
            "focused contracts for data, short-read success, EOF, deadline/stall, typed handshake expiry, typed transport errors and cancellation outcomes on the machine-awaitable PinnedConn receive",
            "per-call controls: deadline and stop racing arm; a firing control settles every loser before return and no accepted read/cell is left unsettled",
            "swept and scheduled deadline branches behave identically; owner-lane delivery and cleanup/settlement pinned across ready and parked paths",
            "Option-shaped data/EOF/stall result typing and typed error constructor preservation pinned; existing PinnedConn recv?/recvTimeout/recvTimeoutAfterSubmit tests stay green",
            "docs/interface and async-guide record the awaitability row and retained pinned operations"
          ]
        },
        {
          "item": "R209",
          "field": "outcome",
          "kind": "criterion",
          "from": "A machine-awaitable cancelable receive over PinnedConn with per-call controls (stop/owner-close, deadline, and any selected ready arm), typed data/EOF/error/timeout/stop outcomes surviving scope cancellation, and owner-lane delivery; built from the existing PinnedConn recv?/recvTimeout/recvTimeoutAfterSubmit and Runtime.select/awaitOp patterns; existing pinned operations and signatures unchanged.",
          "to": "A machine-awaitable cancelable receive over PinnedConn with per-call controls: a per-call deadline (stall expiry maps to none; typed connect/handshake expiry classification is preserved and swept/scheduled branches behave identically), a caller-owned stop/cancel racing arm whose firing leaves no unsettled loser (settle-before-return), and explicit data / clean-EOF / stall-deadline result typing with typed Net/IO errors (.deadline/.cancelled/.closed) preserved and short reads treated as success; owner-lane delivery and existing pinned APIs unchanged."
        }
      ]
    },
    {
      "revision": 6,
      "source": "#proposal",
      "reason": "B213 wiki doc-gap requires benchmark discovery updates in README.md and AGENTS.md (perfDispatch, new drivers/flags, smoke artifacts, fixed #207 caveat); add them to B213 owned scope.",
      "changes": [
        {
          "item": "B213",
          "field": "ownedPaths",
          "kind": "scope",
          "from": [
            "bench/PROTOCOL.md",
            "bench/runtime.sh",
            "bench/run.sh",
            "bench/echo-client.py",
            "bench/echo-client.rs",
            "bench/echo-lean",
            "bench/echo-node.js",
            "bench/echo-tokio",
            "bench/dispatch.sh",
            "bench/results",
            "LeanIn/Exe/PerfBench.lean",
            "LeanIn/Exe/PerfDispatch.lean",
            "LeanIn/Exe/DefuncEcho.lean",
            "lakefile.lean",
            "docs/PERFORMANCE.md"
          ],
          "to": [
            "bench/PROTOCOL.md",
            "bench/runtime.sh",
            "bench/run.sh",
            "bench/echo-client.py",
            "bench/echo-client.rs",
            "bench/echo-lean",
            "bench/echo-node.js",
            "bench/echo-tokio",
            "bench/dispatch.sh",
            "bench/results",
            "LeanIn/Exe/PerfBench.lean",
            "LeanIn/Exe/PerfDispatch.lean",
            "LeanIn/Exe/DefuncEcho.lean",
            "lakefile.lean",
            "docs/PERFORMANCE.md",
            "README.md",
            "AGENTS.md"
          ]
        }
      ]
    },
    {
      "revision": 7,
      "source": "#proposal",
      "reason": "F205 wiki found tests/process-contract.md:721 still names Async.finally in the raw-IO step-throw limit; Process.withSpawn now uses Async.finallyWith with unchanged guarantee. Authorize F205 to correct that stale contract claim.",
      "changes": [
        {
          "item": "F205",
          "field": "ownedPaths",
          "kind": "ownership",
          "from": [
            "LeanIn/Async.lean",
            "LeanIn/Async/Machine.lean",
            "LeanIn/Task/Basic.lean",
            "LeanIn/Runtime/Net.lean",
            "LeanIn/Net/Process.lean",
            "LeanIn/Test/Control.lean",
            "LeanIn/Test/TracePairing.lean",
            "LeanIn/Exe/Controls.lean",
            "tests/machine-bracket-contract.md",
            "tests/machine-bracket-contract.sh",
            "tests/machine-bracket",
            "tests/trace-harness-contract.md",
            "tests/dogfood-census-contract.md",
            "tests/dogfood-census-contract.sh",
            "docs/design/12-machine-spec.md",
            "docs/design/07-compiled-machines.md",
            "docs/interface.md",
            "docs/async-guide.md",
            "docs/decisions.md",
            "docs/releases"
          ],
          "to": [
            "LeanIn/Async.lean",
            "LeanIn/Async/Machine.lean",
            "LeanIn/Task/Basic.lean",
            "LeanIn/Runtime/Net.lean",
            "LeanIn/Net/Process.lean",
            "LeanIn/Test/Control.lean",
            "LeanIn/Test/TracePairing.lean",
            "LeanIn/Exe/Controls.lean",
            "tests/machine-bracket-contract.md",
            "tests/machine-bracket-contract.sh",
            "tests/machine-bracket",
            "tests/trace-harness-contract.md",
            "tests/dogfood-census-contract.md",
            "tests/dogfood-census-contract.sh",
            "tests/process-contract.md",
            "docs/design/12-machine-spec.md",
            "docs/design/07-compiled-machines.md",
            "docs/interface.md",
            "docs/async-guide.md",
            "docs/decisions.md",
            "docs/releases"
          ],
          "basis": "boundary"
        }
      ]
    },
    {
      "revision": 8,
      "source": "#steering",
      "reason": "Split SPSC/MPSC work so each owns separate modules/tests under the shared HCORE layer and integration is deferred to I217.",
      "changes": [
        {
          "item": "H214",
          "field": "evidence",
          "kind": "criterion",
          "from": [
            "focused contracts for single-producer/single-consumer misuse refusal, bounded capacity, atomic publication ordering, no lost wakeup and owner-lane delivery",
            "hot-path tryOffer/tryTake contain no mutex/lock in steady state and the slow path boundaries (full, close, cancel, drain, ticket) are stated and pinned",
            "close/cancel/drain settlement and accepted-item observation pinned with the same guarantees as Home",
            "bench comparison against ParkedLane.Home/Channel on per-stream dispatch and mailbox shapes, separating lock-free hot-path throughput from full handoff",
            "ParkedLane.Home MPMC behavior and existing tests unchanged"
          ],
          "to": [
            "focused contracts for single-producer/single-consumer misuse refusal, bounded capacity, atomic publication ordering, no lost wakeup and wake-target delivery",
            "hot-path tryOffer/tryTake contain no mutex/lock in steady state and the slow path boundaries (full, close, cancel, drain, ticket) are stated and pinned",
            "close/cancel/drain settlement and accepted-item observation pinned with the same guarantees as Home",
            "bench comparison against ParkedLane.Home/Channel on per-stream dispatch and mailbox shapes, separating lock-free hot-path throughput from full handoff",
            "ParkedLane.Home MPMC behavior and existing shared files unchanged"
          ]
        },
        {
          "item": "H214",
          "field": "outcome",
          "kind": "criterion",
          "from": "A distinct single-producer/single-consumer lane handoff primitive provides a lock-free hot path: a bounded SPSC ring with wait-free tryOffer/tryTake using atomic publication and readiness, no mutex in its steady-state enqueue/dequeue path, explicit single-producer/single-consumer ownership and misuse refusal, and a separately stated slow path for full-queue parking, close/cancel/drain and ticket/outcome settlement; ParkedLane.Home MPMC semantics stay unchanged and benchmarks compare the hot path and full handoff with Home/Channel on the same shapes.",
          "to": "A distinct single-producer/single-consumer lane handoff module provides a lock-free hot path: a bounded SPSC ring with wait-free tryOffer/tryTake using atomic publication and readiness, no mutex in its steady-state enqueue/dequeue path, explicit single-producer/single-consumer ownership and misuse refusal, a separately stated slow path for full-queue parking/close/cancel/drain/ticket settlement, and integration through the common wake target without editing shared PinnedConn/executor/docs files; benchmarks compare hot path and full handoff with Home/Channel."
        }
      ]
    },
    {
      "revision": 9,
      "source": "#steering",
      "reason": "Record B213 fixed-worker limits: no supported PMU cycles/instructions events on the worker; true separate-host echo remains open.",
      "changes": [
        {
          "item": "B213",
          "field": "evidence",
          "kind": "criterion",
          "from": [
            "matched-worker peer executor rows state worker/carrier counts and client topology",
            "carrier scaling and worker0 contention rows recorded on a fixed worker",
            "per-stream dispatch inline/shared/mailbox variants and wake decomposition recorded",
            "latency percentiles, perf-stat counters and separate-host echo recorded",
            "bench/PROTOCOL.md and docs/PERFORMANCE.md updated with methods, raw records and limits"
          ],
          "to": [
            "matched-worker peer executor rows state worker/carrier counts and client topology",
            "carrier scaling and worker0 contention rows recorded on a fixed worker",
            "per-stream dispatch inline/shared/mailbox variants and wake decomposition recorded",
            "latency percentiles recorded; fixed-worker perf-stat attempted but the worker exposes no supported cycles/instructions PMU events (perf-failed, sidecars mark counters unavailable); same-host two-step echo recorded, true separate-host echo remains an open requirement",
            "bench/PROTOCOL.md and docs/PERFORMANCE.md updated with methods, raw records and limits"
          ]
        }
      ]
    },
    {
      "revision": 10,
      "source": "#steering",
      "reason": "Include HCORE/H214/M215 reader-facing docs and trusted-base records in the handoff integration docs scope.",
      "changes": [
        {
          "item": "I217",
          "field": "ownedPaths",
          "kind": "ownership",
          "from": [
            "LeanIn/Runtime/Net.lean",
            "LeanIn/Runtime/Basic.lean",
            "LeanIn/Runtime/AtomicUInt64.lean",
            "LeanIn/Exe/Controls.lean",
            "LeanIn/Test/Control.lean",
            "docs/interface.md",
            "docs/async-guide.md",
            "docs/design/12-machine-spec.md",
            "docs/decisions.md"
          ],
          "to": [
            "LeanIn/Runtime/Net.lean",
            "LeanIn/Runtime/Basic.lean",
            "LeanIn/Runtime/AtomicUInt64.lean",
            "LeanIn/Exe/Controls.lean",
            "LeanIn/Test/Control.lean",
            "docs/interface.md",
            "docs/async-guide.md",
            "docs/design/12-machine-spec.md",
            "docs/decisions.md",
            "docs/primitive-theory.md",
            "docs/proof-strategy.md",
            "README.md",
            "AGENTS.md"
          ],
          "basis": "boundary"
        }
      ]
    },
    {
      "revision": 11,
      "source": "#proposal",
      "reason": "Include handoff vocabulary in the integration docs scope.",
      "changes": [
        {
          "item": "I217",
          "field": "ownedPaths",
          "kind": "scope",
          "from": [
            "LeanIn/Runtime/Net.lean",
            "LeanIn/Runtime/Basic.lean",
            "LeanIn/Runtime/AtomicUInt64.lean",
            "LeanIn/Exe/Controls.lean",
            "LeanIn/Test/Control.lean",
            "docs/interface.md",
            "docs/async-guide.md",
            "docs/design/12-machine-spec.md",
            "docs/decisions.md",
            "docs/primitive-theory.md",
            "docs/proof-strategy.md",
            "README.md",
            "AGENTS.md"
          ],
          "to": [
            "LeanIn/Runtime/Net.lean",
            "LeanIn/Runtime/Basic.lean",
            "LeanIn/Runtime/AtomicUInt64.lean",
            "LeanIn/Exe/Controls.lean",
            "LeanIn/Test/Control.lean",
            "docs/interface.md",
            "docs/async-guide.md",
            "docs/design/12-machine-spec.md",
            "docs/design/00-glossary.md",
            "docs/decisions.md",
            "docs/primitive-theory.md",
            "docs/proof-strategy.md",
            "README.md",
            "AGENTS.md"
          ]
        }
      ]
    },
    {
      "revision": 12,
      "source": "#proposal",
      "reason": "Include D208 non-owned teardown-order reader pages in the I217 integration docs scope.",
      "changes": [
        {
          "item": "I217",
          "field": "ownedPaths",
          "kind": "scope",
          "from": [
            "LeanIn/Runtime/Net.lean",
            "LeanIn/Runtime/Basic.lean",
            "LeanIn/Runtime/AtomicUInt64.lean",
            "LeanIn/Exe/Controls.lean",
            "LeanIn/Test/Control.lean",
            "docs/interface.md",
            "docs/async-guide.md",
            "docs/design/12-machine-spec.md",
            "docs/design/00-glossary.md",
            "docs/decisions.md",
            "docs/primitive-theory.md",
            "docs/proof-strategy.md",
            "README.md",
            "AGENTS.md"
          ],
          "to": [
            "LeanIn/Runtime/Net.lean",
            "LeanIn/Runtime/Basic.lean",
            "LeanIn/Runtime/AtomicUInt64.lean",
            "LeanIn/Exe/Controls.lean",
            "LeanIn/Test/Control.lean",
            "docs/interface.md",
            "docs/async-guide.md",
            "docs/design/12-machine-spec.md",
            "docs/design/00-glossary.md",
            "docs/design/04-pinning.md",
            "docs/design/06-io-and-timers.md",
            "docs/decisions.md",
            "docs/primitive-theory.md",
            "docs/proof-strategy.md",
            "README.md",
            "AGENTS.md"
          ]
        }
      ]
    },
    {
      "revision": 13,
      "source": "#proposal",
      "reason": "Include H214/HCORE/M215 reader-facing sync/channel pages and benchmark records in I217 scope.",
      "changes": [
        {
          "item": "I217",
          "field": "ownedPaths",
          "kind": "ownership",
          "from": [
            "LeanIn/Runtime/Net.lean",
            "LeanIn/Runtime/Basic.lean",
            "LeanIn/Runtime/AtomicUInt64.lean",
            "LeanIn/Exe/Controls.lean",
            "LeanIn/Test/Control.lean",
            "docs/interface.md",
            "docs/async-guide.md",
            "docs/design/12-machine-spec.md",
            "docs/design/00-glossary.md",
            "docs/design/04-pinning.md",
            "docs/design/06-io-and-timers.md",
            "docs/decisions.md",
            "docs/primitive-theory.md",
            "docs/proof-strategy.md",
            "README.md",
            "AGENTS.md"
          ],
          "to": [
            "LeanIn/Runtime/Net.lean",
            "LeanIn/Runtime/Basic.lean",
            "LeanIn/Runtime/AtomicUInt64.lean",
            "LeanIn/Exe/Controls.lean",
            "LeanIn/Test/Control.lean",
            "docs/interface.md",
            "docs/async-guide.md",
            "docs/design/12-machine-spec.md",
            "docs/design/00-glossary.md",
            "docs/design/03-synchronization.md",
            "docs/design/04-pinning.md",
            "docs/design/06-io-and-timers.md",
            "docs/channels.md",
            "docs/decisions.md",
            "docs/primitive-theory.md",
            "docs/proof-strategy.md",
            "docs/PERFORMANCE.md",
            "README.md",
            "AGENTS.md"
          ],
          "basis": "boundary"
        }
      ]
    },
    {
      "revision": 14,
      "source": "#steering",
      "reason": "User requests more indicative SPSC numbers; make multi-thread, mixed wake-mode, capacity/burst and latency-percentile dispatch benchmarks an I217 acceptance criterion.",
      "changes": [
        {
          "item": "I217",
          "field": "ownedPaths",
          "kind": "ownership",
          "from": [
            "LeanIn/Runtime/Net.lean",
            "LeanIn/Runtime/Basic.lean",
            "LeanIn/Runtime/AtomicUInt64.lean",
            "LeanIn/Exe/Controls.lean",
            "LeanIn/Test/Control.lean",
            "docs/interface.md",
            "docs/async-guide.md",
            "docs/design/12-machine-spec.md",
            "docs/design/00-glossary.md",
            "docs/design/03-synchronization.md",
            "docs/design/04-pinning.md",
            "docs/design/06-io-and-timers.md",
            "docs/channels.md",
            "docs/decisions.md",
            "docs/primitive-theory.md",
            "docs/proof-strategy.md",
            "docs/PERFORMANCE.md",
            "README.md",
            "AGENTS.md"
          ],
          "to": [
            "LeanIn/Runtime/Net.lean",
            "LeanIn/Runtime/Basic.lean",
            "LeanIn/Runtime/AtomicUInt64.lean",
            "LeanIn/Exe/Controls.lean",
            "LeanIn/Test/Control.lean",
            "LeanIn/Exe/PerfDispatch.lean",
            "bench/PROTOCOL.md",
            "bench/dispatch.sh",
            "bench/results",
            "docs/interface.md",
            "docs/async-guide.md",
            "docs/design/12-machine-spec.md",
            "docs/design/00-glossary.md",
            "docs/design/03-synchronization.md",
            "docs/design/04-pinning.md",
            "docs/design/06-io-and-timers.md",
            "docs/channels.md",
            "docs/decisions.md",
            "docs/primitive-theory.md",
            "docs/proof-strategy.md",
            "docs/PERFORMANCE.md",
            "README.md",
            "AGENTS.md"
          ],
          "basis": "boundary"
        },
        {
          "item": "I217",
          "field": "evidence",
          "kind": "criterion",
          "from": [
            "pinned/shared/external wake adapters pinned with crossing tests and no lost wakeup",
            "public controls and docs expose both handoffs with their ownership/backpressure/close semantics",
            "existing PinnedConn/executor and ParkedLane tests remain green"
          ],
          "to": [
            "pinned/shared/external wake adapters pinned with crossing tests and no lost wakeup",
            "public controls and docs expose both handoffs with their ownership/backpressure/close semantics",
            "existing PinnedConn/executor and ParkedLane tests remain green",
            "indicative multi-thread SPSC/MPSC dispatch benchmarks recorded across scheduler/native-poll/external wake modes, capacities 1/8/64/256 and burst sizes with p50/p99/p999 and comparison against Home/Channel and the single-thread FFI baseline"
          ]
        },
        {
          "item": "I217",
          "field": "outcome",
          "kind": "criterion",
          "from": "Public PinnedConn, shared-executor and external-worker wake adapters, CLI/test controls, public docs and benchmark wiring expose the SPSC and MPSC handoff modules without changing ParkedLane.Home/Channel; the two handoffs are integrated only after their separate modules and common core are accepted.",
          "to": "Public PinnedConn, shared-executor and external-worker wake adapters, CLI/test controls, public docs and benchmark wiring expose the SPSC and MPSC handoff modules without changing ParkedLane.Home/Channel; the integrated handoff is measured in indicative multi-thread executor dispatch across real wake modes (scheduler-parked, native-poll and external OS-thread), capacities and burst sizes against Home/Channel with latency percentiles, not only single-thread FFI microbenchmarks; the two handoffs are integrated only after their separate modules and common core are accepted."
        }
      ]
    },
    {
      "revision": 15,
      "source": "#proposal",
      "reason": "Include docs/pinned-conn.md in I217 scope for R209's public recvWith? enumeration update.",
      "changes": [
        {
          "item": "I217",
          "field": "ownedPaths",
          "kind": "scope",
          "from": [
            "LeanIn/Runtime/Net.lean",
            "LeanIn/Runtime/Basic.lean",
            "LeanIn/Runtime/AtomicUInt64.lean",
            "LeanIn/Exe/Controls.lean",
            "LeanIn/Test/Control.lean",
            "LeanIn/Exe/PerfDispatch.lean",
            "bench/PROTOCOL.md",
            "bench/dispatch.sh",
            "bench/results",
            "docs/interface.md",
            "docs/async-guide.md",
            "docs/design/12-machine-spec.md",
            "docs/design/00-glossary.md",
            "docs/design/03-synchronization.md",
            "docs/design/04-pinning.md",
            "docs/design/06-io-and-timers.md",
            "docs/channels.md",
            "docs/decisions.md",
            "docs/primitive-theory.md",
            "docs/proof-strategy.md",
            "docs/PERFORMANCE.md",
            "README.md",
            "AGENTS.md"
          ],
          "to": [
            "LeanIn/Runtime/Net.lean",
            "LeanIn/Runtime/Basic.lean",
            "LeanIn/Runtime/AtomicUInt64.lean",
            "LeanIn/Exe/Controls.lean",
            "LeanIn/Test/Control.lean",
            "LeanIn/Exe/PerfDispatch.lean",
            "bench/PROTOCOL.md",
            "bench/dispatch.sh",
            "bench/results",
            "docs/interface.md",
            "docs/async-guide.md",
            "docs/design/12-machine-spec.md",
            "docs/design/00-glossary.md",
            "docs/design/03-synchronization.md",
            "docs/design/04-pinning.md",
            "docs/design/06-io-and-timers.md",
            "docs/channels.md",
            "docs/pinned-conn.md",
            "docs/decisions.md",
            "docs/primitive-theory.md",
            "docs/proof-strategy.md",
            "docs/PERFORMANCE.md",
            "README.md",
            "AGENTS.md"
          ]
        }
      ]
    },
    {
      "revision": 16,
      "source": "#steering",
      "reason": "No automated cadence yet; collect more indicative SPSC/MPSC and native sync numbers for downstream time attribution in I217.",
      "changes": [
        {
          "item": "I217",
          "field": "ownedPaths",
          "kind": "ownership",
          "from": [
            "LeanIn/Runtime/Net.lean",
            "LeanIn/Runtime/Basic.lean",
            "LeanIn/Runtime/AtomicUInt64.lean",
            "LeanIn/Exe/Controls.lean",
            "LeanIn/Test/Control.lean",
            "LeanIn/Exe/PerfDispatch.lean",
            "bench/PROTOCOL.md",
            "bench/dispatch.sh",
            "bench/results",
            "docs/interface.md",
            "docs/async-guide.md",
            "docs/design/12-machine-spec.md",
            "docs/design/00-glossary.md",
            "docs/design/03-synchronization.md",
            "docs/design/04-pinning.md",
            "docs/design/06-io-and-timers.md",
            "docs/channels.md",
            "docs/pinned-conn.md",
            "docs/decisions.md",
            "docs/primitive-theory.md",
            "docs/proof-strategy.md",
            "docs/PERFORMANCE.md",
            "README.md",
            "AGENTS.md"
          ],
          "to": [
            "LeanIn/Runtime/Net.lean",
            "LeanIn/Runtime/Basic.lean",
            "LeanIn/Runtime/AtomicUInt64.lean",
            "LeanIn/Exe/Controls.lean",
            "LeanIn/Test/Control.lean",
            "LeanIn/Exe/PerfDispatch.lean",
            "bench/PROTOCOL.md",
            "bench/runtime.sh",
            "bench/dispatch.sh",
            "bench/results",
            "docs/interface.md",
            "docs/async-guide.md",
            "docs/design/12-machine-spec.md",
            "docs/design/00-glossary.md",
            "docs/design/03-synchronization.md",
            "docs/design/04-pinning.md",
            "docs/design/06-io-and-timers.md",
            "docs/channels.md",
            "docs/pinned-conn.md",
            "docs/decisions.md",
            "docs/primitive-theory.md",
            "docs/proof-strategy.md",
            "docs/PERFORMANCE.md",
            "README.md",
            "AGENTS.md"
          ],
          "basis": "boundary"
        },
        {
          "item": "I217",
          "field": "evidence",
          "kind": "criterion",
          "from": [
            "pinned/shared/external wake adapters pinned with crossing tests and no lost wakeup",
            "public controls and docs expose both handoffs with their ownership/backpressure/close semantics",
            "existing PinnedConn/executor and ParkedLane tests remain green",
            "indicative multi-thread SPSC/MPSC dispatch benchmarks recorded across scheduler/native-poll/external wake modes, capacities 1/8/64/256 and burst sizes with p50/p99/p999 and comparison against Home/Channel and the single-thread FFI baseline"
          ],
          "to": [
            "pinned/shared/external wake adapters pinned with crossing tests and no lost wakeup",
            "public controls and docs expose both handoffs with their ownership/backpressure/close semantics",
            "existing PinnedConn/executor and ParkedLane tests remain green",
            "indicative multi-thread SPSC/MPSC dispatch benchmarks recorded across scheduler/native-poll/external wake modes, capacities 1/8/64/256 and burst sizes with p50/p99/p999 and comparison against Home/Channel and the single-thread FFI baseline",
            "downstream-shaped measurement matrix recorded: pinned-owner->shared-worker, shared->pinned-owner and external-worker crossings; inline/shared/mailbox/SPSC/MPSC dispatch; workers 1/2/4 and streams 1/4/16; contention saturator; close/drain/cancel tails; p50/p99/p999",
            "native Channel/Mutex/Semaphore numbers recorded under contention, waiter counts 1/2/8, parked/cancel/close paths and async/cps, with native-core versus Lean-wrapper attribution (C-direct vs public-API microbench)"
          ]
        },
        {
          "item": "I217",
          "field": "outcome",
          "kind": "criterion",
          "from": "Public PinnedConn, shared-executor and external-worker wake adapters, CLI/test controls, public docs and benchmark wiring expose the SPSC and MPSC handoff modules without changing ParkedLane.Home/Channel; the integrated handoff is measured in indicative multi-thread executor dispatch across real wake modes (scheduler-parked, native-poll and external OS-thread), capacities and burst sizes against Home/Channel with latency percentiles, not only single-thread FFI microbenchmarks; the two handoffs are integrated only after their separate modules and common core are accepted.",
          "to": "Public PinnedConn, shared-executor and external-worker wake adapters, CLI/test controls, public docs and benchmark wiring expose the SPSC and MPSC handoff modules without changing ParkedLane.Home/Channel; the integrated handoff and native sync cores are measured in indicative multi-thread executor dispatch across real wake modes (scheduler-parked, native-poll and external OS-thread), capacities, burst sizes and downstream-shaped topologies (pinned owner to shared workers, shared producers to pinned owner, external worker consumer, inline/shared/mailbox/SPSC/MPSC variants, workers 1/2/4, streams 1/4/16, contention saturator, close/drain/cancel tails) with p50/p99/p999 and native-core versus Lean-wrapper attribution, not only single-thread FFI microbenchmarks; the two handoffs are integrated only after their separate modules and common core are accepted."
        }
      ]
    },
    {
      "revision": 17,
      "source": "#proposal",
      "reason": "Authorize I217 integration contract test paths under tests/ for wake adapters and controls.",
      "changes": [
        {
          "item": "I217",
          "field": "ownedPaths",
          "kind": "scope",
          "from": [
            "LeanIn/Runtime/Net.lean",
            "LeanIn/Runtime/Basic.lean",
            "LeanIn/Runtime/AtomicUInt64.lean",
            "LeanIn/Exe/Controls.lean",
            "LeanIn/Test/Control.lean",
            "LeanIn/Exe/PerfDispatch.lean",
            "bench/PROTOCOL.md",
            "bench/runtime.sh",
            "bench/dispatch.sh",
            "bench/results",
            "docs/interface.md",
            "docs/async-guide.md",
            "docs/design/12-machine-spec.md",
            "docs/design/00-glossary.md",
            "docs/design/03-synchronization.md",
            "docs/design/04-pinning.md",
            "docs/design/06-io-and-timers.md",
            "docs/channels.md",
            "docs/pinned-conn.md",
            "docs/decisions.md",
            "docs/primitive-theory.md",
            "docs/proof-strategy.md",
            "docs/PERFORMANCE.md",
            "README.md",
            "AGENTS.md"
          ],
          "to": [
            "LeanIn/Runtime/Net.lean",
            "LeanIn/Runtime/Basic.lean",
            "LeanIn/Runtime/AtomicUInt64.lean",
            "LeanIn/Exe/Controls.lean",
            "LeanIn/Test/Control.lean",
            "LeanIn/Exe/PerfDispatch.lean",
            "bench/PROTOCOL.md",
            "bench/runtime.sh",
            "bench/dispatch.sh",
            "bench/results",
            "tests/lane-integration-contract.md",
            "tests/lane-integration-contract.sh",
            "tests/lane-integration",
            "docs/interface.md",
            "docs/async-guide.md",
            "docs/design/12-machine-spec.md",
            "docs/design/00-glossary.md",
            "docs/design/03-synchronization.md",
            "docs/design/04-pinning.md",
            "docs/design/06-io-and-timers.md",
            "docs/channels.md",
            "docs/pinned-conn.md",
            "docs/decisions.md",
            "docs/primitive-theory.md",
            "docs/proof-strategy.md",
            "docs/PERFORMANCE.md",
            "README.md",
            "AGENTS.md"
          ]
        }
      ]
    },
    {
      "revision": 18,
      "source": "#user",
      "reason": "Split benchmark instrumentation/campaign (B218) and accumulated docs (D217) out of I217.",
      "changes": [
        {
          "item": "I217",
          "field": "ownedPaths",
          "kind": "ownership",
          "from": [
            "LeanIn/Runtime/Net.lean",
            "LeanIn/Runtime/Basic.lean",
            "LeanIn/Runtime/AtomicUInt64.lean",
            "LeanIn/Exe/Controls.lean",
            "LeanIn/Test/Control.lean",
            "LeanIn/Exe/PerfDispatch.lean",
            "bench/PROTOCOL.md",
            "bench/runtime.sh",
            "bench/dispatch.sh",
            "bench/results",
            "tests/lane-integration-contract.md",
            "tests/lane-integration-contract.sh",
            "tests/lane-integration",
            "docs/interface.md",
            "docs/async-guide.md",
            "docs/design/12-machine-spec.md",
            "docs/design/00-glossary.md",
            "docs/design/03-synchronization.md",
            "docs/design/04-pinning.md",
            "docs/design/06-io-and-timers.md",
            "docs/channels.md",
            "docs/pinned-conn.md",
            "docs/decisions.md",
            "docs/primitive-theory.md",
            "docs/proof-strategy.md",
            "docs/PERFORMANCE.md",
            "README.md",
            "AGENTS.md"
          ],
          "to": [
            "LeanIn/Runtime/Net.lean",
            "LeanIn/Runtime/Basic.lean",
            "LeanIn/Runtime/AtomicUInt64.lean",
            "LeanIn/Exe/Controls.lean",
            "LeanIn/Test/Control.lean",
            "tests/lane-integration-contract.md",
            "tests/lane-integration-contract.sh",
            "tests/lane-integration",
            "docs/interface.md",
            "docs/async-guide.md",
            "docs/design/12-machine-spec.md",
            "docs/design/00-glossary.md",
            "docs/decisions.md",
            "docs/primitive-theory.md",
            "docs/proof-strategy.md"
          ],
          "basis": "boundary"
        },
        {
          "item": "I217",
          "field": "evidence",
          "kind": "criterion",
          "from": [
            "pinned/shared/external wake adapters pinned with crossing tests and no lost wakeup",
            "public controls and docs expose both handoffs with their ownership/backpressure/close semantics",
            "existing PinnedConn/executor and ParkedLane tests remain green",
            "indicative multi-thread SPSC/MPSC dispatch benchmarks recorded across scheduler/native-poll/external wake modes, capacities 1/8/64/256 and burst sizes with p50/p99/p999 and comparison against Home/Channel and the single-thread FFI baseline",
            "downstream-shaped measurement matrix recorded: pinned-owner->shared-worker, shared->pinned-owner and external-worker crossings; inline/shared/mailbox/SPSC/MPSC dispatch; workers 1/2/4 and streams 1/4/16; contention saturator; close/drain/cancel tails; p50/p99/p999",
            "native Channel/Mutex/Semaphore numbers recorded under contention, waiter counts 1/2/8, parked/cancel/close paths and async/cps, with native-core versus Lean-wrapper attribution (C-direct vs public-API microbench)"
          ],
          "to": [
            "focused contracts LI1-LI5 for pinned/shared/external wake adapters, no lost wakeup, identity/refusal/stop and CLI/test controls ownership/backpressure/close/drain/cancel",
            "public imports, docs/interface awaitability rows, async-guide/machine-spec/glossary and D37/primitive/trusted-base entries updated",
            "existing PinnedConn/executor/ParkedLane.Home/Channel behavior and tests preserved"
          ]
        },
        {
          "item": "I217",
          "field": "outcome",
          "kind": "criterion",
          "from": "Public PinnedConn, shared-executor and external-worker wake adapters, CLI/test controls, public docs and benchmark wiring expose the SPSC and MPSC handoff modules without changing ParkedLane.Home/Channel; the integrated handoff and native sync cores are measured in indicative multi-thread executor dispatch across real wake modes (scheduler-parked, native-poll and external OS-thread), capacities, burst sizes and downstream-shaped topologies (pinned owner to shared workers, shared producers to pinned owner, external worker consumer, inline/shared/mailbox/SPSC/MPSC variants, workers 1/2/4, streams 1/4/16, contention saturator, close/drain/cancel tails) with p50/p99/p999 and native-core versus Lean-wrapper attribution, not only single-thread FFI microbenchmarks; the two handoffs are integrated only after their separate modules and common core are accepted.",
          "to": "Public PinnedConn, shared-executor and external-worker wake adapters, CLI/test controls, and the adapter/controls reader-facing docs expose the SPSC and MPSC handoff modules without changing ParkedLane.Home/Channel; interface, async-guide, machine-spec, glossary and D37/primitive/trusted-base entries are updated; benchmark instrumentation/campaign and accumulated docs for earlier merged items are tracked in separate items B218 and D217."
        }
      ]
    }
  ],
  "collector": "dag/0.21",
  "base": "21fcda45a76580b9aeb2ad37aed68d57ba89d4de",
  "merge": "merge",
  "delivery": "branch",
  "ci": "advisory",
  "gate": "nix develop -c lake build",
  "interfaces": [],
  "settlements": [],
  "items": [
    {
      "id": "F205",
      "title": "Compiled bracket/finalizer integration (#205)",
      "outcome": "Bracket/finalizer bodies compile as machine entries invoked from cleanup dispatch, with declared finalizer syntax, lifecycle and cleanup-failure precedence, pinned/shared placement, Process.reap migration where applicable, census updates, and reference-CPS paired contracts; task-layer Async.finally and Pinned.finally public semantics stay unchanged where not explicitly settled.",
      "dependsOn": [],
      "ownedPaths": [
        "LeanIn/Async.lean",
        "LeanIn/Async/Machine.lean",
        "LeanIn/Task/Basic.lean",
        "LeanIn/Runtime/Net.lean",
        "LeanIn/Net/Process.lean",
        "LeanIn/Test/Control.lean",
        "LeanIn/Test/TracePairing.lean",
        "LeanIn/Exe/Controls.lean",
        "tests/machine-bracket-contract.md",
        "tests/machine-bracket-contract.sh",
        "tests/machine-bracket",
        "tests/trace-harness-contract.md",
        "tests/dogfood-census-contract.md",
        "tests/dogfood-census-contract.sh",
        "tests/process-contract.md",
        "docs/design/12-machine-spec.md",
        "docs/design/07-compiled-machines.md",
        "docs/interface.md",
        "docs/async-guide.md",
        "docs/decisions.md",
        "docs/releases"
      ],
      "overlap": "advisory",
      "order": 1,
      "overlapNote": "Compiler-owned files stay exclusive; docs/interface.md may be edited alongside C212 under advisory overlap and merged by the conductor. F205 is already in progress on wi/205-bracket.",
      "profile": "Assurance",
      "workflow": "build-first",
      "branch": "wi/205-bracket",
      "evidence": [
        "new bracket/finalizer contract scenarios pin success, raise/abort, cleanup failure, cancellation ordering and pinned/shared placement",
        "reference-CPS paired traces with recorded arm counts",
        "Process.withSpawn/withSpawnPinned lifecycle behavior preserved and census re-pinned",
        "machine-spec channel-matrix rows and interface awaitability/docs updated"
      ],
      "commit": "machine: compile bracket and finalizer entries"
    },
    {
      "id": "F207",
      "title": "Fix pinned-serve setup abortAccept flake (#207)",
      "outcome": "perfWorkloads pinned-serve setup and route teardown no longer intermittently fail with Io.Listener.abortAccept native status 0; repeated workloads.sh pinned-serve runs complete deterministically, and any underlying listener lifecycle race is fixed at its source or the setup ordering is corrected with a focused contract.",
      "dependsOn": [],
      "ownedPaths": [
        "LeanIn/Exe/PerfWorkloads.lean",
        "LeanIn/Runtime/Io.lean",
        "bench/workloads.sh"
      ],
      "overlap": "serialize",
      "order": 2,
      "overlapNote": "Shares LeanIn/Runtime/Io.lean and tests/ with later lifecycle items.",
      "profile": "Standard",
      "workflow": "build-first",
      "evidence": [
        "repeated pinned-serve workload invocation shows zero abortAccept setup failures",
        "listener close/abort ordering contract or setup ordering fix pinned by a focused check",
        "bench/workloads.sh remains runnable for the recorded command shape"
      ],
      "commit": "bench: fix pinned-serve setup abortAccept flake"
    },
    {
      "id": "D208",
      "title": "Pinned-group teardown ordering and refusal remedy (#208)",
      "outcome": "The supported pinned-group teardown ordering (executor.stop before Io.stop) is documented and enforced or assisted at the public boundary, refusal/error messages name the attempted operation, observed state and supported remedy, and a focused contract pins the ordering so a wrong order fails loudly rather than hanging or surfacing a later listener error.",
      "dependsOn": [],
      "ownedPaths": [
        "LeanIn/Runtime/Io.lean",
        "LeanIn/Runtime/Basic.lean",
        "LeanIn/Sched/Executor.lean",
        "docs/interface.md",
        "docs/design/08-service.md",
        "tests/teardown-order-contract.md",
        "tests/teardown-order-contract.sh",
        "tests/teardown-order/"
      ],
      "overlap": "serialize",
      "order": 4,
      "overlapNote": "Shares docs/interface.md with F205 and LeanIn/Runtime/Basic.lean, Executor.lean with C212; follows C212 on the shared runtime files and F207 on LeanIn/Runtime/Io.lean.",
      "profile": "Standard",
      "workflow": "build-first",
      "evidence": [
        "focused contract for pinned-group teardown ordering and misuse refusal",
        "refusal voice names operation, state/cause and remedy",
        "interface and service docs state the ordering and Drain ownership limits"
      ],
      "commit": "runtime: state pinned-group teardown ordering and refusal remedy"
    },
    {
      "id": "C212",
      "title": "Plain-executor read-only carrier snapshot (#212)",
      "outcome": "A read-only, allocation-free per-carrier snapshot is available on plain (non-metered) executors, exposing cheap boundary-updated fields such as park/unpark transitions, poll count and queue occupancy without adding per-item clock/lock work; its approximation, cadence and limits are documented and a focused check pins the fields and metered-vs-plain distinction.",
      "dependsOn": [],
      "ownedPaths": [
        "LeanIn/Sched/Executor.lean",
        "LeanIn/Runtime/Basic.lean",
        "docs/interface.md",
        "tests/carrier-snapshot-contract.md",
        "tests/carrier-snapshot-contract.sh"
      ],
      "overlap": "advisory",
      "order": 3,
      "overlapNote": "Runs alongside F207 with disjoint source files; shares docs/interface.md with F205 under advisory overlap and serializes before D208 on Runtime/Basic.lean and Sched/Executor.lean.",
      "profile": "Standard",
      "workflow": "build-first",
      "evidence": [
        "plain executor snapshot reads stable fields without new per-item clock/lock work",
        "metered Executor.newMetered counters remain unchanged and distinct",
        "focused contract pins snapshot fields, approximation wording and overhead boundary"
      ],
      "commit": "runtime: add plain-executor carrier snapshot"
    },
    {
      "id": "S211",
      "title": "Document heterogeneous-awaitable select idiom (#211)",
      "outcome": "The machine spec and async guide state the endorsed idiom for heterogeneous branch types: Runtime.select over SelectArm cell/timer arms versus the select!/Sum wrapper helper consumed from a compiled body through awaitOp, including spawn/cancel semantics and the deliberate absence of a native arbitrary-awaitable heterogeneous select.",
      "dependsOn": [
        "F205"
      ],
      "ownedPaths": [
        "docs/design/12-machine-spec.md",
        "docs/async-guide.md",
        "docs/interface.md"
      ],
      "overlap": "advisory",
      "order": 5,
      "overlapNote": "Docs-only item after F205; shares docs/interface.md and adjacent pages with R209 under conductor merge.",
      "profile": "Focused",
      "workflow": "build-first",
      "evidence": [
        "docs/design/12-machine-spec.md contains the consumer-facing choice and a SE3/SE4 and SL1-SL5 pointer",
        "docs/async-guide.md and docs/interface.md agree with the spec and keep the absence statement",
        "links and anchors verified"
      ],
      "commit": "docs: state the heterogeneous-awaitable select idiom"
    },
    {
      "id": "B213",
      "title": "Benchmark coverage expansion (#213)",
      "outcome": "The benchmark instrument adds matched-worker peer executor suites (Tokio current_thread and multi-thread with matched carrier counts, Node where meaningful), carrier-count scaling (1/2/4/8), the worker0 contention/saturator arm, per-stream dispatch with inline/shared/mailbox and outcome-cell variants, wake-path decomposition, p50/p99/p999 plus perf-stat counters, a two-worker echo topology with a LeanIn bind-host option, and per-stream lifecycle microbenchmarks; raw records, protocol and performance-map documentation name commit, device, load and limits.",
      "dependsOn": [],
      "ownedPaths": [
        "bench/PROTOCOL.md",
        "bench/runtime.sh",
        "bench/run.sh",
        "bench/echo-client.py",
        "bench/echo-client.rs",
        "bench/echo-lean",
        "bench/echo-node.js",
        "bench/echo-tokio",
        "bench/dispatch.sh",
        "bench/results",
        "LeanIn/Exe/PerfBench.lean",
        "LeanIn/Exe/PerfDispatch.lean",
        "LeanIn/Exe/DefuncEcho.lean",
        "lakefile.lean",
        "docs/PERFORMANCE.md",
        "README.md",
        "AGENTS.md"
      ],
      "overlap": "serialize",
      "order": 6,
      "overlapNote": "Shares bench/tests and PerfWorkloads with F207; serializes after the earlier compiler/runtime items.",
      "profile": "Focused",
      "workflow": "build-first",
      "evidence": [
        "matched-worker peer executor rows state worker/carrier counts and client topology",
        "carrier scaling and worker0 contention rows recorded on a fixed worker",
        "per-stream dispatch inline/shared/mailbox variants and wake decomposition recorded",
        "latency percentiles recorded; fixed-worker perf-stat attempted but the worker exposes no supported cycles/instructions PMU events (perf-failed, sidecars mark counters unavailable); same-host two-step echo recorded, true separate-host echo remains an open requirement",
        "bench/PROTOCOL.md and docs/PERFORMANCE.md updated with methods, raw records and limits"
      ],
      "commit": "bench: expand executor, scaling, contention and dispatch coverage"
    },
    {
      "id": "H214",
      "title": "Single-producer/single-consumer lane handoff fast path (#214)",
      "outcome": "A distinct single-producer/single-consumer lane handoff module provides a lock-free hot path: a bounded SPSC ring with wait-free tryOffer/tryTake using atomic publication and readiness, no mutex in its steady-state enqueue/dequeue path, explicit single-producer/single-consumer ownership and misuse refusal, a separately stated slow path for full-queue parking/close/cancel/drain/ticket settlement, and integration through the common wake target without editing shared PinnedConn/executor/docs files; benchmarks compare hot path and full handoff with Home/Channel.",
      "dependsOn": [
        "HCORE"
      ],
      "ownedPaths": [
        "LeanIn/Runtime/LaneHandoff/Spsc.lean",
        "c/lane_handoff_spsc.c",
        "lakefile.lean",
        "tests/spsc-handoff-contract.md",
        "tests/spsc-handoff-contract.sh",
        "tests/spsc-handoff/"
      ],
      "overlap": "advisory",
      "order": 8,
      "overlapNote": "Depends on HCORE; owns only SPSC module/native/test files and is disjoint from M215 so both run in parallel.",
      "profile": "Assurance",
      "workflow": "build-first",
      "evidence": [
        "focused contracts for single-producer/single-consumer misuse refusal, bounded capacity, atomic publication ordering, no lost wakeup and wake-target delivery",
        "hot-path tryOffer/tryTake contain no mutex/lock in steady state and the slow path boundaries (full, close, cancel, drain, ticket) are stated and pinned",
        "close/cancel/drain settlement and accepted-item observation pinned with the same guarantees as Home",
        "bench comparison against ParkedLane.Home/Channel on per-stream dispatch and mailbox shapes, separating lock-free hot-path throughput from full handoff",
        "ParkedLane.Home MPMC behavior and existing shared files unchanged"
      ],
      "commit": "runtime: add the single-producer/single-consumer lane handoff"
    },
    {
      "id": "M215",
      "title": "Bounded MPSC connection dispatch with control priority lane (#215)",
      "outcome": "A distinct bounded MPSC module/trait serves N unpinned producers to one owner consumer with blocking producers (cancel-safe task park on full), per-producer FIFO, no per-item ticket, shared-to-pinned owner wake through a wake target, typed close/drain-before-exit (control empty, data empty, no in-flight batch), and a separate bounded MPSC control priority queue drained before data; it uses the HCORE common layer, not the SPSC module, and leaves ParkedLane.Home/Channel MPMC semantics unchanged.",
      "dependsOn": [
        "HCORE"
      ],
      "ownedPaths": [
        "LeanIn/Runtime/LaneHandoff/Mpsc.lean",
        "LeanIn/Runtime/LaneHandoff/MpscControl.lean",
        "c/lane_handoff_mpsc.c",
        "lakefile.lean",
        "tests/mpsc-handoff-contract.md",
        "tests/mpsc-handoff-contract.sh",
        "tests/mpsc-handoff/",
        "tests/mpsc-control-contract.md",
        "tests/mpsc-control-contract.sh"
      ],
      "overlap": "advisory",
      "order": 9,
      "overlapNote": "Depends on HCORE; owns only MPSC module/native/test files and is disjoint from H214 so both run in parallel.",
      "profile": "Assurance",
      "workflow": "build-first",
      "evidence": [
        "focused contracts for multi-producer per-producer FIFO, blocking producer park/cancel on full, shared-to-pinned owner wake through wake target and no lost wakeup",
        "separate MPSC control queue drained before data, keepalive owner-internal, and drain-settled predicate pinned",
        "typed close/drain-before-exit and accepted-item settlement pinned; ParkedLane.Home unchanged",
        "benchmark comparing MPSC dispatch with Channel/Home on a connection-dispatch shape; hot path vs slow path separated"
      ],
      "commit": "runtime: add bounded MPSC connection dispatch and control priority lane"
    },
    {
      "id": "R209",
      "title": "Machine-form cancelable receive over PinnedConn (#209)",
      "outcome": "A machine-awaitable cancelable receive over PinnedConn with per-call controls: a per-call deadline (stall expiry maps to none; typed connect/handshake expiry classification is preserved and swept/scheduled branches behave identically), a caller-owned stop/cancel racing arm whose firing leaves no unsettled loser (settle-before-return), and explicit data / clean-EOF / stall-deadline result typing with typed Net/IO errors (.deadline/.cancelled/.closed) preserved and short reads treated as success; owner-lane delivery and existing pinned APIs unchanged.",
      "dependsOn": [
        "F205"
      ],
      "ownedPaths": [
        "LeanIn/Runtime/Net.lean",
        "LeanIn/Runtime/VM.lean",
        "LeanIn/Runtime/Io.lean",
        "LeanIn/Exe/Controls.lean",
        "LeanIn/Test/Control.lean",
        "tests/pinned-recv-contract.md",
        "tests/pinned-recv-contract.sh",
        "tests/pinned-recv/",
        "docs/interface.md",
        "docs/async-guide.md",
        "docs/design/12-machine-spec.md"
      ],
      "overlap": "advisory",
      "order": 10,
      "overlapNote": "Follows F205; source paths are disjoint from running handoff/sync items; shares docs pages with S211 and I217 under conductor merge.",
      "profile": "Assurance",
      "workflow": "build-first",
      "evidence": [
        "focused contracts for data, short-read success, EOF, deadline/stall, typed handshake expiry, typed transport errors and cancellation outcomes on the machine-awaitable PinnedConn receive",
        "per-call controls: deadline and stop racing arm; a firing control settles every loser before return and no accepted read/cell is left unsettled",
        "swept and scheduled deadline branches behave identically; owner-lane delivery and cleanup/settlement pinned across ready and parked paths",
        "Option-shaped data/EOF/stall result typing and typed error constructor preservation pinned; existing PinnedConn recv?/recvTimeout/recvTimeoutAfterSubmit tests stay green",
        "docs/interface and async-guide record the awaitability row and retained pinned operations"
      ],
      "commit": "runtime: add machine-form cancelable receive over PinnedConn"
    },
    {
      "id": "HCORE",
      "title": "Lane-handoff common core and native slot support",
      "outcome": "A small shared lane-handoff core defines the common wake-target/route abstraction, close/result/backpressure conventions, ownership/publication helpers and native slot support needed by both SPSC and MPSC; it contains no SPSC or MPSC queue policy and leaves existing ParkedLane.Home/Channel behavior unchanged.",
      "dependsOn": [],
      "ownedPaths": [
        "LeanIn/Runtime/LaneHandoff/Core.lean",
        "c/lane_handoff_common.c",
        "lakefile.lean",
        "tests/lane-handoff-core-contract.md",
        "tests/lane-handoff-core-contract.sh"
      ],
      "overlap": "advisory",
      "order": 0,
      "overlapNote": "Shares lakefile.lean with the benchmark item's target registration; conductor merges build-registration additions. New module/native files are disjoint from all other items.",
      "profile": "Standard",
      "workflow": "build-first",
      "evidence": [
        "common wake-target, result, backpressure and close conventions pinned by focused checks",
        "native slot/atomic publication helper builds and pins ownership/refcount marking without SPSC/MPSC policy",
        "new module/native paths are importable without changing existing ParkedLane.Home/Channel behavior"
      ],
      "commit": "runtime: add the lane-handoff common core"
    },
    {
      "id": "I217",
      "title": "Lane-handoff integration: pinned/shared/external wake adapters, controls and docs",
      "outcome": "Public PinnedConn, shared-executor and external-worker wake adapters, CLI/test controls, and the adapter/controls reader-facing docs expose the SPSC and MPSC handoff modules without changing ParkedLane.Home/Channel; interface, async-guide, machine-spec, glossary and D37/primitive/trusted-base entries are updated; benchmark instrumentation/campaign and accumulated docs for earlier merged items are tracked in separate items B218 and D217.",
      "dependsOn": [
        "H214",
        "M215"
      ],
      "ownedPaths": [
        "LeanIn/Runtime/Net.lean",
        "LeanIn/Runtime/Basic.lean",
        "LeanIn/Runtime/AtomicUInt64.lean",
        "LeanIn/Exe/Controls.lean",
        "LeanIn/Test/Control.lean",
        "tests/lane-integration-contract.md",
        "tests/lane-integration-contract.sh",
        "tests/lane-integration",
        "docs/interface.md",
        "docs/async-guide.md",
        "docs/design/12-machine-spec.md",
        "docs/design/00-glossary.md",
        "docs/decisions.md",
        "docs/primitive-theory.md",
        "docs/proof-strategy.md"
      ],
      "overlap": "serialize",
      "order": 11,
      "overlapNote": "Integration item owns shared runtime/control/docs surfaces after H214 and M215.",
      "profile": "Assurance",
      "workflow": "build-first",
      "evidence": [
        "focused contracts LI1-LI5 for pinned/shared/external wake adapters, no lost wakeup, identity/refusal/stop and CLI/test controls ownership/backpressure/close/drain/cancel",
        "public imports, docs/interface awaitability rows, async-guide/machine-spec/glossary and D37/primitive/trusted-base entries updated",
        "existing PinnedConn/executor/ParkedLane.Home/Channel behavior and tests preserved"
      ],
      "commit": "runtime: integrate the lane handoff wake adapters and docs"
    },
    {
      "id": "N216",
      "title": "Native channel/mutex/semaphore cores (#216)",
      "outcome": "A native C core implements the hot state and waiter storage for Task.Sync.Channel, Mutex and Semaphore with explicit Lean object ownership/mark_mt/destroy, release/acquire publication and wake/close/drain operations, while Lean wrappers preserve public signatures, typed outcomes, cancellation, close/drain and fairness/loss semantics; the fixed-worker benchmark shows measurable improvement on the channel/mutex/semaphore rows without regressing lifecycle or cancellation behavior, and trusted-base/primitive records document the native primitive and its limits.",
      "dependsOn": [
        "HCORE"
      ],
      "ownedPaths": [
        "c/sync_core.c",
        "LeanIn/Task/Sync.lean",
        "lakefile.lean",
        "tests/native-sync-contract.md",
        "tests/native-sync-contract.sh",
        "tests/native-sync/",
        "docs/decisions.md",
        "docs/primitive-theory.md",
        "docs/proof-strategy.md"
      ],
      "overlap": "advisory",
      "order": 7,
      "overlapNote": "Follows HCORE; shares lakefile.lean registration and docs/decisions.md with I217 under conductor merge; source modules are disjoint from H214/M215.",
      "profile": "Assurance",
      "workflow": "build-first",
      "evidence": [
        "fixed-worker channel/mutex/semaphore rows improve versus the b4c4a0a baseline without lifecycle or cancellation regressions",
        "native hot-path lock, atomic waiter, close/drain and ownership/destroy behavior pinned by focused contracts and stress checks",
        "existing Task.Sync, select and cancellation tests stay green with public signatures and typed semantics unchanged",
        "docs/decisions.md, docs/primitive-theory.md and docs/proof-strategy.md record the native primitive, controls and limits"
      ],
      "commit": "runtime: add native channel, mutex and semaphore cores"
    },
    {
      "id": "B218",
      "title": "Indicative handoff and native-sync benchmark instrumentation and campaign",
      "outcome": "PerfDispatch and bench drivers expose handoff-dispatch, handoff-matrix and native-sync scenarios with capacity/burst/workers/streams/wake-mode/tail axes, single-thread FFI baselines, C-direct versus public-API attribution and p50/p99/p999 records; a clean-commit campaign records raw results and a metadata sidecar with commit/device/load/commands/limits, and docs/PERFORMANCE.md names the measured commit and attribution limits.",
      "dependsOn": [],
      "ownedPaths": [
        "LeanIn/Exe/PerfDispatch.lean",
        "bench/PROTOCOL.md",
        "bench/dispatch.sh",
        "bench/runtime.sh",
        "bench/results/",
        "docs/PERFORMANCE.md",
        "tests/lane-benchmark-contract.md",
        "tests/lane-benchmark-contract.sh",
        "tests/lane-benchmark/"
      ],
      "overlap": "advisory",
      "order": 12,
      "overlapNote": "Split from I217; independent benchmark files and performance page. The external wake-mode arm waits on I217's ExternalWorker/attachWake public adapter names when needed; README/AGENTS discovery changes belong to D217.",
      "profile": "Focused",
      "workflow": "build-first",
      "evidence": [
        "benchmark contract grammar and verification branch pinned; existing dispatch/lifecycle scenarios still accepted",
        "raw campaign records and campaign-lane sidecar name commit, device, load, commands and limits with p50/p99/p999 and attribution rows",
        "native-sync public versus C-direct rows and handoff-dispatch/matrix rows cover capacities, bursts, workers, streams, wake modes and tails",
        "timing rows are printed/compared focused-alternative evidence, not asserted thresholds"
      ],
      "commit": "bench: add handoff and native-sync campaign instrumentation"
    },
    {
      "id": "D217",
      "title": "Accumulated reader-facing sync, pinning, teardown and benchmark docs",
      "outcome": "Reader-facing pages for already-merged sync, lane-handoff, pinning, teardown, PinnedConn and benchmark work are updated with accurate limits and cross-links: docs/design/03-synchronization.md, 04-pinning.md, 06-io-and-timers.md, docs/channels.md, docs/pinned-conn.md, README.md and AGENTS.md, including PinnedConn.recvWith? enumeration, teardown ordering, native sync cores, current census totals and benchmark discovery; source and interface/async-guide/machine-spec/glossary/decisions/primitive/proof/PERFORMANCE docs remain with I217/B218.",
      "dependsOn": [],
      "ownedPaths": [
        "docs/design/03-synchronization.md",
        "docs/design/04-pinning.md",
        "docs/design/06-io-and-timers.md",
        "docs/channels.md",
        "docs/pinned-conn.md",
        "README.md",
        "AGENTS.md"
      ],
      "overlap": "advisory",
      "order": 13,
      "overlapNote": "Docs-only accumulation split from I217; no source files. Reports any needed cross-links into I217/B218 docs.",
      "profile": "Focused",
      "workflow": "build-first",
      "evidence": [
        "all owned pages updated with verified links/anchors and no stale live claims for merged sync/pinning/teardown/PinnedConn work",
        "PinnedConn.recvWith? receive-operation enumeration and limits documented",
        "README/AGENTS current census totals, machine-bracket suite, finalizer/trace-pairing claim and benchmark discovery corrected"
      ],
      "commit": "docs: update accumulated sync, pinning, teardown and benchmark pages"
    },
    {
      "id": "P217",
      "title": "Pinned-connection awaited recv/send waiters stay on owner lane (#217)",
      "outcome": "Awaited Io.recv/Io.send waiters on a pinned connection route through the connection route's ownerPush instead of spawnLocal/shared inject, so LIFO-flush/sibling-carrier delivery no longer rebinds a pinned continuation off the owner lane or causes requireOwner refusal/hang; machine-composition owner-lane resumption and existing executor/ownership semantics are preserved, with focused multi-carrier/LIFO-flush coverage.",
      "dependsOn": [],
      "ownedPaths": [
        "LeanIn/Runtime/Io.lean",
        "LeanIn/Runtime/Send.lean",
        "tests/pinned-await-owner-contract.md",
        "tests/pinned-await-owner-contract.sh",
        "tests/pinned-await-owner/"
      ],
      "overlap": "advisory",
      "order": 14,
      "overlapNote": "Bug fix from issue #217; source paths are disjoint from running I217/B218. If Net.lean is needed, report to conductor rather than editing I217-owned paths.",
      "profile": "Standard",
      "workflow": "build-first",
      "evidence": [
        "focused contract pins pinned recv/send awaited waiter delivery on owner lane across LIFO flush/multi-carrier delivery and no owner-refusal hang",
        "existing executor/pinned-conn/ownership and machine-composition tests stay green",
        "non-pinned shared delivery and cancellation/close behavior unchanged"
      ],
      "commit": "runtime: keep pinned connection awaited waiters on owner lane"
    },
    {
      "id": "B219",
      "title": "Fixed-worker rerun of handoff and native-sync campaign",
      "outcome": "The B218 handoff-dispatch, handoff-matrix and native-sync measurements are rerun on a quiet fixed cloud worker of the B213 class with recorded commit, device, pinning, load and limits; fixed-worker records and sidecar are added under bench/results and docs/PERFORMANCE §14 while the local guanyin rows remain marked indicative; no perfstat claim is made where the worker PMU is unavailable.",
      "dependsOn": [],
      "ownedPaths": [
        "bench/results/",
        "docs/PERFORMANCE.md",
        "bench/PROTOCOL.md",
        "bench/dispatch.sh",
        "LeanIn/Exe/PerfDispatch.lean"
      ],
      "overlap": "serialize",
      "order": 15,
      "overlapNote": "Re-measurement of merged B218 campaign; bench/results and docs/PERFORMANCE are exclusively this item while running.",
      "profile": "Focused",
      "workflow": "build-first",
      "evidence": [
        "fixed-worker handoff-dispatch, handoff-matrix and native-sync raw streams recorded with commit/device/load/pinning",
        "campaign sidecar and PERFORMANCE §14 added while preserving local guanyin rows as indicative",
        "limits stated: no perfstat where PMU unavailable; single-repeat/measurement shape as recorded"
      ],
      "commit": "bench: rerun handoff and native-sync campaign on a fixed worker"
    },
    {
      "id": "D220",
      "title": "Post-split reader-page reconciliation for wake adapters and benchmark discovery",
      "outcome": "Reader pages that were split into completed D217 are reconciled with the final I217 wake-adapter surface and B218/B219 benchmark discovery: docs/design/03-synchronization.md records PinnedConn.attachWake/SharedWake/ExternalWorker/controls --lane-handoff and removes pre-integration limits; docs/pinned-conn.md enumerates attachWake/WakeRegistration; README/AGENTS include lane-integration contracts and the handoff/native-sync benchmark campaign commands/results; links and stale-claim controls verified.",
      "dependsOn": [
        "I217"
      ],
      "ownedPaths": [
        "docs/design/03-synchronization.md",
        "docs/pinned-conn.md",
        "README.md",
        "AGENTS.md"
      ],
      "overlap": "serialize",
      "order": 16,
      "overlapNote": "Post-split docs reconciliation; waits for I217 final wake-adapter surface. B219 docs remain separate.",
      "profile": "Focused",
      "workflow": "build-first",
      "evidence": [
        "03-synchronization and pinned-conn describe the public attachWake/SharedWake/ExternalWorker surface and controls",
        "README/AGENTS include lane-integration contracts and B218/B219 benchmark discovery",
        "stale live-limit claims removed and links/anchors verified"
      ],
      "commit": "docs: reconcile split reader pages with wake adapters and benchmark discovery"
    }
  ]
}
```
