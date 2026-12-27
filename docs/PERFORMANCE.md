# Performance

Measured on this machine, against the two things worth comparing against: **`Std.Async`** — Lean's own async layer, which is what a Lean service would use today — and the **stock task pool** underneath it (`IO.asTask`), which is the only scheduler Lean currently has. Tokio is not a comparison here: it is Rust, and the copy under `Vendor/tokio/` is an algorithm reference, not something that runs in this toolchain.

The runtime rows are diagnostics in `LeanIn/Test/Control.lean`, reproducible with the command printed beside them (§6 lists the modes). The rows that measured the HTTP server are historical records instead: its server, its tools and the commands that drove them were removed with the HTTP layer in 0.11.0, so those rows keep their method, context and values and are not reproducible from this tree — the status note below names the sections. None of them gates anything: a check that reads elapsed time is a check that fails on a busy machine, which is why the repository's *checks* are scenarios with controls and these are measurements.

The current cloud-isolated baseline is §12 (measured on `88d4b13`, with raw records under [`bench/results/`](../bench/results/) and provenance in [`bench/results/campaign-88d4b13.md`](../bench/results/campaign-88d4b13.md)); §13 records the 0.21.0 benchmark coverage expansion as a fixed-worker campaign on `b4c4a0a` and the local shared-host smoke on `2780314`; §14 records the indicative handoff and native-sync instrumentation campaign on `2e95c3a`, with raw records under [`bench/results/`](../bench/results/) and provenance in [`bench/results/campaign-2e95c3a.md`](../bench/results/campaign-2e95c3a.md), and §14.6 records the fixed-worker rerun on `0ec0edb`, with raw files [`bench/results/handoff-dispatch-0ec0edb.txt`](../bench/results/handoff-dispatch-0ec0edb.txt), [`bench/results/handoff-matrix-0ec0edb.txt`](../bench/results/handoff-matrix-0ec0edb.txt) and [`bench/results/native-sync-0ec0edb.txt`](../bench/results/native-sync-0ec0edb.txt) and provenance in [`bench/results/campaign-0ec0edb.md`](../bench/results/campaign-0ec0edb.md); §14.7 records the local paired public-waiter wrapper pass measured on `e9f9af5`, with raw records [`bench/results/native-sync-e9f9af5.txt`](../bench/results/native-sync-e9f9af5.txt), [`bench/results/native-sync-d881a86.txt`](../bench/results/native-sync-d881a86.txt), [`bench/results/w219-paired-e9f9af5.txt`](../bench/results/w219-paired-e9f9af5.txt), [`bench/results/w219-paired-handoff-e9f9af5.txt`](../bench/results/w219-paired-handoff-e9f9af5.txt) and [`bench/results/w219-paired-dispatch-e9f9af5.txt`](../bench/results/w219-paired-dispatch-e9f9af5.txt) and provenance in [`bench/results/campaign-e9f9af5.md`](../bench/results/campaign-e9f9af5.md); and §10 and §11 keep the earlier measurements they record.

§14.9 records the fixed-worker 0.22 rerun and v0.21 baseline comparison measured on `4dd7281` and
`0ec0edb`, with raw records under [`bench/results/`](../bench/results/) and provenance in
[`bench/results/campaign-b222-4dd7281.md`](../bench/results/campaign-b222-4dd7281.md).

## 1. How to read these

- 8 cores, through the nix dev shell, which runs `lake` under `nice -n 19` — for our rows and for the baselines alike, so the handicap is shared.
- 🟢 means **leanin is better**, 🔴 means **leanin is worse**, ⚪ means the row is **not a comparison** — a fact about our own runtime, or two numbers that are not like-for-like. Markdown has no colour, so markers carry it here, as `⚠️` already does elsewhere in `docs/`; the same figures are coloured where they are reported.
- `--runtime-bench` and `--runtime-async` report the **best of 5** runs, `--runtime-ops` and `--runtime-unit` the best of 2.
- **Run-to-run drift is ±30%, so no single pair of numbers attributes anything.** In one session the *same* 10 000-task workload read 7 713 µs in one diagnostic and 10 795 µs in another; the stock pool's own row moved 26 579 ↔ 28 549 µs across days. A comparison between two revisions has to interleave them and take minima — which is how the 1.5× from `Executor`'s ownership fix was measured, and why `--runtime-async` exists.
- **Every multiplier in the two tables is computed inside the run that printed both of its numbers.** Pairing a figure from one run with one from another gives a multiplier that can be off by 1.3×, which is why the same workload's advantage over `Std.Async` appears as 17.0× in one pairing and 13.5× in the next. Where a comparison crosses runs it is marked as such rather than quietly multiplied.
- Both pool sizes are reported for `Std.Async`: its default thread count (8 here) *and* `LEAN_NUM_THREADS=1`, the equal-thread comparison for our single carrier.

**Status (0.11.0): the HTTP server these rows measured has been removed.** LeanIn's HTTP layer, the `server`, `hello`, `stdServer`, `h1bench`, `dispatchBench` and `stdBench` programs, and the `bench/` harness were deleted with the `LeanIn.Http` target. The sections that measured through them — §3.6, "The libuv server path (W16)", "The serving carrier drives the loop", "The `Std`-shaped handler layer (D24)", and the serving/parser rows above and below them — are kept as the run records they are, each with the commit it was measured on; the tools and commands behind them were removed with the server, so those rows cannot be re-run here. What still reproduces is §6's table: the `controls` modes, which measure the runtime rather than a server.

## 2. The server-shaped workload: 10 000 tasks, one mutex each, spawned then joined

`nix develop -c lake exe controls --runtime-async`, and the same workload from `--runtime-bench`.

| run                                     | ours                                        | against                                        | ours is                                     |
| --------------------------------------- | ------------------------------------------- | ---------------------------------------------- | ------------------------------------------- |
| `--runtime-bench`                       | 7 713 µs                                    | stock `Task` pool, default priority: 26 579 µs | 🟢 **3.4× faster**                          |
| `--runtime-bench`                       | 7 713 µs                                    | `Std.Async`, default threads (8): 131 291 µs   | 🟢 **17.0× faster**                         |
| `--runtime-async`                       | 1 worker: 10 795 µs                         | `Std.Async`, default threads: 145 274 µs       | 🟢 **13.5× faster**                         |
| `--runtime-async`                       | 2 / 4 / 8 workers: 8 019 / 7 988 / 8 106 µs | the same `Std.Async` row                       | 🟢 **18× faster**                           |
| `--runtime-async`, `LEAN_NUM_THREADS=1` | 1 worker: 11 370 µs                         | `Std.Async`: 24 910 µs                         | 🟢 **2.2× faster**                          |
| `--runtime-async`, `LEAN_NUM_THREADS=8` | 1 worker: 12 040 µs                         | `Std.Async`: 125 699 µs                        | 🟢 **10.4× faster**                         |
| `--runtime-async`                       | 1 worker vs 2–8 workers                     | —                                              | ⚪ 1.35× from the second carrier, then flat |
| `--runtime-async`                       | no body: 8 269 / 8 436 µs                   | the same rows with the mutex body              | ⚪ the body is free; this is all machinery  |

Re-measured after the cancellation milestone, which added a token to the task handle and a read to every step: `--runtime-bench` read **10 158 / 10 819 / 11 407 / 11 728 µs** across runs, and `--runtime-async` **12 313 µs at one worker** (12 337 / 12 909 / 12 999 at two, four and eight), against 25 655–26 624 µs for the stock pool and 96 409–147 154 µs for `Std.Async` in those same runs.

**This row reads above its recorded 7 713 µs**, by +31.7% at the lowest of those readings and +52.1% at the highest — all four outside this document's stated ±30% band, and the two highest also above the 10.2–11.3 ms range the workplan quotes for it. The two revisions were not interleaved the way §1 requires of a comparison, so the movement is **not attributed**: this is neither evidence that the milestone moved the row nor evidence that it did not. What the same-run pairs do establish is that our row stayed ahead of the stock pool and `Std.Async` measured beside it, and that a gap of this size for *this* workload is within what §1's own example shows between two diagnostics (7 713 µs against 10 795 µs). Re-measuring with the revisions interleaved is what would settle it.

The first two rows and the third are the *same* workload measured twice, which is the drift above: 7 713 µs against 10 795 µs. That is why the headline reads 17.0× in one pairing and 13.5× in the other, and why the number I would defend is the equal-thread one: **2.2×**.

Two things worth taking from the table. `Std.Async` gets *worse* the more threads it is given on this shape — 24.9 ms at one thread, 125.7 ms at eight — because its tasks are `Task`s on the stock pool, whose nine priority deques all sit behind one mutex; concurrency buys contention rather than throughput. And our own row is flat from two workers on, because the client awaits its handles in order, so this workload is serial by construction: it measures the critical path, not throughput, and more carriers cannot shorten a serial path.

## 3. 🟢 Where we are ahead

Each multiplier is same-run, as in §2.

| shape                                                                       | ours                                                                                                                                                                                                                                  | the other one                                                                                                                                | ours is                                                                                                                                                                                                                                                                                                                                                                                                  | source              |
| --------------------------------------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | -------------------------------------------------------------------------------------------------------------------------------------------- | -------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | ------------------- |
| 10 000 tasks spawn+join                                                     | 7 713 µs                                                                                                                                                                                                                              | stock `Task` pool 26 579 µs                                                                                                                  | 🟢 **3.4× faster**                                                                                                                                                                                                                                                                                                                                                                                       | `--runtime-bench`   |
| spawn and await, one round trip                                             | 1 042 ns                                                                                                                                                                                                                              | stock `Task` spawn+join 5 499 ns                                                                                                             | 🟢 **5.3× faster**                                                                                                                                                                                                                                                                                                                                                                                       | `--runtime-ops`     |
| enqueue, one call                                                           | 464 ns                                                                                                                                                                                                                                | —                                                                                                                                            | ⚪ not like-for-like: the native row is a spawn *and* a join, so set it against the round trip above                                                                                                                                                                                                                                                                                                     | `--runtime-ops`     |
| tail: last of 10 000 tasks started                                          | 14 038 µs after the first                                                                                                                                                                                                             | stock pool 46 013 µs                                                                                                                         | 🟢 **3.3× better**                                                                                                                                                                                                                                                                                                                                                                                       | `--runtime-tail`    |
| shared counter, 10 000 increments                                           | 14 014 µs, a plain `IO.Ref` (correct for one carrier)                                                                                                                                                                                 | stock pool with the mutex its 8 threads require: 49 741 µs                                                                                   | 🟢 **3.5× faster**                                                                                                                                                                                                                                                                                                                                                                                       | `--runtime-shared`  |
| four 50 ms timers on one carrier, via libuv                                 | 51 ms                                                                                                                                                                                                                                 | four waits one after another: 200 ms                                                                                                         | ⚪ **not a baseline**, for the reason the pair below gives: it shows the timers overlap, which was the point when it was written                                                                                                                                                                                                                                                                         | `--runtime-sleep`   |
| 16 concurrent 50 ms sleeps, one carrier                                     | 51–52 ms                                                                                                                                                                                                                              | the same 16 sleeps as stock tasks on the pool: 100 ms — two rounds on eight workers, because a blocking sleep occupies the worker it runs on | 🟢 **1.9× better, one thread against eight**                                                                                                                                                                                                                                                                                                                                                             | `--runtime-time`    |
| those 16 waits issued one after another on one thread                       | —                                                                                                                                                                                                                                     | 801 ms                                                                                                                                       | ⚪ **not a baseline**: this is what *not* overlapping them costs, which is the reason the row above exists                                                                                                                                                                                                                                                                                               | `--runtime-time`    |
| the same 16 sleeps against the shipped *timer* path                         | 51–52 ms                                                                                                                                                                                                                              | 64 × 100 ms in 102 ms                                                                                                                        | ⚪ parity, and a citation rather than a same-run pair (`docs/evidence.md`)                                                                                                                                                                                                                                                                                                                               | `spike`             |
| 16 concurrent echo connections on one carrier                               | 4.8–11 ms of wall time across runs (≈ 1.5–3.3 k connections/s)                                                                                                                                                                        | —                                                                                                                                            | ⚪ no baseline: the W16 comparison was against the HTTP server, removed with the HTTP layer in 0.11.0, so the current `runtime-net` row has no surviving server baseline                                                                                                                                                                                                                                 | `--runtime-net`     |
| bounded accept path (`Runtime.serveBounded`): one 5-connection run, bound 2 | 101 630–102 766 µs for the whole run; 20 326–20 553 µs per connection; 48–49 connections/s                                                                                                                                            | —                                                                                                                                            | ⚪ no baseline: the loop is new, and the run's wall time is dominated by the staged 100 ms deadline (id 1's `Runtime.Time.never`), not by admission — the row is what the command reproduces, not an accept-throughput figure                                                                                                                                                                                 | `--runtime-service` |
| a stop with a connection in flight, draining it                             | 0.6–1.9 ms to return the loop's value                                                                                                                                                                                                 | —                                                                                                                                            | ⚪ not a comparison: the poll interval bounds it, because accept-versus-shutdown is a `select` and we have none yet (W7); an earlier shape whose stop arrived with an empty pool read 95 µs – 1.0 ms                                                                                                                                                                                                     | `--runtime-drain`   |
| a cancellation, decomposed                                                  | spawn and await 1.40–1.56 µs without one; spawn and cancel 1.16–1.21 µs; the parts measured alone over one computation and one cell: token set 0.11–0.33 µs, `resolveFirst` 0.14–0.58 µs, **retire 7.9–8.7 µs** (200 iterations each) | —                                                                                                                                            | ⚪ no baseline: the operation did not exist before this milestone. The two whole-operation loops differ in shape as well as in the cancellation they do or do not make, so the parts are the decomposition and the retire is its finding — a linear scan of the registry, measured over the 201 entries the parkers leave, while the cancel loop's own retire scans a registry its own cycles keep empty | `--runtime-cancel`  |
| the registration registry, with 200 awaits in flight on a leaf              | 200 live registrations, and 0 after those are cancelled (201 entries by list length, one of them the cancelling computation's own)                                                                                                    | —                                                                                                                                            | ⚪ no baseline; a same-run pair, and the live count is a count of registrations whose leaf has not completed                                                                                                                                                                                                                                                                                             | `--runtime-cancel`  |
| the blocking pool, over 20 000 trivial jobs on 4 workers                    | submit **1 974–2 655 ns** alone, with the queue kept short by awaiting each job before the next submit; a `spawnBlocking` spawn-and-await round trip **34.7–40.1 µs per job** through the runtime                                     | —                                                                                                                                            | ⚪ no baseline: the pool is new, and neither figure is readable without the job count and pool width its line prints                                                                                                                                                                                                                                                                                     | `--runtime-ops`     |
| critical section, notification with nobody parked                           | 27 ns / 1 ns                                                                                                                                                                                                                          | —                                                                                                                                            | ⚪ no baseline                                                                                                                                                                                                                                                                                                                                                                                           | `--runtime-ops`     |

**The bounded accept path (W14).** `nix develop -c lake exe controls --runtime-service --bound=2` prints a `servicebench|n=5|bound=2|runUs=…|usPerConn=…|connsPerSec=…` line beside SC14's `service|` record, and the row above quotes that line across five runs (five further runs of the check, which invokes the mode three times each, read the same band). It is ⚪ and it is deliberately **not** an accept-throughput figure: the run's whole wall time is dominated by the staged 100 ms deadline — id 1's response is `Runtime.Time.never`, so its `withTimeout` fires at ~100 ms — which is why `runUs` reads ~102 ms and `usPerConn` ~20.5 ms for five one-byte connections. The three numbers are exactly what the mode computes (`runUs`; `runUs / n`; `n · 10⁶ / runUs`) and what the command reproduces; nothing here is attributed to admission, and a per-accept cost would need a run with no staged deadline, which the mode does not offer. `runUs` is printed and never asserted, and this row gates nothing (§1).

Re-measured after the cancellation milestone, the round-trip row above reads **1 369–1 394 ns** across three runs against its recorded 1 042 ns: a 31% delta, at the edge of this document's ±30% band, marked as a cross-revision pair rather than read as a regression — it compares against the recorded value, and while `--runtime-ops` does print a stock row in the same invocation, no re-measured stock figure is quoted beside it here.

Three of these rows are the interesting ones. The tail row says an idle worker does not have to be a slow one: a task pushed while others run is picked up promptly. The shared row compares each design under the discipline it actually needs — ours is single-carrier, so a plain reference is correct and wins; the stock pool cannot drop its lock, and the same diagnostic shows why (`253 115 of 800 000` increments survive without it). And the timer row is the one that shows the *async* path is genuinely non-blocking while the blocking path is the hole in §4.

### 3.1 The synchronisation primitives (W6), and the one comparison that is not ahead

`nix develop -c lake exe controls --runtime-sync` prints these on its `syncbench|` line, in one invocation and never asserted. Each is over n = 2 000 operations: the uncontended lock is n lock/unlock pairs run by one computation; the contended row is the same n pairs split across two spawned computations, **each pair holding the permit across a yield** so the two genuinely interleave at the mutex — one finds the permit gone and parks while the other is in its held section — and the row prints `heldAcrossYield=yes|no` beside the contended figure, the observation that the interleaving actually happened: a non-parking `tryLock` inside the yielding chains found the permit already held by the other computation while this one expected to acquire it, and it reads `no`, never omitted, when it did not; the wake row prices one release that wakes 16 parked waiters, per waiter; the semaphore rows are n acquires and n releases, uncontended; the channel pair sends n values into a **capacity-n** channel and drains them with n receives — capacity n for n sends, so the queue reaches its bound only as the last send completes and the send-park path is never exercised — and pairs our per-message figure with the same n messages through `Std.Sync.Channel` **in the same run**, the run computing the ratio itself.

| shape                                                                 | ours                    | the other one | ours is                                                                             | source           |
| --------------------------------------------------------------------- | ----------------------- | ------------- | ----------------------------------------------------------------------------------- | ---------------- |
| lock/unlock, uncontended                                              | 343–667 ns per pair     | —             | ⚪ no baseline                                                                      | `--runtime-sync` |
| lock/unlock, two computations contending (permit held across a yield) | 1 356–2 059 ns per pair | —             | ⚪ no baseline                                                                      | `--runtime-sync` |
| a release waking 16 parked waiters                                    | 628–1 275 ns per waiter | —             | ⚪ no baseline: the design's O(w) wake cost, with no earlier mechanism to divide by | `--runtime-sync` |
| semaphore acquire / release, uncontended                              | 69–135 ns / 67–148 ns   | —             | ⚪ no baseline                                                                      | `--runtime-sync` |

The lock and semaphore rows are first measurements — the primitives did not exist before W6 — so they carry no baseline and are ⚪. `nsLockContended` now reads *above* `nsLockUncontended` (1 356–2 059 ns against 343–667 ns per pair across four runs), the direction the shape predicts: each contended pair holds the permit across a yield, so one computation finds the permit gone and parks whenever the other is inside its held section, and the row prices that park and wake on top of the pair. The construction this replaces — two chains of `lock; unlock` with no yield — ran each chain's whole sequence inside one step, so the two never interleaved and the row priced two sequential chains plus one spawn and await; its reading fell *below* the uncontended row (140–295 ns), which nothing predicted. A direct trace of the corrected shape shows the contention: `A-try` is separated from `A-acq` by the other computation's `B-rel`/`B-try`/`B-acq` records, i.e. A's `lock` found the permit gone and waited — the case an async mutex exists for. The line carries that evidence itself: its `heldAcrossYield` field reads `yes` when the yielding chains' `tryLock` probe finds the permit held — the same observation the trace records — so the row states the interleaving happened instead of inferring it from the shape. The wake row below — not this one — is where the design's O(w) cost is priced. The channel comparison is the one that is not ahead — its row is carried in §4.8, so that this section holds only rows we win and rows that are not comparisons at all — and the residual is the task layer rather than the queue. The queue used to be a `List` appended under the lock — `state.queue ++ [v]`, O(queue length) per send, so O(n²) to fill a capacity-n channel — and it is now a two-list FIFO with an explicit size, O(1) amortised in both directions. The reading this row replaces was **9.4–14.3 µs** per message against **246–304 ns** for the stock channel in those same runs, the mode's own `chanRatioPct` 1–3. After the change the row (§4.8) reads **275–919 ns** ours against **187–531 ns** stock in the same runs, and what is left of the gap is not the queue: as the `chanunit|` decomposition in §4.8 prices, it is a full mutex transaction whose waiter-list sweep is paid on every operation, plus the CPS closure chain the operation is written in, where `Std.Sync.Channel` is a straight promise-based hand-off — not the item-and-context bookkeeping a step carries, which that row prices at **~22 ns** and which is not incurred per message at all. The comparison is same-run — both figures come from one `syncbench|` line, as §1 requires — and the run's own `chanRatioPct` reads 44–76 on the typical run and 33–106 across the whole set, a spread wider than §1's ±30% because the box was shared while these ran (load average ~4 on 8 cores, and the lock rows moved up and down with it). At `LEAN_NUM_THREADS=1` the same rows read **323–904 ns** for ours against **220–540 ns** for the stock channel, the ratio in the same band; the invocation is the one in §6.

### 3.2 The handle registry (W12)

`nix develop -c lake exe controls --runtime-registry` prints three `registry…|` lines beside SC15's records. The **local context has no row**, and this is the honest statement rather than an omitted one: `Async.local` is a read of a field on the immutable `Ctx` a step already holds and `Async.withLocal` is a structure copy, so there is no operation to time and a row over one would be noise; SC15-O1 is the evidence that the local does what it must. The three registry rows are over n = 10 000 handles, and each is ⚪ — there is no earlier mechanism to divide by.

| shape                                                                                                                                                                                                                                                                                                                                                                                                         | readings                                                                                                                                                                                                                        | source               |
| ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | -------------------- |
| `registrybench\|n=10000\|addUs=…\|drainUs=…\|usPerHandle=…` — 10 000 handles registered (`Registry.spawn`/`add`, each spawn a computation that has already finished) and then drained: the add path (one `Std.Mutex` critical section + a **cons**, and the 10 000 spawns that precede it), the drain path (one take + 10 000 awaits whose cells are already resolved), and the per-handle share of the drain | addUs **14 780 / 15 039 / 14 548 µs**; drainUs **1 950 / 1 919 / 1 061 µs**; usPerHandle **195 / 191 / 106** (the mode's `benchDrainUs / n`, from its nanosecond timer, so this reads nanoseconds per handle) across three runs | `--runtime-registry` |
| `registryhand\|n=10000\|us=…` — the same 10 000 handles awaited from a bare `List` by hand (the `serveNJoin` shape): the control that says the registry costs only the lock                                                                                                                                                                                                                                   | **1 359 / 1 529 / 1 001 µs**, same three runs                                                                                                                                                                                   | `--runtime-registry` |
| `registryheld\|k=4\|drainUs=…` — a drain over 4 outstanding handlers released after the drain begins: the drain's cost when it actually waits (scheduling, not a lock)                                                                                                                                                                                                                                        | **112 / 97 / 58 µs**, same three runs                                                                                                                                                                                           | `--runtime-registry` |

At one pool thread — `LEAN_NUM_THREADS=1 nix develop -c lake exe controls --runtime-registry`, the invocation §3.1's precedent uses, since the registry is single-carrier code and the figure must not be read as a scaling claim — the same rows read addUs **13 811 / 15 172 / 13 798 µs**, drainUs **941 / 1 400 / 968 µs**, usPerHandle **94 / 140 / 96**, `registryhand` **863 / 1 235 / 859 µs** and `registryheld` **69 / 36 / 56 µs**.

The dominant figure is `addUs`, and this milestone's change is what the row was there to expose: `Registry.add` appended with `++`, O(queue length) per add in a serving path, so the same 10 000 adds read **553 742 / 560 483 / 545 200 µs** — ~0.55 s, agreeing with the ~532–586 ms this row recorded before the change — against a drain of about **1.0–1.3 ms**. The registry has no specified order — a `JoinSet` promises none, and no clause of SC15 reads it — so the cheapest correct shape is a cons and nothing more: the same 10 000 adds now read **14 548–15 039 µs** (the table above), roughly the 38× that an O(n²) append costs against an O(1) cons, and **the point of the change is that the add side stops growing with the backlog**. What remains in `addUs` is not the registry's alone: the path spawns each handle and then registers it, so it now prices 10 000 spawns plus 10 000 O(1) conses. `drainUs` still prices one take and 10 000 awaits on resolved cells — about a millisecond for 10 000 handles, the "already there" await cost and not a lock. `registryhand` is the same await count over a bare `List`, so the gap between it and `registrybench`'s drain is what the lock and the one take add; `registryheld` is not comparable to either, because its drain genuinely parks and so prices scheduling a woken continuation rather than a lock. None of the three is asserted, and none gates anything (§1). The registry's construction and its unbounded membership are [`decisions.md`](decisions.md) D16 and the module prose.

### 3.3 Selection, racing and priority (W7)

`nix develop -c lake exe controls --runtime-select` prints four `…bench|`/`priorityorder|` lines beside SC16's records. All are over n = 2 000 rounds except `prioritybench` (100 rounds), and each is ⚪ — the operations did not exist before this milestone, so there is no earlier mechanism to divide by. Each is nevertheless a same-run pair with its own `awaitUs` baseline, which is the comparison the workplan names: a selection's and a race's cost against a plain await.

| shape                                                                                                                                                                                                                                                                                                                                        | readings                                                                                                                                                                                                                                                                                                             | source             |
| -------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | -------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | ------------------ |
| `selectbench\|n=2000\|selectUs=…\|awaitUs=…` — 2 000 rounds of `select` over two handles whose cells are already resolved, against 2 000 plain `Async.await`s on a resolved handle, in one run: `select`'s cost against a plain await, including the shared cell's registration loop (which short-circuits in-step here)                     | selectUs **2 286 / 2 476 / 2 714 / 2 722 µs** against awaitUs **1 149 / 1 321 / 1 605 / 1 618 µs** across four runs (≈1.1–1.4 µs per `select`, ≈0.6–0.8 µs per await); at `LEAN_NUM_THREADS=1` selectUs 2 788 µs against awaitUs 1 601 µs                                                                            | `--runtime-select` |
| `racebench\|n=2000\|raceUs=…\|awaitUs=…` — 2 000 rounds of `race` over a resolved winner against a parked loser, each round spawning the loser, awaiting its start and cancelling it, against 2 000 plain awaits on a resolved handle: the race's cost against a plain await, *including the loser's cancellation and the loser's own spawn* | raceUs **113 871 / 127 662 / 128 943 / 137 594 µs** against awaitUs **836 / 1 048 / 1 071 / 1 117 µs** (≈57–69 µs per race round against ≈0.4–0.6 µs per await); at `LEAN_NUM_THREADS=1` raceUs 88 726 µs against awaitUs 873 µs                                                                                     | `--runtime-select` |
| `priorityorder\|k=4\|normalThenHigh=…\|highThenNormal=…\|servedBeforeHigh=…\|servedBeforeNormal=…` — the served label order for a `.normal`-then-`.high` issue and the reverse, and how many of the 4 preloaded ring tasks were served before the fresh task's first step, high vs normal: the order the argument changes                    | `normalThenHigh=high,normal`, `highThenNormal=high,normal`, `servedBeforeHigh=0`, `servedBeforeNormal=4` — identical in every run                                                                                                                                                                                    | `--runtime-select` |
| `prioritybench\|n=100\|k=4\|highUs=…\|normalUs=…` — enqueue-to-first-step for a `.high` and a `.normal` spawn with the ring preloaded with 4 parked tasks (100 rounds each)                                                                                                                                                                  | highUs **19 622 µs** against normalUs **18 964 µs** in one default run; at `LEAN_NUM_THREADS=1` highUs 9 660 µs against normalUs 9 739 µs — the two lanes do not separate outside §1's ±30% drift, the expected reading, since placement decides *which* preloaded task goes first, not how long enqueuing one costs | `--runtime-select` |

**What each row is evidence for, and where a row's halves are not comparable.** `priorityorder` is the ordering evidence: the stable `servedBeforeHigh=0` / `servedBeforeNormal=4` pair the scenario asserts, printed a second time as a measurement, so its meaning does not depend on the machine — this is where the placement is visible. `prioritybench` is deliberately expected to read flat (`highUs ≈ normalUs`, the difference inside §1's ±30% drift): the lanes change *which* handle is served first, not *how many* are served, so throughput is expected to be the same for both. A reader should not look for a benefit in `prioritybench` and should not read the flat pair as the feature not working — the benefit is `priorityorder`'s `servedBefore*` pair, and `prioritybench` is only the statement that choosing a lane does not cost throughput.

`selectbench` prices the shared-cell machinery against a bare await; the gap is the registration loop plus the extra cell the `select` step parks on. **`racebench` is the row whose two halves are not comparable, said plainly rather than left to the arithmetic.** Per round, `raceUs` includes the **loser's spawn** (a whole computation and the scheduling of its first step), an **await of the loser's readiness gate**, and the **race itself** (select plus the loser's cancellation and registration retire); the `awaitUs` baseline spawns nothing and awaits an already-resolved handle. The ~100× gap is therefore mostly the loser's spawn and its lifecycle, **not** the race's decision — so the row is ⚪ and is not evidence that selection is two orders of magnitude more expensive than an await. It is what the command reproduces, and a like-for-like baseline — a row spawning and awaiting the same handles in the race's shape — is deliberately not offered.

No row is asserted, and none gates anything (§1).

### 3.4 The runtime handle, metering and a signal-driven drain (W13)

`nix develop -c lake exe controls --runtime-handle` prints three `…bench|`/`…cost|`/`…drain|` lines beside SC17's records. Each is ⚪ — the handle, the counters and the signal-driven stop did not exist before this milestone, so there is no earlier mechanism to divide by.

| shape                                                                                                                                                                                                                                                                                                                                                              | readings                                                                                                                                                                                                | source             |
| ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------ | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | ------------------ |
| `handlebench\|n=200\|spawnUs=…\|wakeUs=…` — 200 `Handle.spawn`s from a non-carrier thread against a carrier parked, against 200 carrier-side `Runtime.Spawn.spawn`s in the same run: the cross-thread wake against the same-thread enqueue                                                                                                                               | spawnUs **7 / 8 / 9 / 9 / 13 µs**, wakeUs **2 / 2 / 2 / 2 / 3 µs** across several runs (both are the row's own `spawnNs`/`enqNs` divided by `n`, in microseconds)                                       | `--runtime-handle` |
| `metricscost\|n=10000\|rounds=5\|meteredUs=…\|plainUs=…\|meteredMaxUs=…\|plainMaxUs=…` — the same program, item count and executor construction in both arms, one arm `Executor.newMetered`, over 5 rounds in one invocation with the order alternated (M,P,P,M,…), reporting each arm's **minimum** with its band beside it: what the counters cost the item path | minima (µs), metered / plain, over six runs: **61 237 / 57 700**, **49 648 / 32 980**, **71 687 / 53 918**, **62 257 / 36 196**, **71 113 / 51 208**, **66 893 / 36 188**; per-arm maxima **89–142 ms** | `--runtime-handle` |
| `signaldrain\|pollMs=1\|stopToDrainUs=…\|accepted=1\|offered=2` — from the handler's step recording the stop to the serving loop's drain returning, live and printed for the reason SC10's `drainUs` is: the poll interval bounds it                                                                                                                               | stopToDrainUs **317 / 387 / 409 / 537 / 626 / 984 µs** across six runs, with `accepted=1` and `offered=2` in every run                                                                                  | `--runtime-handle` |

**`handlebench` is ⚪ and same-run.** Both figures come from one invocation: the `spawnUs` half is the non-carrier→carrier wake with the carrier parked, the `wakeUs` half is the carrier-side enqueue, and the pair is the cross-thread against the same-thread route. The two are not equal by design — one crosses a thread and takes a lock the other does not — and neither is asserted.

**The row predates the producer's current wake path.** `Handle.spawn` now reaches the shared list through `Runtime.sharedPush`, which also calls `npUvWheelWake` and `Io.wakeCarrierLoops`, so a re-run measures a different path than the figures above: they remain the reading of the route they were taken on, were not taken again for this change, and are ⚪ like the rest of the section.

**`metricscost` has a stated direction, and it is the design's.** Metering *adds* work — two `now` reads and one critical section per item — and removes none, so the expected reading is `meteredUs ≥ plainUs`. Taking the row as a single non-interleaved pair of 53–70 ms totals on a box whose own §4.7 puts run-to-run drift at ±30% produced a 24% reversal at `n = 10000` that the instrument could not attribute, so the row is taken interleaved instead: the same program and item count in both arms, the order alternated, and each arm's minimum reported with its band beside it. At the minima `meteredUs ≥ plainUs` in **every** run, which is the design's direction and the reason the earlier single-pair reading was withdrawn; but each delta (≈3.5–31 ms over a 33–72 ms baseline) lies inside the per-arm band (max − min ≈ 50–110 ms), so the row claims the **sign** and no magnitude, exactly as §1 requires. A reversal surviving the interleaved minima would have been a fixture defect — the arms differing in work — and it did not survive.

**`signaldrain`'s band is part of the reading.** 317 µs to 984 µs for the same event on the same box, because the serving loop polls at 1 ms and the stop is noticed on whichever poll follows it; so the figure is a poll-interval bound and not a latency claim, and the row says so rather than quoting one number.

**There is deliberately no row for the harness clock.** A virtual instant is not a duration: the harness clock's claim is SC17-O3's assertion (an elapsed reading equal to a stated instant), which is a property, not a measurement, and `--runtime-handle` prints no timing for it. The busiest of the three rows is `metricscost`, whose arm difference the band nearly swallows — which is the honest statement of what this instrument can resolve here.

### 3.5 P carriers: the batch shape, the chain, and a driven steal (W8)

Three rows `--runtime-carriers` prints, beside the SC18 records, all **printed and never asserted** (§1: a timing assertion is a flake with a schedule).

```
parbatch|p=1|n=500|leaninUs=9168|nativeUs=16957|ratio=54|nativeThreads=8|cores=8
parbatch|p=2|n=500|leaninUs=6305|nativeUs=17372|ratio=36|nativeThreads=8|cores=8
parbatch|p=4|n=500|leaninUs=5277|nativeUs=18014|ratio=29|nativeThreads=8|cores=8
parbatch|p=8|n=500|leaninUs=4942|nativeUs=18335|ratio=26|nativeThreads=8|cores=8
parbatchcond|pMin=1|pMax=8|ratioMin=54|ratioMax=26|margin=half|met=yes|...
chain|construction=Async.spawn/await, per-link tid record|links=2000|leaninNs=703|nativeNs=6966|ratio=9.90|chainCarriers=1
chain|construction=Async.spawn/await, no per-link instrumentation (recorded shape)|links=2000|leaninNs=832|nativeNs=6966|ratio=8.37|chainCarriers=n/a
stealbench|n=765|stealNs=307|localTakeNs=320|victimsScanned=2
carriers|carriers=4|p=4|...|distinctCarriers=4|carrierCount1=1|chainCarriers=1|parkedBefore=4|...|remaining=0
```

`--runtime-carriers --workers 4`, one invocation on an eight-core box at load average 2.2; the native calibration from the same tree in the same window is `ops: native Task spawn+join 6100 ns`. The `--workers 8` invocation runs the same rows (`parbatchcond|met=yes`, ratios 50 → 24; chain recorded shape 7.77×, `chainCarriers = 1`; `carriers=8`).

**The batch shape, and its condition.** `parbatch|` is a CPU-shaped batch (a fixed arithmetic loop, its result printed as a checksum so neither arm can be elided) swept over `p = 1, 2, 4, 8`, each arm beside the native pool's own figure taken in the same invocation. The claim is the **endpoints**: `ratio(p_max)` against `ratio(1)`, margin a halving, and the interior arms are reported and expressly *not* asserted between their neighbours (four points at §1's ±30% cannot resolve a monotone path). Here `ratio` falls 66 → 31, a fall of more than half, so `parbatchcond|met=yes`. **A regression** is `ratio(p_max) ≥ ratio(1)`, a shrink the printed bands swallow, or a reversal that does not survive the interleaved minima at a raised `n`. Scope: our arms are capped at `min(8, cores)` and the native pool's width is a fixed configuration printed on the row, so a `ratio` reads ours-at-`p` against a fixed native pool, not a same-width scaling.

**The chain, and its condition.** `chain|` is a dependent chain of `Async.spawn`/`await` links, ours beside a native `Task` chain in the same invocation; the ratio is a multiplier (`nativePerLinkNs / leaninPerLinkNs`) and the row names the construction. **Only the un-instrumented arm is the recorded shape** (a spawn+await per link); the instrumented arm's per-link tid record is quadratic and is printed to show it. On the recorded shape ours reads **1307 ns** per link (within the band recorded around 924–1394 ns) against native **10806 ns**, a **ratio of 8.26×**, with `chainCarriers = 1`. **A regression** is `leaninPerLinkNs` rising into the native row's band, or a `ratioX` below the base revision's own same-session ratio (per step 3b, ≈4.3× on the reading that settled it — the doc's 5.3× and the workplan's historical 7.6× are the same shape at other revisions and are stamped as history, not used as constants).

**The constructions, named, because the route rebinding changed what `chainCarriers` is a claim about.** Before it (D19) a link's continuation closed over the *awaiting* step's route, so a chain whose link was flushed to the inject by the LIFO allowance still returned to the carrier that *created* it: `chainCarriers = 1` was that captured-route artifact, not a property of the chain. After it (D22) a link is pushed on the route of the worker that *resolves* it, so a chain follows the worker that fires each link and `chainCarriers > 1` is legitimate rather than a regression — the allowance's own flush (measured on this row's chain as roughly one flush per two links, D21) can hand a link to another carrier, and the chain follows it. **`chainCarriers` is therefore a consequence of the scheduler's choice and not a criterion**: the row states the count it read, and which construction it read it on. W8's LIFO milestone criterion 2 (`chainCarriers = 1` on *that* milestone's arm) is re-read as the pre-rebinding construction's identity (`w8-lifo-bound/PLAN.md`), and nothing here re-baselines it.

```
session: 8 cores, kernel 6.17.0-1032-oem, load average 2.0–3.3, both trees interleaved in one command
chain|construction=Async.spawn/await, per-link tid record|links=2000|leaninNs=819|nativeNs=8165|ratio=9.96|chainCarriers=1
chain|construction=Async.spawn/await, no per-link instrumentation (recorded shape)|links=2000|leaninNs=810|nativeNs=8165|ratio=10.08|chainCarriers=n/a
carriers|carriers=4|p=4|…|distinctCarriers=4|carrierCount1=1|chainCarriers=1|parkedBefore=4|…|remaining=0
```

**The two readings are one construction, one session.** The rows just given were taken in one W18 session, so they are comparable to each other and to the band above (ours 810–819 ns per link against the recorded 1307 and the 924–1394 band; ratio 9.96–10.08 against 8.26). The count is a reading rather than a control: the arm starts its `p` carriers, so a crossing is *possible* there, and a run that reads 1 records the scheduler's choice, not a requirement — which is why W18's contract had to stop asserting it.

**The other construction, priced by its own record and not by this row.** The chain the rebinding makes visible — one link delivered through the shared route whose continuation is deferred onto a *parked* carrier's own queue — is `SC22`'s completion arm (`tests/executor-contract.sh SC22`), whose record reads `crossed = 1` with every link run once, `waiterParked = 1` and `heldAfterStop = 0`; it is not comparable to the row above (its links are not a spawn/await chain running on one carrier), so it is quoted as a behaviour and never as a multiplier.

**The driven steal.** `stealbench|` prices one driven steal against a local take, and **the pair is not like-for-like and the row says so**: `stealNs` (466) is the driven steal alone while `localTakeNs` (486) is the whole take path including its steal attempt and the inject check. ⚪ no baseline exists, so the row has no regression definition.

**The take path, measured, and its one recorded regression.** The `--runtime-ops` round trip is the *localising* instrument step 3b/c used, not the `chain|` row, and it is the one row in this milestone that does **not** meet its criterion. Taken interleaved against the base revision in the same session (base = the committed tree, a scratch export; balanced AB/BA, minima per §1):

```
native Task spawn+join   base ~5956–7205 ns   current ~5721–6534 ns
spawn+await round trip   base  1540–1685 ns    current 2210–2252 ns
same-session ratioX      base  ~3.9–4.3×        current ~2.6–2.9×
```

So the take path does not return to the base's same-session ratio. What it *was*: the take's spent-allowance arm (flush the LIFO slot to the shared list, then fetch it back) ran on **every** take after three, because nothing refreshed the allowance — the LIFO slot is otherwise dead for the rest of the run, which is also why the chain-shaped rows moved. Two repairs landed. The first had the allowance refresh **inside the take's own transaction** (so the spent-allowance arm runs once per allowance rather than on every take, and the extra fetch is paid once per allowance) — **and it was taken back, because it made the allowance per-chain**: the slot was served for as long as its owner kept refilling it, which starved ring-resident work behind a spawn chain. The bound is now per-tick again, with `lifoPolls` counting *consecutive* slot polls and refreshed by any decision that is not a slot serve, folded into `Pool.takeReport` so both take spellings read one transaction. The three arms, re-measured interleaved against the plan's own definitions with the take path's refresh removed as arm C and the base as arm B (the earlier session's log is not on disk; these are the review pass's independent run, same session, minima per §1):

```
arm A (fixed)              2346 ns                       435 ns
arm B (base, f5e6c9d)      1851 ns                       333 ns
arm C (refresh removed)    2510 ns                       705 ns
```

**A beats C on both** (−6.5% round trip, −38% spawn+take), which is criterion 1's direction and its instrument; **A is above B on both** (+27%, +31%), which is the bound's price and criterion 4's finding. The chain row's A-vs-C half is **unmeasured**: that pair first read at mismatched carrier counts (arm C at four, arm A at one), and the re-measurement labelled its "C" arm with a tree byte-identical to the base, so no figure is claimed for it — the row is recorded as measured against B, not C, and it carries no criterion.

The historical note that follows — the W8-era repairs and their figures — stands as that milestone's record. What changed after it: the refresh **inside the take's own transaction** was taken back, because it made the allowance per-chain and starved ring-resident work behind a spawn chain. The bound is per-tick again, with `lifoPolls` counting consecutive slot polls and any non-slot decision refreshing it, folded into `Pool.takeReport`; the take row's own figures below are from the W8 window and are **not** re-taken here. What that change did to the two condition-2 instruments is in the table above: `--runtime-ops` puts the fixed build below the pre-repair shape (criterion 1's direction), and the `chain|` half is **unmeasured** — no figure is claimed for it. So the sentence below about the second condition not being met by the `--runtime-ops` instrument describes the pre-repair state, not this one; the honest current statement is criterion 3's recorded miss on the chain ratio **(A 8.07–8.52 against B's same-session 9.00–11.26)** with its attribution — the fixed build flushes 1001 times over the chain run against B's 1 and the pre-repair shape's 3997, one flush per two links — its native-pool advantage intact and three levers named for the user rather than pulled.

What remains from it: the hot take and push paths are `@[inline]` (the body's cost is one pool transaction, and a call boundary there cost as much as the transaction outright — measured: the same body inlined is ~380 ns against ~760 ns called). Those repairs moved the take row from 555 ns to **92 ns** and `spawn+take` (steady) from 1407–1683 ns to **442 ns** — at or below the base's 488 ns — and the round trip from ~3524 to **2205 ns** (native 6100 ns, `ratioX` ≈ 2.77 in that window). **The enqueue-side gain W8 gave back is now recovered, and measured rather than assumed.** W8's record priced the per-worker wake flag at `Executor.spawn` **466 ns against 372–389 ns with the bit removed**. W18 removes the flag (the third off-owner local push it covered no longer exists), so the row is re-taken **interleaved against the base revision in one session** — base = the committed tree at `01dcb3b`, a `git archive` export beside the working tree, balanced AB/BA, **four runs an arm, minima per §1** — at 8 cores, kernel 6.17.0-1032-oem, load average 2.6–3.3 through the session:

```
Executor.spawn      base (bit standing)  335 331 359 385     min 331 ns
                    fixed (bit gone)     295 287 289 296     min 287 ns
spawn+await round   base                1906 2412 2047 2411  min 1906 ns
                    fixed               1850 2169 2224 1905  min 1850 ns
native spawn+join   base 5312–6638 ns    fixed 5317–7989 ns  (calibration, same session)
```

So the bit's price is **44 ns** in this session, in the direction W8 stated; the fixed tree's absolute 287–296 ns is at or below the stated bit-free band (372–389 ns), which is a *different session's* level — §1 forbids pairing across sessions — so the recovery is claimed from the interleaved pair rather than from that band. The round trip is **not regressed** by the delivery change: the deferred continuation now builds a `Join.Waiter` and an `Item.ofDeferred` and re-binds a context at fire time, and the row still reads at or below the base's own same-session minimum. The paragraph above is W8's record of the tree *before* this milestone and is left as history; these rows are W18's on the same instrument. **The residual is the split's own per-operation overhead** — the per-worker cell and its placeholder on every transaction, the `TakeReport`-shaped decisions the records need, and the `Sendable` marker on every crossing — and it is recorded here rather than absorbed: the second measurement condition's criterion is the base's same-session ratio, and it is **not met** by the `--runtime-ops` instrument. Per the plan's own rule, a take whose cost is inherent to where the decision now sits rather than a mistake in it is a finding for the plan's owner and the user, not a re-baselining — and this is that finding. The `chain|` row above, which is the plan's §6 condition-2 measurement, reads green; the two instruments disagree because they price different constructions (a 2000-link chain pushed off-carrier against a 20000-link round trip driven on the calling thread), and both readings are recorded rather than one chosen.

### 3.6 Owning the HTTP/1.1 parser: 10× on the parse, invisible at one connection

`Std.Http.Protocol.H1`'s parser is a `Parsec` combinator parser: it converts every token it scans back into a `ByteArray` and then a `String`, tries the method against ~40 `attempt`-wrapped alternatives, and re-allocates a `"\r\n".toUTF8` literal on every line. `LeanIn.Http.H1` replaces it. The method is dispatched on its first byte; the request target and every header name/value stay a `Slice` — a pair of indices **into the read buffer that was already allocated** — so the head parse copies nothing per token, and only the response is built.

The parse, isolated and driven in-memory for the same request by `h1bench` (compiled exe, no sockets, no timers; `stdOnce`/`ourOnce` in `H1Bench.lean`), and the same under `callgrind`:

| arm                    | instructions/parse | ns/parse      |
| ---------------------- | ------------------ | ------------- |
| `Std.Http.Protocol.H1` | 70 837             | 6 679 / 6 712 |
| `LeanIn.Http.H1`       | **9 040**          | **633 / 613** |

**7.8× fewer instructions, 10.8× faster** on the parse itself. `callgrind` puts Std's `scanWhileUpTo` at only 4.3 %, but the parse's real cost is the memory-management column it drives — `lean_dec_ref_cold` 13.2 %, `mi_free` 9.7 %, `lean_alloc_small_object_core` 6.3 % — the allocations the token-to-`String` round trip makes.

**The server cannot see that at one connection.** The removed server's `static` `quiet` mode, driven by the removed keep-alive loader (`bench/load.mjs`), same box and session, with the per-connection request cap raised on both arms so neither closes mid-run:

| arm                    | C=1 rps         | C=1 p50    | C=4 rps             | C=4 p50        |
| ---------------------- | --------------- | ---------- | ------------------- | -------------- |
| `Std.Http.Protocol.H1` | 31 182 / 29 106 | 27 / 31 µs | 28 893 / 30 016     | 132 / 131 µs   |
| `LeanIn.Http.H1`       | 26 704 / 27 815 | 29 / 30 µs | **45 004 / 53 172** | **81 / 67 µs** |

At C=1 the two are a wash, and that is the reading the runtime's own finding predicts rather than a surprise: §4.7 already established that a keep-alive request at one connection is **orchestration, not work**, so a parse seven times cheaper is seven times cheaper on the slice of the path the handoffs dominate, and it lands inside §4.7's ±30 % run-to-run band. At C=4 the parse's share is large enough to resolve: **1.6× the throughput and 1.7× lower p50**. The parse row is the claim; the C=4 row is what the server instrument can see of it; the C=1 row is recorded as a wash, not claimed as a win.

The behaviour was gated, not measured: `tests/executor-contract.sh SC20` drove the connection through `LeanIn.Http.Server.serveConn` and compared the wire bytes against a `Std.Http.Protocol.H1.Machine` driven in memory as an independent oracle — one connection serving two exchanges, a handler failure answered as `500 Connection: close`, and a stalled peer — so the bytes were checked against the protocol it replaced, not only against a pinned literal. Both the parser and that scenario were removed with the HTTP layer in 0.11.0, so the comparison has no successor in this tree.

Method, and why it is not reproducible: the ns/parse rows came from `h1bench`, a compiled in-memory driver of the two parsers (`stdOnce`/`ourOnce`, no sockets, no timers), and the instruction split from a `callgrind` run over that binary at 4 000 parses, read with `--inclusive=yes`. The server rows came from the removed server's `static` `quiet` mode, driven by the keep-alive loader for 5 s per level. `h1bench`, the server, the loader and the `LeanIn.Http.H1` parser were all removed with the HTTP layer in 0.11.0, so neither form can be run from this tree.

### 3.7 The M4 machine effects on the echo loop, and the per-request cost of a spawn and a deadline race (M4)

Measured on `285fa21` (the binary built at `b3a627f`; the two commits differ only in docs), 2026-12-16, host `guanyin` (32 cores, kernel 6.18.67), Node v24.22.3. The echo row runs through the standing external benchmark's own instrument (`bench/run.sh`, §10 — landed on the collector branch with #187; this record re-ran that script against this tree's `defuncEcho`, its command `nix develop -c bash bench/run.sh`, C=8 × 10 000 rounds of a 1024-byte payload, byte-exact), satisfying the coordination rule that rows measure through B1's instrument where the shapes match — and the compiled `async`/CPS `cps`/interpreted `vm` echo shapes match it exactly. The per-request rows use a paired-session instrument instead (a scratch caller compiled per the SC28/SC23 embedded-caller idiom, driven by the same bench client, one invocation, modes interleaved per cycle): neither shape exists as a serving mode, and the isolation the workplan asks for is per-request, not per-connection.

| row | measured on | sessions (leanin rps) | ratio (same invocation) | host load | reading |
| --- | ----------- | --------------------- | ----------------------- | --------- | ------- |
| echo `async` | `285fa21` | 123 481.7 / 129 492.2 vs node 137 349.3 / 140 470.4 | 1.112 / 1.085 | 2.7–5.9 | ⚪ the first reading sits above the anchor's quoted band (1.062–1.071 at load 0.85–1.20) and the second inside it — both inside the ±30% drift rule at this host's higher load, so not attributed; the M4 additions cost nothing measurable on the echo loop |
| echo `cps` | `285fa21` | 69 642.8 / 73 641.0 vs node 142 653.3 / 142 839.5 | 2.048 / 1.940 | 2.7–5.9 | ⚪ at/inside the anchor (2.079–2.089) — the standing ~2× CPS gap, unchanged |
| echo `vm` | `285fa21` | 133 499.5 / 127 610.5 vs node 146 293.4 / 149 845.7 | 1.096 / 1.174 | 2.7–5.9 | ⚪ the first reading is at the anchor's band edge (0.990–1.104; its own sign flips across invocations) and the second above it — both inside the ±30% drift rule, so not attributed |
| per-request spawn isolation | `285fa21` | sa 97 950.8 / 103 522.6, call 104 821.3 / 118 387.6, spawn+cell-join 87 782.3 / 95 749.0 (C=8 × 20 000 rounds, two cycles, modes interleaved) | spawn-await over the call 1.070 / 1.144; cell-join over the call 1.194 / 1.237 | 2.2–3.4 | ⚪ direction consistent in both cycles (call, then spawn-await, then cell-join); magnitudes inside the ±30% band — the instrument bounds the per-request spawn-await cost at ≲14% and the cell-join's extra park at ≲24%, and attributes neither |
| deadline race | `285fa21` | bounded 83 552.0 / 85 653.9 / 66 530.6, unbounded 116 772.3 / 117 081.6 / 95 006.5 (three cycles, interleaved) | 0.7156 / 0.7315 / 0.7003 | 2.2–3.5 | 🔴 the race costs ≈27–30% per request at one race per request, consistent in all three same-invocation pairs; the attributable work is one cell allocation, one wheel push with its exactly-once retirement, two executor-delivered resolutions, and one cell park/unpark around the child call |

Same-session compiled-vs-CPS-vs-interpreted on this revision: 129 492.2 against 73 641.0 and 127 610.5 — compiled and interpreted within noise of each other, compiled ≈ 1.76× the CPS echo, inside the invocation that printed all three.

The host was busier than the anchor's recording window (load 2.7–5.9 against the anchor's 0.85–1.20) and the readings still land in the anchor's ranges; the echo-loop row is the one the M4 claim lives on, and it moved inside the band only. These rows measure the effect forms SC28–SC31 pin; they say nothing about shapes the instrument does not serve, and the scratch callers behind the per-request rows are not part of the tree — the command that reproduces the echo row is §10's.

**Decision: keep.** The echo row re-established through B1's instrument on the M4 revision supports "no measurable echo-loop cost" and nothing stronger; the per-request rows are the isolation the workplan's M4 note said the connection figures could not give.

## 4. 🔴 Where we are worse

Stated before anything above it, because it is the honest part of this document. The section holds one **external comparison that we lose** — a message through our bounded channel against `Std.Sync.Channel`, our **275–919 ns** against its **187–531 ns** in the same run (§4.8) — and one **external comparison at parity** — blocking work against the stock pool, which W4's blocking pool moved from 🔴 4.0× worse to a tie and which is marked ⚪ because a pair that ties attributes nothing either way (§4.1). It also holds the **internal cost decompositions**, all ⚪: the burst submit and burst spawn (§4.3), the submit burst against our own steady state (§4.4) and the ring push with the array shared (§4.5) each set this runtime against a narrower arm of itself, and the structural rows (§4.2, §4.6) and the instrument row (§4.7) are facts about this runtime and these instruments, or pairs of our own numbers, rather than comparisons at all. Which rows have another implementation as their baseline and which are against ourselves is readable from the marker and from each row's own stated reason.

Of the 47 rows in §§2–4, **12 compare us against another implementation and carry a verdict — 11 🟢 and 1 🔴 — and 35 are ⚪**. Thirteen rows in all have another implementation as their baseline: those 12, plus the §4.1 parity pair, which is external and ⚪ at once because a tie attributes nothing. The other 34 ⚪ rows are internal: decompositions of our own cost, same-run pairs against ourselves, and facts about the instruments. (The printed rows in §3.5 and §5 are outside this count.) Each multiplier is same-run, like every other in this document, and the subsections below explain the mechanism rather than repeat the arithmetic.

| row, and where it comes from                                            | ours                                               | baseline                                     | leanin is                                                                                                                                                                                                      | source               |
| ----------------------------------------------------------------------- | -------------------------------------------------- | -------------------------------------------- | -------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | -------------------- |
| blocking work, on a carrier or through the pool (§4.1)                  | 25 767 µs through the pool                         | stock pool 25 146 µs                         | ⚪ **an external comparison at parity**: W4's blocking pool moved it from 🔴 4.0× worse, and a tie attributes nothing either way; a blocking call that does not take the pool still stops everything           | `--runtime-bench`    |
| core parallelism (§4.2)                                                 | 4 distinct carriers at `p=4`, `distinctCarriers=4` | —                                            | ⚪ **not a comparison**: a fact about our own runtime with no baseline to divide by; the structural row is superseded by W8's carriers, whose `parbatch` sweep is §3.5                                         | `--runtime-carriers` |
| a burst submit into an undrained pool (§4.3)                            | 586–881 ns                                         | 53–77 ns of lock, state copy and enqueue     | ⚪ **not a comparison**: the baseline is our own step's transaction plumbing — the same runtime without the pool — so the ~11× decomposes our own cost rather than measuring us against another implementation | `--runtime-unit`     |
| a burst spawn into an undrained pool (§4.3)                             | 440–792 ns                                         | the same 53–77 ns                            | ⚪ **not a comparison**, for the same reason: our own plumbing figure again, so the ~10× is a decomposition of our own cost                                                                                    | `--runtime-unit`     |
| the submit burst against steady state (§4.4)                            | 850–894 ns, one transaction                        | 485–502 ns, which is two                     | ⚪ **not a comparison**: the baseline is our own steady-state spawn-and-take — one of our transactions set against two of ours — so the ~1.7–1.8× is a decomposition and not a defeat                          | `--runtime-ops`      |
| a ring push whose array is shared (§4.5)                                | 191–464 ns                                         | 10–16 ns, the same push uniquely held        | ⚪ **not a comparison**: the baseline is the same operation under a different ownership discipline — our own ring with the array uniquely held — so the ~20× prices the copy between two arms of our own ring  | `--runtime-unit`     |
| carriers added to a serial client (§4.6)                                | 1 worker: 10 795 µs                                | 4 workers: 7 988 µs                          | ⚪ **not a comparison**: that client is serial by construction, so the pair is internal; the parallel row is the `parbatch` sweep in §3.5                                                                      | `--runtime-async`    |
| what the instruments can resolve (§4.7)                                 | ±30% run-to-run                                    | —                                            | ⚪ **not a comparison**: a limit of the measurement, not of the runtime                                                                                                                                        | all of the above     |
| a message through our bounded channel against `Std.Sync.Channel` (§4.8) | **275–919 ns**                                     | `Std.Sync.Channel`, same run: **187–531 ns** | 🔴 **~1.3–2.3× worse**: the one external comparison this document loses, same-run as §1 requires; the residual is the per-operation step machinery, not the queue                                              | `--runtime-sync`     |

### 4.1 Blocking work stops everything, unless it takes the pool

```
4 x 25ms sleeps      : stock 25146us / leanin 25767us
64 spawned tasks     : 1 distinct threads
```

Four tasks that sleep with `IO.sleep` take **25.8 ms** on our runtime against **25.1 ms** on the stock pool — parity, both ≈25 ms, where before W4 the row read 100 ms here because the four sleeps serialised on the one carrier. The sentence this subsection used to carry — "the row should become ~25 ms once blocking work can leave the carrier" — is now the record of what happened: W4's blocking pool is the change, and `--runtime-bench`'s shape 2 routes each sleep through `Runtime.spawnBlocking`, so the four overlap off the carrier exactly as they do on the stock pool's eight workers. The ~2.5% by which the pool-backed reading sits above the stock row is inside §1's ±30% drift and is not attributed. What is *not* fixed is a blocking call that does not take the pool route: a leaf that blocks on the carrier still stops everything, which is the residual this subsection keeps — the pool is a route blocking work must take, not a change to the carrier. The `64 spawned tasks : 1 distinct threads` line stays, as the vacuity control for "one carrier"; the pool's own cost is the blocking-pool row in §3, and its effect on the queued workload is the `blockqueue` lines in §5.

### 4.2 One carrier, so no core parallelism

`64 spawned tasks : 1 distinct threads` was structural until W8 and is now superseded: `Runtime.runCarriers` starts `p` dedicated carriers and the parallel arm's work runs on them — SC18-O1's control reads `distinctCarriers = 1` at `P = 1` and `≥ 2` at `P = 4`, with every ran tid in the started carriers' set. The row's old form (`--runtime-bench`'s one-carrier client) still reads one thread, because that client drives `Runtime.run`; the multi-carrier reading is `--runtime-carriers` and is in §3.5.

### 4.3 A burst into an undrained pool no longer grows with the backlog

```
unit: transaction plumbing 61ns | + Pool.submit 695ns | + Pool.spawn 664ns
```

One line from one of nine invocations (`nix develop -c lake exe controls --runtime-unit`, already the best of two inside each). Across them, on this eight-core box at load average 3.05–4.00 — a shared box; the same tree in the same window reads `ops: native Task spawn+join 9 602–15 512 ns` — the plumbing row reads **53–77 ns**, `Pool.submit` **586–881 ns** and `Pool.spawn` **440–792 ns**. The plumbing figure is the lock, the state copy and the scheduler record: the whole of a transaction that does not touch the pool. Each pool operation adds one ring placement to it, and the harness loops 20 000 of them through a 256-slot ring with nothing taking, so the ring is saturated and the overflow arm runs about once per 128 placements. That arm sheds the newer half by *moving the live count* — `Ring.keepFirst`, nothing copied — and **returns** the evicted half to the caller. There is no `inject` field here to append it to: the pool is inject-free ("the shared queue is the executor's cell, not a worker's"), so the append a burst would walk is not in this structure at all. It is the caller's work, in `Executor.pushItems`, into the shared cell's `Deque`, whose `push` writes at the back of the live range and rebuilds only when the store is exhausted — **amortised O(1)** where the pool's own `List` append was O(length). (This harness takes the pool half of each placement, so it prices the pool's own work; the shared deque's push is what §4.4's `--runtime-ops` burst and the `--runtime-carriers` rows reach.) (**Corrected:** that "amortised O(1)" held only for a uniquely owned store, which the shared cell's never was; see §4.9.) `Pool.spawn`'s row is where the old cost showed: it read **2 730 ns** against `Pool.submit`'s 830 ns when the overflow appended a growing list, and reads **440–792 ns** now that it only returns the overflow; `Pool.submit`, whose overflow the old shape reached on the same saturation, moved less, to **586–881 ns**. Both are burst rows, and the burst rows are what happens when nothing takes. The figure both divide by — the plumbing row — is our own step's transaction without the pool, so the ~11× and ~10× decompose our own cost and the rows are ⚪, not a comparison with another implementation.

### 4.4 The same, seen from one operation

`Executor.submit` sits in the table against `spawn+take (steady)`, and the comparison is deliberately harsh: one transaction against two — but it is a comparison inside our own runtime, which is why the row is ⚪ and its ratio decomposes our cost rather than measuring us against another implementation. `Executor.spawn` (**496–517 ns** in this window) does not show the effect, because it writes the LIFO slot and only occasionally reaches the ring. Re-taken with `--runtime-ops` in the window §4.3 names (load average 3.5–4.0), the burst submit reads **850–894 ns** against the steady spawn-and-take's **485–502 ns**, so the one transaction still costs **~1.7–1.8×** the two it is set against — the recorded pair, 951 ns against 339 ns, was the same shape at 2.8× in an earlier window. The burst's own cost is the ring placement on a saturated ring (the shared-array copy §4.5 prices), not the transaction.

### 4.5 A ring mutation still copies its slots when the array is shared

```
unit: Ring.push unique array 15ns | array shared with a live ring 422ns
```

The copy is 2 KB, and it happens whenever the array is referenced twice. `Executor` now releases the cell's hold before it modifies the pool, which is where that sharing came from, and the take path asks the scheduler before it reads the pool — but the row stays in the harness because the effect is easy to reintroduce. Re-taken across the §4.3 window (load average 3.05–4.00, and 15 further runs at 3.3), the pair reads **10–16 ns** uniquely held against **191–464 ns** shared, roughly 20× either way; the recorded 6 ns / 121 ns is an earlier window that I did not reproduce here, and the ratio is what the row exists for. Both arms are our own ring — the same push with the array uniquely held — so the pair is ⚪ and prices a copy inside our own structure, not a comparison with another implementation.

**Corrected:** "`Executor` now releases the cell's hold" removed one source of the sharing, not the copy. See §4.9: a cell another thread has reached copies on every write regardless, and the row's unique arm is not the state a running carrier's pool is in.

### 4.6 Added carriers no longer read as "no scaling"

The old row — 1 worker 10 795 µs against 4 workers 7 988 µs, "1.35×, then flat" — was the serial client's in-order `await` loop, which cannot scale however many carriers run, and this document used to say so and then say there was no second measurement. W8 supplies it: `--runtime-carriers`' `parbatch|` row is a CPU-shaped batch swept over `p = 1, 2, 4, 8` beside the native pool **in the same invocation**, and its condition is the endpoints (`ratio(p_max)` against `ratio(1)`) rather than the interior. That row, its regression definition and its reading are in §3.5.

### 4.7 Measurement itself is a limitation

Not a claim about the runtime, but about the instruments, and it limits what can be claimed at all. There **is** a paused clock and a deterministic driver — W13 delivered the harness clock (`--runtime-handle`'s `clock|` rows) — so the old sentence saying there was none is corrected here; what remains is that there is no ThreadSanitizer in the runtime. Combined with the ±30% drift in §1, small effects cannot be resolved today: the reorder in `Executor`'s take path was worth 2–8%, which is inside the noise of a single run and needed five interleaved pairs to see.

### 4.8 The one external comparison we lose: a message through our bounded channel

Against `Std.Sync.Channel`, in the same run: **275–919 ns** ours against **187–531 ns** stock per message, the run's own `chanRatioPct` reading 44–76 on the typical run and 33–106 across the whole set — a spread wider than §1's ±30%, because the box was shared while these ran. Both figures come from one `syncbench|` line, as §1 requires of a comparison: n sends into a capacity-n channel drained by n receives, ours beside the same n messages through the stock channel, with the ratio computed inside the run; at `LEAN_NUM_THREADS=1` the same rows read **323–904 ns** ours against **220–540 ns** stock. This is the row that makes the section title true — a comparison with another implementation, and one we lose.

What remains of the gap was previously written as the **per-operation step machinery** — "every send and receive is a step carrying its item and its context bookkeeping and taking a full mutex transaction". The decomposition `--runtime-chan` prints in the same construction (`chanunit|`, n = 2 000, measured on `1962845` in the same run as the pair above, on this box at load average 3.95–4.35) prices that sentence and does not support it. The step construction is nearly free: `nsStep` — `Item.ofAction` plus the stamp that fills its token — reads **19–25 ns** and `nsCtx` — the `Ctx`'s two `BaseIO` closure fields — **1–2 ns**, and both are per *construction*, not per message: the served run builds a single root `Item.ofIndexed` and one `Ctx` for the whole `2n`-operation program, so neither costs anything in this row. The park path is not taken either — the capacity-n channel never fills, as §3.1 records — so the waiter's `Join` is never built (`nsJoinPark`, `Join.new` plus `Join.onReady`, **134–224 ns per registration**, contributing zero here).

The served message instead decomposes as **574–735 ns** (`nsWhole`, the row's own figure) against the stock channel's **460–589 ns** in the same run — the 1.06–1.35× (`chanRatioPct` 74–94 there) inside the recorded band. Of that whole, in nanoseconds per message:

- **108–150 ns** is the half that remains measurable through the public operations — the enqueue or dequeue and the wake (`nsEnqueue`), a full capacity-1 channel's `trySend`, which runs the served branch's `else`, against a roomy channel's `trySend`/`tryRecv`, which run the `then` and add it;
- *withdrawn*, measured on `1962845` and superseded by the opaque public `Channel` change: **78–92 ns** is the mutual exclusion itself — two bare `Std.Mutex.atomically` transactions (`nsBareTx`), consistent with `--runtime-unit`'s plumbing row (61–68 ns) and `--runtime-ops`' mutex section (29–49 ns); **200–256 ns** is the served transaction's own state work (`nsServedTx` minus `nsBareTx`), split — by a full capacity-1 channel's `trySend`, which runs the served branch's `else`, against a roomy channel's `trySend`/`tryRecv` — into the `live`/`prune` walk plus the room check, **92–110 ns** (`nsPruneWalk`), and the enqueue or dequeue and the wake; `nsOpBare`, `nsOpPrune` and `nsPruneEnqueue` are the other readings of that baseline. All of these rest on a bare `Std.Mutex.atomically` over the channel's own state, which a public caller can no longer reach; they are recorded here as history only and are no longer printed. On this path the two halves were comparable, and neither was a few nanoseconds: the enqueue is a cons but each send also copies the `ChanState` record twice, and the `sweep` that decides whether a walk is due is paid over two *empty* lists even when it walks nothing — which is why this figure was largely fixed cost rather than a walk's cost, and why amortizing the walk (see below) left the served row within noise;
- **~120–180 ns** is the CPS closure chain the operation is written in (`nsLoopAsync`, the same program with `pure ()` in place of every send and receive), with the served operation's own closure and its call into `sendStep`/`recvStep` in the residual between `nsChanWork` and `nsServedTx`.

So the served row's cost is a full mutex transaction whose waiter-list sweep is paid on every operation, plus the CPS closure chain the operation is written in — not item-and-context bookkeeping, which is zero here. It is not the queue: the queue was a `List` appended under the lock (`state.queue ++ [v]`, O(queue length) per send, so O(n²) to fill a capacity-n channel) and is now a two-list FIFO with an explicit size, O(1) amortised in both directions, which took the row from the **9.4–14.3 µs** ours against **246–304 ns** stock it replaced to the figures above. The construction, field by field, is §3.1.

**The `live` walk was the park path's quadratic, and it is now amortized.** Parking n waiters cost more than linearly per waiter, and the cause was not the list append an earlier commit replaced but `live`, which filters the whole waiter list with a per-element `token.isSet` read. That walk is what makes a cancelled waiter discoverable — a parked waiter holds no `Hooks` registration to retire, so it is found only when the primitive next touches its list — and it sat on the park path **twice per parked operation**: `acquireStep` walked in the readiness check and again in the parked branch, and `Channel.prune` walks both the sender and the receiver list, so the channel's park paid four walks. Pruning is garbage collection over list *length* and not a correctness requirement: a cancelled waiter left in place is stamped by `ctx.resume`, skipped by `Item.fire`, and consumes no permit, no slot and no message. So the parked branch no longer re-walks a list its own readiness check has just cleaned, and the walk that remains runs only when the list has grown past twice its length at the previous walk (`sweep`), which charges a walk of length L to at least L/2 registrations made since and makes registration O(1) amortized — parking n waiters is O(n).

The `waiterbench|` rows price both sides of that. The per-waiter cost of parking was **25 016 ns at n=256 rising to 285 915 ns at n=4096**, doubling with each doubling of n — the quadratic's signature — and is now **flat at 647/448/673/397/1776** ns across the same sizes, 39× to 354× lower. What remains after subtracting the row's own spawn-only control shows no trend with n; the absolute per-waiter figure tracks the control at every size (at n=4096, 42 469 ns against 41 887), so the only rise left in the row is the harness's own `spawn` path. The decomposition above does not price this path, since the served row never parks; the `waiterbench|` rows on the same line do.

Both sides of that row are a trade, and the trade is what the ratio prices. `Std.Sync.Channel`'s `send` is a blocking wait: `Channel.Sync.send` is `IO.wait (← Channel.send ch v)`, and the bounded send path underneath parks the sender on a bare `IO.Promise` — it creates one, enqueues it as a producer and `BaseIO.bindTask`s its `result?` (`Std/Sync/Channel.lean`) — so the stock channel's per-operation cheapness is bought by occupying a pool worker for the whole wait, and Lean's pool grows around that (a `Task.get` from a pooled task raises the pool cap by one, the mechanism `docs/lean-scheduler.md` records). Ours parks the *computation* and leaves the carrier free, and the CPS closure chain and the mutex transaction this row prices are exactly what buys that. So we are **1.3–2.3× slower per message because we do not block the carrier** — the same trade seen from the other side in §4.1, where a blocking call that does not take the pool stops everything — and the row reads as the price of that choice rather than a plain deficit.

### 4.9 The inject's depth cliff, removed

A loop that spawned 50 000 timer jobs without yielding did not finish in 60 s, reported from a downstream project. Measured on `8de3ff6` against `8de3ff6` plus the change that replaces the inject's store and `timerPending` (`Data/Deque.lean`, `Runtime/Io.lean`); 2026-10-31, macOS, 8 cores, elan `v4.35.0`, load average 3.4–4.9. Command: an out-of-tree probe, three interleaved rounds per row, killed at 60 s, on one carrier through `runCarriersWait` unless stated. `Task` is `withTimeout 30 s (sleep 1 s)`, spawned by `spawnShared`; `VM` is two 500 ms `VM.sleep`s.

| Jobs   | Shape                 | Before: spawn / total     | After: spawn / total     |
| ------ | --------------------- | ------------------------- | ------------------------ |
| 10 000 | `Task`                | 473–494 ms / 2.76–2.87 s  | 3.8–4.1 ms / 1.04 s      |
| 20 000 | `Task`                | 1.59–1.61 s / 13.9–14.1 s | 7.7–8.2 ms / 1.08–1.09 s |
| 50 000 | `Task`                | killed, 3 of 3            | 19 ms / 1.19 s           |
| 50 000 | `Task`, `Runtime.run` | killed, 3 of 3            | 14 ms / 1.15–1.17 s      |
| 50 000 | `VM`                  | 9.8 s / 53.9–54.7 s       | 15–16 ms / 1.11–1.14 s   |

**Three causes, separated by ablation** (one round each at 50 000, `Task` shape, on `8de3ff6`):

- **A shared array is copied by every write.** With the placeholder idiom on a bare mutex over 20 000 slots, the array's address changed on 2000 of 2000 writes once another thread had reached the cell, and 0 of 2000 before. This is the mechanism §The libuv server path records for `lean_st_ref_put`/`swap`, and it is what `Deque` and §4.3's "amortised" did not account for. At a depth of 40 000 a push read 155 µs and a pop 207 µs.
- **`timerPending` is the same defect in a global.** Arming read 14 µs each at 5 000 pending and 234 µs at 80 000. A single-carrier driver only drains it when its queues are empty. Replacing the inject alone left `Runtime.run` at 33–35 s, and with both it read 1.15–1.2 s; `runCarriersWait` was already fixed by the inject alone, because its pump drains the hand-off.
- **`popInject` held `st` across the pop**, so pops copied on an unshared cell too (60 µs at 40 000, 52 ns with `st` released). Fixing this alone left every shape killed at 60 s. It is moot with the two-list store.

**The price:** the reversal is paid in one pop, under the lock. On the new store the worst single pop read 2.2 ms at a depth of 100 000 and 23 ms at 1 000 000, and the mean 133–138 ns. The old store's pop read a mean of 172 µs at 20 000.

**The ring is not fixed by this.** At `cap = 256` and depth 0, a push and a take each read about 720 ns on a shared cell (7.2 µs at `cap = 4096`), and about 300 ns unshared (3 µs). Releasing `p` before the write took the unshared arm to 48–89 ns independent of `cap`, one run each, and left the shared arm unchanged, so it was not kept: a running pool's cell is shared. How much of a request this is was not measured.

**Decision:** keep. `tests/queue-scaling.sh` holds it: on the unfixed code it read `inject` 15.4× and `timers` 20.9× at 16× the depth, with its control at 18.3×; on the fixed code 0.99× and 1.07×, with the control at 14.2×.

### The libuv server path (W16): the socket layer without the promise bridge

**Record (0.11.0):** every row in this section was measured through LeanIn's HTTP server, which was removed with the HTTP layer, so the driver rows and the `Server.lean`/`Http.serveConn` references below are the record of that code. The socket layer the rows also exercised — `c/netuv.c`, `LeanIn/Runtime/Io.lean` and the accept loops — is current, and so is the method each row states.

`c/netuv.c` and `LeanIn/Runtime/Io.lean` are the server-side socket layer on our own libuv loop, and that layer is current: `Listener.bind`/`sockName`/`accept` and `Conn.recv`/`send`/`sendAll`/`shutdown` keep their names, types and semantics, and the runtime's accept loops run a connection's body on one of our carriers. **Later note (#284, directional finish):** the signatures and single-call success paths above are unchanged; with the optional finish capability, public awaited `Conn.send`/`Conn.sendAll` refuse once the write side is finished with the stable `Io: the connection's write side is shut down` voice (reads remain admitted), and repeated `Io.shutdown`/`Conn.shutdown` (and their `PinnedConn` wrapper) is idempotent after success and reports a stored failure or closed refusal instead of submitting a second native shutdown, while `Tcp.Client.shutdown` replays a stored failure or its already-shut-down success and `close` remains full release; see `docs/transport.md` and `tests/connected-stream-finish-contract.md`. Its completion mechanism is current as well: the shim's loop runs on a dedicated stock Lean task, and it resolves the runtime's own `Join` cell through `Runtime.sharedPush`, so it no longer matters that the lease arrives through a promise. For pinned connections, the awaited `Io.recv`, `Io.send`, `Io.sendAll`, `Io.shutdown` and `Io.closeWaitWithRefusal` waiters now commit their continuation through the connection route's `ownerPush`, so a completion resumes on the connection's owner lane instead of a sibling carrier and a following owner-gated call is not refused; non-pinned waited operations keep `Runtime.sharedPush`. The contract is `tests/pinned-await-owner-contract.md`. What was removed is the HTTP layer's serve loop — its accept loop over the runtime's `serveNJoin`, with `LeanIn.Http`'s `Http.serveConn` as the per-connection body and its handler — while the runtime's own accept loops (`serveNJoin`, `serveUntilStopped*`, `serveBounded`, `serveGroupCarriers`) are retained. With the HTTP loop went SC19's `carrierThreads = 1` reading; today's per-carrier evidence is the raw-TCP `SC34` and PL1–PL3.

**Where it landed, connection-per-request, the same client and mode as §2's baseline** (the keep-alive loader in its `close` mode, 5-second runs, the former server's `static` handler):

| connections | `Std.Async` path | libuv path             |
| ----------- | ---------------- | ---------------------- |
| 1           | 2 864 req/s      | **4 024** (p50 112 µs) |
| 8           | 5 096            | **7 585**              |
| 32          | 3 722            | **6 103**              |

The `Std.Async` column is from the run notes rather than re-measured on this machine, so the multipliers (1.40×, 1.49×, 1.64×) are indicative. The error column is not: 61–80% before these fixes, **0** at every level after.

**The four-way, keep-alive, echo handler, every server on this box inside one run** (`threeway.sh` in the run notes), with the load caveat stated below:

| server                    | C=1                   | C=8        | C=32      | CPU per request, C=1                       |
| ------------------------- | --------------------- | ---------- | --------- | ------------------------------------------ |
| Node 22                   | 31 833                | 70 175     | 73 396    | 24 µs                                      |
| leanin, `Io.lean`         | **8 273** (p50 79 µs) | **10 259** | **6 712** | 118 µs                                     |
| leanin, `e2b2988`         | 5 103                 | 5 560      | 4 157     | 199 µs                                     |
| shipped `Std.Http.Server` | 666                   | 1 548      | 1 382     | not read — the pid sampled was the wrapper |

Against the path it replaces: 1.62× / 1.85× / 1.62×, on **1.7× less CPU per request** (118 against 199 µs). Against the shipped Lean server: 12.4× / 6.6× / 4.9×, where the path we replaced *lost* at C=32. Against Node it is 3.8× / 6.8× / 10.9× behind — and the gap that matters, CPU per request, has gone from ~120× (this document's earlier reading of 2 072–2 148 µs against 17 µs) to **~5×**. **The load average was 4.8–6.0 through that run and Node's own row sits below its recorded 41 195 / 95 800, so the absolute figures are depressed and the ratios are what to read; a settled re-run is owed for the record.**

**That re-run, at the four-way's own levels** — the `bench/threeway.sh` script, which was this driver committed rather than kept in run notes, so the rows below were reproducible from the tree while it existed; the script and the driver it drove were removed with the HTTP layer in 0.11.0. Load average **2.59**, echo handler, one invocation, 5 s per point:

| server                    | C=1                | C=8     | C=32    |
| ------------------------- | ------------------ | ------- | ------- |
| Node 22                   | 45 380 (p50 20 µs) | 139 857 | 101 042 |
| leanin (this commit)      | 29 932 (p50 29 µs) | 42 241  | 37 705  |
| shipped `Std.Http.Server` | 2 166 (p50 400 µs) | 3 363   | 2 687   |

The shape is the contended run's, less the depression the paragraph above names. Against the shipped server ours reads **13.8× / 12.6× / 14.0×**; against Node we are **1.5× / 3.3× / 2.7×** behind at the three levels. That last direction is neither the parser nor the driver: `Server.lean` ran `workers := 1`, one carrier, so added connections queue on a single thread while Node's one event loop stays ahead by not paying the handoffs. The `e2b2988` row above is left as history and not re-read — it is a superseded commit, and re-reading it costs a build of that commit for a path nothing runs now.

**The compiled `async` driver, four arms** — one invocation of the `bench/threeway.sh` script, which also built the removed `hello` example; 5 s per point. (The script and both programs it drove were removed with the HTTP layer in 0.11.0; the rows are the run's record.) Both sides are pinned to distinct P-cores (server core 1, client core 2; `THREEWAY_SERVER_CPU`/`THREEWAY_CLIENT_CPU` override) and the host's energy-performance preference is `performance`. Those two conditions are not optional: this host is an Intel Ultra 7 268V with P-cores 0–3 and E-cores 4–7, and an unpinned client lands on either, which moved the rows below by up to 50 % when it was not controlled.

| server                                    | C=1                | C=8             | C=32             |
| ----------------------------------------- | ------------------ | --------------- | ---------------- |
| Node 22                                   | 70 018 (p50 12 µs) | 146 999 (44 µs) | 150 085 (200 µs) |
| compiled driver (`server`)                | **77 891 (12 µs)** | 114 058 (63 µs) | 104 369 (283 µs) |
| compiled, no protocol work (`hello keep`) | 77 150 (11 µs)     | 197 070 (35 µs) | 168 592 (165 µs) |
| shipped `Std.Http.Server`                 | 5 163              | 5 773           | 7 577            |

Against Node: **1.11× at C=1**, 0.78× at C=8, 0.70× at C=32. Per-request CPU, measured from `/proc` deltas over a pinned run (`server` on core 1, client on core 2, C=8): driver 8.2 µs, Node 6.7 µs, no-parse control 4.8 µs. So the serving path, the shim and raw delivery cost less than Node's whole server, and the deficit is the difference between 8.2 and 6.7 — the parse, pump, framing and handler that the no-parse control does not pay, of which `h1bench` attributes 0.41 µs to parsing. The follow-up work named by that decomposition is the pump, not the I/O path. The instrument's ±30 % spread (§4.7) applies; these are single-run rows per point.

**The swept read deadline.** The per-read stall bound used to arm a timer per read: a mutex, a cancel token, closures, a `timerPending` push and a wheel insert, plus a later inert fire. It is now a slot the read writes and the driver expires on its own poll timeout — no scheduling on the request path. Same-session A/B, server core 1 / client core 2, three runs each: **8.39–8.59 → 7.28–7.66 µs CPU/request**, 112.4–115.4 k → **120.4–132.7 k rps**, p50 63–65 → **55–58 µs**. The pinned threeway then read **116 191** against Node's **100 431** at C=8 (1.16×) and 106 673 against 103 433 at C=32 (1.03×). The harness-clock path is unchanged (`Clock.swept`), so SC20-O3/SC24 keep their exact instants.

**Keep-armed reads.** The shim used to arm and disarm a read per submission (`uv_read_start` / `uv_read_stop`, an `epoll_ctl` pair per request). It now arms once, buffers arrivals up to 256 KiB, delivers one event per pending read and re-arms after a take. Interleaved sign test, five pairs per shape: depth-1 medians 126.3 k → **133.8 k (+5.9 %)**, depth 16 471.1 k → 482.8 k (+2.5 %), 5/5 wins in both; repeated on the ported build at higher host load, 125.0 k → 130.9 k, 5/5. The same server at depth 16 reads ~483 k against Node's ~106 k in the pipelined shape.

**The ratio needs pairing, not a larger sample.** Two defects made the single-shot rows unusable as a claim. First, absolute rows drift with the host's state by up to 50 %, and both arms drift together; pairing the arms inside one round — both servers up, one arm after the other, order alternating, the ratio computed *within* the round and only then medianed — cancels that drift where averaging rows cannot. Second, a server left running across levels carries heap and connection state into the next: over one long invocation Node's C=32 rows fell about 30 % while ours held, which reading rows alone would have reported as a win for us. `bench/paired.sh` did both, restarting both servers fresh at each level. Nine rounds per level, five seconds per arm, host load 2.3–4.5:

| level | leanin / Node, median of round ratios                       | IQR         | medians, node / leanin |
| ----- | ----------------------------------------------------------- | ----------- | ---------------------- |
| C=1   | **0.94** (pre-fix runs: 0.912–0.952; post-fix: 0.936–0.937) | 0.926–0.956 | 68 074 / 64 826        |
| C=8   | **1.002**                                                   | 0.958–1.006 | 124 501 / 123 819      |
| C=32  | **1.237**                                                   | 1.179–1.274 | 84 565 / 106 753       |

**So the C=1 deficit is real but smaller than a single run suggests**: ~6 % across paired runs (0.91–0.95), and it is the protocol layer rather than the I/O path: in the same session the compiled driver with no protocol work (`hello keep`) read 79 692 against Node's 74 427 at C=1, so the runtime, shim and raw delivery are already faster than Node, and the ~3 µs gap is parse, pump, framing and response encoding. **The C=8 "0.84×" in earlier single-run rows was drift, not a deficit** — paired, the two are level (1.002, IQR straddling 1.0). At C=32 we are ahead by ~24 %; Node's absolute there settles near 85 k in this harness after warm-up, which is why the ratio, not the row, is the claim. The four-arm three-way was the instrument for the shipped-server multiplier (medians of three invocations, load 3.31→6.76: Node 74 427 / 89 950 / 92 055, driver 69 096 / 122 546 / 109 623, `hello keep` 79 692 / 181 354 / 176 237, shipped server 4 306 / 4 456 / 6 709 — 12–24× our favour). Per-request CPU still grows with connections (7.0 → 8.3 µs from C=8 to C=32), which is the remaining gap and the subject of the scaling note.

**Part of that C=1 deficit was ours, and it is now mostly recovered.** The pre-change build (`1f1afdf^`, before the deadline sweep) paired two-armed against the post-change one read **1.097 at C=1 — 9/9 rounds** (IQR 1.091–1.104), so the changes cost ~9 % at one connection; attribution by the same method put ~7.4 % on the sweep and ~2 % on keep-armed. Four ablations of the deadline commit — the per-iteration stall scans, the per-read stall bookkeeping, the `if cfg.clock.swept` branch, and the `rawLive` probe — each still measured ~1.09–1.10, so the cost was not in any one of those pieces. A poll trace found it instead: the deadline's slot exists only for reads, so while a response **write** was outstanding there was no deadline at all, `nextDue` was `none`, and the driver polled at **1 ms** — one extra `epoll_wait` per request (241 045 polls for 239 660 requests, where the pre-change driver had none). Blocking on an event instead of a 1 ms timeout (`| none => if nothing then 0 else 1000`) measured **+6.2 % at C=1 (9/9, IQR 1.059–1.072)** and is neutral at C=8 (0.996) and C=32 (1.000). With it the paired C=1 ratio against Node reads **0.936–0.937** across two runs (Node 77.6–78.1 k, ours 72.9–73.1 k), against 0.945 before the change and ~1.04 for the pre-change build; one traced iteration per request remains (2.99 polls/request against the pre-change 2.1) and is not yet removed — removing that iteration is the next step toward C=1 parity. At C=8 and C=32 the same changes are what the wins above measure: ~15.6 % and ~10 % ahead of the pre-change build paired (1/0.865 and 1/0.909, 9/9).

**The direct-write fast path is inert on the serving path (measured, and its earlier claim withdrawn).** The shim's `uv_try_write` branch is gated on `g_loop_running`, and counters added to the shim show, over 200 write submissions from the server, **`gate_loop=200`, `attempts=0`, `ok=0`** — the flag is false throughout dispatch, so the branch never runs and its recorded "+2.6 % at C=1" was noise between builds. The branch remains in the shim because it is upstream code and its reachability in the pump-driven entry (where `g_loop_running` is set around non-blocking iterations) is unverified; the served path does not exercise it. Activating it needs the ownership contract and completion-first progress the review note describes, not a widened flag: a submission must be attributable to the loop's owner across dispatch, and a recorded completion must be delivered before any blocking poll.

**The event bridge carries `UInt32` fields (candidate 1 of the review note).** `np_uv_events` built an `Array UInt64`; on 64-bit `lean_box_uint64` allocates a constructor per field, so one request's read and write completions cost six box objects. Both sides now carry `Array UInt32` — `lean_box_uint32` is an immediate — with the sign of a libuv status decoded explicitly from two's complement (`signed`) rather than from a 64-bit encoding. Paired, nine rounds per level: **1.028 at C=1 (IQR 1.010–1.032), 1.005 at C=8, 1.009 at C=32**. SC19/20/23/24/27 and BT1–3 pass, covering EOF and negative-status paths. Measured on `5b74698`; the change landed as `c24f381`.

**Candidate 2 was then tested both ways, and both were rejected.** *Owner-gated direct writes*: the write path was re-gated on an explicit loop-owner claim (taken in `takeover`, released when the driver finishes) instead of the polling flag, with `c->writes` counting queued writes too so ordering holds. Counters confirm the branch now runs — `calls=200, attempts=200, ok=200` — and it measures **0.972 at C=1, 1.011 at C=8, 0.985 at C=32**: making the fast path live makes C=1 and C=32 worse. *Completion-first progress*: returning from the poll when a submission has already recorded events measures **0.981 / 0.976 / 0.950** and is additionally not semantics-preserving as written, because it returns before arming the wheel timer the swept deadline relies on. Neither variant is in the tree. The counters and the owner contract remain the useful artefacts: they settle that the old branch was inert (`gate_loop=200, attempts=0`) and that activating it is not a win on this driver.

**Clean per-request attribution, and candidate 3.** Differencing profiles at 300 and 1000 requests gives **58 807 Ir/request** (700-request delta, startup cancels). The top terms: `lean_dec_ref_cold` 8 668 (14.7 %), `mi_free` 4 535 (7.7 %), **`lean_mark_mt` 4 282 (7.3 %)**, `lean_alloc_small_object_core` 2 390 (4.1 %), `Std.Mutex.atomically` on a cancellation token 2 095 (3.6 %), `lean_apply_2` 1 517, pthread lock/unlock 2 267, string building (`utf8_set` + `append` + `shouldKeepAlive`) 2 954, `driveOnce` 1 098, `findLF` 1 018, `copy_expand_array` 1 008. The review note's candidate 3 has a real 7.3 % ceiling, and the ablation of the whole stall machinery measures 2 941 Ir/request (5.0 %).

**The stall slot now carries data, not a continuation.** `StallSlot` holds only its deadline, and the sweep delivers the timeout as `.ok .timedOut` through the raw registration instead of calling a stored `fire` closure. `recvStallRaw` registers directly (the `recvRaw` wrapper maps any non-`read` result to an error, which would have turned a timeout into a mismatch error). This removes the per-read closure allocation and its publication into the global stall table — 1 083 Ir/request (1.8 %). Paired: **1.016 at C=1, 1.025 at C=8, 1.012 at C=32**. SC24 still reports the stall at the exact instant and every other scenario passes. The remaining publication is the raw registry's resume closure, which is where the rest of the 7.3 % marking term lives.

**The raw registry's publication cost, measured, and why it is not simply removed.** Replacing the registry's `Std.Mutex` with an `IO.Ref` (same `HashMap`, no lock) saves **1 810 Ir/request (3.1 %)**, which locates the marking cost at the mutex publication rather than at the hash operation. It is not shippable as written: `recvRaw`/`sendRaw` are public, and an unsynchronized `IO.Ref` is a data race the moment a raw operation is submitted off the driver thread — the cross-thread-state rule this repository states elsewhere. The shape proposed as the safe substitute — a per-connection trampoline capturing a cell and registered once — was then tested and **withdrawn**: publishing a cell into a persistent global reference, and then writing fresh 16 k-`UInt32` state into it, makes the identical update cost **22 984 ns/iter against 277 ns/iter** for the same cell never published (same `modifyGet` + `set!`, 2000 iterations). The runtime sources confirm why (v4.35.0-rc3): `lean_mark_mt` traverses closure environments and ref contents, and `lean_st_ref_put`/`swap` mark the stored value whenever `ref_maybe_mt(ref)` — when the reference is itself multi-threaded *or persistent*. Indirection through an ordinary cell is not an ownership boundary, so the trampoline cannot take the marking term; the driver-private context (variants C/D of the ownership handoff) is the remaining design.

**Cumulative effect of the handoff's changes** — current server code (`f2dbf02`) against the pre-handoff revision (`5b74698`), paired, nine rounds: **1.009 at C=1, 1.021 at C=8, 1.024 at C=32** (measured on `729d9e2`; the C=1 interval straddles 1.0, so no gain is claimed there).

**What the remaining gap is made of (C=1, pinned, `/proc` CPU per request).** The compiled driver costs **12.07 µs** per request against Node's **8.92 µs**, but the same runtime and shim with **no protocol at all** (`hello keep`) cost **9.47 µs** — already more than Node's whole request. The HTTP layer is therefore only **2.6 µs** of the 12.07, and no amount of protocol work can close the C=1 gap on its own; the per-operation runtime path is the floor to attack. Two bounds on the protocol side: `encodeResponseHead` measures **235 ns** per call in isolation (2 % of a request, so rebuilding it cannot pay), and the profile's remaining protocol spend is refcount/alloc/free (~6.7 k Ir) — worth a few percent, not the 10 % needed. The runtime path's cost is the raw completion: per read and per write, a closure plus a `Std.Mutex (HashMap (conn, op) closure)` insert/erase and the executor/loop handoff. Replacing that with fixed per-connection slots holding a data state (the "data, not closures" design) is the change that can reach the ~1.2 µs a 10 % cut requires; an earlier Lean-side slot attempt collapsed to ~9 k rps — one request per millisecond per connection — which points at the driver's idle/liveness test around the slots rather than the storage shape, so it is a retry with the write-wait path now understood, not a repeat of a dead end.

**Fixed-slot raw registry, retried and rejected.** With the liveness count and the slots in one structure under one lock (so they cannot drift), and the 16 k-entry collapse explained as array copying, the registry was sized to 256 entries — enough for 64 connections, larger than the benchmark uses, and small enough that copying is free. It measured **0.968 at C=1 and 0.871 at C=32** against the HashMap build: fixed Lean slots under `Std.Mutex` are slower than the hash insert they replace even when the array is small, so the shape is rejected on its own merits rather than on a bug. The registry is not where the floor is.

**Thread topology: the request path is single-threaded.** The runtime shows three OS threads under the benchmark: the initial thread (parked in `futex`), the driver thread, and one idle thread parked in `ep_poll` whose creator is not yet identified. The **driver thread is the loop and the handler** — the non-quiet server prints the handler's thread id and it is the same thread that drives `blockOnIo` and burns the CPU (154 of 156 ticks in a two-second window) — so the request path is single-threaded, as `blockOnIo`'s design states. The pump started by `startListener` (needed only in the window between `bind` and the driver's `takeover`) is asked to quit and does: traced with the synchronized flags, it enters and exits, and its id is absent afterwards. It is not the idle thread. The executor worker is excluded too: `workers := 0` still leaves three threads while the server serves correctly. So the extra threads are runtime scaffolding, one still unnamed; a literally single-threaded process would need Lean's own initial thread and that one removed, which is outside this runtime. An experiment giving the process a second core read 1.037 at C=1, but a one-core control read 0.965 and only one thread does work, so that figure was placement and host noise and is withdrawn.

That investigation did surface a real violation: `pumpQuitRef` and `driverActiveRef` were plain `IO.Ref Bool`s written by the driver's thread and read by the pump thread and carriers — the cross-thread-state rule this repository states elsewhere (`runWith`: "a plain `IO.Ref` would be a violation"). They are now `Std.Mutex Bool` flags with locked get/set, so a quit request cannot be lost. Paired against the commit before it, nine rounds per level, it measures **0.991 at C=1** (IQR 0.984–1.027), **0.997 at C=8** (0.979–1.010) and **1.006 at C=32** (1.001–1.013) — neutral, as expected for flags read by `startListener`/`takeover`/`liveSchedule` rather than per request. SC19/20/23/24/27 and BT1–3 pass.

**Sustained load, the realistic shape.** One server at a time, pinned, driven back to back for 150 s at C=32 and 120 s at C=1 (5 s samples, no gaps), to test whether leaving the server up favours ours:

| level | arm    | first window | last window | min–max         |
| ----- | ------ | ------------ | ----------- | --------------- |
| C=32  | Node   | 147 587      | 127 491     | 115 659–149 940 |
| C=32  | leanin | 119 660      | 117 047     | 102 331–130 541 |
| C=1   | Node   | 70 480       | 66 744      | 48 782–75 269   |
| C=1   | leanin | 60 471       | 60 538      | 58 682–65 107   |

Node degrades under sustained load (148→127 k, −14 %) and has hiccups (one window at 48.8 k), but ours degrades too (130→117 k, −11 %), so the ordering is unchanged: Node ahead at C=1 and C=32, level at C=8. The 84 k C=32 reading behind the withdrawn 1.24× row was an outlier in our own environment, not Node's steady state; the sustained series above is what the "left running" case actually looks like.

**The C=32 "win" was Node's slow tail, and the distribution settles it.** Six alternating runs per level with both servers pinned and each kept up for the level: at C=8 Node read 103 735–146 120 (median 126 877) and ours 101 003–135 711 (median 128 456); at C=32 Node read 113 494–141 220 (median 125 474) and ours 103 508–121 607 (median 116 108). At C=1 the paired runs read Node 68–78 k and ours 62–73 k. So Node's spread is ~40 % at the high levels while ours is ~10 %; on medians we are level at C=8, ~4 % behind at C=1 and ~8 % behind at C=32, and at Node's best it is ahead at every level. The paired ratios are still the right instrument for a *comparison within one invocation*, but a ratio against a server whose own spread is 40 % cannot support a standing claim of the form "1.24× at C=32"; the earlier row that reported one is withdrawn, and the absolute distributions are the record.

Two further attempts were measured and discarded. Suppressing the async wake for loop-thread submissions removed the empty poll but collapsed the server to ~1.5 k req/s: the wake is load-bearing on that path. Caching the stall table's earliest deadline (one lock and no per-iteration traversal) measured 0.990 against the current build — the 2.3 % that removing the scan calls had shown did not come from the traversal. Neither is in the tree.

**Load shapes** — measured on `41943fa` with `bench/screen.sh` (`bench/screen.sh`: d1 = keep-alive depth 1, p16 = 16 requests in flight per connection, churn = one connection per request), one server per arm, 5 s per point, load 2.5 rising to 6.6 through the run. Requests per second:

| shape | arm     | C=1         | C=8         | C=32        |
| ----- | ------- | ----------- | ----------- | ----------- |
| d1    | Node    | 70 593      | 146 038     | 147 049     |
| d1    | leanin  | 66 040      | 150 736     | 132 916     |
| d1    | shipped | 5 463       | 5 851       | 7 733       |
| p16   | Node    | 173 792     | 181 052     | 181 153     |
| p16   | leanin  | **419 596** | **521 336** | **508 627** |
| p16   | shipped | 7 636       | 11 572      | 12 649      |
| churn | Node    | 29 988      | 48 526      | 51 064      |
| churn | leanin  | 15 430      | 43 486      | 50 762      |
| churn | shipped | 2 808       | 2 044       | 1 546       |

Pipelining is where the runtime pulls ahead: **2.4×, 2.9× and 2.8× Node** at the three levels, with p50 35 vs 82 µs, 232 vs 639 µs and 972 vs 2583 µs. At depth 1 the two are within 10 % either way. Connection churn is the shape we lose: at C=1 we serve 15 430 against Node's 29 988 (p50 29 µs, p99 879 µs), recovering to parity by C=32; the close path drains the peer's end of stream before closing rather than resetting, which is the behaviour that removed the reset storm, and its cost shows here. Against the shipped server we are 5–12× ahead in d1, 22–40× in p16, and 5–33× in churn.

**The raw registry moves to C (`e55b7db`).** The marking term was attacked at the ownership boundary rather than through indirection: the shim now holds one **owned Lean closure pointer** per `(connection, op)` in a C array behind the shim's own mutex, instead of a `Std.Mutex` holding a Lean `HashMap`. Storing a closure in a Lean reference — global or reached through one — marks it and its captures multi-threaded, which is what the publication control showed (22 984 vs 277 ns/iter), and then every exclusive update copies. A C pointer is not visible to that classification, the shim still never calls Lean, and the public raw operations keep a real lock; taking an entry transfers ownership back to Lean, and a withdrawn entry is dropped.

Measured against `133aff1`: **47 970 Ir/request against 58 807 (−18.4 %)**, and paired, nine rounds per level, **1.121 at C=1 (IQR 1.103–1.127), 1.183 at C=8 (1.175–1.202), 1.400 at C=32 (1.354–1.416)**. SC19/20/23/24/27 and BT1–3 pass, including SC24's exact stall instant; a 30 s mixed stress run at C=8 (keep-alive 177 690 rps, pipelined 484 298 rps, churn 42 096 rps) reports zero errors and the server stays healthy.

The load-shape screen on `e55b7db` (one invocation; load rose from ~2.6 to 7.4 during it, after Node's rows):

| shape | arm     | C=1         | C=8         | C=32        |
| ----- | ------- | ----------- | ----------- | ----------- |
| d1    | Node    | 70 729      | 124 145     | 112 915     |
| d1    | leanin  | 70 250      | **144 518** | **162 714** |
| d1    | shipped | 5 592       | 5 499       | 7 321       |
| p16   | Node    | 169 492     | 148 022     | 141 954     |
| p16   | leanin  | **352 966** | **432 545** | **456 357** |
| p16   | shipped | 7 495       | 11 782      | 11 622      |
| churn | Node    | 29 054      | 35 442      | 39 942      |
| churn | leanin  | 15 310      | 35 961      | 42 521      |
| churn | shipped | 2 611       | 2 212       | 1 500       |

Depth-1 is at parity at C=1, **1.16× at C=8 and 1.44× at C=32**; pipelining is **2.1–3.2×**; churn is still 0.53× at C=1 and 1.02–1.06× by C=8/C=32. The C=32 depth-1 figure is the one to re-check on a settled box: Node's rows were taken before the load rose, so the ordering is conservative rather than flattering.

**Second screen, on the hardened build (`554e3b0`).** Same command and method; load rose from ~2.5 to 8.1 during the run and Node's rows were taken first, into the lighter load. Requests per second:

| shape | arm     | C=1     | C=8     | C=32    |
| ----- | ------- | ------- | ------- | ------- |
| d1    | Node    | 64 100  | 140 011 | 144 473 |
| d1    | leanin  | 62 568  | 147 791 | 126 481 |
| d1    | shipped | 5 323   | 5 584   | 7 626   |
| p16   | Node    | 164 090 | 168 179 | 177 930 |
| p16   | leanin  | 424 573 | 512 451 | 411 417 |
| p16   | shipped | 7 472   | 11 436  | 12 462  |
| churn | Node    | 26 067  | 46 106  | 48 686  |
| churn | leanin  | 16 128  | 42 115  | 39 992  |
| churn | shipped | 2 815   | 1 923   | 1 438   |

Against the earlier `e55b7db` run this is 0.98 / 1.06 / 0.88 at depth 1, 2.59 / 3.05 / 2.31 pipelined and 0.62 / 0.91 / 0.82 under churn: the pipelined lead reproduces, depth-1 C=32 and churn move with the load, and the honest reading is that the screen is an illustration, not a ratio claim — `bench/paired.sh` was the instrument for that, until it was removed with the server in 0.11.0. Depth-1 C=32 is the figure most sensitive to a busy box and is the one to re-check settled.

**The close path is where the resets were, and it was worth more than everything else here together.** The first version closed the handle from the shutdown callback. Closing a socket whose receive buffer still holds unread data makes the kernel send RST instead of a clean FIN, and in `close` mode the receive side is nearly always dirty: reading stops at the header terminator, so the peer's FIN is never read and neither is a pipelined request. That made the client's error column a report of *our* resets rather than the client's own reconnect race, and each reset was a connection the server accepted, read and closed for nothing — which is why `completed`/s under-credited the server by roughly five-fold at C=8. `on_shutdown` no longer closes: a connection whose write side has gone is drained to the peer's end of stream first, and only then closed. Errors went to zero and C=1 close-mode went 1 160 → 4 024 req/s.

**Still open on this path.** A full 16 384-slot event ring is treated in `c/netuv.c` as an impossible internal state, and `Io.lean` throws on it: the loop thread dies, every parked operation hangs with it, `Io.stop` re-raises during shutdown and the process ends inside its own exit path, with the message reaching no log. It is reachable from load. The sibling condition is worse if it is reached — a refused submission (`MAX_SUBMIT`, 8 192) returns 0, and a caller that parks anyway hangs a connection silently, with no error anywhere. Both are correctness items before they are performance items. And C=32's p50 (2.35 ms against C=1's 79 µs) says the per-operation cost is still the ceiling at concurrency: the number of shim operations a request costs has not been counted, and the loop thread does not yet double as a carrier.

**What the instruments did establish, on a server that survived:**

- **It is not one thread and it is not spinning.** Per-thread CPU over a window of a C=1 run and a C=8 run (`/proc/<pid>/task/*/stat`): the carrier and the loop thread each consume roughly half a core at C=1 and saturate together at C=8-plus. Over the same window the carrier reads 5 280 ms user against 370 ms system, the loop thread 3 960 against 980, and the context switches are 84 351 voluntary against 2 021 nonvoluntary (carrier) and 77 609 against 1 770 (loop thread). So the cost is **Lean work on both sides of a handoff**, not syscall traffic and not a contended lock — a hypothesis those counters refuted rather than supported. The per-operation share is ~32 µs of user CPU on the loop thread and ~364 µs per completed request on the carrier, and what that 364 µs is *made of* is not yet localised.

- **`completed`/s under-credits the server, and the gap grows with connections.** The client's error share — each error a connection the server also accepted, read and closed — reads 61% at C=1 and **80% at C=8**. So at eight connections the server does roughly five connections' worth of work per request the client counts. In the one run where both instruments were read, the server served 6 633 while the client completed 5 295 (different runs, so not a clean pair). The calibration has since run: against the same client in keep-alive mode, `e2b2988`'s path shows **no** such inflation (0 errors at every level) and the path above still beats it at every level — so the multiplier was ours, and the close-path fix is what removed it.

- **Where the CPU actually is, from a profile rather than from arithmetic.** `callgrind` over ~1 100 requests at one connection (keep-alive, echo handler, the removed server's `static` `quiet` mode) records **300 M instructions, about 272 000 per request**, and its self-cost table is a memory-management table: `lean_dec_ref_cold` 16.1%, `lean_mark_mt` (the GC mark phase) 8.2%, `mi_free` 8.1%, `lean_alloc_small_object_core` 3.8%, `mi_theap_malloc_zero` 2.8%, `lean_alloc_object` 1.6%, `lean_free_object` 1.2% — **allocation, refcounting and GC together above 42%** — with closure application (`lean_apply_1/2/3/4`) about 12%, `Std.Mutex` and `pthread_mutex_lock`/`unlock` under 3%, the H1 header scan (`Parsec.ByteArray.scanWhileUpTo`) 0.9%, and `c/netuv.c` absent from the top 22 entirely.

  The inclusive view says where those objects come from: `Join.deliver` 46.9%, `Item.ofDeferred` 47.4%, `Item.fire`/`fireAt` 54.7%, `Http.drive`'s loops ~35%, `EAsync.ofAsync` 28.8%. So roughly half the program is the **completion-delivery path**, allocating closures, waiter records and items per completion and paying refcount and GC on them — not the socket layer, not the locks, and not the HTTP machine. `lean_copy_expand_array` at 2.1% is the per-iteration event array: real, small, and worth doing, but not the story.

  What this rules out is worth as much as what it names. The remaining cost is **not** in the shim, **not** lock contention (which the context-switch counters had already refused), and **not** the per-read deadline's timer arming. The lever is fewer and cheaper objects on the delivery path.

- **The gap at one connection is orchestration, not work.** `voluntary_ctxt_switches` summed over a server's threads and divided by the client's completed requests — keep-alive, one connection, echo handler, `quiet` — reads **7.98** for this path against **0.93** for Node, in the same shape: 4 895 against 18 843 req/s, p50 162 against 39 µs. At ~10–15 µs per handoff that is essentially the whole latency difference.

  The decomposition is exact, from the gated operation counters: a keep-alive request costs two shim operations (read and writev), and each costs four switches — the completion wake, the carrier's wake, the carrier's submission while the loop is parked, and the loop's wake to apply it. The wake suppression committed in `b1afd0b` applies only while the loop is *running*, which is not the case in that steady state, so it removes less than it could; the figure above is *with* it, and would read higher without.

  **This is the measurement that instruction counting cannot make, and the reason the two disagree.** `callgrind` serialises the two threads, so the same path reads a *favourable* 277 943 instructions per request against Node's ~378 000 while being four times slower in wall time — the counts are sound and the conclusion drawn from them was wrong. The instrument to reuse is the switch count: a count, therefore load-invariant on a machine that never idles, and the only one in this section that prices waiting rather than work.

  The method, as taken: the removed server's `static` `quiet` mode ran under `callgrind`, driven by the keep-alive loader at one connection for a few seconds (callgrind is 20–50× slower, so a small load is the point), and the output was read with `--inclusive=yes` in `callgrind_annotate`. The server and the loader were removed with the HTTP layer in 0.11.0, so the profile cannot be retaken from this tree.

- **The 41 ms floor was ours, and no scenario could see it.** Before the fix, stage timing put 4–5 µs in enqueue→apply and 42 244 µs in apply→completion; the shim asked for the read promptly and the completion arrived 41 ms later. `Conn.sendAll` was issuing one `uv_write` per buffer, so a response went out as two back-to-back small segments and the peer's delayed-ACK timer held the second, and the accepted connection never had `TCP_NODELAY` set. The old `sendAll` wrote them as one operation, which its own docstring states — **a documented promise that none of SC1–SC22 asserts**, found by measurement rather than by the contract. With both fixed the floor is gone (308 / 127 / 77 / 208 µs for successive responses on one connection) and C=1 close-mode moved 1 160 → 2 509 req/s.

**Not a comparison.** The spike that motivated this path measured 5 538–10 494 / 14 934–18 664 / 18 025–21 496 req/s, and it is ⚪ here for a reason worth stating: it handled each request *on the loop thread*, so it had no handoff at all, and it parsed no HTTP. Those figures are a ceiling for a different shape, not a target this one is failing to reach.

### The read deadline's thread, removed: the timing wheel

`Clock.live`'s `sleep` was `awaitAsync hooks (Std.Async.sleep d)`: every `withTimeout` on a read armed a libuv timer, a promise and a task on the standard library's own loop, and that loop's thread was a third worker the switch count could see — 2.02 of the 7.98 voluntary switches a keep-alive request cost — plus the seam itself, ~99 µs to await a resolved promise through it against ~11 µs on our own `resumeShared`. The wheel replaces that with a `Std.TreeMap Nat (Array WheelTimer)` ordered on the deadline, owned by the loop thread that already services socket completions: a `sleep` is one `Array.push` onto a mutex hand-off queue, the loop thread drains it in one pointer swap into its own map, and it wakes for the earliest deadline exactly as it wakes for I/O, through one `uv_timer_t` armed to that deadline. There is no third thread, and no second worker appears in SC19's `carrierThreads`.

Same client and mode as the 7.98 row above (`load.mjs`, keep-alive, one connection, echo handler, `quiet`, 5 s):

|                              | baseline (`Std.Async.sleep`) | the timing wheel |
| ---------------------------- | ---------------------------- | ---------------- |
| throughput                   | 4 895 req/s                  | **12 767 req/s** |
| p50                          | 162 µs                       | **63 µs**        |
| p99                          | 535 µs                       | **229 µs**       |
| voluntary switches / request | 7.98                         | **4.78**         |

🟢 on every row, and the gate holds at 22/22. The 2.6× throughput is mostly the seam, not the switches: taking the ~99 µs `awaitAsync` bridge off the read's critical path is what moves p50 from 162 µs to 63 µs, and at one connection the throughput follows the latency. The switch figure is with the losers accumulating — `withTimeout` leaves each deadline in the wheel (D20), so thousands of 12 s entries accumulated in the measured run — and it is the ordered map that keeps that cheap: the loop's two per-iteration readings, the earliest deadline for the park timeout and the timers already due, are O(log n) where a flat list paid O(n) for the same pair, which is what halved an earlier flat-list attempt's throughput (3 809 req/s) and doubled its p50 (240 µs). The thread that parked only for timers is gone from the switch attribution entirely.

The method, as taken: the removed server's `static` `quiet` mode driven by the keep-alive loader at one connection for 5 s, with `voluntary_ctxt_switches` summed over `/proc/<pid>/task/*` and divided by `completed`. The server and the loader were removed with the HTTP layer in 0.11.0; the `/proc` reading itself is of any process and outlives them.

### The serving carrier drives the loop: the handoff removed

The W16 path left the loop on its own thread and handed each readiness to a carrier as a scheduled item — the 7.98 voluntary switches a keep-alive request cost, decomposed above as two shim operations at four switches each. The single-carrier entry now takes the loop over instead: `Runtime.run`'s driver (`blockOnIo`) calls `Io.driveOnce` on the serving carrier when its queues are empty, so the poll, the completion it records, and the handler that completion resumes all run on one thread, and there is no handoff left to price. The multi-carrier and `runVirtual` entries keep a pump thread — their carriers never take the loop over — and `driveOnce`'s nothing-to-drive test is split between the two shapes: the pump keeps serving while a listener is bound, because the accept that gives it work is registered by a task it has not yet run; the single-carrier driver, which *has* taken the loop over, condvar-parks on its own executor's work rather than on a listener another executor bound (SC20's idle accept is the first case, SC17's bare `Join` wait the second, and one test serving both is what broke each in turn).

Same client and mode as the 7.98 row (`load.mjs`, keep-alive, echo handler, `quiet`), the merged driver against its **direct predecessor** `5e608ba` — the timing-wheel path with the loop still on its own thread — interleaved two reps each so neither sees a systematically fresher box:

|                   | switches / request | p50                  | req/s               |
| ----------------- | ------------------ | -------------------- | ------------------- |
| C=1, predecessor  | 4.82 / 4.81        | 122 / 122 µs         | 6 262 / 6 579       |
| C=1, merged       | **0.15 / 0.15**    | **82 / 78 µs**       | **9 181 / 9 326**   |
| C=32, predecessor | 1.71 / 1.76        | 1 647 / 1 570 µs     | 16 646 / 17 614     |
| C=32, merged      | **0.02 / 0.02**    | **1 093 / 1 098 µs** | **27 438 / 26 684** |

🟢 on every row. The predecessor's 4.81 reproduces the timing-wheel section's recorded 4.78 to inside this document's drift band, which is the method check rather than a coincidence: the switch count is the load-invariant instrument (§4's 7.98 row: it prices waiting, not work), and it says the handoff is **gone** — 32× fewer switches at one connection, ~85× at 32, both **below Node's ~0.93–0.98** in the same shape. p50 follows it (1.5× at both levels) and throughput rises (1.44× / 1.58×). Against Node, from the four-way run of §4's table re-run at this commit (`threeway.sh`), the remaining gap is p50 **2.1–2.4×** at one connection and **1.6×** at 32, and CPU per request **2.8×** (108 µs against 38 µs) — narrowed from the ~5× the W16 section recorded for the predecessor (118 µs against 24 µs). Both leanin figures scale from C=1 to C=32 here (the predecessor 2.7×, the merged 2.9×); the merged is the higher base at every level.

Two driver bugs were found on the way, and the gate — not the benchmark — is the evidence for them: the shim reported libuv `EAGAIN` (`nread == 0`) as end-of-stream when only `UV_EOF` is one, which hung keep-alive teardown (SC20); and one nothing-to-drive test served both the pump and the single-carrier driver, which either stranded a `runVirtual` accept or loop-parked a bare `Join` wait (SC20 and SC17 respectively). The gate holds at **22/22** with the fix.

The method, as taken: a run-notes script, `pred-compare.sh`, interleaved the two servers at each connection level, the predecessor being a worktree at `5e608ba` whose server was built from that revision. The server went with the HTTP layer in 0.11.0, so the comparison cannot be repeated here. The switch count is `voluntary_ctxt_switches` summed over `/proc/<pid>/task/*` divided by `completed`, as in the 7.98 row — a `/proc` reading of any process, so it outlives the server.

### The `Std`-shaped handler layer (D24): what the stock types cost

**Record (0.11.0):** the layer, its `StdHandler` type, the `dispatchBench`/`stdBench` executables and `bench/stdpaired.sh` were removed with the HTTP layer, so nothing below can be run from this tree: each row's method is stated as history. The rows are kept because the decision they settled is recorded against them in D24.

⚪ **Not an external comparison**: both arms are this runtime, through the same streaming driver; the pair prices the layer `StdHandler` adds on top of a native `StreamHandler`. Measured on the layer as committed in `9564a64` (the in-memory rows on the same code before it was rebased onto `main`), with the instruments `dispatchBench`, `stdBench` and `bench/stdpaired.sh` added alongside this entry, on 2026-10-22, on an aarch64 Linux container (18 cores, kernel 7.0.14-linuxkit), server pinned to CPU 1 and client to CPU 2, Node v24.21.0 from `nix shell nixpkgs#nodejs`.

**In memory** (the `dispatchBench` executable, 200 000 iterations while it existed, three invocations, each alternating the arms twice; load average 0.92). `native` parses the head and builds the response head the writer encodes; `std` adds `headToStock`, the `Request` with its `RemoteAddr`, the stock `Response`, its conversion back and the cached `Date`; `head` is `std` stopped after `headToStock`. Ranges are over the six readings per arm:

| request                     | native         | head             | std              | std − native |
| --------------------------- | -------------- | ---------------- | ---------------- | ------------ |
| `load.mjs`'s, two headers   | 413–425 ns     | 1 626–1 778 ns   | 1 750–1 943 ns   | ~1.35–1.5 µs |
| browser-shaped, ten headers | 1 915–1 936 ns | 12 880–13 125 ns | 12 987–13 506 ns | ~11 µs       |

`headToStock` is nearly all of it, about a microsecond per header. A one-off decomposition of the browser request (temporary arms, one invocation, not kept) split its ~11 µs as: the header slices to `String` (`Slice.toString?`, ours) ~1.1 µs; `Std.Http.Header.Name.ofString?` ~3.5 µs; `Header.Value.ofString?` ~4.0 µs; `RequestTarget.parse?` ~2.1 µs; the map inserts and the rest ~0.4 µs. So ~85–90 % is `Std.Http`'s own validation and URI parsing — the cost of producing its types at all, which `Std.Http.Server`'s own parser pays too — and ~10 % is the UTF-8 conversion on our side.

**At the socket, on the target x86_64 host** (the `bench/stdpaired.sh` script while it existed, nine paired rounds of five seconds per level, measured on `38f7ccb`: the keep-alive loader, depth 1, `/bench`, both arms started fresh per level and alternated within it; Intel Core Ultra 7 268V, 8 cores, server pinned to CPU 1 and client to CPU 2, load average 4.06 before and 8.24 after; shared host, so the absolute rates are lower than the aarch64 container's and only the paired ratios are comparable):

| C   | median std/native | IQR         | median native | median std   |
| --- | ----------------- | ----------- | ------------- | ------------ |
| 1   | **0.846**         | 0.825–0.893 | 15 665 req/s  | 13 295 req/s |
| 8   | **0.804**         | 0.769–0.831 | 28 171 req/s  | 22 697 req/s |
| 32  | **0.779**         | 0.735–0.792 | 32 271 req/s  | 24 305 req/s |

**On the aarch64 container**, retained as a cross-platform shape rather than the target record (the `bench/stdpaired.sh` script at nine paired rounds of five seconds per level, measured on `db8be50` with the script's start fix below: same load shape, both arms started fresh per level and alternated within it; 18 cores, load average 0.25 before, 1.88 after):

| C   | median std/native | IQR         | median native | median std   |
| --- | ----------------- | ----------- | ------------- | ------------ |
| 1   | **0.886**         | 0.880–0.893 | 37 559 req/s  | 33 268 req/s |
| 8   | **0.811**         | 0.808–0.812 | 105 383 req/s | 85 479 req/s |
| 32  | **0.827**         | 0.825–0.828 | 117 890 req/s | 97 333 req/s |

*Withdrawn*, superseded by the rows above: the first run of this table (0.891 / 0.817 / 0.822, IQR within 0.811–0.892) stated both arms were fresh per level, and they were not. `stdpaired.sh` started each server through a backgrounded shell function, so `kill` reached the subshell and not the server; each later level's servers failed to bind, and the C=8 and C=32 rounds were served by the C=1 processes. The pairs were still the same two builds, alternated, which is why the rerun agrees to within 0.006; the script now starts the servers directly and refuses a port already in use.

At C=32 that is ~1.79 µs more per request (8.48 → 10.27 µs), consistent with the in-memory two-header delta plus the `Date` and the response conversion. `load.mjs` sends two headers, so a browser's requests would pay more: on the in-memory figures, roughly ten microseconds more per request.

**Decision, as recorded at the time.** Keep the layer as an opt-in alongside the native path; **reject** making it the only public handler shape, which D24 left to this measurement. Both hosts agree on the direction: the layer retains roughly 78–85 % of native throughput at the socket, and the remaining cost is mostly inside `Std.Http`'s constructors. Cutting it would mean building `Headers` without re-validating what LeanIn's parser has already accepted, which the public `Std` API does not offer.

## 5. ⚪ Rows that are about a pool, not about us

These appear in the same diagnostics — Lean's pool's starvation shape, W4's blocking pool beside it, and the one escape Lean offers from the stock pool. They are not comparisons with this runtime's scheduler, and they should not be read as such:

```
queue      : 8 workers blocked 300ms; 8 further tasks finished at 300229us
blockqueue : 8 pool jobs of 300ms on 8 workers; last finished at 300883us
blockqueue : 8 pool jobs of 300ms on 1 workers; last finished at 2401532us
dedicat    : 10000 dedicated tasks, one thread each, ran in 476336us
```

`queue` is the stock pool's starvation shape — with all eight workers blocked, ready work does not run at all. `blockqueue` is the *same* 8 × 300 ms workload with the blockers routed through W4's blocking pool, at a pool width printed on each line: at eight workers the work queued behind the blockers finishes about a blocker later, and at one worker it serialises again (8 × 300 ms), so the two lines are a same-run pair and the movement is the pool's width, from `W×d` to `d`. It is the same reading under `LEAN_NUM_THREADS=1` as under the default — 301 411 µs against 300 883/301 050 µs at eight workers — because the blockers are no longer on the stock pool at all. `dedicat` is the only escape the stock pool offers: `Task.Priority.dedicated` gives a task its own OS thread, which is one thread per task rather than a bounded blocking pool — the per-job price the blocking-pool row in §3 avoids by reusing threads. It carries no baseline, and on the W4 re-run it read 746–773 ms against the 476 ms recorded above, so it is a drifting machine fact rather than a comparison — this record is not updated for it.

## 6. Reproduce

| command                                                                  | what it measures                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                 |
| ------------------------------------------------------------------------ | -------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `nix develop -c lake exe controls --runtime-bench`                       | the two server shapes: 10 000 tasks spawn+join (native, leanin, `Std.Async`) and 4 × 25 ms blocking sleeps routed through the blocking pool; plus the thread count our tasks ran on                                                                                                                                                                                                                                                                                                                                                                                                                                              |
| `nix develop -c lake exe controls --runtime-async`                       | that workload swept over worker counts, with a no-body control, and the `Std.Async` row; also the one to run under `LEAN_NUM_THREADS=1` and `8`                                                                                                                                                                                                                                                                                                                                                                                                                                                                                  |
| `nix develop -c lake exe controls --runtime-ops`                         | per-operation costs: enqueue, take, a spawn+await round trip, a critical section, a notification, a reference pair; plus the blocking pool's submit alone and a spawn-and-await round trip through it, over 20 000 jobs on 4 workers                                                                                                                                                                                                                                                                                                                                                                                             |
| `nix develop -c lake exe controls --runtime-unit`                        | one transaction decomposed: plumbing, pool operations, and the ring's array sharing                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                              |
| `nix develop -c lake exe controls --runtime-tail`                        | how late the last of 10 000 tasks starts, the stock pool's starvation shape, the same 8 × 300 ms workload in the blocking pool at two widths, and the dedicated-thread shape                                                                                                                                                                                                                                                                                                                                                                                                                                                     |
| `nix develop -c lake exe controls --runtime-blocking`                    | the blocking pool at the executor boundary (SC12): four 25 ms pool jobs on two threads that are not the carrier, a carrier step falling strictly between the first job's start and its completion, a stock-priority task finishing before the jobs, the outstanding-work peak of four and its final zero with both workers exited, and the timing; plus a `blockctl\|` control counting two on two distinct tids, rejecting the blocking-shaped order and rejecting a record claiming the stock pool was taken                                                                                                                   |
| `nix develop -c lake exe controls --runtime-shared`                      | the same counter under each design's required discipline, and what the stock pool loses without its lock                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                         |
| `nix develop -c lake exe controls --runtime-sleep`                       | four 50 ms libuv timers on one carrier — 51 ms, against 200 ms for a serial sleep path                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                           |
| `nix develop -c lake exe controls --runtime-net`                         | 16 concurrent echo connections on one carrier: the connection count, the server's thread count, whether the client shares it, the byte-identical replies, and the pool alongside                                                                                                                                                                                                                                                                                                                                                                                                                                                 |
| `nix develop -c lake exe controls --runtime-service --bound=2`           | the bounded accept path (SC14): one 5-connection run's wall time, its per-connection share, and the connections/s that implies — the figures §3's service row quotes — plus SC14's `service\|` record and its checker's `servicectl\|` readings                                                                                                                                                                                                                                                                                                                                                                                  |
| `nix develop -c lake exe controls --runtime-time`                        | 16 × 50 ms sleeps and their event order, two timeout outcomes, the task layer's first-writer law, and the blocking path for the same sleeps                                                                                                                                                                                                                                                                                                                                                                                                                                                                                      |
| `nix develop -c lake exe controls --runtime-drain`                       | a stop with a connection in flight: whether the connection completes after the stop, whether the pool is empty and whether a leaf registration is outstanding when the run returns, and how long the drain takes                                                                                                                                                                                                                                                                                                                                                                                                                 |
| `nix develop -c lake exe controls --runtime-cancel`                      | a disconnect cancelling the work: the counter as it stood in the cancelling step and after the run returns, the work's own registrations before and after, the cancelled handle's outcome, and a second cancellation; plus the `cancelbench\|` row — the cost of the new operation: spawn-and-await against cancelling a parked task, the first-writer flag and resolve, retiring the registration, and the registry's size before and after cancelling 200 parked awaits                                                                                                                                                        |
| `nix develop -c lake exe controls --runtime-sync`                        | the sync primitives' cost (§3.1): lock/unlock uncontended, and contended with the permit held across a yield — the row printing `heldAcrossYield=yes\|no` from the yielding chains' own `tryLock` probe — a release that wakes 16 parked waiters, the semaphore's acquire and release, and a message through the bounded channel beside the same message count through `Std.Sync.Channel` in one run; plus SC13's `sync\|` record and its checker's `syncctl\|` readings, the `waiterbench\|` rows for parking waiters, and the `chanunit\|` decomposition of the served channel operation                                       |
| `nix develop -c lake exe controls --runtime-chan`                        | the served channel operation decomposed (§4.8): the whole served send/receive, the stock channel beside it in the same run, the served transaction through the public `trySend`/`tryRecv` and the enqueue or dequeue and the wake as that transaction's public difference from a full capacity-1 channel's `trySend` (`nsServedTx`, `nsEnqueue`, `nsOpEnqueue`, `nsOpServed`), the `Async` loop skeleton, the parked waiter's `Join`, one step and its `Ctx`, and a native `Task` calibration                                                                                                                                    |
| `LEAN_NUM_THREADS=1 nix develop -c lake exe controls --runtime-sync`     | the same `syncbench\|` rows, and the invocation §3.1's `LEAN_NUM_THREADS=1` channel figures come from — the stock channel beside ours at one pool thread                                                                                                                                                                                                                                                                                                                                                                                                                                                                         |
| `nix develop -c lake exe controls --runtime-registry`                    | the handle registry's cost (§3.2): 10 000 handles registered and drained, the same count awaited from a bare `List` as the control, and a drain over 4 outstanding handlers released after it begins; plus SC15's `context\|` and `registry\|` records and its checker's `registryctl\|` readings                                                                                                                                                                                                                                                                                                                                |
| `LEAN_NUM_THREADS=1 nix develop -c lake exe controls --runtime-registry` | the same `registrybench\|`/`registryhand\|`/`registryheld\|` rows at one pool thread — the invocation §3.2's one-thread figures come from, since the registry is single-carrier code and the figure is not a scaling claim                                                                                                                                                                                                                                                                                                                                                                                                       |
| `nix develop -c lake exe controls --runtime-select`                      | selection, racing and priority (§3.3): 2 000 rounds of `select` against a plain await, 2 000 rounds of `race` (each round spawning, awaiting and cancelling a parked loser) against a plain await, the served label order for a `.normal`-then-`.high` issue and the reverse with the preloaded-ring counts, and enqueue-to-first-step for both lanes; plus SC16's `select\|`, `race\|` and `priority\|` records and its checker's `selectctl\|` readings                                                                                                                                                                        |
| `LEAN_NUM_THREADS=1 nix develop -c lake exe controls --runtime-select`   | the same `selectbench\|`/`racebench\|`/`priorityorder\|`/`prioritybench\|` rows at one pool thread — the invocation §3.3's one-thread figures come from, since the runtime is single-carrier code and the figures are not scaling claims                                                                                                                                                                                                                                                                                                                                                                                         |
| `nix develop -c lake exe controls --runtime-handle --ready-file PATH`    | the runtime handle, the counters and a signal-driven drain (§3.4): 200 non-carrier `Handle.spawn`s against a parked carrier beside 200 carrier-side spawns; the metered and unmetered accumulators over 5 alternated rounds (minima and band) on the same program; and the signal-to-drain return. Started as a background executable and sent `SIGTERM` at the pid it writes to `PATH`, like `tests/executor-contract.sh SC17`; it also prints SC17's `handle\|`, `clock\|`, `signal\|`, `tokens\|` records and its checker's `handlectl\|` readings, and no timing for the harness clock (a virtual instant is not a duration) |

## 7. What these numbers are not

- **Not a gate.** They are printed, never asserted: a timing assertion is a flake with a schedule.
- **Not evidence about correctness.** That is SC1–SC6 at the executor boundary, the model's obligations, and the controls in `docs/evidence.md`.
- **Not a comparison with Tokio.** None runs here; the Rust reference copy is for the algorithms.
- **Not a claim about a different machine.** Same toolchain, same box, `nice -n 19`.

## 8. The 0.13.0 lock slate

Three mechanism measurements were taken during the lock work, each on the commit named beside it. They are not end-to-end server rows: each isolates one change against a reference of the previous mechanism in the same invocation, and the run-to-run drift this page describes applies as it does everywhere here.

**The private pinned lane, measured on `d991e2a` (the item commit).** Command `nix develop -c bash tests/pinned-private-lane.sh --measure`; 30 interleaved pairs per workload, alternating order; 100 handoffs per batch for the handoff routes, 10 000 deliveries for the bulk route. Host: AMD Ryzen 9 7950X3D (16 cores), load average 1.13 / 1.24 / 1.19 at the run. The ratio is the median of the 30 within-pair candidate/reference per-item times, so below 1 means the new cell is faster than the previous lane:

| route                     | ratio (candidate / previous lane) |
| ------------------------- | --------------------------------- |
| owner continuation        | **0.401**                         |
| foreign producer delivery | **0.223**                         |
| bulk completion           | **0.243**                         |
| parked handoff            | 1.005                             |
| timer handoff             | 1.051                             |

The reference is an in-process reconstruction of the lane the item replaced, because the production tree no longer contains it. The timer row times the live timer callback to the pinned push and omits the continuation hop both sides share; the accepted plan states no numeric threshold for the timer route (its C18 gate is functional correctness only), so the two rows at or just above 1.0 are recorded, not gated.

**The owner ring, measured on `0a537ff5`.** Command `nix develop -c bash tests/ring-capacity.sh`; UTC 2026-12-12T22:28:12Z; host `guanyin`, AMD Ryzen 9 7950X3D, load average 1.15 / 1.11 / 1.02; capacities 64, 256, 1024 and 4096, ordinary no-overflow push/drain. The spread is the per-round maximum/minimum ns-per-op across capacities, medianed over three rounds, so the capacity-scaled copy reads clearly and a capacity-independent representation reads near 1:

| arm                            | push spread    | take spread    |
| ------------------------------ | -------------- | -------------- |
| legacy capacity-scaled control | **24.298619x** | **23.625964x** |
| Deque-backed owner ring        | **1.119750x**  | **1.100311x**  |

Decision: keep the new representation for this workload. The row is a measurement of the mechanism under the fixed workload and capacities, not an asymptotic independence claim, and overflow is covered by SC5 rather than by this sweep.

**The Join fast path, measured on `f0d45ef`.** Command `nix develop -c bash tests/join-fast-path.sh` (JP1-JP3). The fast-path minima beat the locked-path minima 30.8M vs 32.1M ns in the recorded run. The row is host-specific and is a mechanism comparison for the tested read shape, not a claim about every waiter path.

## 9. The pool mutex attribution

This is an internal attribution record for the per-worker pool `OwnerCell` mutex (`LeanIn/Sched/Executor.lean`, `LeanIn/Sched/OwnerCell.lean`), not a comparison against `Std.Async` or the stock pool, so it carries no README row. It was measured with the retention bench's `--pool-step` and `--pool-pair` modes on host `guanyin` (32 cores) on 2026-12-15, in two passes: a first pass at commit `8e8d88e` (01:33Z) that covered the owner path, and a second pass at commit `10fda8d` (01:45Z) that reran the single-worker shape at the same revision so that the owner and multi-worker numbers share `10fda8d`, and added the thief/flush coverage. Every ratio quoted here is same-run: it was computed inside the one invocation that printed both of its numbers, never across invocations or revisions.

### First pass — 2026-12-15T01:33Z, commit `8e8d88e`

Host load average 0.69–0.74 across all invocations.

| measurement | command |
| ----------- | ------- |
| single-worker attribution and wall | `nix develop -c lake exe controls --pinned-lane-bench --pool-step --iterations 10000` |
| paired owner-pair ceiling | `nix develop -c lake exe controls --pinned-lane-bench --pool-pair` (at `8e8d88e` the mode had three arms: production owner cell, bare `Std.BaseMutex`, private `IO.Ref`; 9 interleaved pairs × 20 000 iterations per arm, the mode's defaults) |

The `--pool-step` mode runs the same production path twice under `valgrind --tool=callgrind`, at 10 000 steps and at a 0-step baseline, annotates both profiles with `callgrind_annotate --auto=no --threshold=100`, and reports the slope between the two step counts as instructions per step. The record fields at commit `8e8d88e` (instructions per step, 10 000 steps):

| record field | instructions/step at `8e8d88e` |
| ------------ | ------------------------------ |
| `itemAllocApplyPerStep` | 21 201 |
| `joinCancelSpawnPerStep` | 3 299 |
| `poolOwnerVerbsPerStep` | 2 864 |
| `mutexPrimitivesPerStep` | 1 475 |
| `otherPerStep` | 2 475 |
| `injectPerStep` | 241 |
| `tickPerStep` | 53 |
| `stealFlushPerStep` | 0 |
| `totalPerStep` | 31 611 |

Wall time at commit `8e8d88e`: 3 567 ns/step. The single-worker `stealFlushPerStep` field is 0 by construction of that shape (one worker, owner path only), not evidence that steal/flush is negligible.

`--pool-pair` at commit `8e8d88e`, arm minima over the interleaved pairs: production owner pair 136–138 ns/pair, bare `Std.BaseMutex` lock/unlock 13–14 ns/pair, private `IO.Ref` pool pair 80–81 ns/pair. Same-run minimum ratios at `8e8d88e`: production/baseMutex 9.90–9.98, production/privateRef 1.69–1.70. Repeating the paired invocation twice gave an arm-minima spread of 0.74–1.94%, inside §1's ±30% band.

### Second pass — 2026-12-15T01:45Z, commit `10fda8d`

Host load average 1.03–1.08.

| measurement | command |
| ----------- | ------- |
| multi-worker attribution and wall | `nix develop -c lake exe controls --pinned-lane-bench --pool-step --workers 2 --iterations 10000` |
| single-worker rerun (same revision as the multi-worker numbers) | `nix develop -c lake exe controls --pinned-lane-bench --pool-step --iterations 10000` |
| four-arm paired ceiling, two repeats | `nix develop -c lake exe controls --pinned-lane-bench --pool-pair` (four arms: production owner cell, bare `Std.BaseMutex`, private `IO.Ref`, and one `Executor.stealInto` against a populated victim cell; 9 interleaved pairs × 20 000 iterations per arm, two runs) |

The multi-worker callgrind child separates callers (`--separate-callers=1`) so the victim's cell mutex is its own bucket, and the same 10 000-step/0-step slope gives instructions per step. The workload shape at `10fda8d`: 10 000 steps, 2 workers, steals = 10 000, flushes = 10 000, unmatched = 0 — every step steals and flushes, a fully-saturated theft shape and an adversarial upper bound, not a typical workload. The nonzero-steal control passed.

| record field (multi-worker, `10fda8d`) | instructions/step |
| -------------------------------------- | ----------------- |
| `itemAllocApplyPerStep` | 6 261 |
| `poolOwnerVerbsPerStep` | 5 281 |
| `victimCellMutexPerStep` | 3 081 |
| `injectPerStep` | 2 707 |
| `mutexPrimitivesPerStep` | 2 135 |
| `stealFlushPerStep` | 189 |
| `tickPerStep` | 19 |
| `otherPerStep` | 1 021 |
| `joinCancelSpawnPerStep` | 0 |
| `totalPerStep` | 20 695 |

Wall time for the multi-worker run at commit `10fda8d`: 3 050 ns/step. The single-worker rerun at the same commit `10fda8d` read 3 383 ns/step and 31 611 instructions/step, with fields consistent with the first pass (`8e8d88e`: `itemAllocApplyPerStep` 21 201, `joinCancelSpawnPerStep` 3 299, `poolOwnerVerbsPerStep` 2 864, `mutexPrimitivesPerStep` 1 475, `otherPerStep` 2 475, `injectPerStep` 241, `tickPerStep` 53, `stealFlushPerStep` 0, `totalPerStep` 31 611). Wall across the two single-worker readings is 3 383–3 567 ns/step.

`--pool-pair` arm minima at commit `10fda8d` (two runs): production owner pair 131–137 ns/pair, bare `Std.BaseMutex` 13 ns/pair, private `IO.Ref` 80–84 ns/pair, thief steal 62–63 ns/steal. Same-run minimum ratios at `10fda8d`: production/baseMutex 9.85–9.96, production/privateRef 1.63–1.64, thief/production 0.46–0.47. The two repeats' arm-minima spread was 0–4.76%, inside §1's ±30% band.

### Decision: keep — "measured, not worth it" for the owner path

At `8e8d88e` the bound is 136 − 81 ≈ 56 ns/pair against a 3 567 ns step (≈1.6%); at `10fda8d` it is 137 − 84 ≈ 53 ns and 131 − 80 ≈ 51 ns/pair against a 3 383 ns step (≈1.5–1.6%). The bounded saving is 51–56 ns/pair, below the 2% gate at both revisions, and only same-run ratios are quoted. The owner path therefore stays as it is: the per-worker `OwnerCell` mutex is kept; the code-change branch of the decision rule is not triggered.

Cross-worker paths keep their locks per the design intent stated in scidonia/leanin#137 (issue comment 7621715391). The thief/flush cost is now attributed rather than assumed: a steal through the victim's cell costs 62–63 ns/steal at `10fda8d` (0.46–0.47 of the production owner pair in the same run), and under the saturated two-worker shape at `10fda8d` the `victimCellMutexPerStep` share reaches 14.9% of instructions (3 081 of 20 695 per step).

### Caveats

- Callgrind serializes threads, so the instruction buckets are instruction shares, not live contention.
- `poolOwnerVerbsPerStep` includes the `Pool` ring operations themselves, not only the lock; the lock-only bound is the pair comparison (private `IO.Ref` arm against production), not the instruction share.
- The multi-worker shape is fully-saturated theft — every step steals and flushes — an adversarial upper bound, not a typical workload; the victim-cell 14.9% share belongs to that shape.
- The `--pool-pair` arms are synthetic owner-heavy shapes and their calibration arms (`Std.BaseMutex`, private `IO.Ref`) are instrument constants, not production claims.
- All ratios are same-run, computed inside the invocation that printed both numbers.

## 10. The standing external benchmark

**What re-establishes it, and why.** The 0.11.0 withdrawal removed the HTTP server and with it the Node anchor. This section is the echo-loop comparison on the surface that remains — the SC27/SC23 subject: `defuncEcho` serving the compiled `async` state machine, the CPS `EAsync` echo (`cps`) through the Join-cell delivery, and the interpreted `VM` echo (`vm`), each against a Node stdlib-net echo with identical wire behavior. It answers the standing-comparison requirement in [`docs/async-workplan.md`](async-workplan.md) §1 and issue #187 on the one shape this tree can still serve, and it is the anchor the M4 (#185) wake work is measured against.

**The instrument and its construction.** `bench/run.sh` runs three cycles of A followed by B in one invocation, strictly A then B (`order|A/B/A/B/A/B|...` is the literal on the record), so the arms are paired and interleaved within that invocation and every ratio comes only from the two complete sessions of the same pair — never across invocations. A is the LeanIn `defuncEcho` server, its modes cycling `async`, `cps` and `vm` (`defuncEcho` serves single-carrier — one executor worker); B is Node 24's stdlib `net` echo. Each session is C=8 connections × R=10 000 ping-pong rounds (80 000 round trips) of a 1024-byte payload, byte-exact verified, with one client worker process per connection (`bench/echo-client.py`); the client's overhead is part of the instrument and is shared by both arms. The record carries `session|...|rps=...|loadBefore=...|loadAfter=...` per session and `pair|...|ratio=<node/leanin>` per pair. Reproduce with `nix develop -c bash bench/run.sh`.

**The readings, measured on `6b7e53a`.** Two invocations on 2026-12-15, command `nix develop -c bash bench/run.sh`, host `guanyin` (32 cores, kernel 6.18.67), Node v24.22.3. `ratio` is `node / leanin` from that pair's own line, so above 1 is leanin slower and below 1 is leanin faster. Commit `6b7e53a` changes no runtime source — it adds only `bench/` — so the measured surface is the base `adb0b09`'s.

| invocation | measured on | mode    | leanin rps | node rps | ratio (node/leanin) | host load | ours is                                             |
| ---------- | ----------- | ------- | ---------- | -------- | ------------------- | --------- | --------------------------------------------------- |
| 1          | `6b7e53a`   | `async` | 130 455    | 138 505  | 1.062               | 0.85–0.94 | 🔴 parity-to-slightly-behind, inside the drift band |
| 1          | `6b7e53a`   | `cps`   | 69 059.6   | 144 274  | 2.089               | 0.85–0.94 | 🔴 ~2.09× behind, same-run pair                     |
| 1          | `6b7e53a`   | `vm`    | 128 271    | 141 616  | 1.104               | 0.85–0.94 | 🔴 behind, inside the drift band                    |
| 2          | `6b7e53a`   | `async` | 129 508    | 138 734  | 1.071               | 0.87–1.20 | 🔴 parity-to-slightly-behind, inside the drift band |
| 2          | `6b7e53a`   | `cps`   | 63 328.9   | 131 645  | 2.079               | 0.87–1.20 | 🔴 ~2.08× behind, same-run pair                     |
| 2          | `6b7e53a`   | `vm`    | 121 480    | 120 283  | 0.990               | 0.87–1.20 | 🟢 ahead, inside the band                           |

**Markers, per §1's convention, measured on `6b7e53a`.** `async` sits 6.2–7.1% behind Node in both invocations (ratio 1.062–1.071 — the behind-ness is the ratio less one): 🔴 by the convention because leanin is the slower arm, but the magnitude is inside the ±30% drift band and is therefore not attributed — the readings support parity-to-slightly-behind on this shape, not a measured 6% deficit. `cps` is the one consistently separated row: ~2.08× behind Node in both invocations (2.089 and 2.079), same-run pairs, well outside the band, so 🔴 is a real separation. `vm` flipped 1.104 to 0.990 across the two invocations (🔴 then 🟢); the sign changes inside the band, so it is recorded and not attributed.

**Cross-invocation context, never a ratio, measured on `6b7e53a`.** Between the two invocations the `vm` pair's ratio flipped (1.104 then 0.990) while `cps` stayed separated (2.089 then 2.079) and `async` moved 1.062 → 1.071: the vm sign change and the small async movement are inside the band and are not attributed, the cps separation is not. These are the two invocations' own rows read across them — the retained records — so no multiplier is taken and no further run is quoted here.

**The instrument's limits.** It can falsify "leanin is slower than Node" on this shape; it cannot establish a universal ranking. One shape (single-carrier echo, depth-1 ping-pong, one executor worker), one machine, one kernel. The removed HTTP rows (pipe-16 leanin 2.3–3× ahead, measured on `554e3b0`) were a different shape and stay historical — they are not comparable with this row and cannot be re-run from this tree. The per-connection client process is shared by both arms and bounds what the server-side differences can resolve: differences smaller than the client's own cost are compressed.

**Decision: keep.** The comparison itself is kept as the standing anchor: the first readings, measured on `6b7e53a`, support a standing benchmark at parity-to-slightly-behind on the compiled and VM forms and a reproducible ~2.08× CPS gap; they do not support a universal ranking, a claim about the removed HTTP shapes, or an attribution of the async/vm deltas inside the band. Re-run `bench/run.sh` at each release commit; the README carries the short table and this section holds the method, ranges and rejected attempts.

**The M4 anchor.** This row measures the surface before #185 (M4) changes it; M4's effect on the echo loop will be measured against this anchor by re-running this instrument interleaved with this commit's tree.

**Dogfood re-run, measured on `d776e9b` (2026-12-16).** Two invocations on 2026-12-16, command `nix develop -c bash bench/run.sh` (defaults ROUNDS=3, CONNS=8, REQS=10000, PAYLOAD=1024; one pair per mode per invocation), host `guanyin` (32 cores, kernel 6.18.67), Node v24.22.3, host load 1-minute 2.09→2.24 on invocation 1 and 1.90→2.15 on invocation 2 (5-minute 3.13–3.24, 15-minute 3.34–3.37). The Lean binary was built at `d776e9b`, and the tree at this row's citation equals the measured tree: the commit that records these rows changes only `docs/`. `ratio` is `node / leanin` from that pair's own line, as above.

| invocation | measured on | mode    | leanin rps | node rps | ratio (node/leanin) |
| ---------- | ----------- | ------- | ---------- | -------- | ------------------- |
| 1          | `d776e9b`   | `async` | 136649.0   | 127929.1 | 0.936               |
| 1          | `d776e9b`   | `cps`   | 70694.1    | 124515.4 | 1.761               |
| 1          | `d776e9b`   | `vm`    | 128517.5   | 130774.8 | 1.018               |
| 2          | `d776e9b`   | `async` | 129177.6   | 142168.3 | 1.101               |
| 2          | `d776e9b`   | `cps`   | 72149.2    | 145379.1 | 2.015               |
| 2          | `d776e9b`   | `vm`    | 132571.8   | 135816.7 | 1.024               |

**Per-mode minima, measured on `d776e9b`.** Each mode has two readings — one pair per invocation, two invocations — so each minimum is a two-reading minimum:

| mode    | leanin min rps | node min rps |
| ------- | -------------- | ------------ |
| `async` | 129177.6       | 127929.1     |
| `cps`   | 70694.1        | 124515.4     |
| `vm`    | 128517.5       | 130774.8     |

**What the rows support, and their limits, measured on `d776e9b`.** The dogfood item's claim is that the internal ports did not regress the standing echo shapes: the compiled arm stays at or above its standing-benchmark band and the CPS arm shows no worse separation than recorded (1.761, 2.015 against 2.089/2.079). The standing benchmark's own readings at `6b7e53a` are history for that comparison, not constants — async parity-to-slightly-behind (1.062, 1.071), cps ~2.08× (2.089, 2.079), vm parity (1.104, 0.990). Each mode's pair count here is 2 and its min is a two-reading minimum. The instrument falsifies "leanin is slower than Node" on this shape; it cannot establish a universal ranking. The cps-vs-async delta inside one invocation (invocation 1: 70694.1 vs 136649.0; invocation 2: 72149.2 vs 129177.6) is a same-invocation observation — modes interleave by construction — not an attributed regression claim.

**No matching shape for the ported fixture drivers, measured on `d776e9b`.** The ported programs (`asyncFailure`, `asyncRelay`, `handlerService`) are one-shot fixture drivers with no serving mode and no standing throughput shape, so no standing instrument matches them. The SC23 paired-session instrument is the named alternative for these ports, and no per-request rows are warranted for this item's ports.

**Decision: keep.** The dogfood re-run supports "no measurable echo-loop regression from the internal ports" and nothing stronger.

## 11. Computed inlining: graph, merge bound and capture lifetime (M3)

All rows in this section were measured on commit `d329801` (`d329801f0fff2005e4a0a130dd9618b4fb915053`) at 2026-12-16T22:56:42Z, host load average 2.01, unless a row is explicitly marked withdrawn. `typeBytes` is the UTF-8 byte length of generated type text from the compile-time environment probe: a proxy for the size of generated declarations, not machine-code bytes or object size. `decls`, `states` and `fields` are generated-declaration, state-constructor and constructor-field counts; state layout remains internal and is not promised. The compiler options `LeanIn.Async.reportInlining`, `computedInlining`, `mergeBound` and `pruneDeadCaptures` are diagnostic and policy options, not effect verbs or attributes, and no awaitability table row changes. `tests/machine-inlining-contract.md` states the machine-inlining scenarios (MI1-MI6); the measurement commands below run its shell fixture `tests/machine-inlining-contract.sh`.

### 11.1 Analysis graph definition and prediction (before measurement)

The computed inlining graph is defined before any policy decision. The counted unit is one callback declaration, not an invocation site and not a specialized instance. A node's uses are the syntactic `await (callback <name>)` invocation sites across the enclosing body and every callback body (a loop counts once per lexical occurrence), and exported callback families are roots kept. The graph definition and its prediction for the Process.reap-shaped two-wrapper control were fixed before the code-size and runtime measurements below; scenario MI2 pins the report.

Report measured on `d329801` with command `nix develop -c lake env lean -D LeanIn.Async.reportInlining=true LeanIn/Test/Control.lean`:

| declaration (measured on `d329801`) | graph record | node uses | exported | states | captures | policy |
| --- | --- | --- | --- | --- | --- | --- |
| `LeanIn.Test.miTwoWrapperHost` | `unit=callback-declaration`, `nodes=2`, `roots=-` | `reapA` 1, `reapB` 1 | false | 7 each | `pubCell,slot,push,rec` | both `inline` / `single-use-local`, `bound=unbounded`, `merge=7` |
| `LeanIn.Test.miSharedHelperHost` | `unit=callback-declaration`, `nodes=1`, `roots=-` | `reap` 2 | false | 7 | `pubCell,slot,push,rec` | `keep` / `multi-use`, `bound=unbounded`, `merge=7` |
| `LeanIn.Test.mcReapHost` | `unit=callback-declaration`, `nodes=1`, `roots=LeanIn.Test.mcReapHost.reap` | `reap` 1 | true | 7 | `pubCell,slot,push,rec` | `keep` / `exported-root`, `bound=unbounded`, `merge=7` |

**Prediction, recorded before the measurements below (scenario MI2, measured on `d329801`).** Both independently declared single-use callbacks of the two-wrapper control are predicted `inline`/`single-use-local`; the shared helper invoked twice is predicted `keep`/`multi-use`; the exported root is predicted `keep`/`exported-root`.

### 11.2 Generated code-size records

Command `nix develop -c bash tests/machine-inlining-contract.sh MI3`, measured on `d329801`. The fixture's scratch meta probe reads the generated declarations of the actual `LeanIn.Test.Control` hosts and prints one `mi-size|shape=<shape>|arm=<arm>|decls=<n>|states=<n>|fields=<n>|typeBytes=<n>` record per arm:

| shape | arm | decls | states | fields | typeBytes |
| --- | --- | --- | --- | --- | --- |
| two-wrapper | inline | 18 | 16 | 116 | 15735 |
| two-wrapper | kept | 24 | 18 | 130 | 17101 |
| merge-small | inline | 6 | 4 | 15 | 2500 |
| merge-small | bound | 9 | 5 | 19 | 3017 |
| merge-medium | inline | 10 | 8 | 31 | 4934 |
| merge-medium | bound | 13 | 9 | 35 | 5167 |
| merge-large | inline | 18 | 16 | 63 | 9754 |
| merge-large | bound | 21 | 17 | 67 | 9407 |

All eight rows were measured on `d329801`. `decls` counts environment constants whose name contains the host declaration name, `states` counts state-constructor constants among them, `fields` counts total constructor fields of those state constructors, and `typeBytes` is the UTF-8 byte length of their type strings (a text proxy, not machine code). Every inline arm has strictly fewer declarations, states and fields than its paired kept/bound arm; `typeBytes` is recorded and not asserted.

### 11.3 Paired runtime cost

Command `.lake/build/bin/controls --machine-inlining bench --iterations 50 --pairs 7` (the executable built by `nix develop -c lake build controls`), measured on `d329801` on 2026-12-16T22:56:42Z at host load 2.01. Each shape runs both arms in one invocation with a 2-iteration warm-up per arm, then interleaves A/B/A/B across 7 pairs of 50 iterations, each operation on a fresh single-carrier executor; executor setup dominates each about 0.2 ms operation. The reported figure is each arm's minimum batch elapsed time divided by 50 in ns/op, and the ratio is arm B over arm A from that pair's own minima (multiplier: 0.966 means B is 0.966 times A). A ratio inside §1's ±30% drift band is not attributed; timing is a measurement record and never a contract assertion or CI gate.

| shape | arm A (min ns/op) | arm B (min ns/op) | ratio B/A (paired minima) |
| --- | --- | --- | --- |
| two-wrapper | inlined 166728 | kept 161178 | 0.966 |
| merge-small | inlined 192942 | bound-kept 193679 | 1.003 |
| merge-medium | inlined 189843 | bound-kept 222747 | 1.173 |
| merge-large | inlined 206520 | bound-kept 206792 | 1.001 |
| capture-prune | retained 217934 | pruned 223866 | 1.027 |

All five rows were measured on `d329801`. All five ratios lie inside the ±30% drift band; no runtime difference outside the band is observed.

**Withdrawn preliminary readings, measured on uncommitted work on top of `5d98e06`.** Two earlier runs on uncommitted work were taken before the committed revision: `nix develop -c lake exe controls --machine-inlining bench --iterations 20 --pairs 7` at host load 4.10 read ratios two-wrapper 0.996, merge-small 0.940, merge-medium 0.838, merge-large 1.094 and capture-prune 1.037; `nix develop -c lake exe controls --machine-inlining bench --iterations 50 --pairs 5` at host load 4.68 read two-wrapper 0.953, merge-small 1.065, merge-medium 0.860, merge-large 0.954 and capture-prune 1.302. Signs flipped between the two runs and the tree was uncommitted, so these are withdrawn as final rows and superseded by the committed `d329801` rows above. Preliminary generated type-byte readings from the same uncommitted work at `5d98e06` (for example two-wrapper inline 19046 and kept 18878 typeBytes) are likewise withdrawn and superseded by the committed `d329801` records in §11.2.

### 11.4 Merge-bound decision

**Decision: keep `LeanIn.Async.mergeBound` default at `0` (no bound applied); the measured evidence did not support a positive bound.** On `d329801`, every paired runtime ratio in §11.3 stayed inside the ±30% drift band (two-wrapper 0.966, merge-small 1.003, merge-medium 1.173, merge-large 1.001), so no outside-band runtime harm from large merges was observed; the generated-size records in §11.2 showed strictly fewer declarations, states and fields for inlining at every sweep size, with `typeBytes` mixed (merge-large inline 9754 against bound 9407, both measured on `d329801`) and recorded only as a text proxy. The bound mechanism remains available as an explicit opt-in: a positive `set_option LeanIn.Async.mergeBound N` keeps callbacks whose compiled state count exceeds `N` with reason `merge-bound-exceeded` while inlining those within it, pinned by scenario MI3.

### 11.5 Capture lifetime: state dumps, measurement and decision

Command `nix develop -c bash tests/machine-inlining-contract.sh MI4`, measured on `d329801`; the fixture elaborates the state-type dump and size probes and runs `.lake/build/bin/controls --machine-inlining capture` once each for the four capture arms.

State-type dumps measured on `d329801` (scenario MI4):
- `LeanIn.Test.miCaptureHost.work.St`: state `s0` and post-first-suspension state `s1` both retain `Array Nat` under the default `LeanIn.Async.pruneDeadCaptures false` (the documented threaded-parameter cost).
- `LeanIn.Test.miCaptureSmallHost.work.St`: same state shape with a scalar `Nat` field instead of `Array Nat`.
- `LeanIn.Test.miCapturePrunedHost.work.St`: state `s0` retains `Array Nat`; state `s1` drops `Array Nat` under opt-in `set_option LeanIn.Async.pruneDeadCaptures true`.
- `LeanIn.Test.miCaptureRecurseHost.poll.St`: state `s1` retains `Array Nat` and the trailing `Nat before` under opt-in pruning because `recurse` jumps to state 0 and genuinely needs the capture.

Size records measured on `d329801` with command `nix develop -c bash tests/machine-inlining-contract.sh MI4`:

| shape | arm | decls | states | fields | typeBytes |
| --- | --- | --- | --- | --- | --- |
| capture | retained | 48 | 3 | 17 | 22513 |
| capture | small | 48 | 3 | 17 | 22470 |
| capture | pruned | 48 | 3 | 16 | 22492 |
| capture | recurse | 48 | 3 | 18 | 23640 |

The four rows were measured on `d329801`; `typeBytes` is the generated type-text proxy, not machine code.

Capture execution records measured on `d329801` with `.lake/build/bin/controls --machine-inlining capture` (also run by scenario MI4):

| case | arm | steps | outcome |
| --- | --- | --- | --- |
| capture-retained | retained | 1025 | ok |
| capture-small | small | 5 | ok |
| capture-pruned | pruned | 1025 | ok |
| capture-recurse | recurse | 1025 | ok |

These four records were measured on `d329801`; `steps` is a deterministic execution count, not a timing measurement, and no timing is asserted.

**Decision: keep `LeanIn.Async.pruneDeadCaptures` default at `false` (documented threaded-parameter cost); opt-in pruning is available.** On `d329801` the default retains the large capture in the post-first-suspension state while opt-in pruning drops it and the recursion control genuinely retains it; the paired runtime ratio in §11.3 is 1.027 (retained 217934 against pruned 223866 ns/op, inside the ±30% drift band), so no outside-band runtime benefit supports turning pruning on by default; pruning saves one field per post-suspension state (retained 17 fields against pruned 16, declarations 48 and states 3 unchanged, measured on `d329801`). Retaining the threaded field is recorded as the documented threaded-parameter cost, with `set_option LeanIn.Async.pruneDeadCaptures true` as an explicit opt-in pinned by scenario MI4.
## 12. The v0.20.0 cloud-isolated baseline (measured on 88d4b13)

This section records the v0.20.0 baseline campaign measured on commit `88d4b1332c64fe48ab61c18a8dd114c243a4d61e` (`88d4b13`) on 2026-12-17. The raw streams are in [`bench/results/`](../bench/results/) with the campaign metadata sidecar [`campaign-88d4b13.md`](../bench/results/campaign-88d4b13.md). Every row below names its measured commit, device and host load; the device column abbreviates the provenance recorded in the sidecar.

**Worker and device provenance.** Worker `bench-01a27fa0`, zone `europe-west4-a`, GCE machine shape `n4d-standard-8` (8 vCPU / 32 GB), CPU platform AMD EPYC 9B45, kernel `6.18.64` (`#1-NixOS SMP PREEMPT_DYNAMIC Tue Nov 17 10:11:40 UTC 2026`), OS NixOS, online CPUs `0-7`. The zone and machine shape are recorded in `bench/results/campaign-88d4b13.md` because a `BENCH-RECORD` line carries `cores`, `pinning`, `kernel`, `cpuPlatform`, `loadBefore`/`loadAfter` and `commit`, but has no zone or shape field. Device in the tables below is `bench-01a27fa0 / n4d-standard-8 / EPYC 9B45`.

**Method and commands.** All runs are at commit `88d4b13` on the device above; each raw stream carries the full command and per-run metadata.

- Runtime suite (`runtime-88d4b13.txt`): `nix develop -c bash bench/runtime.sh --iterations 1000 --repeats 3 --pin-cpus first` — 24 scenario/mode pairs × 3 repeats, calibration first; each record's `pinning` is `0` (the first allowed CPU).
- Dependent workload suite (`workloads-88d4b13.txt`): `nix develop -c bash bench/workloads.sh --iterations 1000 --repeats 3 --pin-cpus first` — `pinned-serve`, `mailbox-loop` and `tcp-framed` at their default knobs, 3 repeats each, `pinning=0`.
- Echo calibration (`echo-88d4b13.txt`): `ROUNDS=9 CONNS=8 REQS=10000 PAYLOAD=1024 bash bench/run.sh --client compiled` under `nix shell nixpkgs#nodejs_24` on loopback `127.0.0.1` — 9 paired cycles (3 per mode), 8 connections × 10 000 round trips × 1024-byte payload; Node `v24.22.3`, Tokio `1.54.2`, kernel `6.18.64`, compiled `bench/echo-client`. The client-ceiling arm is the compiled client against itself as a control, not a target.
- Perf profiles (`profile-*.txt`): `perf record -e cpu-clock -F 999` for echo-cps, echo-async, spawn-join, cross-worker-wake, owner-lane, mailbox, workload-mailbox-loop, workload-pinned-serve and workload-tcp-framed; `-F 4000` for channel, mutex and semaphore. `perf_event_paranoid=2`, user-space self-time symbols only, no callgraph, no kernel stacks. The echo profile server was stopped with `SIGTERM` after the client completed (`perf record` exit 143, data written). The exact commands, iteration counts and loads are in the profile files and the campaign sidecar; raw `perf.data` files are not shipped.

### 12.1 Runtime performance map

`runtime-88d4b13.txt`, measured on `88d4b13`, worker `bench-01a27fa0`, `n4d-standard-8` (8 vCPU / 32 GB), AMD EPYC 9B45, kernel `6.18.64`, NixOS, online CPUs `0-7`. `Min nsPerOp` is the minimum of the 3 repeats and `Range` is the min–max across those 3 repeats, both from `nsPerOp`. Load is `loadBefore/loadAfter` from the records, shown as the 1/5/15-minute triplet or its per-repeat range. Calibration is a **host/instrument control, not a runtime target**: it times stock `IO.asTask` spawn and join, and its mode label is only a label.

| scenario               | mode    | min nsPerOp | range (3 repeats) | load (1/5/15)                   | device                                      | measured on |
| ---------------------- | ------- | ----------- | ----------------- | ------------------------------- | ------------------------------------------- | ----------- |
| `calibration`          | `async` | 4566        | 4566–4712         | 0.22/0.34/0.18                  | bench-01a27fa0 / n4d-standard-8 / EPYC 9B45 | `88d4b13`   |
| `calibration`          | `cps`   | 4600        | 4600–4744         | 0.22/0.34/0.18                  | bench-01a27fa0 / n4d-standard-8 / EPYC 9B45 | `88d4b13`   |
| `calibration`          | `vm`    | 4590        | 4590–4639         | 0.22/0.34/0.18                  | bench-01a27fa0 / n4d-standard-8 / EPYC 9B45 | `88d4b13`   |
| `spawn-join`           | `async` | 1750        | 1750–1783         | 0.22/0.34/0.18                  | bench-01a27fa0 / n4d-standard-8 / EPYC 9B45 | `88d4b13`   |
| `spawn-join`           | `cps`   | 4628        | 4628–4692         | 0.22/0.34/0.18                  | bench-01a27fa0 / n4d-standard-8 / EPYC 9B45 | `88d4b13`   |
| `cross-worker-wake`    | `async` | 25484       | 25484–26599       | 0.22/0.34/0.18 → 0.28/0.35/0.19 | bench-01a27fa0 / n4d-standard-8 / EPYC 9B45 | `88d4b13`   |
| `cross-worker-wake`    | `cps`   | 25557       | 25557–26030       | 0.28/0.35/0.19                  | bench-01a27fa0 / n4d-standard-8 / EPYC 9B45 | `88d4b13`   |
| `channel`              | `async` | 918         | 918–969           | 0.28/0.35/0.19                  | bench-01a27fa0 / n4d-standard-8 / EPYC 9B45 | `88d4b13`   |
| `channel`              | `cps`   | 653         | 653–720           | 0.28/0.35/0.19                  | bench-01a27fa0 / n4d-standard-8 / EPYC 9B45 | `88d4b13`   |
| `mailbox`              | `cps`   | 20313       | 20313–20401       | 0.28/0.35/0.19                  | bench-01a27fa0 / n4d-standard-8 / EPYC 9B45 | `88d4b13`   |
| `mutex`                | `async` | 383         | 383–414           | 0.28/0.35/0.19                  | bench-01a27fa0 / n4d-standard-8 / EPYC 9B45 | `88d4b13`   |
| `mutex`                | `cps`   | 383         | 383–392           | 0.28/0.35/0.19                  | bench-01a27fa0 / n4d-standard-8 / EPYC 9B45 | `88d4b13`   |
| `semaphore`            | `async` | 382         | 382–393           | 0.28/0.35/0.19                  | bench-01a27fa0 / n4d-standard-8 / EPYC 9B45 | `88d4b13`   |
| `semaphore`            | `cps`   | 377         | 377–398           | 0.28/0.35/0.19                  | bench-01a27fa0 / n4d-standard-8 / EPYC 9B45 | `88d4b13`   |
| `timer`                | `async` | 1690        | 1690–1718         | 0.28/0.35/0.19                  | bench-01a27fa0 / n4d-standard-8 / EPYC 9B45 | `88d4b13`   |
| `timer`                | `cps`   | 1765        | 1765–1810         | 0.28/0.35/0.19                  | bench-01a27fa0 / n4d-standard-8 / EPYC 9B45 | `88d4b13`   |
| `timer`                | `vm`    | 1823        | 1823–1847         | 0.28/0.35/0.19                  | bench-01a27fa0 / n4d-standard-8 / EPYC 9B45 | `88d4b13`   |
| `pinned-lane`          | `async` | 120         | 120–135           | 0.28/0.35/0.19                  | bench-01a27fa0 / n4d-standard-8 / EPYC 9B45 | `88d4b13`   |
| `pinned-lane`          | `cps`   | 119         | 119–120           | 0.28/0.35/0.19                  | bench-01a27fa0 / n4d-standard-8 / EPYC 9B45 | `88d4b13`   |
| `pinned-lane`          | `vm`    | 120         | 120–128           | 0.28/0.35/0.19                  | bench-01a27fa0 / n4d-standard-8 / EPYC 9B45 | `88d4b13`   |
| `owner-lane`           | `cps`   | 30616       | 30616–32094       | 0.28/0.35/0.19                  | bench-01a27fa0 / n4d-standard-8 / EPYC 9B45 | `88d4b13`   |
| `cancellation-cleanup` | `async` | 14022       | 14022–14132       | 0.28/0.35/0.19                  | bench-01a27fa0 / n4d-standard-8 / EPYC 9B45 | `88d4b13`   |
| `cancellation-cleanup` | `cps`   | 12925       | 12925–13219       | 0.28/0.35/0.19                  | bench-01a27fa0 / n4d-standard-8 / EPYC 9B45 | `88d4b13`   |
| `cancellation-cleanup` | `vm`    | 7197        | 7197–7309         | 0.28/0.35/0.19                  | bench-01a27fa0 / n4d-standard-8 / EPYC 9B45 | `88d4b13`   |

### 12.2 Dependent workload map

`workloads-88d4b13.txt`, measured on `88d4b13`, same device and provenance as §12.1. All rows are `--iterations 1000` at the default knobs; `pinning=0`. The three repeat values are the recorded `nsPerOp` values; `min` is their minimum. Optional fields follow `loadAfter` in the documented order.

| scenario       | mode  | repeat `nsPerOp` values  | min nsPerOp | load (1/5/15)  | optional fields                                                                                                                                | device                                      | measured on |
| -------------- | ----- | ------------------------ | ----------- | -------------- | ---------------------------------------------------------------------------------------------------------------------------------------------- | ------------------------------------------- | ----------- |
| `pinned-serve` | `cps` | 143764 / 142080 / 140649 | 140649      | 0.52/0.40/0.21 | `serveWorkers=2 serveConnections=2 serveRefused=1 accepted=2 served=2 refused=1 settled=2 cancelRequested=0 cancelFailures=0 drainKind=closed` | bench-01a27fa0 / n4d-standard-8 / EPYC 9B45 | `88d4b13`   |
| `mailbox-loop` | `cps` | 20914 / 41072 / 43110    | 20914       | 0.22/0.33/0.18 | `mailboxCapacity=1`                                                                                                                            | bench-01a27fa0 / n4d-standard-8 / EPYC 9B45 | `88d4b13`   |
| `tcp-framed`   | `cps` | 298793 / 157130 / 223803 | 157130      | 0.22/0.33/0.18 | `connections=1 frameBytes=64`                                                                                                                  | bench-01a27fa0 / n4d-standard-8 / EPYC 9B45 | `88d4b13`   |

**Pinned-serve flake and fixed-component caveat (recorded `88d4b13` campaign).** In the historical `88d4b13` campaign, the `pinned-serve` invocation intermittently exited 2 with `perfWorkloads: setup: pinned-serve route task failed: Io.Listener.abortAccept: the listener's accept side was not stopped (native status 0)` in **3 of 13 observed pinned-serve invocations**: the first full workload run failed at `pinned-serve` repeat 3 after 2 records; a direct 5-repeat loop failed on repeat 5; the first `pinned-serve` driver re-run failed at repeat 1; the next driver re-run succeeded all 3 repeats (the records shipped here). Including the successful `--iterations 20000` profile invocation gives 13 observed pinned-serve invocations (3 failed, 10 succeeded). This flake was fixed in #207 on `release/0.21.0` (merge `350795a`, commit `7513a9d`); the historical records and rows above are unchanged. The `perfWorkloads` timed span runs from t0 (after client connect/entered gates) to t1 (after the client handles finish and the route task's drain returns); setup and the post-close refused probes are outside that span. At `N = 1000` the `nsPerOp` row (~140.6–143.8 µs/op) contains a non-scaling per-invocation component inside the t0..t1 span (client completion through route-task drain return, likely listener close/drain, not isolated by a controlled experiment), so it is not a pure per-request cost. The profile row at `N = 20000` reads **46649 ns/op** (932 991 005 ns / 20 000); that is a different invocation, load and iteration count and is cross-run context only, not a paired ratio. The same caveat applies to the other default-knob workload rows when set against their larger-N profile runs (`mailbox-loop` profile at 50 000 reads 20 152 ns/op; `tcp-framed` profile at 10 000 reads 155 477 ns/op) — context only.

### 12.3 Paired echo calibration (compiled client, Node 24, Tokio 1.54.2, client-ceiling control)

`echo-88d4b13.txt`, measured on `88d4b13`, device `bench-01a27fa0 / n4d-standard-8 / EPYC 9B45`, kernel `6.18.64`, Node `v24.22.3`, Tokio `1.54.2`, compiled client, loopback `127.0.0.1`, 8 connections × 10 000 round trips × 1024-byte payload, 9 cycles = 3 paired cycles per mode. Every ratio is taken from that pair's own `pair|` line in the same invocation (peer / LeanIn rps; above 1 means LeanIn is slower); **these are same-invocation paired rows, not cross-invocation ratios**. The client-ceiling arm is a control (compiled client against itself), not a target. The earlier `6b7e53a` and `d776e9b` rows in §10 were taken with the earlier Python-client, A/B-only instrument and remain historical measurements of that instrument, not rows of this table.

| pair i | mode    | LeanIn rps | Node rps | Tokio rps | ceiling rps | node/LeanIn | tokio/LeanIn | ceiling/LeanIn | load (1/5/15)                 | device                                      | measured on |
| ------ | ------- | ---------- | -------- | --------- | ----------- | ----------- | ------------ | -------------- | ----------------------------- | ------------------------------------------- | ----------- |
| 1      | `async` | 139530.5   | 160604.2 | 333727.3  | 795579.9    | 1.151       | 2.392        | 5.702          | 0.67/0.46/0.23                | bench-01a27fa0 / n4d-standard-8 / EPYC 9B45 | `88d4b13`   |
| 2      | `cps`   | 56233.0    | 167093.9 | 324350.2  | 809182.4    | 2.971       | 5.768        | 14.390         | 0.67–0.78/0.46–0.49/0.23–0.24 | bench-01a27fa0 / n4d-standard-8 / EPYC 9B45 | `88d4b13`   |
| 3      | `vm`    | 132821.1   | 164945.1 | 327753.2  | 800724.5    | 1.242       | 2.468        | 6.029          | 0.78/0.49/0.24                | bench-01a27fa0 / n4d-standard-8 / EPYC 9B45 | `88d4b13`   |
| 4      | `async` | 160323.2   | 170722.0 | 335683.6  | 800056.5    | 1.065       | 2.094        | 4.990          | 0.78/0.49/0.24                | bench-01a27fa0 / n4d-standard-8 / EPYC 9B45 | `88d4b13`   |
| 5      | `cps`   | 52662.7    | 161049.8 | 334703.7  | 801757.1    | 3.058       | 6.356        | 15.224         | 0.78–0.79/0.49/0.24–0.25      | bench-01a27fa0 / n4d-standard-8 / EPYC 9B45 | `88d4b13`   |
| 6      | `vm`    | 134477.8   | 172945.1 | 331277.1  | 801577.8    | 1.286       | 2.463        | 5.961          | 0.79/0.49/0.25                | bench-01a27fa0 / n4d-standard-8 / EPYC 9B45 | `88d4b13`   |
| 7      | `async` | 165025.8   | 171020.2 | 333686.7  | 787976.8    | 1.036       | 2.022        | 4.775          | 0.79–0.89/0.49–0.52/0.25–0.26 | bench-01a27fa0 / n4d-standard-8 / EPYC 9B45 | `88d4b13`   |
| 8      | `cps`   | 58755.2    | 159231.6 | 343675.1  | 794819.7    | 2.710       | 5.849        | 13.528         | 0.89/0.52/0.26                | bench-01a27fa0 / n4d-standard-8 / EPYC 9B45 | `88d4b13`   |
| 9      | `vm`    | 135988.9   | 168914.7 | 333305.7  | 786930.2    | 1.242       | 2.451        | 5.787          | 0.89/0.52/0.26                | bench-01a27fa0 / n4d-standard-8 / EPYC 9B45 | `88d4b13`   |

**Per-mode minima (each arm's minimum over that mode's 3 pairs), measured on `88d4b13`.** The load column is the campaign range across the pairs; minima are per-arm selections, so no ratio is computed from these minima — the paired ratios above are the ratio record.

| mode    | LeanIn min rps | Node min rps | Tokio min rps | ceiling min rps | load (1/5/15)                 | device                                      | measured on |
| ------- | -------------- | ------------ | ------------- | --------------- | ----------------------------- | ------------------------------------------- | ----------- |
| `async` | 139530.5       | 160604.2     | 333686.7      | 787976.8        | 0.67–0.89/0.46–0.52/0.23–0.26 | bench-01a27fa0 / n4d-standard-8 / EPYC 9B45 | `88d4b13`   |
| `cps`   | 52662.7        | 159231.6     | 324350.2      | 794819.7        | 0.67–0.89/0.46–0.52/0.23–0.26 | bench-01a27fa0 / n4d-standard-8 / EPYC 9B45 | `88d4b13`   |
| `vm`    | 132821.1       | 164945.1     | 327753.2      | 786930.2        | 0.67–0.89/0.46–0.52/0.23–0.26 | bench-01a27fa0 / n4d-standard-8 / EPYC 9B45 | `88d4b13`   |

### 12.4 Perf profile evidence

All profiles measured on `88d4b13`, device `bench-01a27fa0 / n4d-standard-8 / EPYC 9B45`, kernel `6.18.64`, `perf_event_paranoid=2`, software `cpu-clock` sampling, user-space self-time symbols only, no callgraph. `Top costs` are the raw self-time percentages in the shipped `profile-*.txt` files; the self-time shares are not paired ratios.

| target (file)                                                 | command / iteration count                                                                                          | samples | top self-time costs                                                                                                                                                                                                                    | load (1/5/15)                 | device                                      | measured on |
| ------------------------------------------------------------- | ------------------------------------------------------------------------------------------------------------------ | ------- | -------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | ----------------------------- | ------------------------------------------- | ----------- |
| `echo-cps` (`profile-echo-cps.txt`)                           | `perf record -e cpu-clock -F 999` `defuncEcho cps` + `echo-client` 8 conns × 20 000 × 1024 (client rps 52664.6)    | 2261    | `lean_dec_ref_cold` 23.71%; `syscall` 13.40%; `__syscall_cancel_arch_end` 5.75%; `lean_st_ref_get` 4.51%; `lean_mark_mt` 4.38%; `pthread_mutex_lock` 2.92%; `pthread_mutex_unlock_usercnt` 2.57%; `lean_alloc_small_object_core` 2.30% | 0.24–0.30/0.45–0.46/0.28–0.29 | bench-01a27fa0 / n4d-standard-8 / EPYC 9B45 | `88d4b13`   |
| `echo-async` (`profile-echo-async.txt`)                       | `perf record -e cpu-clock -F 999` `defuncEcho async` + `echo-client` 8 conns × 40 000 × 1024 (client rps 153976.5) | 979     | `__syscall_cancel_arch_end` 24.00%; `syscall` 7.87%; `lean_dec_ref_cold` 5.52%; `pthread_mutex_lock` 4.90%; `lean_st_ref_get` 3.68%; `pthread_mutex_unlock_usercnt` 3.58%; `mi_free` 2.86%; `lean_alloc_small_object_core` 2.45%       | 0.30–0.51/0.46–0.51/0.29–0.30 | bench-01a27fa0 / n4d-standard-8 / EPYC 9B45 | `88d4b13`   |
| `spawn-join-cps` (`profile-spawn-join-cps.txt`)               | `perfBench --scenario spawn-join --mode cps`, `-F 999`, N=500000                                                   | 2227    | `lean_dec_ref_cold` 27.89%; `syscall` 13.29%; `lean_st_ref_get` 6.15%; `lean_mark_mt` 4.76%; `Ctx.rebind` 3.23%; `lean_del_core_other` 3.19%; `pthread_mutex_lock` 3.05%; `lean_alloc_small_object_core` 2.83%                         | 0.45/0.45/0.25                | bench-01a27fa0 / n4d-standard-8 / EPYC 9B45 | `88d4b13`   |
| `spawn-join-async` (`profile-spawn-join-async.txt`)           | `perfBench --scenario spawn-join --mode async`, `-F 999`, N=1500000                                                | 2514    | `lean_dec_ref_cold` 26.33%; `syscall` 16.75%; `lean_st_ref_get` 6.25%; `lean_mark_mt` 6.21%; `pthread_mutex_lock` 3.98%; `pthread_mutex_unlock_usercnt` 3.90%; `lean_apply_2` 3.02%; `lean_del_core_other` 2.78%                       | 0.45–0.50/0.45–0.46/0.25      | bench-01a27fa0 / n4d-standard-8 / EPYC 9B45 | `88d4b13`   |
| `cross-worker-wake-cps` (`profile-cross-worker-wake-cps.txt`) | `perfBench --scenario cross-worker-wake --mode cps`, `-F 999`, N=100000                                            | 2900    | `lean_dec_ref_cold` 17.66%; `pthread_mutex_lock` 6.45%; `lean_st_ref_get` 5.90%; `syscall` 5.83%; `lean_mark_mt` 4.66%; `__GI___lll_lock_wake` 3.90%; `pthread_cond_broadcast` 3.66%; `pthread_mutex_unlock_usercnt` 3.59%             | 0.50/0.46/0.25                | bench-01a27fa0 / n4d-standard-8 / EPYC 9B45 | `88d4b13`   |
| `owner-lane-cps` (`profile-owner-lane-cps.txt`)               | `perfBench --scenario owner-lane --mode cps`, `-F 999`, N=60000                                                    | 2380    | `lean_dec_ref_cold` 18.91%; `lean_st_ref_get` 6.09%; `pthread_mutex_lock` 5.25%; `syscall` 4.58%; `pthread_mutex_unlock_usercnt` 4.03%; `pthread_cond_broadcast` 3.53%; `__GI___lll_lock_wake` 3.24%; `lean_apply_2` 3.24%             | 0.93–0.94/0.56–0.57/0.29–0.30 | bench-01a27fa0 / n4d-standard-8 / EPYC 9B45 | `88d4b13`   |
| `mailbox-cps` (`profile-mailbox-cps.txt`)                     | `perfBench --scenario mailbox --mode cps`, `-F 999`, N=100000                                                      | 1963    | `lean_dec_ref_cold` 25.93%; `syscall` 19.51%; `lean_st_ref_get` 5.71%; `lean_mark_mt` 3.41%; `pthread_mutex_lock` 2.95%; `lean_alloc_small_object_core` 2.75%; `mi_free` 2.75%                                                         | 0.93/0.56/0.29                | bench-01a27fa0 / n4d-standard-8 / EPYC 9B45 | `88d4b13`   |
| `mailbox-loop` (`profile-workload-mailbox-loop.txt`)          | `perfWorkloads --scenario mailbox-loop --mode cps`, `-F 999`, N=50000                                              | 992     | `lean_dec_ref_cold` 24.19%; `syscall` 20.36%; `lean_st_ref_get` 4.44%; `lean_mark_mt` 4.03%; `pthread_mutex_lock` 3.43%; `lean_alloc_small_object_core` 3.23%                                                                          | 0.94/0.57/0.30                | bench-01a27fa0 / n4d-standard-8 / EPYC 9B45 | `88d4b13`   |
| `channel-cps` (`profile-channel-cps.txt`)                     | `perfBench --scenario channel --mode cps`, `-F 4000`, N=1000000                                                    | 3143    | `lean_apply_3` 18.87%; `lean_free_object` 14.06%; `mi_free` 7.51%; `lean_alloc_small_object_core` 6.71%; `lean_dec_ref_cold` 4.77%; `mi_malloc` 4.74%; `Channel.prune` 4.20%; `lean_alloc_object` 3.40%; `Channel.recvStep` 3.02%      | 0.81/0.58/0.31                | bench-01a27fa0 / n4d-standard-8 / EPYC 9B45 | `88d4b13`   |
| `mutex-cps` (`profile-mutex-cps.txt`)                         | `perfBench --scenario mutex --mode cps`, `-F 4000`, N=1000000                                                      | 2011    | `lean_apply_3` 29.99%; `lean_free_object` 16.56%; `mi_free` 5.72%; `Std.Legacy.Range.forIn'` loop 5.32%; `lean_alloc_small_object_core` 3.33%; `lean_alloc_object` 3.13%; `pthread_mutex_lock` 2.73%; `mi_malloc` 2.64%                | 0.81/0.58/0.31                | bench-01a27fa0 / n4d-standard-8 / EPYC 9B45 | `88d4b13`   |
| `semaphore-cps` (`profile-semaphore-cps.txt`)                 | `perfBench --scenario semaphore --mode cps`, `-F 4000`, N=1000000                                                  | 2007    | `lean_apply_3` 29.90%; `lean_free_object` 16.64%; `mi_free` 6.83%; `Range.forIn'` loop 4.33%; `lean_alloc_object` 3.69%; `lean_alloc_small_object_core` 2.84%; `pthread_mutex_lock` 2.64%; `mi_malloc` 2.54%                           | 0.83/0.59/0.31                | bench-01a27fa0 / n4d-standard-8 / EPYC 9B45 | `88d4b13`   |
| `workload-pinned-serve` (`profile-workload-pinned-serve.txt`) | `perfWorkloads --scenario pinned-serve --mode cps`, `-F 999`, N=20000 (46649 ns/op)                                | 1787    | `lean_dec_ref_cold` 20.93%; `syscall` 8.39%; `__syscall_cancel_arch_end` 7.89%; `lean_st_ref_get` 6.38%; `pthread_mutex_lock` 4.98%; `pthread_mutex_unlock_usercnt` 3.86%; `lean_mark_mt` 2.35%; `mi_free` 2.01%                       | 0.94/0.57/0.30                | bench-01a27fa0 / n4d-standard-8 / EPYC 9B45 | `88d4b13`   |
| `workload-tcp-framed` (`profile-workload-tcp-framed.txt`)     | `perfWorkloads --scenario tcp-framed --mode cps`, `-F 999`, N=10000 (155477 ns/op)                                 | 1397    | `lean_dec_ref_cold` 25.20%; `syscall` 7.87%; `lean_st_ref_get` 6.87%; `__syscall_cancel_arch_end` 4.87%; `lean_mark_mt` 4.58%; `pthread_mutex_lock` 2.86%; `lean_del_core_other` 2.79%; `pthread_mutex_unlock_usercnt` 2.72%           | 0.94/0.57/0.30                | bench-01a27fa0 / n4d-standard-8 / EPYC 9B45 | `88d4b13`   |

**The four path groups, with dominant costs.**

- **Slow CPS echo (`profile-echo-cps`, contrasted with `profile-echo-async`).** CPS echo is dominated by `lean_dec_ref_cold` 23.71%, libc `syscall` 13.40%, `__syscall_cancel_arch_end` 5.75%, `lean_st_ref_get` 4.51%, `lean_mark_mt` 4.38%, and the pthread mutex pair 2.92% + 2.57% (with `lean_alloc_small_object_core` 2.30% and `lean_del_core_other`/`mi_free` 1.95% each). In contrast, async echo is dominated by `__syscall_cancel_arch_end` 24.00% and `syscall` 7.87%, with `lean_dec_ref_cold` only 5.52%. In the paired echo calibration the CPS mode is 2.710–3.058× behind Node and 5.849–6.356× behind Tokio (pair-level ratios), while async is 1.036–1.151× behind Node and 2.022–2.392× behind Tokio.
- **Spawn/join (`profile-spawn-join-cps` and `profile-spawn-join-async`).** Both modes are led by `lean_dec_ref_cold` (27.89% CPS, 26.33% async) and `syscall` (13.29% CPS, 16.75% async), followed by `lean_st_ref_get` (6.15% / 6.25%), `lean_mark_mt` (4.76% / 6.21%), and locking (CPS `pthread_mutex_lock` 3.05%; async lock+unlock 3.98% + 3.90%). In the runtime map spawn-join CPS is 4628–4692 ns/op against async 1750–1783 ns/op (rows from the same suite, not a paired ratio).
- **Waiter/sync (`profile-cross-worker-wake-cps`, `profile-owner-lane-cps`, `profile-mailbox-cps`, `profile-workload-mailbox-loop`, `profile-channel-cps`, `profile-mutex-cps`, `profile-semaphore-cps`).** Cross-worker wake shows `lean_dec_ref_cold` 17.66% plus lock/unlock + `lll_lock_wake` + `pthread_cond_broadcast` at 6.45% + 3.59% + 3.90% + 3.66% = 17.60%; owner-lane shows `lean_dec_ref_cold` 18.91% plus lock/unlock + broadcast + `lll_lock_wake` at 5.25% + 4.03% + 3.53% + 3.24% = 16.05%; mailbox shows `lean_dec_ref_cold` 25.93% + `syscall` 19.51%, and mailbox-loop 24.19% + 20.36%. Channel shows `lean_apply_3` 18.87%, `lean_free_object` 14.06%, allocator/free symbols `mi_free` 7.51% + `lean_alloc_small_object_core` 6.71% + `mi_malloc` 4.74% + `lean_alloc_object` 3.40%, `Channel.prune` 4.20% and `sweep` 2.48%. Mutex shows `lean_apply_3` 29.99%, `lean_free_object` 16.56%, `mi_free` 5.72%, `Range.forIn'` loop 5.32%, `lean_alloc_small_object_core` 3.33%, `lean_alloc_object` 3.13%, `mi_malloc` 2.64%; semaphore shows `lean_apply_3` 29.90%, `lean_free_object` 16.64%, `mi_free` 6.83%, `Range.forIn'` loop 4.33%, `lean_alloc_object` 3.69%, `lean_alloc_small_object_core` 2.84%, `mi_malloc` 2.54%. The cross-worker-wake rows are 25484–26599 (async) / 25557–26030 (cps) ns/op, owner-lane 30616–32094 ns/op and mailbox 20313–20401 ns/op, while the channel rows read 918–969 (async) / 653–720 (cps) ns/op in the runtime map; these are separate invocations and shapes, so the comparison is scale context only and is not a ratio claim.
- **Network paths (`profile-echo-cps`, `profile-echo-async`, `profile-workload-pinned-serve`, `profile-workload-tcp-framed`).** The libc syscall pair is the network-loop signature: echo async `__syscall_cancel_arch_end` 24.00% + `syscall` 7.87%; echo CPS `syscall` 13.40% + `__syscall_cancel_arch_end` 5.75%; tcp-framed `syscall` 7.87% + `__syscall_cancel_arch_end` 4.87% (with `lean_dec_ref_cold` 25.20%); pinned-serve `syscall` 8.39% + `__syscall_cancel_arch_end` 7.89% (with `lean_dec_ref_cold` 20.93%).

### 12.5 Limits of this campaign

- **Software sampling, user-space only.** Profiles are `perf record -e cpu-clock` at 999 Hz (4000 Hz for channel, mutex and semaphore), `perf_event_paranoid=2`, user-space self-time symbols only, no callgraph and no kernel stacks. Self-time shares are not paired ratios and cannot decompose a libc symbol (`syscall`, `__syscall_cancel_arch_end`, pthread helpers) into epoll/read/write/futex.
- **Small samples on some targets.** Sample counts range from 979 (`echo-async`) and 992 (`mailbox-loop`) to 3 143 (`channel-cps`); small-sample percentages are coarse.
- **Different loads and iteration counts.** Profile runs were taken at the loads shown per file (e.g. `mailbox`/`mailbox-loop` 0.93–0.94, `pinned-serve`/`tcp-framed` 0.94) while the N=1000 workload rows ran at 0.22–0.52. Profile rows use larger N than the N=1000 workload records; none of these differences may be turned into a paired ratio.
- **Echo server termination.** The echo profile server was stopped with `SIGTERM` after the client completed, so `perf record` exited 143 with the data written; the shipped summary files retain the client result line and the report.
- **Record streams are not interchangeable.** The echo stream (`echo-88d4b13.txt`) uses `bench/run.sh`'s own line grammar, not `BENCH-RECORD`; workload records extend `BENCH-RECORD` with scenario-specific optional fields and are single-run records, not comparison ratios. Only the runtime and workload raw streams are `BENCH-RECORD` lines (`bench/PROTOCOL.md`).
- **Pinned-serve flake and stack-overflow aborts (recorded `88d4b13` campaign).** In that historical campaign `pinned-serve` setup failed intermittently in 3 of 13 invocations (`Io.Listener.abortAccept: the listener's accept side was not stopped (native status 0)`; the driver re-run succeeded); the flake was fixed in #207 on `release/0.21.0` (merge `350795a`, commit `7513a9d`). 2M/4M profile runs of channel, mutex and semaphore aborted with `Stack overflow detected. Aborting.` in the scenario process (1M profiled cleanly).
- **Worker binary setup.** Prebuilt binaries carried a generic `/lib64` interpreter unavailable on NixOS; the worker patched interpreters with `patchelf --set-interpreter $(gcc -print-file-name=ld-linux-x86-64.so.2)` for `perfBench`, `perfWorkloads`, `defuncEcho` and `bench/echo-client`, and placed untracked `echo-client` and `echo-tokio` copies at the paths `bench/run.sh` expects. No source changed.
- **Drift and single-run care.** §1's ±30% run-to-run drift applies; the runtime and workload repeats are single-session samples, the echo rows are paired only within one cycle/invocation, and no cross-invocation ratio is claimed. Raw `perf.data` and temporary worker artifacts are not part of `bench/results/`.

### 12.6 Ranked optimization candidates (hypotheses, not accepted changes)

These are ranked hypotheses derived from the profiles and runtime/workload maps above. They are not accepted changes, and no controlled experiment yet attributes a delta to any of them.

1. **Reduce per-step Lean refcount/allocation churn in CPS echo, spawn-join and network paths.** Evidence: `lean_dec_ref_cold` is 23.71% of CPS echo (against 5.52% of async echo) and 27.89% of spawn-join CPS / 26.33% of spawn-join async, 25.20% of tcp-framed and 20.93% of pinned-serve; allocator/free symbols (`mi_free`, `mi_malloc`, `lean_alloc_small_object_core`, `lean_free_object`) are prominent alongside it. Echo CPS is 2.710–3.058× behind Node and 5.849–6.356× behind Tokio in paired rows, and spawn-join CPS reads 4628–4692 ns/op against async 1750–1783 ns/op in the runtime map. Limits: no callgraph and no controlled experiment; self-time shares are not paired ratios; profile runs differ in load and N.
2. **Reduce cross-carrier waiter wake locking and condvar broadcast.** Evidence: cross-worker-wake and owner-lane spend ~17.6% / ~16.1% in `pthread_mutex_lock`/`unlock` + `pthread_cond_broadcast` + `__GI___lll_lock_wake` (6.45 + 3.59 + 3.66 + 3.90 = 17.60%; 5.25 + 4.03 + 3.53 + 3.24 = 16.05%), besides `lean_dec_ref_cold` 17.66% / 18.91%; the rows are 25.5–26.6 µs/op (cross-worker-wake) and 30.6–32.1 µs/op (owner-lane), while the channel rows read 0.65–0.97 µs/op in the runtime map; these are separate invocations and shapes, so the comparison is scale context only and is not a ratio claim. Limits: user-space shares only; waiter-count dependence was not measured; no callgraph.
3. **Reduce per-request network event-loop syscall overhead.** Evidence: echo async `__syscall_cancel_arch_end` 24.00% + `syscall` 7.87%; echo CPS `syscall` 13.40% + `__syscall_cancel_arch_end` 5.75%; tcp-framed 7.87% + 4.87%; pinned-serve 8.39% + 7.89%. Limits: libc symbols cannot separate epoll/read/write/futex without callgraph or syscall tracing; user-space only.
4. **Reduce sync/channel per-operation closure/object churn.** Evidence: mutex `lean_apply_3` 29.99% + `lean_free_object` 16.56% + `mi_free` 5.72% + `lean_alloc_small_object_core` 3.33% + `lean_alloc_object` 3.13% + `mi_malloc` 2.64%; semaphore `lean_apply_3` 29.90% + `lean_free_object` 16.64% + `mi_free` 6.83% + `lean_alloc_object` 3.69% + `lean_alloc_small_object_core` 2.84%; channel `lean_apply_3` 18.87% + `lean_free_object` 14.06% + allocator/free `mi_free` 7.51% + `lean_alloc_small_object_core` 6.71% + `mi_malloc` 4.74% + `lean_alloc_object` 3.40% + `Channel.prune` 4.20% + `sweep` 2.48%. Limits: the 1M-iteration profiles are near the stack limit (2M/4M aborted), use 4000 Hz sampling, and symbols may inline-merge; no callgraph.
5. **Reduce mailbox/home refcount and syscall cost.** Evidence: mailbox `lean_dec_ref_cold` 25.93% + `syscall` 19.51% (20.3–20.4 µs/op in the runtime map); mailbox-loop 24.19% + 20.36% (20.9–43.1 µs/op in the workload map; profile at N=50000 reads 20 152 ns/op). Limits: runs are at different loads (profile mailbox 0.93/0.56/0.29 and mailbox-loop 0.94/0.57/0.30; N=1000 workload rows at 0.22/0.33/0.18) and different N, so this is cross-run context only; no callgraph.

**Downstream consumer context (external, unverified here; not a measurement of this repository).** A downstream HTTP consumer reports that its per-request timing leaves 92–97% unattributed to scheduling, event-channel crossings, GC and loopback, and that it has no profiler, asking which substrate costs dominate. The fixed-worker profiles in §12.4 are complementary to that question: they are qualitatively consistent with (a) the cross-worker-wake/owner-lane profiles showing `pthread_mutex_lock`/unlock + `__GI___lll_lock_wake` + `pthread_cond_broadcast` at 17.60% and 16.05% (roughly 16–18%) and `lean_dec_ref_cold` at 17.66% and 18.91% (roughly 18–19%), (b) the sync/channel profiles showing `lean_apply_3` ≈18.9–30.0% + `lean_free_object` ≈14.1–16.6% + allocator/free symbols roughly 12–26% depending on grouping, and (c) the CPS echo/spawn-join/network profiles showing `lean_dec_ref_cold` ≈21–28%, allocator/free costs, and libc `syscall` / `__syscall_cancel_arch_end` roughly 13–32%. These are user-space self-time symbol shares; they cannot separate scheduler vs GC vs loopback costs or verify the downstream decomposition, and no HTTP-specific code path is profiled in this repository. Also note that the cross-worker-wake / owner-lane rows read 25.6–32.1k ns/op while the channel row reads 0.65–0.97k ns/op in the runtime map: those are separate invocations and shapes, so the comparison is scale context only and is not a cross-invocation ratio claim.

## 13. The 0.21.0 benchmark coverage expansion (fixed-worker campaign on b4c4a0a and local smoke on 2780314)

This section records the 0.21.0 benchmark coverage expansion in two separate parts: a fixed-worker
campaign measured on commit `b4c4a0a4b369ee7bf27545e5ef30a5092698b1f4` (`b4c4a0a`) on 2026-12-17 on
worker `bench-01a27fa0` (`europe-west4-a`, GCE `n4d-standard-8` 8 vCPU / 32 GB, AMD EPYC 9B45,
kernel `6.18.64`, NixOS, online CPUs `0-7`), and the local shared-host instrument smoke measured on
`2780314` (§13.8–§13.16). The fixed-worker raw records are
[`runtime-b4c4a0a.txt`](../bench/results/runtime-b4c4a0a.txt),
[`dispatch-b4c4a0a.txt`](../bench/results/dispatch-b4c4a0a.txt),
[`echo-b4c4a0a.txt`](../bench/results/echo-b4c4a0a.txt) and
[`perfstat-b4c4a0a.txt`](../bench/results/perfstat-b4c4a0a.txt); provenance, exact commands, setup
notes and limits are in
[`bench/results/campaign-b4c4a0a.md`](../bench/results/campaign-b4c4a0a.md). The record grammar,
optional-field order, latency rule, `perfstat|` sidecar and driver options are in
[`bench/PROTOCOL.md`](../bench/PROTOCOL.md).

**Fixed-worker limits stated up front.** On `bench-01a27fa0` the VM exposes no supported
`cycles`/`instructions` PMU events, so all 16 fixed-worker `perfstat|` lines are
`status=unavailable|reason=perf-failed` with every counter field `na` (§13.6). True separate-host echo
was **not** run (it needs a second host or worker); the two-worker echo cycle is a same-host
`--serve`/`--server-host` loopback run on the same worker (§13.5). No ratio beyond the same-cycle
paired rows is claimed: repeat=3 minima and ranges are selections within one stream, and the local
smoke on `2780314` remains instrument-only.

### 13.1 Fixed-worker campaign on `b4c4a0a`: provenance, commands and file index

**Provenance.** Worker `bench-01a27fa0`, zone `europe-west4-a`, GCE `n4d-standard-8` (8 vCPU / 32 GB),
AMD EPYC 9B45, kernel `6.18.64`, NixOS, online CPUs `0-7`. Runtime, dispatch and executor records
carry `cores=8` and `pinning=0-7` because every invocation used `--pin-cpus none`; echo `session|`,
`summary|` and `serve|` lines also record `cores=8`, `pinning=0-7`. Echo used Node v24.22.3, Tokio
1.54.2 and the compiled client. Recorded load ranges (1/5/15-minute): runtime `0.34–0.67 / 0.47–0.54
/ 0.20–0.23`; dispatch `0.67–0.70 / 0.54 / 0.23`; echo `0.59–2.17 / 0.53–0.88 / 0.23–0.35`
(executor `0.59–0.70 / 0.53–0.54 / 0.23`; local echo cycle `0.59–2.17 / 0.53–0.88 / 0.23–0.35`;
two-worker same-host cycle `2.08–2.17 / 0.88 / 0.35`).

**Setup notes.** Prebuilt worker binaries carried a generic `/lib64` ELF interpreter unavailable on
NixOS; `patchelf --set-interpreter /nix/store/h4wfwic161kxrr74jlzla5lsm28hgary-glibc-2.44-25/lib/ld-linux-x86-64.so.2`
(obtained from `nix develop -c gcc -print-file-name=ld-linux-x86-64.so.2`) was applied to `perfBench`,
`perfDispatch`, `defuncEcho`, `bench/echo-client`, `echo-tokio` and `tokio-exec`; no source changed.
`perf` 7.3.5 came from `nix shell nixpkgs#perf` with `perf_event_paranoid=2`; `/usr/bin/time` is
absent on this worker, so every `rssKb` is `na`.

**Exact commands (also in [`campaign-b4c4a0a.md`](../bench/results/campaign-b4c4a0a.md)).** Runtime
repeat=3 commands used `--iterations 1000 --repeats 3 --pin-cpus none`:

```bash
bash bench/runtime.sh --scenario carrier-scaling --mode cps --carriers 1,2,4,8 --waiters 1 --iterations 1000 --repeats 3 --pin-cpus none
bash bench/runtime.sh --scenario carrier-scaling --mode cps --carriers 2,4,8 --waiters 4 --iterations 1000 --repeats 3 --pin-cpus none
bash bench/runtime.sh --scenario worker0-contention --mode cps --carriers 2 --saturator off --iterations 1000 --repeats 3 --pin-cpus none
bash bench/runtime.sh --scenario worker0-contention --mode cps --carriers 2 --saturator on --saturator-spins 10000 --iterations 1000 --repeats 3 --pin-cpus none
for sc in wake-same-carrier wake-cross-worker wake-owner-lane wake-timer; do
  c=2; [ "$sc" = wake-same-carrier ] && c=1
  for st in full park placement wake; do
    bash bench/runtime.sh --scenario "$sc" --mode cps --carriers "$c" --waiters 1 --stage "$st" --iterations 1000 --repeats 3 --pin-cpus none
  done
done
bash bench/runtime.sh --scenario wake-cross-worker --mode cps --carriers 2,4,8 --waiters 1,8 --stage full --iterations 1000 --repeats 3 --pin-cpus none
```

```bash
bash bench/dispatch.sh --scenario dispatch --variant all --outcome-cell all --workers 1 --streams 1 --iterations 1000 --repeats 3 --pin-cpus none
bash bench/dispatch.sh --scenario dispatch --variant all --outcome-cell join --workers 2 --streams 4 --iterations 1000 --repeats 3 --pin-cpus none
for sc in lifecycle-join lifecycle-rawcell lifecycle-outcome lifecycle-spawn-cancel; do
  bash bench/dispatch.sh --scenario "$sc" --workers 1 --streams 1 --iterations 1000 --repeats 3 --pin-cpus none
  bash bench/dispatch.sh --scenario "$sc" --workers 2 --streams 4 --iterations 1000 --repeats 3 --pin-cpus none
done
```

The three runtime and two dispatch `--perf-stat` invocations ran repeat=1 and appended to
`perfstat-b4c4a0a.txt` (runtime: carrier-scaling carriers 1,2,4,8 waiters 1; worker0-contention
saturator on spins 10000; wake-cross-worker carriers 2 waiters 1 full; dispatch: dispatch all
variants × all cells workers 1 streams 1; lifecycle-spawn-cancel workers 1 streams 1). Echo commands
ran under `nix shell nixpkgs#nodejs_24 nixpkgs#perf nixpkgs#python3`:

```bash
nix shell nixpkgs#nodejs_24 nixpkgs#perf nixpkgs#python3 -c bash -c 'bash bench/run.sh --suite executor --peer-carriers 1,2,4,8 --iterations 1000'
ROUNDS=9 CONNS=8 REQS=10000 PAYLOAD=1024 bash bench/run.sh --client compiled --lean-workers 2 --tokio-flavor multi_thread --tokio-workers 2
( LD_LIBRARY_PATH=.lake/build/lib bash bench/run.sh --serve --bind-host 0.0.0.0 --lean-workers 2 --tokio-workers 2 > serve.out 2>serve.err & echo $! > serve.pid )
for i in $(seq 1 150); do grep -q '^serve|' serve.out 2>/dev/null && break; sleep 0.1; done
ROUNDS=3 CONNS=8 REQS=10000 PAYLOAD=1024 bash bench/run.sh --server-host 127.0.0.1 --client compiled --lean-workers 2 --tokio-workers 2 > client.out 2>client.err
kill $(cat serve.pid) 2>/dev/null || true; sleep 0.3; pkill -P $(cat serve.pid) 2>/dev/null || true
cat serve.out >> bench/results/echo-b4c4a0a.txt; cat client.out >> bench/results/echo-b4c4a0a.txt
```

**File index.** All fixed-worker rows name commit `b4c4a0a` and device `bench-01a27fa0 /
n4d-standard-8 / AMD EPYC 9B45` (kernel `6.18.64`), with the per-row load shown in each table.

| file | producer | contents |
| --- | --- | --- |
| [`runtime-b4c4a0a.txt`](../bench/results/runtime-b4c4a0a.txt) | `bench/runtime.sh` | 165 `BENCH-RECORD` lines: 63 calibration lines from 21 repeat=3 invocations, 93 repeat=3 scenario lines (31 selections × repeats 1..3), plus 3 calibration and 6 scenario repeat=1 stdout lines from the 3 perfstat-wrapped invocations, commit `b4c4a0a`, `pinning=0-7` |
| [`dispatch-b4c4a0a.txt`](../bench/results/dispatch-b4c4a0a.txt) | `bench/dispatch.sh` | 58 `BENCH-RECORD` lines: 51 repeat=3 lines (27 `dispatch` + 24 lifecycle), plus 7 repeat=1 stdout lines from the 2 perfstat-wrapped invocations, commit `b4c4a0a`, `pinning=0-7` |
| [`echo-b4c4a0a.txt`](../bench/results/echo-b4c4a0a.txt) | `bench/run.sh` | 194 lines: 54 `exec\|`, 25 `execpair\|`, 6 `execsummary\|`, 2 `order\|`, 48 `session\|`, 36 `pair\|`, 22 `summary\|`, 1 `serve\|` (executor suite, local echo cycle, same-host two-step cycle), commit `b4c4a0a` in summaries/serve, `pinning=0-7` |
| [`perfstat-b4c4a0a.txt`](../bench/results/perfstat-b4c4a0a.txt) | `bench/runtime.sh` and `bench/dispatch.sh` (`--perf-stat`) | 16 `perfstat\|` lines (9 runtime, 7 dispatch), all `status=unavailable\|reason=perf-failed`, all counter fields `na` |
| [`campaign-b4c4a0a.md`](../bench/results/campaign-b4c4a0a.md) | campaign sidecar | provenance, commands, load ranges, setup notes, limits and file index for this fixed-worker campaign |

### 13.2 Fixed-worker runtime (`runtime-b4c4a0a.txt`)

All rows below are mode `cps`, `iterations=1000`, `samples=1000`, the minimum and range over the three
repeat=3 invocations, commit `b4c4a0a`, device `bench-01a27fa0 / n4d-standard-8 / AMD EPYC 9B45`
(kernel `6.18.64`). The 66 `calibration` control rows (63 repeat=3 plus 3 wrapped repeat=1; nsPerOp
6669–7978) are host controls, not targets. The final six scenario repeat=1 rows emitted by the
perfstat-wrapped invocations (`carrier-scaling` carriers 1/2/4/8: 22119/25129/29148/43227;
`worker0-contention saturator=1`: 36916; `wake-cross-worker` carriers=2 waiters=1 full: 28214; all at
load `0.67/0.54/0.23`) are excluded from the repeat=3 min/range tables.

| scenario / settings | min nsPerOp | range | min p50/p99/p999 ns | load (1/5/15) | measured on | device |
| --- | --- | --- | --- | --- | --- | --- |
| `carrier-scaling` carriers=1 waiters=1 | 21829 | 21829–22067 | 19980/26059/35333 | 0.34/0.47/0.20 | `b4c4a0a` | bench-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `carrier-scaling` carriers=2 waiters=1 | 24383 | 24383–24794 | 21582/31217/44026 | 0.55/0.51/0.22 | `b4c4a0a` | bench-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `carrier-scaling` carriers=4 waiters=1 | 29467 | 29467–32815 | 26880/39860/66369 | 0.55/0.51/0.22 | `b4c4a0a` | bench-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `carrier-scaling` carriers=8 waiters=1 | 42557 | 42557–43494 | 39079/55343/79740 | 0.55/0.51/0.22 | `b4c4a0a` | bench-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `carrier-scaling` carriers=2 waiters=4 | 43944 | 43944–44246 | 39669/52369/76214 | 0.55/0.51/0.22 | `b4c4a0a` | bench-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `carrier-scaling` carriers=4 waiters=4 | 62202 | 62202–63971 | 56816/73100/109915 | 0.55/0.51/0.22 | `b4c4a0a` | bench-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `carrier-scaling` carriers=8 waiters=4 | 87750 | 87750–89139 | 81121/107832/127601 | 0.55/0.51/0.22 | `b4c4a0a` | bench-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `worker0-contention` carriers=2 saturator=0 spins=10000 | 26515 | 26515–26841 | 23766/33540/67571 | 0.55/0.51/0.22 | `b4c4a0a` | bench-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `worker0-contention` carriers=2 saturator=1 spins=10000 | 34800 | 34800–35261 | 32799/43855/76645 | 0.55/0.51/0.22 | `b4c4a0a` | bench-01a27fa0 / n4d-standard-8 / EPYC 9B45 |

Wake decomposition (stages full/park/placement/wake; `wake-same-carrier` carriers=1 waiters=1, the
other three carriers=2 waiters=1):

| scenario | stage | min nsPerOp | range | min p50/p99/p999 ns | load (1/5/15) | measured on | device |
| --- | --- | --- | --- | --- | --- | --- | --- |
| `wake-same-carrier` | full | 25174 | 25174–25725 | 22593/33460/69425 | 0.55/0.51/0.22 | `b4c4a0a` | bench-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `wake-same-carrier` | park | 25469 | 25469–25893 | 10646/15213/24096 | 0.55/0.51/0.22 | `b4c4a0a` | bench-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `wake-same-carrier` | placement | 24453 | 24453–24897 | 1372/2674/10596 | 0.55/0.51/0.22 | `b4c4a0a` | bench-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `wake-same-carrier` | wake | 24569 | 24569–25762 | 11558/17316/26800 | 0.55/0.51/0.22 | `b4c4a0a` | bench-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `wake-cross-worker` | full | 25291 | 25291–29557 | 22053/31777/59189 | 0.55/0.51/0.22 | `b4c4a0a` | bench-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `wake-cross-worker` | park | 25198 | 25198–28279 | 10355/17296/27060 | 0.55/0.51/0.22 | `b4c4a0a` | bench-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `wake-cross-worker` | placement | 24602 | 24602–25269 | 1823/2644/7691 | 0.55/0.51/0.22 | `b4c4a0a` | bench-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `wake-cross-worker` | wake | 25054 | 25054–25371 | 11387/18368/31968 | 0.55/0.51/0.22 | `b4c4a0a` | bench-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `wake-owner-lane` | full | 31386 | 31386–35078 | 28243/39620/58628 | 0.55/0.51/0.22 | `b4c4a0a` | bench-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `wake-owner-lane` | park | 30633 | 30633–31531 | 11577/17106/29214 | 0.55–0.67/0.51–0.54/0.22–0.23 | `b4c4a0a` | bench-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `wake-owner-lane` | placement | 30420 | 30420–31117 | 1763/3125/9274 | 0.67/0.54/0.23 | `b4c4a0a` | bench-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `wake-owner-lane` | wake | 31776 | 31776–31980 | 16405/25338/33590 | 0.67/0.54/0.23 | `b4c4a0a` | bench-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `wake-timer` | full | 22275 | 22275–22471 | 20451/29714/64266 | 0.67/0.54/0.23 | `b4c4a0a` | bench-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `wake-timer` | park | 22315 | 22315–22674 | 10817/19229/42844 | 0.67/0.54/0.23 | `b4c4a0a` | bench-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `wake-timer` | placement | 22076 | 22076–22355 | 1762/3094/9804 | 0.67/0.54/0.23 | `b4c4a0a` | bench-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `wake-timer` | wake | 22381 | 22381–22560 | 9885/15523/34221 | 0.67/0.54/0.23 | `b4c4a0a` | bench-01a27fa0 / n4d-standard-8 / EPYC 9B45 |

`wake-cross-worker` full stage, carriers × waiters sweep:

| carriers | waiters | min nsPerOp | range | min p50/p99/p999 ns | load (1/5/15) | measured on | device |
| --- | --- | --- | --- | --- | --- | --- | --- |
| 2 | 1 | 25394 | 25394–27951 | 22073/33791/54562 | 0.67/0.54/0.23 | `b4c4a0a` | bench-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| 2 | 8 | 73121 | 73121–78771 | 65849/80621/109754 | 0.67/0.54/0.23 | `b4c4a0a` | bench-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| 4 | 1 | 29613 | 29613–31254 | 26270/35854/44366 | 0.67/0.54/0.23 | `b4c4a0a` | bench-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| 4 | 8 | 87211 | 87211–97825 | 79389/103295/126169 | 0.67/0.54/0.23 | `b4c4a0a` | bench-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| 8 | 1 | 40981 | 40981–41919 | 37556/54352/73390 | 0.67/0.54/0.23 | `b4c4a0a` | bench-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| 8 | 8 | 148083 | 148083–148576 | 137236/173830/194532 | 0.67/0.54/0.23 | `b4c4a0a` | bench-01a27fa0 / n4d-standard-8 / EPYC 9B45 |

### 13.3 Fixed-worker dispatch and lifecycle (`dispatch-b4c4a0a.txt`)

All rows are mode `cps`, `iterations=1000`, `samples=1000`, the minimum and range over three repeat=3
invocations, `dispatched`/`completed=1000` for `dispatch`, `completed=1000` for lifecycle rows, commit
`b4c4a0a`, device `bench-01a27fa0 / n4d-standard-8 / AMD EPYC 9B45` (kernel `6.18.64`). The 7
perfstat-wrapped repeat=1 stdout rows (dispatch `inline/join` 1848, `inline/cell` 1793,
`shared/join` 6081, `shared/cell` 5218, `mailbox/join` 15820, `mailbox/cell` 15791 and
`lifecycle-spawn-cancel` 13519, all at load `0.70/0.54/0.23`) are excluded from these repeat=3 tables.
The `cell` outcome is the local `Std.Mutex` waiter-list single-assignment baseline, not a runtime
primitive.

| scenario / settings | min nsPerOp | range | min p50/p99/p999 ns | load (1/5/15) | measured on | device |
| --- | --- | --- | --- | --- | --- | --- |
| `dispatch` workers=1 streams=1 inline/join | 2033 | 2033–2057 | 1232/2754/12249 | 0.67/0.54/0.23 | `b4c4a0a` | bench-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `dispatch` workers=1 streams=1 inline/cell | 1766 | 1766–1832 | 500/2494/6700 | 0.67/0.54/0.23 | `b4c4a0a` | bench-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `dispatch` workers=1 streams=1 shared/join | 6077 | 6077–6372 | 5719/9684/13971 | 0.67/0.54/0.23 | `b4c4a0a` | bench-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `dispatch` workers=1 streams=1 shared/cell | 5120 | 5120–5434 | 4808/7421/12269 | 0.67/0.54/0.23 | `b4c4a0a` | bench-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `dispatch` workers=1 streams=1 mailbox/join | 15890 | 15890–16081 | 15253/22564/26019 | 0.67/0.54/0.23 | `b4c4a0a` | bench-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `dispatch` workers=1 streams=1 mailbox/cell | 15830 | 15830–16413 | 15163/22313/29635 | 0.67/0.54/0.23 | `b4c4a0a` | bench-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `dispatch` workers=2 streams=4 inline/join | 936 | 936–1076 | 510/2744/8763 | 0.70/0.54/0.23 | `b4c4a0a` | bench-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `dispatch` workers=2 streams=4 shared/join | 6600 | 6600–6869 | 24998/37496/45358 | 0.70/0.54/0.23 | `b4c4a0a` | bench-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `dispatch` workers=2 streams=4 mailbox/join | 43831 | 43831–47506 | 84497/818338/8403135 | 0.70/0.54/0.23 | `b4c4a0a` | bench-01a27fa0 / n4d-standard-8 / EPYC 9B45 |

| scenario / settings | min nsPerOp | range | min p50/p99/p999 ns | load (1/5/15) | measured on | device |
| --- | --- | --- | --- | --- | --- | --- |
| `lifecycle-join` workers=1 streams=1 | 1269 | 1269–1303 | 341/2354/5067 | 0.70/0.54/0.23 | `b4c4a0a` | bench-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `lifecycle-join` workers=2 streams=4 | 674 | 674–813 | 320/2403/5128 | 0.70/0.54/0.23 | `b4c4a0a` | bench-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `lifecycle-rawcell` workers=1 streams=1 | 2323 | 2323–2408 | 2103/2714/10575 | 0.70/0.54/0.23 | `b4c4a0a` | bench-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `lifecycle-rawcell` workers=2 streams=4 | 3313 | 3313–3504 | 11747/24386/33370 | 0.70/0.54/0.23 | `b4c4a0a` | bench-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `lifecycle-outcome` workers=1 streams=1 | 1054 | 1054–1108 | 271/2223/5799 | 0.70/0.54/0.23 | `b4c4a0a` | bench-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `lifecycle-outcome` workers=2 streams=4 | 635 | 635–766 | 270/2484/4177 | 0.70/0.54/0.23 | `b4c4a0a` | bench-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `lifecycle-spawn-cancel` workers=1 streams=1 | 13432 | 13432–13886 | 13060/18978/22764 | 0.70/0.54/0.23 | `b4c4a0a` | bench-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `lifecycle-spawn-cancel` workers=2 streams=4 | 12468 | 12468–12697 | 47772/64647/96726 | 0.70/0.54/0.23 | `b4c4a0a` | bench-01a27fa0 / n4d-standard-8 / EPYC 9B45 |

### 13.4 Fixed-worker matched-worker executors (`echo-b4c4a0a.txt`, executor suite)

`--suite executor --peer-carriers 1,2,4,8 --iterations 1000` produced 54 `exec|` rows, 25 `execpair|`
rows and 6 `execsummary|` rows, all `topology=local`, commit `b4c4a0a`, device
`bench-01a27fa0 / n4d-standard-8 / AMD EPYC 9B45`; `execsummary|` records Node `v24.22.3`, Tokio
`1.54.2`, `pinning=0-7`, `cores=8`. LeanIn rows are `flavor=cps` with `workers=carriers=P`; Tokio
`multi_thread` runs at matched `P`, Tokio `current_thread` and Node `single_thread` only at `P=1`;
Node runs only `spawn-join`, `channel` and `timer`; `cross-worker-wake` requires `P>=2`. All rows
below are single invocations (`iterations=1000`) and carry their load and device.

| shape | workers/carriers | peer | flavor | min nsPerOp | p50/p99/p999 ns | load (1/5/15) | measured on | device |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| `spawn-join` | 1/1 | `leanin` | `cps` | 5926 | 4807/8593/17967 | 0.70/0.54/0.23 | `b4c4a0a` | bench-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `spawn-join` | 1/1 | `tokio` | `current_thread` | 595 | na/na/na | 0.70/0.54/0.23 | `b4c4a0a` | bench-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `spawn-join` | 1/1 | `tokio` | `multi_thread` | 6307 | na/na/na | 0.70/0.54/0.23 | `b4c4a0a` | bench-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `spawn-join` | 1/1 | `node` | `single_thread` | 287 | na/na/na | 0.70/0.54/0.23 | `b4c4a0a` | bench-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `channel` | 1/1 | `leanin` | `cps` | 1671 | 521/2654/7231 | 0.70/0.54/0.23 | `b4c4a0a` | bench-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `channel` | 1/1 | `tokio` | `current_thread` | 76 | na/na/na | 0.70/0.54/0.23 | `b4c4a0a` | bench-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `channel` | 1/1 | `tokio` | `multi_thread` | 72 | na/na/na | 0.70/0.54/0.23 | `b4c4a0a` | bench-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `channel` | 1/1 | `node` | `single_thread` | 425 | na/na/na | 0.70/0.54/0.23 | `b4c4a0a` | bench-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `mutex` | 1/1 | `leanin` | `cps` | 1316 | 211/2204/5889 | 0.70/0.54/0.23 | `b4c4a0a` | bench-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `mutex` | 1/1 | `tokio` | `current_thread` | 44 | na/na/na | 0.70/0.54/0.23 | `b4c4a0a` | bench-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `mutex` | 1/1 | `tokio` | `multi_thread` | 39 | na/na/na | 0.70/0.54/0.23 | `b4c4a0a` | bench-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `semaphore` | 1/1 | `leanin` | `cps` | 1291 | 210/2164/4517 | 0.70/0.54/0.23 | `b4c4a0a` | bench-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `semaphore` | 1/1 | `tokio` | `current_thread` | 40 | na/na/na | 0.70/0.54/0.23 | `b4c4a0a` | bench-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `semaphore` | 1/1 | `tokio` | `multi_thread` | 35 | na/na/na | 0.70/0.54/0.23 | `b4c4a0a` | bench-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `timer` | 1/1 | `leanin` | `cps` | 2556 | 1993/2814/8022 | 0.70/0.54/0.23 | `b4c4a0a` | bench-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `timer` | 1/1 | `tokio` | `current_thread` | 2078085 | na/na/na | 0.70/0.54/0.23 | `b4c4a0a` | bench-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `timer` | 1/1 | `tokio` | `multi_thread` | 2095617 | na/na/na | 0.70/0.54/0.23 → 0.64/0.54/0.23 | `b4c4a0a` | bench-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `timer` | 1/1 | `node` | `single_thread` | 1068146 | na/na/na | 0.64/0.54/0.23 | `b4c4a0a` | bench-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `spawn-join` | 2/2 | `leanin` | `cps` | 5956 | 4927/9184/14342 | 0.64/0.54/0.23 | `b4c4a0a` | bench-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `spawn-join` | 2/2 | `tokio` | `multi_thread` | 6206 | na/na/na | 0.64/0.54/0.23 | `b4c4a0a` | bench-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `cross-worker-wake` | 2/2 | `leanin` | `cps` | 23263 | 21382/31077/61302 | 0.64/0.54/0.23 | `b4c4a0a` | bench-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `cross-worker-wake` | 2/2 | `tokio` | `multi_thread` | 6962 | na/na/na | 0.64/0.54/0.23 | `b4c4a0a` | bench-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `channel` | 2/2 | `leanin` | `cps` | 1626 | 520/2674/4256 | 0.64/0.54/0.23 | `b4c4a0a` | bench-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `channel` | 2/2 | `tokio` | `multi_thread` | 75 | na/na/na | 0.64/0.54/0.23 | `b4c4a0a` | bench-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `mutex` | 2/2 | `leanin` | `cps` | 1326 | 211/2183/12710 | 0.64/0.54/0.23 | `b4c4a0a` | bench-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `mutex` | 2/2 | `tokio` | `multi_thread` | 38 | na/na/na | 0.64/0.54/0.23 | `b4c4a0a` | bench-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `semaphore` | 2/2 | `leanin` | `cps` | 1305 | 210/2274/6960 | 0.64/0.54/0.23 | `b4c4a0a` | bench-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `semaphore` | 2/2 | `tokio` | `multi_thread` | 35 | na/na/na | 0.64/0.54/0.23 | `b4c4a0a` | bench-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `timer` | 2/2 | `leanin` | `cps` | 2589 | 2013/3014/17597 | 0.64/0.54/0.23 | `b4c4a0a` | bench-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `timer` | 2/2 | `tokio` | `multi_thread` | 2092850 | na/na/na | 0.64/0.54/0.23 | `b4c4a0a` | bench-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `spawn-join` | 4/4 | `leanin` | `cps` | 5912 | 4887/8222/16575 | 0.64/0.54/0.23 | `b4c4a0a` | bench-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `spawn-join` | 4/4 | `tokio` | `multi_thread` | 6541 | na/na/na | 0.64/0.54/0.23 | `b4c4a0a` | bench-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `cross-worker-wake` | 4/4 | `leanin` | `cps` | 26136 | 23976/36224/78858 | 0.64/0.54/0.23 | `b4c4a0a` | bench-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `cross-worker-wake` | 4/4 | `tokio` | `multi_thread` | 6847 | na/na/na | 0.64/0.54/0.23 | `b4c4a0a` | bench-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `channel` | 4/4 | `leanin` | `cps` | 1669 | 511/2684/11016 | 0.64/0.54/0.23 | `b4c4a0a` | bench-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `channel` | 4/4 | `tokio` | `multi_thread` | 73 | na/na/na | 0.59/0.53/0.23 | `b4c4a0a` | bench-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `mutex` | 4/4 | `leanin` | `cps` | 1298 | 210/2053/4848 | 0.59/0.53/0.23 | `b4c4a0a` | bench-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `mutex` | 4/4 | `tokio` | `multi_thread` | 44 | na/na/na | 0.59/0.53/0.23 | `b4c4a0a` | bench-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `semaphore` | 4/4 | `leanin` | `cps` | 1317 | 211/2043/4487 | 0.59/0.53/0.23 | `b4c4a0a` | bench-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `semaphore` | 4/4 | `tokio` | `multi_thread` | 38 | na/na/na | 0.59/0.53/0.23 | `b4c4a0a` | bench-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `timer` | 4/4 | `leanin` | `cps` | 2597 | 2023/2975/14903 | 0.59/0.53/0.23 | `b4c4a0a` | bench-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `timer` | 4/4 | `tokio` | `multi_thread` | 2096168 | na/na/na | 0.59/0.53/0.23 | `b4c4a0a` | bench-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `spawn-join` | 8/8 | `leanin` | `cps` | 5938 | 4888/9074/14392 | 0.59/0.53/0.23 | `b4c4a0a` | bench-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `spawn-join` | 8/8 | `tokio` | `multi_thread` | 7622 | na/na/na | 0.59/0.53/0.23 | `b4c4a0a` | bench-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `cross-worker-wake` | 8/8 | `leanin` | `cps` | 39621 | 37756/56175/68373 | 0.59/0.53/0.23 | `b4c4a0a` | bench-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `cross-worker-wake` | 8/8 | `tokio` | `multi_thread` | 7391 | na/na/na | 0.59/0.53/0.23 | `b4c4a0a` | bench-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `channel` | 8/8 | `leanin` | `cps` | 1724 | 521/2624/21593 | 0.59/0.53/0.23 | `b4c4a0a` | bench-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `channel` | 8/8 | `tokio` | `multi_thread` | 88 | na/na/na | 0.59/0.53/0.23 | `b4c4a0a` | bench-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `mutex` | 8/8 | `leanin` | `cps` | 1290 | 210/2173/3165 | 0.59/0.53/0.23 | `b4c4a0a` | bench-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `mutex` | 8/8 | `tokio` | `multi_thread` | 42 | na/na/na | 0.59/0.53/0.23 | `b4c4a0a` | bench-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `semaphore` | 8/8 | `leanin` | `cps` | 1357 | 210/2063/4507 | 0.59/0.53/0.23 | `b4c4a0a` | bench-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `semaphore` | 8/8 | `tokio` | `multi_thread` | 38 | na/na/na | 0.59/0.53/0.23 | `b4c4a0a` | bench-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `timer` | 8/8 | `leanin` | `cps` | 2627 | 2043/3045/14111 | 0.59/0.53/0.23 | `b4c4a0a` | bench-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `timer` | 8/8 | `tokio` | `multi_thread` | 2106355 | na/na/na | 0.59/0.53/0.23 | `b4c4a0a` | bench-01a27fa0 / n4d-standard-8 / EPYC 9B45 |

Same-cycle `execpair|` ratios (peer ns/op ÷ LeanIn ns/op from the same cycle; never a
cross-invocation multiplier): `spawn-join` Tokio `current_thread` `0.100`, Tokio `multi_thread`
`1.042–1.284` (P=1/2/4/8: 1.064/1.042/1.106/1.284), Node `0.048`; `channel` Tokio
`current_thread` `0.045`, Tokio `multi_thread` `0.043–0.051` (0.043/0.046/0.044/0.051), Node
`0.254`; `cross-worker-wake` Tokio `multi_thread` `0.187–0.299` (0.299/0.262/0.187 at P=2/4/8);
`mutex` Tokio `current_thread` `0.033`, Tokio `multi_thread` `0.029–0.034`; `semaphore` Tokio
`current_thread` `0.031`, Tokio `multi_thread` `0.027–0.029`; `timer` has no `execpair|` row
(`timer-clock-mismatch`). Skip notes on stderr totaled 45: 4 `cross-worker-wake` at `carriers=1`
(all peers), 18 Tokio `current_thread` at P=2/4/8, 18 Node `single_thread` at P=2/4/8, 2 Node
`mutex`/`semaphore` at P=1 (`shape-unsupported`), and 3 `timer-clock-mismatch` notes (Tokio
`current_thread`, Tokio `multi_thread`, Node `single_thread`). Timer `exec|` rows exist for all
peers; no timer `execpair|` row is emitted.

### 13.5 Fixed-worker echo cycles (`echo-b4c4a0a.txt`)

**Local cycle (`topology=local`).** Compiled client, `ROUNDS=9 CONNS=8 REQS=10000 PAYLOAD=1024`
(`rounds=80000`), three paired cycles per mode (`pairs=3`), LeanIn `--lean-workers 2` (2/2), Tokio
`multi_thread --tokio-workers 2` (2/2), Node (1/1), ceiling (1/1), loopback `127.0.0.1`, commit
`b4c4a0a`, device `bench-01a27fa0 / n4d-standard-8 / AMD EPYC 9B45` (kernel `6.18.64`, Node
v24.22.3, Tokio 1.54.2). Minima are selections within the mode's paired cycles; ratio ranges are the
same-cycle peer/LeanIn rps ratios emitted in `pair|` rows (above 1 means LeanIn is slower), never
cross-invocation ratios.

| topology | mode | pairs | LeanIn min rps (2/2) | Node min rps (1/1) / ratio range | Tokio min rps (2/2) / ratio range | ceiling min rps (1/1) / ratio range | load (1/5/15) | measured on | device |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| `local` | `async` | 3 | 84185.8 | 164026.7 / 1.948–2.020 | 380452.7 / 4.519–4.552 | 789900.5 / 9.265–9.500 | 0.59–1.14/0.53–0.66/0.23–0.28 | `b4c4a0a` | bench-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `local` | `cps` | 3 | 42070.4 | 156862.7 / 3.371–3.729 | 381564.9 / 7.516–9.070 | 794460.9 / 15.444–18.884 | 0.70–1.14/0.55–0.66/0.24–0.28 | `b4c4a0a` | bench-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `local` | `vm` | 3 | 75623.9 | 158672.6 / 2.027–2.242 | 386625.6 / 4.896–5.119 | 795956.2 / 10.079–10.598 | 0.70–2.17/0.55–0.88/0.24–0.35 | `b4c4a0a` | bench-01a27fa0 / n4d-standard-8 / EPYC 9B45 |

**Two-worker same-host cycle (`topology=two-worker` label).** Started
`bench/run.sh --serve --bind-host 0.0.0.0 --lean-workers 2 --tokio-workers 2` and then ran
`--server-host 127.0.0.1 --client compiled --lean-workers 2 --tokio-workers 2` with `ROUNDS=3
CONNS=8 REQS=10000 PAYLOAD=1024`; the serve line is `serve|host=0.0.0.0|ports=8391,8395,8396,8392,8393,8394|commit=b4c4a0a|leanWorkers=2|leanCarriers=2|tokioFlavor=multi_thread|tokioWorkers=2|nodeWorkers=1|bindHost=0.0.0.0|topology=two-worker`.
The `0.0.0.0` bind maps to IPv6 dual-stack `::` in `Runtime.Listener.bind`; the client connected to
loopback `127.0.0.1`. ROUNDS=3 gave one paired cycle per mode (`pairs=1`); the summary records
`node=unobserved` because `--server-host` does not observe the server's Node version. This is a
separate server/client process pair on the same worker, not two hosts; **true separate-host echo was
not run** (it requires a second host or worker). Ratios are that cycle's same-invocation `pair|`
ratios (peer/LeanIn rps).

| topology | mode | pairs | LeanIn min rps (2/2) | Node min rps (1/1) / ratio | Tokio min rps (2/2) / ratio | ceiling min rps (1/1) / ratio | load (1/5/15) | measured on | device |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| `two-worker` (same host) | `async` | 1 | 84732.5 | 177687.6 / 2.097 | 388088.5 / 4.580 | 792675.2 / 9.355 | 2.17/0.88/0.35 | `b4c4a0a` | bench-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `two-worker` (same host) | `cps` | 1 | 52512.2 | 171076.8 / 3.258 | 388143.9 / 7.391 | 776971.8 / 14.796 | 2.17/0.88/0.35 | `b4c4a0a` | bench-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `two-worker` (same host) | `vm` | 1 | 79555.1 | 181278.4 / 2.279 | 376038.1 / 4.727 | 784359.8 / 9.859 | 2.08–2.17/0.88/0.35 | `b4c4a0a` | bench-01a27fa0 / n4d-standard-8 / EPYC 9B45 |

### 13.6 Fixed-worker perf-stat sidecar (`perfstat-b4c4a0a.txt`)

`perf` 7.3.5 was supplied through `nix shell nixpkgs#perf` with
`/proc/sys/kernel/perf_event_paranoid=2`. The worker VM exposes no supported `cycles`/`instructions`
PMU events: `perf stat -e cycles -x, -- true` and `perf stat -e cycles:u,instructions:u -x, -- true`
both reported `Error: No supported events found. The cycles:u event is not supported.`. Software
events `task-clock,context-switches,page-faults` work individually, but the shared `perfstat|`
preflight requires the `cycles` probe, so all 16 wrapped invocations emitted
`status=unavailable|reason=perf-failed` with `cycles=na|instructions=na|contextSwitches=na|pageFaults=na|rssKb=na`;
no counters were fabricated and `/usr/bin/time` is absent (hence `rssKb=na`). The `perfstat|` grammar
itself carries no commit or load field; the enclosing stdout records carry the commit, device and
load shown below.

| stream | lines | scenarios | status / reason | cycles/instructions/contextSwitches/pageFaults | rssKb | enclosing commit | device | load (1/5/15) |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| `runtime-b4c4a0a.txt` (`--perf-stat`) | 9 | `calibration` 3, `carrier-scaling` 4, `worker0-contention` 1, `wake-cross-worker` 1 | `unavailable` / `perf-failed` (all) | na/na/na/na | `na` | `b4c4a0a` | bench-01a27fa0 / n4d-standard-8 / EPYC 9B45 | 0.67/0.54/0.23 |
| `dispatch-b4c4a0a.txt` (`--perf-stat`) | 7 | `dispatch` 6, `lifecycle-spawn-cancel` 1 | `unavailable` / `perf-failed` (all) | na/na/na/na | `na` | `b4c4a0a` | bench-01a27fa0 / n4d-standard-8 / EPYC 9B45 | 0.70/0.54/0.23 |

The local smoke on `2780314` (§13.15) has 3 `perfstat|` lines with `status=ok` (cycles 120626317,
146737213, 130426619; instructions 179357986, 182248918, 180427954; contextSwitches 0; pageFaults
2137, 2795, 2836; rssKb `na`) on host `guanyin / Ryzen 9 7950X3D`, which exposes PMU events; those
remain local instrument-only records and are not fixed-worker counters. A fixed-worker
hardware-counter run requires a host or VM exposing `cycles`/`instructions` PMU events.

### 13.7 Fixed-worker campaign limits

- **Perf counters unavailable on `bench-01a27fa0`.** All 16 fixed-worker `perfstat|` lines are
  `status=unavailable|reason=perf-failed` because `perf` reports no supported `cycles`/`instructions`
  PMU events; software events `task-clock,context-switches,page-faults` work individually.
  `rssKb=na` because `/usr/bin/time` is absent. The local smoke's 3 `status=ok` rows are the only
  `status=ok` counters shipped here and are instrument-only.
- **True separate-host echo not recorded.** The two-worker echo cycle is a same-host loopback
  `--serve`/`--server-host` run with separate server and client processes on one worker
  (`--bind-host 0.0.0.0` maps to IPv6 dual-stack `::`; client connects to `127.0.0.1`;
  `node=unobserved` in the client summary). True separate-host echo needs a second host or worker
  and remains an open requirement.
- **No cross-invocation ratios.** Repeat=3 summaries are minima and ranges within one stream;
  echo `pair|` and executor `execpair|` ratios are same-cycle quantities only, and no multiplier is
  claimed across invocations or across the two campaigns. The local smoke remains instrument-only.
- **Timer clock mismatch.** LeanIn `timer` uses the virtual `HarnessClock` with no live wait while
  Tokio and Node use live ~1 ms timers; timer `exec|` rows exist but no timer `execpair|` row is
  emitted (3 `timer-clock-mismatch` skip notes), and timer is excluded from `execsummary|` minima.
- **Echo executor skip notes.** The 45 skip notes correspond to the carrier/flavor rules and timer
  mismatch recorded in §13.4; no row is emitted for a skipped arm.
- **Outcome-cell local baseline.** The `dispatch`/`lifecycle-outcome` `cell` outcome is the local
  `Std.Mutex` waiter-list single-assignment cell in `PerfDispatch.lean`, not a public runtime
  primitive.
- **Perfstat-wrapped repeat=1 stdout duplicates.** The runtime and dispatch streams include 6 and 7
  repeat=1 stdout rows from the perfstat-wrapped invocations; they are named in §13.2–§13.3 and
  excluded from repeat=3 minima/ranges.

### 13.8 Local shared-host smoke on 2780314

This section records the benchmark coverage added for 0.21.0 and a local shared-host instrument smoke
run measured on commit `2780314539dd96202297f55e747a74e0b4edd310` (`2780314`) on 2026-12-17. Raw records
are in [`smoke-runtime-2780314.txt`](../bench/results/smoke-runtime-2780314.txt),
[`smoke-dispatch-2780314.txt`](../bench/results/smoke-dispatch-2780314.txt),
[`smoke-echo-2780314.txt`](../bench/results/smoke-echo-2780314.txt) and
[`smoke-perfstat-2780314.txt`](../bench/results/smoke-perfstat-2780314.txt); provenance and setup notes
are in [`bench/results/campaign-smoke-2780314.md`](../bench/results/campaign-smoke-2780314.md). The
record grammar, optional-field order, latency rule, `perfstat|` sidecar and driver options are in
[`bench/PROTOCOL.md`](../bench/PROTOCOL.md).

**Provenance.** Shared workstation host `guanyin`, local (no cloud worker or zone), 32 logical CPUs
online `0-31`, AMD Ryzen 9 7950X3D 16-Core Processor, kernel `6.18.67`, NixOS 27.05, unpinned
`pinning=0-31` on every record. The runtime and dispatch smoke records were taken at loads
`15.67–33.05 / 6.42–11.31 / 4.48–6.16`; the echo smoke records were taken at loads
`35.29–44.52 / 12.14–16.16 / 6.45–7.94` (1/5/15-minute load averages from the same files). Every row
below names its measured commit, device and load; values are single-invocation readings from the smoke
files, not a fixed-worker campaign and not ratio claims.

**Method notes.** The runtime smoke ran `--iterations 50 --repeats 1 --pin-cpus none` over the new
`carrier-scaling`, `worker0-contention` and `wake-*` scenarios plus a `--latency` check of the
existing `cross-worker-wake` in `async`; every scenario in the new set always records
`carriers`, `waiters`/`stage`/`saturator` as applicable, `samples=50` and nearest-rank
`p50Ns`/`p99Ns`/`p999Ns` after `loadAfter`. The 20 `calibration` control records in
`smoke-runtime-2780314.txt` are host/instrument controls, not targets. The dispatch smoke ran 50
iterations at `workers=1 streams=1` for all three variants × both outcome cells, at `workers=2
streams=2` for the three variants with `outcomeCell=join`, and the four lifecycle scenarios at
`workers=1 streams=1`; every record carries `samples=50` and `dispatched`/`completed` equal to 50.
The dispatch variants are `inline` (handler body runs in the stream step on its carrier), `shared`
(handler body is spawned through the shared inject so any carrier may run it), and `mailbox`
(request offered to a capacity-1 `Runtime.ParkedLane.Home` attached through
`Runtime.ParkedLane.attach`, awaiting its `Ticket`); outcome cells are `join` (`Task.Join`) and
`cell` (the local `Std.Mutex` waiter-list single-assignment baseline described below).
The executor suite smoke used `--peer-carriers 1,2 --iterations 20`, with LeanIn `perfBench`
`--carriers P --latency`, Tokio `tokio-exec` current_thread/multi_thread at matched `P` where the
runtime has it, and Node `single_thread` at `P=1` on `spawn-join`, `channel` and `timer`; all
executor rows are `topology=local`. The echo smoke ran `ROUNDS=1 CONNS=2 REQS=100 PAYLOAD=64`
(`rounds=200`) with compiled client in local mode and in a two-step `--serve`/`--server-host` loopback
run; both are two-worker topologies in the line grammar (`--lean-workers 2`,
`--tokio-workers 2`; Node/ceiling `1`). The `perfstat|` smoke ran the two `--perf-stat` invocations
under `nix shell nixpkgs#perf` (with `LD_LIBRARY_PATH=.lake/build/lib`); `/usr/bin/time` is absent on
this host, so `rssKb=na`.

### 13.9 Local smoke exact commands run

From the repository root on the built tree at commit `2780314`:

```bash
{ \
  bash bench/runtime.sh --scenario carrier-scaling --mode cps --carriers 1,2,4,8 --waiters 1 --iterations 50 --repeats 1 --pin-cpus none; \
  bash bench/runtime.sh --scenario worker0-contention --mode cps --carriers 2 --saturator off --iterations 50 --repeats 1 --pin-cpus none; \
  bash bench/runtime.sh --scenario worker0-contention --mode cps --carriers 2 --saturator on --saturator-spins 10000 --iterations 50 --repeats 1 --pin-cpus none; \
  for sc in wake-same-carrier wake-cross-worker wake-owner-lane wake-timer; do \
    c=2; [ "$sc" = wake-same-carrier ] && c=1; \
    for st in full park placement wake; do \
      bash bench/runtime.sh --scenario "$sc" --mode cps --carriers "$c" --waiters 1 --stage "$st" --iterations 50 --repeats 1 --pin-cpus none; \
    done; \
  done; \
  bash bench/runtime.sh --scenario cross-worker-wake --mode async --carriers 2 --iterations 50 --repeats 1 --pin-cpus none --latency; \
} > bench/results/smoke-runtime-2780314.txt 2>/tmp/smoke-runtime.err
```

```bash
{ \
  bash bench/dispatch.sh --scenario dispatch --variant all --outcome-cell all --workers 1 --streams 1 --iterations 50 --repeats 1 --pin-cpus none; \
  bash bench/dispatch.sh --scenario dispatch --variant all --outcome-cell join --workers 2 --streams 2 --iterations 50 --repeats 1 --pin-cpus none; \
  for sc in lifecycle-join lifecycle-rawcell lifecycle-outcome lifecycle-spawn-cancel; do \
    bash bench/dispatch.sh --scenario "$sc" --workers 1 --streams 1 --iterations 50 --repeats 1 --pin-cpus none; \
  done; \
} > bench/results/smoke-dispatch-2780314.txt 2>/tmp/smoke-dispatch.err
```

```bash
{ \
  bash bench/run.sh --suite executor --peer-carriers 1,2 --iterations 20; \
  ROUNDS=1 CONNS=2 REQS=100 PAYLOAD=64 bash bench/run.sh --client compiled --lean-workers 2 --tokio-flavor multi_thread --tokio-workers 2; \
} > bench/results/smoke-echo-2780314.txt 2>/tmp/smoke-echo.err
```

```bash
( LD_LIBRARY_PATH=.lake/build/lib bash bench/run.sh --serve --bind-host 127.0.0.1 --lean-workers 2 > /tmp/smoke-serve.out 2>/tmp/smoke-serve.err & echo $! > /tmp/smoke-serve.pid )
for i in $(seq 1 150); do grep -q '^serve|' /tmp/smoke-serve.out 2>/dev/null && break; sleep 0.1; done
ROUNDS=1 CONNS=2 REQS=100 PAYLOAD=64 bash bench/run.sh --server-host 127.0.0.1 --client compiled --lean-workers 2 --tokio-flavor multi_thread --tokio-workers 2 > /tmp/smoke-client.out 2>/tmp/smoke-client.err
kill $(cat /tmp/smoke-serve.pid) 2>/dev/null || true; sleep 0.3; pkill -P $(cat /tmp/smoke-serve.pid) 2>/dev/null || true
cat /tmp/smoke-serve.out >> bench/results/smoke-echo-2780314.txt
cat /tmp/smoke-client.out >> bench/results/smoke-echo-2780314.txt
```

```bash
nix shell nixpkgs#perf -c bash -c 'LD_LIBRARY_PATH=.lake/build/lib bash bench/runtime.sh --scenario wake-same-carrier --mode cps --carriers 1 --waiters 1 --stage full --iterations 20 --repeats 1 --pin-cpus none --perf-stat --perf-stat-out bench/results/smoke-perfstat-2780314.txt' > /tmp/smoke-ps-runtime.out 2>/tmp/smoke-ps-runtime.err
nix shell nixpkgs#perf -c bash -c 'LD_LIBRARY_PATH=.lake/build/lib bash bench/dispatch.sh --scenario lifecycle-join --workers 1 --streams 1 --iterations 20 --repeats 1 --pin-cpus none --perf-stat --perf-stat-out bench/results/smoke-perfstat-2780314.txt' > /tmp/smoke-ps-dispatch.out 2>/tmp/smoke-ps-dispatch.err
```

### 13.10 Local smoke file index

| file | producer | contents |
| --- | --- | --- |
| [`smoke-runtime-2780314.txt`](../bench/results/smoke-runtime-2780314.txt) | `bench/runtime.sh` | 43 `BENCH-RECORD` lines: 20 `calibration` control records plus 23 scenario records (`carrier-scaling` 4, `worker0-contention` 2, four `wake-*` scenarios × 4 stages = 16, one `cross-worker-wake --mode async --latency`), all at commit `2780314`, `pinning=0-31` |
| [`smoke-dispatch-2780314.txt`](../bench/results/smoke-dispatch-2780314.txt) | `bench/dispatch.sh` | 13 `BENCH-RECORD` lines: 9 `dispatch` records (3 variants × 2 outcome cells at `workers=1 streams=1`, 3 variants × `join` at `workers=2 streams=2`) and 4 lifecycle records, all commit `2780314`, `pinning=0-31` |
| [`smoke-echo-2780314.txt`](../bench/results/smoke-echo-2780314.txt) | `bench/run.sh` | 88 lines: 30 `exec\|`, 15 `execpair\|`, 4 `execsummary\|`, 1 `serve\|`, and two echo cycles (each 1 `order\|`, 4 `session\|`, 3 `pair\|`, 11 `summary\|` lines: local and two-worker), commit `2780314` in summaries/serve, `pinning=0-31` |
| [`smoke-perfstat-2780314.txt`](../bench/results/smoke-perfstat-2780314.txt) | `bench/runtime.sh` and `bench/dispatch.sh` (`--perf-stat`) | 3 `perfstat\|` sidecar lines with `status=ok` (calibration cps, wake-same-carrier cps, lifecycle-join cps), `rssKb=na` |
| [`campaign-smoke-2780314.md`](../bench/results/campaign-smoke-2780314.md) | smoke campaign sidecar | provenance, exact commands, load ranges, setup notes, limits and file index for this local smoke |

### 13.11 Local runtime smoke (`smoke-runtime-2780314.txt`)

All rows are mode `cps`, `iterations=50`, `samples=50`, single repeat, commit `2780314`, device
`guanyin / Ryzen 9 7950X3D`, and carry `loadBefore`/`loadAfter` as shown. Latency columns are
`p50Ns/p99Ns/p999Ns`; settings show the scenario's optional inputs (the full optional field order is
in `bench/PROTOCOL.md`).

| scenario | settings | nsPerOp | p50/p99/p999 ns | load (1/5/15) | measured on | device |
| --- | --- | --- | --- | --- | --- | --- |
| `carrier-scaling` | carriers=1 waiters=1 | 351313 | 290353/1563198/1563198 | 15.67/6.42/4.48 | `2780314` | guanyin / Ryzen 9 7950X3D |
| `carrier-scaling` | carriers=2 waiters=1 | 73464 | 50756/742334/742334 | 15.67/6.42/4.48 | `2780314` | guanyin / Ryzen 9 7950X3D |
| `carrier-scaling` | carriers=4 waiters=1 | 354988 | 102655/1854323/1854323 | 15.67/6.42/4.48 | `2780314` | guanyin / Ryzen 9 7950X3D |
| `carrier-scaling` | carriers=8 waiters=1 | 440198 | 191645/2017043/2017043 | 15.67/6.42/4.48 | `2780314` | guanyin / Ryzen 9 7950X3D |
| `worker0-contention` | carriers=2 saturator=0 spins=10000 | 791524 | 841603/1878589/1878589 | 15.67/6.42/4.48 | `2780314` | guanyin / Ryzen 9 7950X3D |
| `worker0-contention` | carriers=2 saturator=1 spins=10000 | 542047 | 115731/10331945/10331945 | 15.67/6.42/4.48 | `2780314` | guanyin / Ryzen 9 7950X3D |
| `wake-same-carrier` | carriers=1 waiters=1 stage=full | 1716847 | 1989140/3535246/3535246 | 15.67/6.42/4.48 | `2780314` | guanyin / Ryzen 9 7950X3D |
| `wake-same-carrier` | carriers=1 waiters=1 stage=park | 95703 | 30128/1174849/1174849 | 15.67/6.42/4.48 | `2780314` | guanyin / Ryzen 9 7950X3D |
| `wake-same-carrier` | carriers=1 waiters=1 stage=placement | 71944 | 1032/15009/15009 | 21.38/7.75/4.93 | `2780314` | guanyin / Ryzen 9 7950X3D |
| `wake-same-carrier` | carriers=1 waiters=1 stage=wake | 207233 | 57349/226692/226692 | 21.38/7.75/4.93 | `2780314` | guanyin / Ryzen 9 7950X3D |
| `wake-cross-worker` | carriers=2 waiters=1 stage=full | 89948 | 47791/1775443/1775443 | 21.38/7.75/4.93 | `2780314` | guanyin / Ryzen 9 7950X3D |
| `wake-cross-worker` | carriers=2 waiters=1 stage=park | 1324793 | 541892/1750294/1750294 | 21.38/7.75/4.93 | `2780314` | guanyin / Ryzen 9 7950X3D |
| `wake-cross-worker` | carriers=2 waiters=1 stage=placement | 1211274 | 3095/20629/20629 | 21.38/7.75/4.93 | `2780314` | guanyin / Ryzen 9 7950X3D |
| `wake-cross-worker` | carriers=2 waiters=1 stage=wake | 192187 | 37221/572772/572772 | 21.38/7.75/4.93 | `2780314` | guanyin / Ryzen 9 7950X3D |
| `wake-owner-lane` | carriers=2 waiters=1 stage=full | 1808810 | 1747570/4954980/4954980 | 21.38/7.75/4.93 | `2780314` | guanyin / Ryzen 9 7950X3D |
| `wake-owner-lane` | carriers=2 waiters=1 stage=park | 894349 | 37692/1368908/1368908 | 21.38/7.75/4.93 | `2780314` | guanyin / Ryzen 9 7950X3D |
| `wake-owner-lane` | carriers=2 waiters=1 stage=placement | 2228934 | 9879/1002370/1002370 | 24.31/8.59/5.21 | `2780314` | guanyin / Ryzen 9 7950X3D |
| `wake-owner-lane` | carriers=2 waiters=1 stage=wake | 345723 | 120930/2445119/2445119 | 24.31/8.59/5.21 | `2780314` | guanyin / Ryzen 9 7950X3D |
| `wake-timer` | carriers=2 waiters=1 stage=full | 675509 | 124677/2900015/2900015 | 24.31/8.59/5.21 | `2780314` | guanyin / Ryzen 9 7950X3D |
| `wake-timer` | carriers=2 waiters=1 stage=park | 377582 | 111552/1570812/1570812 | 24.31/8.59/5.21 | `2780314` | guanyin / Ryzen 9 7950X3D |
| `wake-timer` | carriers=2 waiters=1 stage=placement | 149483 | 5791/44795/44795 | 24.31/8.59/5.21 | `2780314` | guanyin / Ryzen 9 7950X3D |
| `wake-timer` | carriers=2 waiters=1 stage=wake | 275166 | 47741/540580/540580 | 24.31/8.59/5.21 | `2780314` | guanyin / Ryzen 9 7950X3D |
| `cross-worker-wake` (async, `--latency` check) | carriers=2 | 514912 | 363212/2933749/2933749 | 24.31/8.59/5.21 | `2780314` | guanyin / Ryzen 9 7950X3D |

The `--latency` check also emitted its paired `calibration` control (`mode=async`, `samples=50`,
`p50Ns=17313`, `p99Ns=p999Ns=1142437`, load `24.31/8.59/5.21`, commit `2780314`, device
`guanyin / Ryzen 9 7950X3D`), not a runtime target.

### 13.12 Local dispatch and lifecycle smoke (`smoke-dispatch-2780314.txt`)

All rows are mode `cps`, `iterations=50`, `samples=50`, `dispatched`/`completed=50` where present,
single repeat, commit `2780314`, device `guanyin / Ryzen 9 7950X3D`; load is `loadBefore/loadAfter`.
The `cell` outcome is the local `Std.Mutex` waiter-list single-assignment cell baseline, not a runtime
primitive.

| scenario | settings | nsPerOp | p50/p99/p999 ns | load (1/5/15) | measured on | device |
| --- | --- | --- | --- | --- | --- | --- |
| `dispatch` | workers=1 streams=1 inline/join | 24073 | 2535/30428/30428 | 31.14/10.58/5.89 | `2780314` | guanyin / Ryzen 9 7950X3D |
| `dispatch` | workers=1 streams=1 inline/cell | 24374 | 2936/8947/8947 | 31.14/10.58/5.89 | `2780314` | guanyin / Ryzen 9 7950X3D |
| `dispatch` | workers=1 streams=1 shared/join | 20107 | 7053/36419/36419 | 31.14/10.58/5.89 | `2780314` | guanyin / Ryzen 9 7950X3D |
| `dispatch` | workers=1 streams=1 shared/cell | 49377 | 6692/27232/27232 | 31.14/10.58/5.89 | `2780314` | guanyin / Ryzen 9 7950X3D |
| `dispatch` | workers=1 streams=1 mailbox/join | 74437 | 23034/74953/74953 | 31.14/10.58/5.89 | `2780314` | guanyin / Ryzen 9 7950X3D |
| `dispatch` | workers=1 streams=1 mailbox/cell | 25317 | 19257/85723/85723 | 31.14/10.58/5.89 | `2780314` | guanyin / Ryzen 9 7950X3D |
| `dispatch` | workers=2 streams=2 inline/join | 10155 | 2455/15730/15730 | 31.14/10.58/5.89 | `2780314` | guanyin / Ryzen 9 7950X3D |
| `dispatch` | workers=2 streams=2 shared/join | 62212 | 15790/507396/507396 | 31.14/10.58/5.89 → 33.05/11.31/6.16 | `2780314` | guanyin / Ryzen 9 7950X3D |
| `dispatch` | workers=2 streams=2 mailbox/join | 43270 | 24797/689454/689454 | 33.05/11.31/6.16 | `2780314` | guanyin / Ryzen 9 7950X3D |
| `lifecycle-join` | workers=1 streams=1 | 5749 | 571/5220/5220 | 33.05/11.31/6.16 | `2780314` | guanyin / Ryzen 9 7950X3D |
| `lifecycle-rawcell` | workers=1 streams=1 | 8288 | 2906/8747/8747 | 33.05/11.31/6.16 | `2780314` | guanyin / Ryzen 9 7950X3D |
| `lifecycle-outcome` | workers=1 streams=1 | 50366 | 992/100592/100592 | 33.05/11.31/6.16 | `2780314` | guanyin / Ryzen 9 7950X3D |
| `lifecycle-spawn-cancel` | workers=1 streams=1 | 20022 | 13846/80964/80964 | 33.05/11.31/6.16 | `2780314` | guanyin / Ryzen 9 7950X3D |

### 13.13 Local matched-worker executors (`smoke-echo-2780314.txt`, executor suite)

All rows are `iterations=20`, `topology=local`, commit `2780314`, device
`guanyin / Ryzen 9 7950X3D`; columns show cycle index `i`, shape, peer, flavor, `workers/carriers`,
`nsPerOp`, `p50/p99/p999 ns`, and load (1/5/15). LeanIn rows carry latency samples; Tokio and Node
rows carry `na`. No ratio is claimed from these smoke rows. Raw `execpair|` rows are same-cycle
instrument output under the recorded load; `execsummary|` minima are selections over these rows.

| i | shape | peer | flavor | workers/carriers | nsPerOp | p50/p99/p999 ns | load (1/5/15) | measured on | device |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| 1 | `spawn-join` | `leanin` | `cps` | 1/1 | 9495 | 6493/38424/38424 | 35.29/12.14/6.45 | `2780314` | guanyin / Ryzen 9 7950X3D |
| 1 | `spawn-join` | `tokio` | `current_thread` | 1/1 | 1106 | na/na/na | 35.29/12.14/6.45 | `2780314` | guanyin / Ryzen 9 7950X3D |
| 1 | `spawn-join` | `tokio` | `multi_thread` | 1/1 | 435018 | na/na/na | 35.29/12.14/6.45 | `2780314` | guanyin / Ryzen 9 7950X3D |
| 1 | `spawn-join` | `node` | `single_thread` | 1/1 | 2358 | na/na/na | 35.29/12.14/6.45 | `2780314` | guanyin / Ryzen 9 7950X3D |
| 2 | `channel` | `leanin` | `cps` | 1/1 | 3615 | 1703/14107/14107 | 35.29/12.14/6.45 → 37.75/13.03/6.77 | `2780314` | guanyin / Ryzen 9 7950X3D |
| 2 | `channel` | `tokio` | `current_thread` | 1/1 | 568 | na/na/na | 37.75/13.03/6.77 | `2780314` | guanyin / Ryzen 9 7950X3D |
| 2 | `channel` | `tokio` | `multi_thread` | 1/1 | 213 | na/na/na | 37.75/13.03/6.77 | `2780314` | guanyin / Ryzen 9 7950X3D |
| 2 | `channel` | `node` | `single_thread` | 1/1 | 7856 | na/na/na | 37.75/13.03/6.77 | `2780314` | guanyin / Ryzen 9 7950X3D |
| 3 | `mutex` | `leanin` | `cps` | 1/1 | 2753 | 611/6022/6022 | 37.75/13.03/6.77 | `2780314` | guanyin / Ryzen 9 7950X3D |
| 3 | `mutex` | `tokio` | `current_thread` | 1/1 | 138 | na/na/na | 37.75/13.03/6.77 | `2780314` | guanyin / Ryzen 9 7950X3D |
| 3 | `mutex` | `tokio` | `multi_thread` | 1/1 | 135 | na/na/na | 37.75/13.03/6.77 | `2780314` | guanyin / Ryzen 9 7950X3D |
| 4 | `semaphore` | `leanin` | `cps` | 1/1 | 3792 | 1213/12193/12193 | 37.75/13.03/6.77 | `2780314` | guanyin / Ryzen 9 7950X3D |
| 4 | `semaphore` | `tokio` | `current_thread` | 1/1 | 175 | na/na/na | 37.75/13.03/6.77 | `2780314` | guanyin / Ryzen 9 7950X3D |
| 4 | `semaphore` | `tokio` | `multi_thread` | 1/1 | 126 | na/na/na | 37.75/13.03/6.77 | `2780314` | guanyin / Ryzen 9 7950X3D |
| 5 | `timer` | `leanin` | `cps` | 1/1 | 7029 | 4178/39205/39205 | 37.75/13.03/6.77 | `2780314` | guanyin / Ryzen 9 7950X3D |
| 5 | `timer` | `tokio` | `current_thread` | 1/1 | 2285008 | na/na/na | 37.75/13.03/6.77 | `2780314` | guanyin / Ryzen 9 7950X3D |
| 5 | `timer` | `tokio` | `multi_thread` | 1/1 | 2335825 | na/na/na | 37.75/13.03/6.77 | `2780314` | guanyin / Ryzen 9 7950X3D |
| 5 | `timer` | `node` | `single_thread` | 1/1 | 1241822 | na/na/na | 37.75/13.03/6.77 | `2780314` | guanyin / Ryzen 9 7950X3D |
| 6 | `spawn-join` | `leanin` | `cps` | 2/2 | 10171 | 7264/43292/43292 | 37.75/13.03/6.77 | `2780314` | guanyin / Ryzen 9 7950X3D |
| 6 | `spawn-join` | `tokio` | `multi_thread` | 2/2 | 650077 | na/na/na | 37.75/13.03/6.77 | `2780314` | guanyin / Ryzen 9 7950X3D |
| 7 | `cross-worker-wake` | `leanin` | `cps` | 2/2 | 124515 | 61016/1257215/1257215 | 37.75/13.03/6.77 | `2780314` | guanyin / Ryzen 9 7950X3D |
| 7 | `cross-worker-wake` | `tokio` | `multi_thread` | 2/2 | 702590 | na/na/na | 37.75/13.03/6.77 → 40.01/13.91/7.09 | `2780314` | guanyin / Ryzen 9 7950X3D |
| 8 | `channel` | `leanin` | `cps` | 2/2 | 2708 | 972/11602/11602 | 40.01/13.91/7.09 | `2780314` | guanyin / Ryzen 9 7950X3D |
| 8 | `channel` | `tokio` | `multi_thread` | 2/2 | 361 | na/na/na | 40.01/13.91/7.09 | `2780314` | guanyin / Ryzen 9 7950X3D |
| 9 | `mutex` | `leanin` | `cps` | 2/2 | 2790 | 571/6242/6242 | 40.01/13.91/7.09 | `2780314` | guanyin / Ryzen 9 7950X3D |
| 9 | `mutex` | `tokio` | `multi_thread` | 2/2 | 149 | na/na/na | 40.01/13.91/7.09 | `2780314` | guanyin / Ryzen 9 7950X3D |
| 10 | `semaphore` | `leanin` | `cps` | 2/2 | 2771 | 862/5119/5119 | 40.01/13.91/7.09 | `2780314` | guanyin / Ryzen 9 7950X3D |
| 10 | `semaphore` | `tokio` | `multi_thread` | 2/2 | 143 | na/na/na | 40.01/13.91/7.09 | `2780314` | guanyin / Ryzen 9 7950X3D |
| 11 | `timer` | `leanin` | `cps` | 2/2 | 7026 | 4639/35488/35488 | 40.01/13.91/7.09 | `2780314` | guanyin / Ryzen 9 7950X3D |
| 11 | `timer` | `tokio` | `multi_thread` | 2/2 | 2218690 | na/na/na | 40.01/13.91/7.09 | `2780314` | guanyin / Ryzen 9 7950X3D |

No `timer` `execpair|` row was emitted because LeanIn's `timer` uses the virtual `HarnessClock` while
Tokio and Node wait on live ~1 ms timers; the three stderr notes read
`skipped|shape=timer|peer=<peer>|flavor=<flavor>|reason=timer-clock-mismatch`. Node omitted
`mutex`/`semaphore` as unsupported shapes and all peers omitted `cross-worker-wake` at `P=1`; Tokio
`current_thread` and Node `single_thread` ran only at `P=1`, with the corresponding skip notes in
`/tmp/smoke-echo.err` during the run.

### 13.14 Local echo two-worker topology (`smoke-echo-2780314.txt`)

Both cycles used compiled client, `ROUNDS=1 CONNS=2 REQS=100 PAYLOAD=64` (`rounds=200`), loopback
`127.0.0.1`, commit `2780314`, device `guanyin / Ryzen 9 7950X3D`; Node `v24.22.3` and Tokio `1.54.2`
appear in both `summary|` lines. The local cycle used `topology=local`; the two-step cycle started
`bench/run.sh --serve --bind-host 127.0.0.1 --lean-workers 2` and then ran the client with
`--server-host 127.0.0.1`, recording `topology=two-worker` and `node=unobserved` in its summary
because `--server-host` does not observe the server's Node version. The serve record printed was:

```text
serve|host=127.0.0.1|ports=8391,8395,8396,8392,8393,8394|commit=2780314|leanWorkers=2|leanCarriers=2|tokioFlavor=multi_thread|tokioWorkers=1|nodeWorkers=1|bindHost=127.0.0.1|topology=two-worker
```

| topology | arm | mode/peer | workers/carriers | rps | load (1/5/15) | measured on | device |
| --- | --- | --- | --- | --- | --- | --- | --- |
| `local` | A | `async` / `leanin` | 2/2 | 20893.0 | 40.97/14.55/7.33 | `2780314` | guanyin / Ryzen 9 7950X3D |
| `local` | B | `node` / `node` | 1/1 | 17109.0 | 40.97/14.55/7.33 | `2780314` | guanyin / Ryzen 9 7950X3D |
| `local` | C | `tokio` / `tokio` | 2/2 | 18313.9 | 40.97/14.55/7.33 | `2780314` | guanyin / Ryzen 9 7950X3D |
| `local` | D | `ceiling` / `ceiling` | 1/1 | 33760.3 | 40.97/14.55/7.33 | `2780314` | guanyin / Ryzen 9 7950X3D |
| `two-worker` | A | `async` / `leanin` | 2/2 | 17671.5 | 41.69/15.13/7.56 | `2780314` | guanyin / Ryzen 9 7950X3D |
| `two-worker` | B | `node` / `node` | 1/1 | 21005.4 | 41.69/15.13/7.56 → 44.52/16.16/7.94 | `2780314` | guanyin / Ryzen 9 7950X3D |
| `two-worker` | C | `tokio` / `tokio` | 2/2 | 24314.0 | 44.52/16.16/7.94 | `2780314` | guanyin / Ryzen 9 7950X3D |
| `two-worker` | D | `ceiling` / `ceiling` | 1/1 | 15450.2 | 44.52/16.16/7.94 | `2780314` | guanyin / Ryzen 9 7950X3D |

The raw file also carries the same-invocation `pair|` rows; no ratio is claimed from these smoke rows.
The two-worker topology was tested on the same host through loopback `127.0.0.1` with separate server
and client processes, not on two separate machines; the serve process was stopped after the
server-host client run (`kill`, then `pkill -P` of the serve PID).

### 13.15 Local perf-stat sidecar (`smoke-perfstat-2780314.txt`)

Three `perfstat|` lines with `status=ok` were recorded at commit `2780314`, device
`guanyin / Ryzen 9 7950X3D`, on a shared host whose wrapping `bench|` stdout records for those two
invocations (captured to `/tmp/smoke-ps-runtime.out` and `/tmp/smoke-ps-dispatch.out` during the
run, not shipped) read load `44.52/16.16/7.94` (1/5/15-minute); the sidecar grammar itself has no
commit or load field.
`rssKb=na` because `/usr/bin/time` is absent on this host. `perf` was not on the bare PATH, so both
commands ran under `nix shell nixpkgs#perf`; `perf_event_paranoid=2`. These are process-invocation
counters wrapping the whole child (including process startup and host metadata reads), not profiles
of the timed span; no `perf record` profiles were taken for this coverage expansion.

| scenario | mode | status | cycles | instructions | contextSwitches | pageFaults | rssKb | load (1/5/15) | measured on | device |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| `calibration` | `cps` | `ok` | 120626317 | 179357986 | 0 | 2137 | `na` | 44.52/16.16/7.94 | `2780314` | guanyin / Ryzen 9 7950X3D |
| `wake-same-carrier` | `cps` | `ok` | 146737213 | 182248918 | 0 | 2795 | `na` | 44.52/16.16/7.94 | `2780314` | guanyin / Ryzen 9 7950X3D |
| `lifecycle-join` | `cps` | `ok` | 130426619 | 180427954 | 0 | 2836 | `na` | 44.52/16.16/7.94 | `2780314` | guanyin / Ryzen 9 7950X3D |

The first two rows came from `bench/runtime.sh --scenario wake-same-carrier ... --iterations 20
--perf-stat` (calibration control plus the scenario); the third came from
`bench/dispatch.sh --scenario lifecycle-join ... --iterations 20 --perf-stat`.

### 13.16 Limits of this local smoke

- **Local smoke only.** Every row in §13.9–§13.15 is local smoke on shared workstation `guanyin` under
  high concurrent load (1-minute load 15.67–44.52), with `iterations=50` for runtime/dispatch,
  `iterations=20` for the executor suite and a single echo cycle per topology, `repeats=1` (single
  invocation per selection). The fixed-worker campaign for the added shapes is §13.1–§13.7 on
  `b4c4a0a`; its limits are recorded in §13.7 (fixed-worker perf counters unavailable; true
  separate-host echo not run). No ratio is claimed from these local smoke rows.
- **Timer clock mismatch.** LeanIn `perfBench --scenario timer` uses the virtual `HarnessClock` with no
  live wait, while Tokio and Node use live ~1 ms timers; therefore timer `exec|` rows are emitted but
  no timer `execpair|` row is emitted, with `timer-clock-mismatch` skip notes, and timer is excluded
  from `execsummary|` minima.
- **Outcome-cell local baseline.** The `dispatch`/`lifecycle-outcome` `cell` outcome is a local
  single-assignment cell implemented with one `Std.Mutex` and a waiter list in `PerfDispatch.lean`
  (first-wins publish resuming waiters via `resumeShared` deferred items, no thread allocation per
  wait). It is a measured local baseline and not a public runtime primitive; `LeanIn` has no public
  `OutcomeCell`.
- **LeanIn executor `carriers` semantics.** For the single-driver shapes `spawn-join`, `channel`,
  `mutex`, `semaphore` and `timer`, LeanIn constructs the executor with `P` carriers and drives the
  measured loop through one `Runtime.run` call, so `carriers=P` records the configured executor width;
  Tokio `multi_thread` `workers=carriers=P` records its runtime worker threads, and `current_thread`
  and Node `single_thread` are single-worker runtimes (Node at `P=1` and only on `spawn-join`,
  `channel`, `timer`; Node omits `cross-worker-wake`, `mutex`, `semaphore`).
- **Bind-host and topology.** `defuncEcho --bind-host` accepts `127.0.0.1`, `::1`,
  `::ffff:127.0.0.1`, `::`/`[::]` and `0.0.0.0`; `0.0.0.0` maps to IPv6 wildcard `::` with
  `dualStack=true` because `Runtime.Listener.bind` refuses IPv4 wildcard, and other hosts exit 2. The
  two-worker echo smoke used same-host loopback `127.0.0.1` with `--serve` and `--server-host`
  (separate server/client processes, `node=unobserved` in the client summary), not two machines; the
  server was stopped after the run.
- **Counters and profiles.** Hardware counters are `perf stat` totals for the wrapped child invocation
  (not the measured span alone), obtained through `nix shell nixpkgs#perf` because `perf` is not on the
  bare PATH; `perf_event_paranoid=2`; `rssKb=na` because `/usr/bin/time` is absent. No `perf record`
  profiles were taken in this local smoke.

## 14. Indicative handoff and native-sync instrumentation campaign (measured on 2e95c3a)

**§14.1–§14.5 are the preserved indicative/local guanyin record measured on `2e95c3a`; §14.6 adds the
fixed-worker rerun measured on `0ec0edb`.** The `2e95c3a` rows and limits below remain unchanged and
indicative/local; §14.6 records the same core invocations on a fixed cloud worker and claims no
cross-machine ratio or speedup against the local rows.

This section records the indicative handoff and native-sync instrumentation campaign measured on
commit `2e95c3a8859c3ba7c62f70b6897ef8422eeb8346` (`2e95c3a`), with prerequisite commit `bec0b2a`
(the public wake-adapter API: `SharedWake`, `ExternalWorker`, `WakeRegistration` and friends)
merged at `c893760`. The raw records are
[`handoff-dispatch-2e95c3a.txt`](../bench/results/handoff-dispatch-2e95c3a.txt),
[`handoff-matrix-2e95c3a.txt`](../bench/results/handoff-matrix-2e95c3a.txt) and
[`native-sync-2e95c3a.txt`](../bench/results/native-sync-2e95c3a.txt); provenance, exact commands,
coverage, load ranges, observed results, attribution rows and limits are also in
[`campaign-2e95c3a.md`](../bench/results/campaign-2e95c3a.md). The record grammar, optional-field
orders, applicability matrices, driver options and attribution limits are in
[`bench/PROTOCOL.md`](../bench/PROTOCOL.md).

**Provenance and limits stated up front.** Measured on 2026-12-17 on host `guanyin`, a local
machine (no cloud worker or zone) with 32 online logical CPUs, AMD Ryzen 9 7950X3D 16-Core
Processor, kernel `6.18.67` (`#1-NixOS SMP PREEMPT_DYNAMIC @1796515771 x86_64`), NixOS 27.05
(Axolotl). Every invocation used `--pin-cpus none`; every record carries
`cores=32` and `pinning=0-31`. The working tree was clean (`git status --porcelain` empty) at `2e95c3a`
before and after the campaign, each driver invocation passed `--commit
2e95c3a8859c3ba7c62f70b6897ef8422eeb8346`, and every raw record names that commit. Recorded load
ranges (1/5/15-minute) across the campaign were `1.19-4.38 / 2.47-3.23 / 2.78-3.03`: handoff-dispatch
`1.19-3.02 / 2.47-2.80 / 2.78-2.89`, handoff-matrix `2.86-4.38 / 2.77-3.16 / 2.88-3.00`, and
native-sync `3.70-4.28 / 3.08-3.23 / 2.98-3.03` (all measured on `2e95c3a`). Every selection ran one
repeat (`repeats=1`): public handoff-dispatch and handoff-matrix rows and all native-sync rows used
`iterations=200`, and FFI handoff-dispatch rows used `iterations=1000` (all measured on `2e95c3a`).
Timing rows below are printed and compared evidence, never asserted thresholds, and no ratio or
speedup is claimed across invocations or between the public and C-direct attribution columns.

### 14.1 Provenance, exact commands and file index

**Setup.** The campaign ran from the repository root at `2e95c3a` after `nix develop -c lake build
perfDispatch` had succeeded. `M=2e95c3a8859c3ba7c62f70b6897ef8422eeb8346` below; driver stdout was
redirected to the corresponding raw file and driver stderr (skip notes and helper build output) was
captured separately. All commands below are the exact core invocations from
[`campaign-2e95c3a.md`](../bench/results/campaign-2e95c3a.md) (measured on `2e95c3a`).

```bash
M=2e95c3a8859c3ba7c62f70b6897ef8422eeb8346
bash bench/dispatch.sh --scenario handoff-dispatch --mode cps --arm spsc,mpsc,channel,home --lane-path public --wake scheduler --capacity 1,8,64,256 --burst 1 --workers 1 --streams 1 --tail none --iterations 200 --repeats 1 --pin-cpus none --commit "$M"
bash bench/dispatch.sh --scenario handoff-dispatch --mode cps --arm spsc,mpsc,channel,home --lane-path public --wake scheduler --capacity 64 --burst 1,8 --workers 1,2,4 --streams 1,4,16 --tail none --iterations 200 --repeats 1 --pin-cpus none --commit "$M"
bash bench/dispatch.sh --scenario handoff-dispatch --mode cps --arm all --lane-path public --wake all --capacity 8 --burst 1 --workers 2 --streams 4 --tail none --iterations 200 --repeats 1 --pin-cpus none --commit "$M"
bash bench/dispatch.sh --scenario handoff-dispatch --mode cps --arm all --lane-path public --wake scheduler --capacity 8 --burst 8 --workers 2 --streams 4 --tail none,close,drain,cancel --iterations 200 --repeats 1 --pin-cpus none --commit "$M"
bash bench/dispatch.sh --scenario handoff-dispatch --mode cps --arm spsc,mpsc,channel --lane-path public --wake external --capacity 8 --burst 8 --workers 2 --streams 4 --tail none,close,drain,cancel --iterations 200 --repeats 1 --pin-cpus none --commit "$M"
bash bench/dispatch.sh --scenario handoff-dispatch --mode cps --arm spsc,mpsc,channel --lane-path ffi --capacity 1,8,64,256 --burst 1,8 --tail none --iterations 1000 --repeats 1 --pin-cpus none --commit "$M"

bash bench/dispatch.sh --scenario handoff-matrix --mode cps --route pinned-to-shared,shared-to-pinned,external --handoff all --capacity 8,64 --burst 1,8 --workers 2,4 --streams 1,4 --contention off,on --tail none --iterations 200 --repeats 1 --pin-cpus none --commit "$M"
bash bench/dispatch.sh --scenario handoff-matrix --mode cps --route pinned-to-shared,shared-to-pinned,external --handoff all --capacity 8 --burst 1 --workers 2 --streams 1 --contention off --tail none,close,drain,cancel --iterations 200 --repeats 1 --pin-cpus none --commit "$M"

for mode in async cps; do
  bash bench/dispatch.sh --scenario native-sync --mode "$mode" --native-path public,c-direct --family channel,mutex,semaphore --case contention,parked,cancel,close --waiters 1,2,8 --iterations 200 --repeats 1 --pin-cpus none --commit "$M"
done
```

The driver filtered unsupported combinations with stderr skip notes: `handoff-dispatch --wake all`
skipped `home` for `native-poll` and `external`; `--tail none,close,drain,cancel` skipped `cancel`
for `mpsc`/`channel` and non-`none`/`close` tails for `home`; `handoff-matrix` skipped unsupported
route x handoff pairs (`pinned-to-shared` with `mailbox`/`spsc`/`mpsc`, `shared-to-pinned` with
`inline`/`shared`, `external` with `shared`/`mailbox`) and unsupported tail pairs (`inline`/`shared`
only `none`, `mailbox` `none`/`close`, `mpsc` no `cancel`); `native-sync` skipped `close` for
`mutex` and `semaphore`.

**Coverage summary.** All rows name commit `2e95c3a` (`2e95c3a8859c3ba7c62f70b6897ef8422eeb8346`).

- `handoff-dispatch-2e95c3a.txt`: 144 `BENCH-RECORD` lines, arms `spsc` 41 / `mpsc` 39 /
  `channel` 39 / `home` 25; paths `public` 120 / `ffi` 24; wake modes `scheduler` 104 /
  `native-poll` 3 / `external` 13 / `none` 24; capacities `1` 10 / `8` 42 / `64` 82 / `256` 10;
  bursts `1` 74 / `8` 70; workers `1` 64 / `2` 56 / `4` 24; streams `1` 64 / `4` 56 / `16` 24;
  tails `none` 129 / `close` 7 / `drain` 6 / `cancel` 2.
- `handoff-matrix-2e95c3a.txt`: 275 `BENCH-RECORD` lines, routes `pinned-to-shared` 66 /
  `shared-to-pinned` 105 / `external` 104; handoffs `inline` 66 / `shared` 33 / `mailbox` 34 /
  `spsc` 72 / `mpsc` 70; contention `0` 147 / `1` 128; capacities `8` 147 / `64` 128; bursts `1`
  147 / `8` 128; workers `2` 147 / `4` 128; streams `1` 147 / `4` 128; tails `none` 264 /
  `close` 5 / `drain` 4 / `cancel` 2.
- `native-sync-2e95c3a.txt`: 120 `BENCH-RECORD` lines, both `async` and `cps`, families
  `channel` 48 / `mutex` 36 / `semaphore` 36; paths `public` 60 / `c-direct` 60; cases
  `contention` 36 / `parked` 36 / `cancel` 36 / `close` 12; waiters `1` 40 / `2` 40 / `8` 40.

**File index** (all measured on `2e95c3a`).

| file | producer | contents |
| --- | --- | --- |
| [`handoff-dispatch-2e95c3a.txt`](../bench/results/handoff-dispatch-2e95c3a.txt) | `bench/dispatch.sh` (`perfDispatch`) | 144 `BENCH-RECORD` lines covering public `scheduler`/`native-poll`/`external` and `ffi` arms across capacities 1/8/64/256, bursts 1/8, workers 1/2/4, streams 1/4/16 and tails none/close/drain/cancel, all commit `2e95c3a`, `pinning=0-31` |
| [`handoff-matrix-2e95c3a.txt`](../bench/results/handoff-matrix-2e95c3a.txt) | `bench/dispatch.sh` (`perfDispatch`) | 275 `BENCH-RECORD` lines covering `pinned-to-shared`/`shared-to-pinned`/`external` routes, `inline`/`shared`/`mailbox`/`spsc`/`mpsc` handoffs, capacities 8/64, bursts 1/8, workers 2/4, streams 1/4, contention 0/1 and tails none/close/drain/cancel, all commit `2e95c3a`, `pinning=0-31` |
| [`native-sync-2e95c3a.txt`](../bench/results/native-sync-2e95c3a.txt) | `bench/dispatch.sh` (`perfDispatch` + `tests/lane-benchmark/native-sync-direct.lean`) | 120 `BENCH-RECORD` lines in paired public/c-direct order: 60 `async` + 60 `cps`, families channel/mutex/semaphore, cases contention/parked/cancel/close, waiters 1/2/8, all commit `2e95c3a`, `pinning=0-31` |
| [`campaign-2e95c3a.md`](../bench/results/campaign-2e95c3a.md) | campaign sidecar | provenance, commands, coverage, load ranges, observed p50/p99/p999 and attribution rows, limits and file index for this campaign |

### 14.2 Observed handoff-dispatch results (`handoff-dispatch-2e95c3a.txt`)

All rows below are measured on `2e95c3a`; timing values are `nsPerOp / p50Ns / p99Ns / p999Ns` and
are printed/comparison evidence only, not asserted thresholds and not a cross-invocation ratio.

**Minimum `nsPerOp` per path / wake mode / arm (`tail=none`), measured on `2e95c3a`.** Settings are
`workers/streams/capacity/burst`.

| path / wakeMode / arm | settings | nsPerOp / p50Ns / p99Ns / p999Ns | measured on |
| --- | --- | --- | --- |
| ffi / none / channel | 1/1/64/1 | 128 / 80 / 231 / 331 | `2e95c3a` |
| ffi / none / mpsc | 1/1/1/1 | 164 / 120 / 160 / 261 | `2e95c3a` |
| ffi / none / spsc | 1/1/8/1 | 93 / 50 / 131 / 180 | `2e95c3a` |
| public / external / channel | 2/4/8/1 | 5147 / 18575 / 29015 / 43042 | `2e95c3a` |
| public / external / mpsc | 2/4/8/1 | 7277 / 24827 / 75655 / 85122 | `2e95c3a` |
| public / external / spsc | 2/4/8/8 | 12130 / 40487 / 88569 / 173210 | `2e95c3a` |
| public / native-poll / channel | 2/4/8/1 | 7442 / 27432 / 58601 / 63250 | `2e95c3a` |
| public / native-poll / mpsc | 2/4/8/1 | 19080 / 71236 / 143062 / 167980 | `2e95c3a` |
| public / native-poll / spsc | 2/4/8/1 | 14381 / 50195 / 78550 / 83830 | `2e95c3a` |
| public / scheduler / channel | 1/1/256/1 | 6898 / 6492 / 10640 / 17914 | `2e95c3a` |
| public / scheduler / home | 1/4/64/1 | 12547 / 47841 / 63972 / 65465 | `2e95c3a` |
| public / scheduler / mpsc | 1/1/1/1 | 8086 / 7615 / 11632 / 24827 | `2e95c3a` |
| public / scheduler / spsc | 4/4/64/1 | 4715 / 15079 / 29035 / 31430 | `2e95c3a` |

**`spsc`, public `scheduler`, capacity sweep (`workers=1, streams=1, burst=1, tail=none`), measured
on `2e95c3a`.**

| capacity | nsPerOp | p50Ns | p99Ns | p999Ns | measured on |
| --- | --- | --- | --- | --- | --- |
| 1 | 8123 | 7475 | 11332 | 23816 | `2e95c3a` |
| 8 | 8329 | 7574 | 14057 | 27262 | `2e95c3a` |
| 64 | 8794 | 7855 | 13436 | 26601 | `2e95c3a` |
| 256 | 9473 | 8125 | 13455 | 28124 | `2e95c3a` |

**`external` wake tails (`capacity=8, burst=8, workers=2, streams=4`), measured on `2e95c3a`.**

| arm | tail | nsPerOp | p50Ns | p99Ns | p999Ns | measured on |
| --- | --- | --- | --- | --- | --- | --- |
| channel | close | 32582 | 9909 | 20038 | 20889 | `2e95c3a` |
| channel | drain | 15459 | 46568 | 142241 | 587008 | `2e95c3a` |
| channel | none | 10981 | 40708 | 60616 | 75324 | `2e95c3a` |
| mpsc | close | 33465 | 7465 | 15219 | 20188 | `2e95c3a` |
| mpsc | drain | 18816 | 69392 | 117574 | 123435 | `2e95c3a` |
| mpsc | none | 10415 | 39655 | 55516 | 67488 | `2e95c3a` |
| spsc | cancel | 34885 | 5380 | 14898 | 19577 | `2e95c3a` |
| spsc | close | 31787 | 4939 | 12604 | 17172 | `2e95c3a` |
| spsc | drain | 19970 | 58852 | 92827 | 545098 | `2e95c3a` |
| spsc | none | 12130 | 40487 | 88569 | 173210 | `2e95c3a` |

### 14.3 Observed handoff-matrix results (`handoff-matrix-2e95c3a.txt`)

All rows below are measured on `2e95c3a`; timing values are printed/comparison evidence only, not
asserted thresholds and not a cross-invocation ratio.

**Minimum `nsPerOp` per route / handoff (`tail=none`), measured on `2e95c3a`.** Settings are
`workers/streams/capacity/burst`, with contention shown as `cont=`.

| route / handoff | settings | nsPerOp / p50Ns / p99Ns / p999Ns | measured on |
| --- | --- | --- | --- |
| external / inline | 2/1/64/1 cont=0 | 3761 / 3005 / 9888 / 27272 | `2e95c3a` |
| external / mpsc | 2/4/8/1 cont=0 | 7444 / 26651 / 58111 / 66296 | `2e95c3a` |
| external / spsc | 2/4/64/8 cont=0 | 9113 / 28143 / 46880 / 186124 | `2e95c3a` |
| pinned-to-shared / inline | 2/1/8/1 cont=0 | 1372 / 161 / 3487 / 7745 | `2e95c3a` |
| pinned-to-shared / shared | 4/4/64/1 cont=0 | 5971 / 18876 / 46709 / 132032 | `2e95c3a` |
| shared-to-pinned / mailbox | 2/1/8/1 cont=0 | 17075 / 15649 / 22803 / 45957 | `2e95c3a` |
| shared-to-pinned / mpsc | 2/4/8/1 cont=0 | 10838 / 41229 / 65284 / 72428 | `2e95c3a` |
| shared-to-pinned / spsc | 4/4/64/8 cont=0 | 10749 / 39254 / 56607 / 62409 | `2e95c3a` |

**Contention comparison (`capacity=64, burst=1, workers=2, streams=1, tail=none`), measured on
`2e95c3a`.**

| route | handoff | contention | nsPerOp | p50Ns | p99Ns | p999Ns | measured on |
| --- | --- | --- | --- | --- | --- | --- | --- |
| external | inline | 0 | 3761 | 3005 | 9888 | 27272 | `2e95c3a` |
| external | inline | 1 | 14940 | 14317 | 19557 | 43613 | `2e95c3a` |
| pinned-to-shared | inline | 0 | 2123 | 210 | 3757 | 5921 | `2e95c3a` |
| pinned-to-shared | inline | 1 | 3527 | 2094 | 6081 | 12154 | `2e95c3a` |
| pinned-to-shared | shared | 0 | 18074 | 16532 | 30939 | 38453 | `2e95c3a` |
| pinned-to-shared | shared | 1 | 8708 | 7484 | 16401 | 35197 | `2e95c3a` |
| shared-to-pinned | spsc | 0 | 24240 | 23014 | 35547 | 36299 | `2e95c3a` |
| shared-to-pinned | spsc | 1 | 34052 | 32592 | 48212 | 74011 | `2e95c3a` |

**Tails (`workers=2, streams=1, contention=0`), measured on `2e95c3a`.**

| route | handoff | tail | nsPerOp | p50Ns | p99Ns | p999Ns | measured on |
| --- | --- | --- | --- | --- | --- | --- | --- |
| external | mpsc | close | 35705 | 3497 | 8436 | 20759 | `2e95c3a` |
| external | mpsc | drain | 20843 | 20599 | 32502 | 47641 | `2e95c3a` |
| external | spsc | cancel | 36963 | 2675 | 10049 | 24997 | `2e95c3a` |
| external | spsc | close | 39984 | 2725 | 8937 | 42722 | `2e95c3a` |
| external | spsc | drain | 21820 | 20098 | 54725 | 101203 | `2e95c3a` |
| shared-to-pinned | mailbox | close | 60453 | 41219 | 66136 | 74522 | `2e95c3a` |
| shared-to-pinned | mpsc | close | 6408 | 3397 | 12444 | 30728 | `2e95c3a` |
| shared-to-pinned | mpsc | drain | 22399 | 20929 | 35979 | 41119 | `2e95c3a` |
| shared-to-pinned | spsc | cancel | 7433 | 2385 | 6713 | 17343 | `2e95c3a` |
| shared-to-pinned | spsc | close | 6586 | 2725 | 6002 | 9969 | `2e95c3a` |
| shared-to-pinned | spsc | drain | 23049 | 20289 | 33353 | 37331 | `2e95c3a` |

### 14.4 Observed native-sync public versus C-direct attribution (`native-sync-2e95c3a.txt`)

Every row below is measured on `2e95c3a` and each cell is `nsPerOp / p50Ns / p99Ns / p999Ns`.
`public` is the Lean wrapper and machine/carrier choreography; `c-direct` is the standalone helper
calling the native `np_sync_*` core with bare wait nodes. The two columns measure different scopes
(see §14.5) and are attribution rows, not a claimed speedup ratio or asserted threshold.

| mode | family | case | waiters | public | c-direct | measured on |
| --- | --- | --- | --- | --- | --- | --- |
| async | channel | cancel | 1 | 16965 / 7374 / 11432 / 39695 | 1695 / 371 / 761 / 851 | `2e95c3a` |
| async | channel | cancel | 2 | 29756 / 12183 / 26079 / 57580 | 1168 / 251 / 320 / 1392 | `2e95c3a` |
| async | channel | cancel | 8 | 78336 / 36029 / 79531 / 107765 | 2038 / 441 / 651 / 1242 | `2e95c3a` |
| async | channel | close | 1 | 10449 / 4428 / 6703 / 22193 | 934 / 170 / 250 / 1012 | `2e95c3a` |
| async | channel | close | 2 | 15961 / 6733 / 10830 / 26982 | 1172 / 240 / 441 / 1513 | `2e95c3a` |
| async | channel | close | 8 | 48809 / 20359 / 26651 / 41879 | 1895 / 401 / 481 / 1513 | `2e95c3a` |
| async | channel | contention | 1 | 5386 / 2695 / 6813 / 80894 | 5280 / 4679 / 8075 / 8186 | `2e95c3a` |
| async | channel | contention | 2 | 4815 / 1783 / 8216 / 12975 | 6586 / 6022 / 39355 / 579684 | `2e95c3a` |
| async | channel | contention | 8 | 2470 / 931 / 4368 / 7995 | 8263 / 6763 / 717987 / 917958 | `2e95c3a` |
| async | channel | parked | 1 | 16138 / 6682 / 12855 / 27262 | 1129 / 231 / 371 / 1082 | `2e95c3a` |
| async | channel | parked | 2 | 22825 / 11071 / 20248 / 39225 | 1411 / 300 / 411 / 1553 | `2e95c3a` |
| async | channel | parked | 8 | 74072 / 44164 / 77808 / 108988 | 2187 / 501 / 582 / 1253 | `2e95c3a` |
| async | mutex | cancel | 1 | 18282 / 8336 / 13195 / 43834 | 993 / 221 / 261 / 761 | `2e95c3a` |
| async | mutex | cancel | 2 | 31151 / 14778 / 24216 / 57199 | 1485 / 361 / 411 / 842 | `2e95c3a` |
| async | mutex | cancel | 8 | 92588 / 44275 / 91004 / 122644 | 3283 / 762 / 1012 / 1844 | `2e95c3a` |
| async | mutex | contention | 1 | 3977 / 1022 / 4829 / 6773 | 1008 / 191 / 241 / 1222 | `2e95c3a` |
| async | mutex | contention | 2 | 2261 / 501 / 2905 / 8657 | 841 / 190 / 1122 / 3757 | `2e95c3a` |
| async | mutex | contention | 8 | 2128 / 481 / 2715 / 5100 | 3214 / 7054 / 63421 / 83238 | `2e95c3a` |
| async | mutex | parked | 1 | 13110 / 4990 / 7855 / 25068 | 1015 / 251 / 321 / 1152 | `2e95c3a` |
| async | mutex | parked | 2 | 21206 / 8776 / 26180 / 40658 | 1383 / 341 / 811 / 5862 | `2e95c3a` |
| async | mutex | parked | 8 | 49870 / 19347 / 34495 / 46148 | 3577 / 852 / 1012 / 1643 | `2e95c3a` |
| async | semaphore | cancel | 1 | 17554 / 7414 / 13906 / 50166 | 1019 / 210 / 251 / 812 | `2e95c3a` |
| async | semaphore | cancel | 2 | 29540 / 13095 / 30478 / 59043 | 1178 / 240 / 341 / 1022 | `2e95c3a` |
| async | semaphore | cancel | 8 | 87281 / 39485 / 84541 / 104880 | 1977 / 421 / 491 / 1232 | `2e95c3a` |
| async | semaphore | contention | 1 | 3225 / 962 / 4589 / 11502 | 756 / 121 / 171 / 2014 | `2e95c3a` |
| async | semaphore | contention | 2 | 2187 / 672 / 4038 / 4238 | 1178 / 941 / 2264 / 2605 | `2e95c3a` |
| async | semaphore | contention | 8 | 1657 / 321 / 2325 / 4609 | 3067 / 4589 / 46689 / 63882 | `2e95c3a` |
| async | semaphore | parked | 1 | 11407 / 4709 / 7655 / 25649 | 1209 / 280 / 350 / 761 | `2e95c3a` |
| async | semaphore | parked | 2 | 26626 / 8526 / 19597 / 41439 | 1217 / 281 / 341 / 932 | `2e95c3a` |
| async | semaphore | parked | 8 | 51972 / 21080 / 29787 / 52500 | 2564 / 501 / 1423 / 2294 | `2e95c3a` |
| cps | channel | cancel | 1 | 19526 / 9237 / 15550 / 52870 | 1086 / 240 / 281 / 1092 | `2e95c3a` |
| cps | channel | cancel | 2 | 28983 / 13676 / 23434 / 70314 | 1199 / 250 / 351 / 1032 | `2e95c3a` |
| cps | channel | cancel | 8 | 83867 / 42050 / 56819 / 86244 | 2095 / 461 / 642 / 1213 | `2e95c3a` |
| cps | channel | close | 1 | 11305 / 4558 / 6914 / 21842 | 921 / 161 / 260 / 932 | `2e95c3a` |
| cps | channel | close | 2 | 16612 / 6703 / 9468 / 24778 | 1332 / 230 / 531 / 902 | `2e95c3a` |
| cps | channel | close | 8 | 51002 / 20188 / 26831 / 39766 | 2084 / 431 / 531 / 872 | `2e95c3a` |
| cps | channel | contention | 1 | 2428 / 612 / 3647 / 5821 | 5527 / 4568 / 8596 / 15940 | `2e95c3a` |
| cps | channel | contention | 2 | 2126 / 551 / 4549 / 5821 | 6010 / 5641 / 20970 / 485985 | `2e95c3a` |
| cps | channel | contention | 8 | 1795 / 561 / 2245 / 3837 | 8517 / 6442 / 820984 / 1068935 | `2e95c3a` |
| cps | channel | parked | 1 | 15750 / 7064 / 11391 / 23735 | 1080 / 231 / 300 / 731 | `2e95c3a` |
| cps | channel | parked | 2 | 29729 / 17052 / 24777 / 47691 | 1862 / 421 / 712 / 1323 | `2e95c3a` |
| cps | channel | parked | 8 | 196240 / 157821 / 219017 / 267971 | 2392 / 511 / 1062 / 1193 | `2e95c3a` |
| cps | mutex | cancel | 1 | 17092 / 7695 / 33193 / 50316 | 1349 / 290 / 370 / 1032 | `2e95c3a` |
| cps | mutex | cancel | 2 | 26170 / 12724 / 21611 / 62699 | 1167 / 260 / 361 / 1002 | `2e95c3a` |
| cps | mutex | cancel | 8 | 74895 / 38212 / 86946 / 106924 | 2061 / 491 / 681 / 1082 | `2e95c3a` |
| cps | mutex | contention | 1 | 3207 / 481 / 2955 / 5531 | 872 / 110 / 131 / 1943 | `2e95c3a` |
| cps | mutex | contention | 2 | 1489 / 180 / 2315 / 3657 | 872 / 160 / 2194 / 3056 | `2e95c3a` |
| cps | mutex | contention | 8 | 1946 / 350 / 1944 / 2505 | 3673 / 7464 / 68781 / 77217 | `2e95c3a` |
| cps | mutex | parked | 1 | 11593 / 4679 / 8276 / 20970 | 1046 / 251 / 501 / 952 | `2e95c3a` |
| cps | mutex | parked | 2 | 16275 / 6793 / 11853 / 24456 | 1369 / 321 / 400 / 881 | `2e95c3a` |
| cps | mutex | parked | 8 | 47746 / 20199 / 25258 / 40907 | 2216 / 511 / 601 / 1412 | `2e95c3a` |
| cps | semaphore | cancel | 1 | 17756 / 8076 / 15620 / 47450 | 1023 / 230 / 261 / 952 | `2e95c3a` |
| cps | semaphore | cancel | 2 | 29555 / 12494 / 47261 / 99881 | 1167 / 270 / 311 / 1283 | `2e95c3a` |
| cps | semaphore | cancel | 8 | 79142 / 38985 / 88249 / 205011 | 2470 / 471 / 1172 / 42341 | `2e95c3a` |
| cps | semaphore | contention | 1 | 2244 / 330 / 3687 / 4739 | 773 / 110 / 130 / 2034 | `2e95c3a` |
| cps | semaphore | contention | 2 | 1386 / 191 / 1974 / 3677 | 857 / 150 / 231 / 1844 | `2e95c3a` |
| cps | semaphore | contention | 8 | 1147 / 170 / 1583 / 2705 | 3368 / 7454 / 63311 / 72158 | `2e95c3a` |
| cps | semaphore | parked | 1 | 10988 / 4639 / 7825 / 21861 | 956 / 220 / 280 / 1163 | `2e95c3a` |
| cps | semaphore | parked | 2 | 18466 / 7364 / 11381 / 27703 | 1483 / 311 / 561 / 1974 | `2e95c3a` |
| cps | semaphore | parked | 8 | 52865 / 20399 / 51268 / 63241 | 2570 / 581 / 771 / 1664 | `2e95c3a` |

### 14.5 Attribution limits of this campaign

All limits below apply to every row measured on `2e95c3a` in this section.

- **Local host, not fixed-worker.** The campaign ran on the local workstation `guanyin` under shared
  load (1-minute load 1.19-4.38) with `--pin-cpus none`; no cloud worker, zone or fixed machine shape
  was used. Raw records carry `cores=32`, `pinning=0-31`, `kernel=6.18.67` and
  `cpuPlatform=AMD Ryzen 9 7950X3D 16-Core Processor`.
- **Single repeat, 200 iterations (FFI 1000).** Every selection ran once (`repeats=1`); public
  handoff and matrix rows and all native-sync rows used `iterations=200` and FFI rows used
  `iterations=1000`. A single reading is one sample, not a ratio; no paired ratio or speedup claim is
  made across rows or invocations.
- **No perfstat counters or profiles.** `--perf-stat` was not used; no PMU counters or `perf record`
  profiles back these rows.
- **Wake modes.** `scheduler` and `native-poll` public rows use `Runtime.SharedWake` registrations on
  fixed shared workers; `scheduler` parks the owner computation through the carrier scheduler, and
  `native-poll` uses the staged carrier native-poll boundary (`Runtime.Leaf.awaitSignal` +
  `Sched.Executor.setCarrierWake`). `external` rows use `Runtime.ExternalWorker` on one dedicated OS
  thread: MPSC attaches the owner through `Mpsc.attachOwner` with the registration target, SPSC uses
  an explicit `SpscConsumer.deliverWake` pump on the external thread (not an autonomous blocking SPSC
  consumer), and channel spawns a receiver task on the external worker via `ExternalWorker.spawn`
  (no lane-handoff registration). `ExternalWorker` has one short target-local mutex over its
  queue/admission, so a producer may briefly block on that lock; `shutdownAndWait` runs outside the
  timed span after work settles. `home`/mailbox are not supported on `native-poll`/`external`, and
  the external matrix route supports `inline`/`spsc`/`mpsc` only.
- **Tails.** `close` and `cancel` construct a fresh handoff inside the iteration loop before the
  sample timestamp (outside the timed span); `drain` reuses the open handoff. `channel`/`home` have
  no `cancel` tail; `mpsc` close seals data and control before `Mpsc.finish` reaches `.settled`.
- **Native-sync attribution scope.** Public rows measure `Task.Sync.Channel`/`Mutex`/`Semaphore`
  through the Lean wrapper and executor/carrier choreography in `async` (compiled `async def` +
  `awaitOp`) and `cps` (hand-written `Task.EAsync`). C-direct rows measure the standalone helper's
  direct `np_sync_*` calls in `tests/lane-benchmark/native-sync-direct.lean`; the helper re-declares
  the private C ABI names with local result-type mirrors, uses stock Lean tasks for contention, and
  bare native waiter nodes without attached Lean `Waiter` descriptors for parked/cancel/close. C
  calls are synchronous at the C layer, so `async`/`cps` is a pairing label there, not a machine
  distinction. C-direct cancel/parked/close omit the Lean waiter registration and continuation costs
  that public rows include, so those columns are attribution scopes rather than equivalent
  implementations.
- **Compiled async cancel.** In the public `async` cancel case each round uses a fresh primitive and
  the compiled task machine/finalizer settles while the inner `awaitOp` waiter is retired with that
  round's primitive; the record verifies cancellation settlement and cleanup counts without a timing
  threshold.
- **FFI baselines.** `path=ffi` rows are single-thread public Lean FFI baselines
  (`SpscProducer.tryOffer`/`SpscConsumer.tryTake`, `Mpsc.tryOffer`/`takeDataBatch`/`settleInFlight`,
  `Channel.trySend`/`tryRecv`) with `workers=1`, `streams=1`, `wakeMode=none`; they include
  Lean/FFI wrapper overhead and no executor wake.
- **Timing rows are printed evidence.** No contract or driver assertion compares elapsed durations,
  percentiles or ratios against a bound; contract checks cover grammar, field order, knob binding,
  counts, percentile ordering and refusal classes only.

### 14.6 Fixed-worker rerun (measured on `0ec0edb`)

This subsection records the fixed-worker rerun of the same core handoff-dispatch, handoff-matrix and
native-sync invocations, measured on commit `0ec0edbd2dc7423331813827f5e03fbebed9c181` (`0ec0edb`).
The raw records are [`handoff-dispatch-0ec0edb.txt`](../bench/results/handoff-dispatch-0ec0edb.txt),
[`handoff-matrix-0ec0edb.txt`](../bench/results/handoff-matrix-0ec0edb.txt) and
[`native-sync-0ec0edb.txt`](../bench/results/native-sync-0ec0edb.txt); provenance, setup notes, exact
commands, coverage, load ranges, observed results, attribution rows and limits are also in
[`campaign-0ec0edb.md`](../bench/results/campaign-0ec0edb.md). The record grammar, optional-field
orders, applicability matrices, driver options and attribution limits are in
[`bench/PROTOCOL.md`](../bench/PROTOCOL.md). This docs-only update does not change the measured code
commit `0ec0edb`.

**Provenance and limits stated up front.** Measured on 2026-12-17 (pre-run `date -u`
2026-12-17T15:11:32Z, post-run 2026-12-17T15:12:03Z) on fixed cloud worker `bench2-01a27fa0` in zone
`europe-west4-a`, GCE machine shape `n4d-standard-8` (8 vCPU / 32 GB), AMD EPYC 9B45, kernel `6.18.64`,
NixOS 26.05 (Yarara), 8 online CPUs `0-7` (`nproc` = 8). Every invocation used `--pin-cpus none`;
every raw record carries `cores=8`, `pinning=0-7`, `kernel=6.18.64` and
`cpuPlatform=AMD EPYC 9B45`. The remote repository `~/b219` was on branch `wi/b219` at
`0ec0edbd2dc7423331813827f5e03fbebed9c181` before and after the campaign; `git status --porcelain`
was empty in both captures, each driver invocation passed `--commit
0ec0edbd2dc7423331813827f5e03fbebed9c181`, and every raw record names that commit. Host load at
preflight/post was `0.66/0.61/0.33` before and `0.97/0.70/0.37` after; recorded load ranges
(1/5/15-minute) across the campaign were `0.66–1.05 / 0.61–0.70 / 0.33–0.37` (handoff-dispatch
`0.66–0.77 / 0.61–0.64 / 0.33–0.34`, handoff-matrix `0.70–1.05 / 0.63–0.70 / 0.33–0.36`,
native-sync `0.97–0.97 / 0.69–0.70 / 0.36–0.37`, all measured on `0ec0edb`). Every selection ran one
repeat (`repeats=1`): public and matrix rows used `iterations=200` and FFI rows used
`iterations=1000` (all measured on `0ec0edb`). Local guanyin rows measured on `2e95c3a` in
§14.1–§14.5 are preserved unchanged as the indicative/local record; the fixed-worker rows below
claim no cross-machine ratio or speedup against those local rows. Timing rows below are printed
evidence, never asserted thresholds, and no ratio or speedup is claimed across invocations or
between the public and C-direct attribution columns. `perf` is absent on the worker and
`/proc/sys/kernel/perf_event_paranoid=2`; `--perf-stat` was not used, so no perfstat counters or
`perf record` profiles back these rows and no perfstat or profiling claim is made.

**Setup notes (no source change).** The prebuilt ignored binary `.lake/build/bin/perfDispatch`
carried the generic ELF interpreter `/lib64/ld-linux-x86-64.so.2`, which on this NixOS worker is
`stub-ld`; the first dispatch invocation failed with `status=127` before printing any record, and
direct execution (plain or under `nix develop`) failed the same way.
`nix develop -c gcc -print-file-name=ld-linux-x86-64.so.2` resolved the loader path
`/nix/store/h4wfwic161kxrr74jlzla5lsm28hgary-glibc-2.44-25/lib/ld-linux-x86-64.so.2` (the dev shell
prints a Lean version banner before the path). The interpreter was patched in place with
`nix develop -c patchelf --set-interpreter /nix/store/h4wfwic161kxrr74jlzla5lsm28hgary-glibc-2.44-25/lib/ld-linux-x86-64.so.2 .lake/build/bin/perfDispatch`.
`.lake/` is gitignored (`.gitignore:1`), so the patch touched only the ignored untracked build
artifact; no tracked source or driver file changed, and the worker git tree stayed clean. For
`c-direct` rows, `bench/dispatch.sh` compiles `native-sync-direct` fresh in a temporary directory on
each invocation; the helper inherits the same `/lib64/ld-linux-x86-64.so.2` stub interpreter and
failed with `status=127` after the public record. The two native-sync invocations ran under an
unprivileged private mount namespace (`unshare -rm`) with only the resolved glibc loader bind-mounted
over `/lib64/ld-linux-x86-64.so.2`:
`unshare -rm bash -c "mount --bind /nix/store/h4wfwic161kxrr74jlzla5lsm28hgary-glibc-2.44-25/lib/ld-linux-x86-64.so.2 /lib64/ld-linux-x86-64.so.2 && cd ~/b219 && M=0ec0edbd2dc7423331813827f5e03fbebed9c181 && for mode in async cps; do bash bench/dispatch.sh --scenario native-sync --mode \"$mode\" --native-path public,c-direct --family channel,mutex,semaphore --case contention,parked,cancel,close --waiters 1,2,8 --iterations 200 --repeats 1 --pin-cpus none --commit \"$M\" >> ~/b219-results/native-sync-0ec0edb.txt 2>> ~/b219-results/campaign-0ec0edb.err; done"`.
The bind was confined to that private namespace; no tracked source, driver or `PerfDispatch` code
changed and the worker git tree stayed clean; only the two native-sync invocations used the
namespace mount. Handoff-dispatch and handoff-matrix ran directly against the patched ignored
`perfDispatch`.

**Exact commands and setup (measured on `0ec0edb`).** All commands ran from the repository root
`~/b219` at `0ec0edb` on worker `bench2-01a27fa0`; `nix develop -c lake build perfDispatch` had
already succeeded before the campaign, and helper build output and skip diagnostics went to stderr.
`M` is `0ec0edbd2dc7423331813827f5e03fbebed9c181`; driver stdout was appended to the raw file named
below and driver stderr (including skip notes and the native-sync helper build) was captured
separately in `~/b219-results/campaign-0ec0edb.err`. No invocation passed `--perf-stat`.

```bash
M=0ec0edbd2dc7423331813827f5e03fbebed9c181
bash bench/dispatch.sh --scenario handoff-dispatch --mode cps --arm spsc,mpsc,channel,home --lane-path public --wake scheduler --capacity 1,8,64,256 --burst 1 --workers 1 --streams 1 --tail none --iterations 200 --repeats 1 --pin-cpus none --commit "$M"
bash bench/dispatch.sh --scenario handoff-dispatch --mode cps --arm spsc,mpsc,channel,home --lane-path public --wake scheduler --capacity 64 --burst 1,8 --workers 1,2,4 --streams 1,4,16 --tail none --iterations 200 --repeats 1 --pin-cpus none --commit "$M"
bash bench/dispatch.sh --scenario handoff-dispatch --mode cps --arm all --lane-path public --wake all --capacity 8 --burst 1 --workers 2 --streams 4 --tail none --iterations 200 --repeats 1 --pin-cpus none --commit "$M"
bash bench/dispatch.sh --scenario handoff-dispatch --mode cps --arm all --lane-path public --wake scheduler --capacity 8 --burst 8 --workers 2 --streams 4 --tail none,close,drain,cancel --iterations 200 --repeats 1 --pin-cpus none --commit "$M"
bash bench/dispatch.sh --scenario handoff-dispatch --mode cps --arm spsc,mpsc,channel --lane-path public --wake external --capacity 8 --burst 8 --workers 2 --streams 4 --tail none,close,drain,cancel --iterations 200 --repeats 1 --pin-cpus none --commit "$M"
bash bench/dispatch.sh --scenario handoff-dispatch --mode cps --arm spsc,mpsc,channel --lane-path ffi --capacity 1,8,64,256 --burst 1,8 --tail none --iterations 1000 --repeats 1 --pin-cpus none --commit "$M"

bash bench/dispatch.sh --scenario handoff-matrix --mode cps --route pinned-to-shared,shared-to-pinned,external --handoff all --capacity 8,64 --burst 1,8 --workers 2,4 --streams 1,4 --contention off,on --tail none --iterations 200 --repeats 1 --pin-cpus none --commit "$M"
bash bench/dispatch.sh --scenario handoff-matrix --mode cps --route pinned-to-shared,shared-to-pinned,external --handoff all --capacity 8 --burst 1 --workers 2 --streams 1 --contention off --tail none,close,drain,cancel --iterations 200 --repeats 1 --pin-cpus none --commit "$M"

for mode in async cps; do
  bash bench/dispatch.sh --scenario native-sync --mode "$mode" --native-path public,c-direct --family channel,mutex,semaphore --case contention,parked,cancel,close --waiters 1,2,8 --iterations 200 --repeats 1 --pin-cpus none --commit "$M"
done
```

**Coverage and skip notes.** All rows name commit `0ec0edb`
(`0ec0edbd2dc7423331813827f5e03fbebed9c181`). The rerun observed the same 144 / 275 / 120 records as
the earlier `2e95c3a` campaign, and every field distribution below matches that campaign's inventory
exactly; no count differences were observed. Unsupported combinations appeared only as stderr skip
notes.

- `handoff-dispatch-0ec0edb.txt`: 144 `BENCH-RECORD` lines, arms `spsc` 41 / `mpsc` 39 /
  `channel` 39 / `home` 25; paths `public` 120 / `ffi` 24; wake modes `scheduler` 104 /
  `native-poll` 3 / `external` 13 / `none` 24; capacities `1` 10 / `8` 42 / `64` 82 / `256` 10;
  bursts `1` 74 / `8` 70; workers `1` 64 / `2` 56 / `4` 24; streams `1` 64 / `4` 56 / `16` 24;
  tails `none` 129 / `close` 7 / `drain` 6 / `cancel` 2; iterations 200 on 120 records and 1000 on
  the 24 `ffi` records.
- `handoff-matrix-0ec0edb.txt`: 275 `BENCH-RECORD` lines, routes `pinned-to-shared` 66 /
  `shared-to-pinned` 105 / `external` 104; handoffs `inline` 66 / `shared` 33 / `mailbox` 34 /
  `spsc` 72 / `mpsc` 70; contention `0` 147 / `1` 128; capacities `8` 147 / `64` 128; bursts `1`
  147 / `8` 128; workers `2` 147 / `4` 128; streams `1` 147 / `4` 128; tails `none` 264 /
  `close` 5 / `drain` 4 / `cancel` 2; iterations 200.
- `native-sync-0ec0edb.txt`: 120 `BENCH-RECORD` lines, both `async` (60) and `cps` (60); families
  `channel` 48 / `mutex` 36 / `semaphore` 36; paths `public` 60 / `c-direct` 60; cases
  `contention` 36 / `parked` 36 / `cancel` 36 / `close` 12; waiters `1` 40 / `2` 40 / `8` 40;
  iterations 200.
- Skip notes (39 `dispatch.sh: skipping ... (not supported)` lines in stderr):
  `handoff-dispatch` (8): `home` wake `native-poll`/`external` (2); `mpsc`/`channel` tail `cancel`
  (4 across the two tail sweeps); `home` tail `drain`/`cancel` (2). `handoff-matrix` (27):
  unsupported route×handoff pairs (`pinned-to-shared` with `mailbox`/`spsc`/`mpsc`,
  `shared-to-pinned` with `inline`/`shared`, `external` with `shared`/`mailbox`) and unsupported
  tail pairs (`inline`/`shared` only `none`, `mailbox` `none`/`close`, `mpsc` no `cancel`).
  `native-sync` (4): `mutex` and `semaphore` have no `close` case (one each per mode). The same
  stderr log also carries `dispatch.sh: building native-sync-direct helper` twice and
  `lake build`/linter output; no record lines were emitted to stderr.

**File index** (all measured on `0ec0edb`).

| file | producer | contents |
| --- | --- | --- |
| [`handoff-dispatch-0ec0edb.txt`](../bench/results/handoff-dispatch-0ec0edb.txt) | `bench/dispatch.sh` (`perfDispatch`) | 144 `BENCH-RECORD` lines covering public `scheduler`/`native-poll`/`external` and `ffi` arms across capacities 1/8/64/256, bursts 1/8, workers 1/2/4, streams 1/4/16 and tails none/close/drain/cancel, all commit `0ec0edb`, `cores=8`, `pinning=0-7` |
| [`handoff-matrix-0ec0edb.txt`](../bench/results/handoff-matrix-0ec0edb.txt) | `bench/dispatch.sh` (`perfDispatch`) | 275 `BENCH-RECORD` lines covering `pinned-to-shared`/`shared-to-pinned`/`external` routes, `inline`/`shared`/`mailbox`/`spsc`/`mpsc` handoffs, capacities 8/64, bursts 1/8, workers 2/4, streams 1/4, contention 0/1 and tails none/close/drain/cancel, all commit `0ec0edb`, `cores=8`, `pinning=0-7` |
| [`native-sync-0ec0edb.txt`](../bench/results/native-sync-0ec0edb.txt) | `bench/dispatch.sh` (`perfDispatch` + `tests/lane-benchmark/native-sync-direct.lean`) | 120 `BENCH-RECORD` lines in paired public/c-direct order: 60 `async` + 60 `cps`, families channel/mutex/semaphore, cases contention/parked/cancel/close, waiters 1/2/8, all commit `0ec0edb`, `cores=8`, `pinning=0-7` |
| [`campaign-0ec0edb.md`](../bench/results/campaign-0ec0edb.md) | campaign sidecar | provenance, setup notes, commands, coverage, load ranges, observed p50/p99/p999 and attribution rows, limits and file index for this campaign |

**Observed handoff-dispatch results (`handoff-dispatch-0ec0edb.txt`).** Rows below are selected
diagnostic readings from the raw file; every raw line carries `wallNs`, `nsPerOp`,
`processWallMs`, `processCpu*Ms`, `samples` and nearest-rank `p50Ns`/`p99Ns`/`p999Ns`. Timing values
are `nsPerOp / p50Ns / p99Ns / p999Ns` and are printed/comparison evidence only, not asserted
thresholds and not a cross-invocation ratio.

**Minimum `nsPerOp` per path / wake mode / arm (`tail=none`), measured on `0ec0edb`.** Settings are
`workers/streams/capacity/burst`.

| path / wakeMode / arm | settings | nsPerOp / p50Ns / p99Ns / p999Ns | fixed-worker commit |
| --- | --- | --- | --- |
| ffi / none / channel | 1/1/1/1 | 213 / 160 / 200 / 411 | `0ec0edb` |
| ffi / none / mpsc | 1/1/64/1 | 251 / 200 / 230 / 531 | `0ec0edb` |
| ffi / none / spsc | 1/1/1/1 | 139 / 80 / 120 / 381 | `0ec0edb` |
| public / external / channel | 2/4/8/1 | 4865 / 16314 / 36985 / 40751 | `0ec0edb` |
| public / external / mpsc | 2/4/8/1 | 9110 / 34080 / 56955 / 92287 | `0ec0edb` |
| public / external / spsc | 2/4/8/1 | 8860 / 29714 / 77675 / 113038 | `0ec0edb` |
| public / native-poll / channel | 2/4/8/1 | 7942 / 27411 / 59858 / 64085 | `0ec0edb` |
| public / native-poll / mpsc | 2/4/8/1 | 10289 / 37556 / 61111 / 73048 | `0ec0edb` |
| public / native-poll / spsc | 2/4/8/1 | 7372 / 23275 / 57706 / 106297 | `0ec0edb` |
| public / scheduler / channel | 4/4/64/8 | 6828 / 24146 / 52217 / 62312 | `0ec0edb` |
| public / scheduler / home | 2/4/8/1 | 14349 / 26600 / 79828 / 1499330 | `0ec0edb` |
| public / scheduler / mpsc | 4/4/64/8 | 9116 / 31086 / 73469 / 77644 | `0ec0edb` |
| public / scheduler / spsc | 4/4/64/1 | 5151 / 16975 / 42813 / 57235 | `0ec0edb` |

**`spsc`, public `scheduler`, capacity sweep (`workers=1, streams=1, burst=1, tail=none`), measured
on `0ec0edb`.**

| capacity | nsPerOp | p50Ns | p99Ns | p999Ns | fixed-worker commit |
| --- | --- | --- | --- | --- | --- |
| 1 | 10703 | 9684 | 17816 | 36323 | `0ec0edb` |
| 8 | 11312 | 9695 | 27301 | 44947 | `0ec0edb` |
| 64 | 11100 | 9965 | 21342 | 36564 | `0ec0edb` |
| 256 | 10615 | 9604 | 14451 | 36214 | `0ec0edb` |

**`external` wake tails (`capacity=8, burst=8, workers=2, streams=4`), measured on `0ec0edb`.**

| arm | tail | nsPerOp | p50Ns | p99Ns | p999Ns | fixed-worker commit |
| --- | --- | --- | --- | --- | --- | --- |
| channel | close | 24252 | 7050 | 19269 | 24977 | `0ec0edb` |
| channel | drain | 12877 | 37506 | 63364 | 359252 | `0ec0edb` |
| channel | none | 6519 | 22804 | 42223 | 50825 | `0ec0edb` |
| mpsc | close | 22843 | 5278 | 12278 | 18567 | `0ec0edb` |
| mpsc | drain | 10651 | 40420 | 68962 | 74811 | `0ec0edb` |
| mpsc | none | 10594 | 39889 | 57575 | 100869 | `0ec0edb` |
| spsc | cancel | 23160 | 4146 | 11958 | 17616 | `0ec0edb` |
| spsc | close | 25029 | 4006 | 12959 | 20030 | `0ec0edb` |
| spsc | drain | 11857 | 32858 | 113137 | 373093 | `0ec0edb` |
| spsc | none | 13064 | 38437 | 80809 | 319703 | `0ec0edb` |

**Observed handoff-matrix results (`handoff-matrix-0ec0edb.txt`).** Rows below are selected
diagnostic readings from the raw file; timing values are printed/comparison evidence only, not
asserted thresholds and not a cross-invocation ratio.

**Minimum `nsPerOp` per route / handoff (`tail=none`), measured on `0ec0edb`.** Settings are
`workers/streams/capacity/burst`, with contention shown as `cont=`.

| route / handoff | settings | nsPerOp / p50Ns / p99Ns / p999Ns | fixed-worker commit |
| --- | --- | --- | --- |
| external / inline | 2/1/64/1 cont=0 | 5091 / 4407 / 15614 / 42204 | `0ec0edb` |
| external / mpsc | 2/4/64/1 cont=0 | 8994 / 33161 / 79962 / 88896 | `0ec0edb` |
| external / spsc | 4/4/64/1 cont=0 | 8758 / 30877 / 64458 / 82146 | `0ec0edb` |
| pinned-to-shared / inline | 4/4/8/1 cont=0 | 1212 / 180 / 1202 / 6469 | `0ec0edb` |
| pinned-to-shared / shared | 2/4/8/1 cont=0 | 6754 / 24727 / 39509 / 42683 | `0ec0edb` |
| shared-to-pinned / mailbox | 2/1/8/1 cont=0 | 19088 / 17676 / 34471 / 76663 | `0ec0edb` |
| shared-to-pinned / mpsc | 2/4/8/1 cont=0 | 13067 / 49674 / 67560 / 68532 | `0ec0edb` |
| shared-to-pinned / spsc | 2/4/64/1 cont=0 | 8564 / 28903 / 72237 / 116052 | `0ec0edb` |

**Contention comparison (`capacity=64, burst=1, workers=2, streams=1, tail=none`), measured on
`0ec0edb`.**

| route | handoff | contention | nsPerOp | p50Ns | p99Ns | p999Ns | fixed-worker commit |
| --- | --- | --- | --- | --- | --- | --- | --- |
| external | inline | 0 | 5091 | 4407 | 15614 | 42204 | `0ec0edb` |
| external | inline | 1 | 19591 | 18167 | 33131 | 70598 | `0ec0edb` |
| external | mpsc | 0 | 13905 | 12740 | 21673 | 95336 | `0ec0edb` |
| external | mpsc | 1 | 28503 | 26941 | 42765 | 90658 | `0ec0edb` |
| external | spsc | 0 | 15795 | 13922 | 27481 | 148888 | `0ec0edb` |
| external | spsc | 1 | 28889 | 26390 | 49606 | 110849 | `0ec0edb` |
| pinned-to-shared | inline | 0 | 1224 | 171 | 2313 | 11677 | `0ec0edb` |
| pinned-to-shared | inline | 1 | 2349 | 1402 | 6570 | 11767 | `0ec0edb` |
| pinned-to-shared | shared | 0 | 9380 | 7942 | 17616 | 40841 | `0ec0edb` |
| pinned-to-shared | shared | 1 | 7823 | 6360 | 19599 | 41221 | `0ec0edb` |
| shared-to-pinned | mailbox | 0 | 19239 | 18127 | 34341 | 65246 | `0ec0edb` |
| shared-to-pinned | mailbox | 1 | 23260 | 18287 | 60389 | 506129 | `0ec0edb` |
| shared-to-pinned | mpsc | 0 | 14158 | 13049 | 22335 | 47333 | `0ec0edb` |
| shared-to-pinned | mpsc | 1 | 26818 | 25559 | 42575 | 54303 | `0ec0edb` |
| shared-to-pinned | spsc | 0 | 13038 | 12138 | 21903 | 53890 | `0ec0edb` |
| shared-to-pinned | spsc | 1 | 26815 | 25658 | 33781 | 58017 | `0ec0edb` |

**Tails (`workers=2, streams=1, contention=0`), measured on `0ec0edb`.**

| route | handoff | tail | nsPerOp | p50Ns | p99Ns | p999Ns | fixed-worker commit |
| --- | --- | --- | --- | --- | --- | --- | --- |
| external | mpsc | close | 23192 | 2614 | 19209 | 21413 | `0ec0edb` |
| external | mpsc | drain | 14510 | 13050 | 37487 | 83648 | `0ec0edb` |
| external | spsc | cancel | 22489 | 1833 | 7031 | 13491 | `0ec0edb` |
| external | spsc | close | 25820 | 1873 | 8353 | 12158 | `0ec0edb` |
| external | spsc | drain | 15852 | 13991 | 26240 | 148786 | `0ec0edb` |
| shared-to-pinned | mailbox | close | 40208 | 25699 | 43907 | 79642 | `0ec0edb` |
| shared-to-pinned | mpsc | close | 4679 | 2273 | 16275 | 19359 | `0ec0edb` |
| shared-to-pinned | mpsc | drain | 14262 | 12970 | 28243 | 50828 | `0ec0edb` |
| shared-to-pinned | spsc | cancel | 4164 | 1663 | 7422 | 17697 | `0ec0edb` |
| shared-to-pinned | spsc | close | 4419 | 1663 | 3335 | 12429 | `0ec0edb` |
| shared-to-pinned | spsc | drain | 12747 | 11908 | 25839 | 55234 | `0ec0edb` |

**Observed native-sync public versus C-direct attribution (`native-sync-0ec0edb.txt`).** Every row
below is measured on `0ec0edb` and each cell is `nsPerOp / p50Ns / p99Ns / p999Ns`. `public` is the
Lean wrapper and machine/carrier choreography; `c-direct` is the standalone helper calling the
native `np_sync_*` core with bare wait nodes. The two columns measure different scopes and are
attribution rows, not a claimed speedup ratio or asserted threshold.

| mode | family | case | waiters | public | c-direct | fixed-worker commit |
| --- | --- | --- | --- | --- | --- | --- |
| async | channel | cancel | 1 | 18978 / 8453 / 21192 / 62515 | 843 / 160 / 201 / 1762 | `0ec0edb` |
| async | channel | cancel | 2 | 31043 / 14402 / 28934 / 61934 | 995 / 200 / 271 / 1833 | `0ec0edb` |
| async | channel | cancel | 8 | 94175 / 47392 / 73122 / 134965 | 1835 / 431 / 501 / 2253 | `0ec0edb` |
| async | channel | close | 1 | 13742 / 5969 / 16726 / 75214 | 794 / 150 / 211 / 1783 | `0ec0edb` |
| async | channel | close | 2 | 20322 / 9324 / 19130 / 29284 | 931 / 181 / 281 / 1933 | `0ec0edb` |
| async | channel | close | 8 | 62658 / 29284 / 43757 / 48523 | 1751 / 421 / 611 / 1632 | `0ec0edb` |
| async | channel | contention | 1 | 4321 / 1652 / 6410 / 84028 | 4498 / 3776 / 6140 / 9755 | `0ec0edb` |
| async | channel | contention | 2 | 3862 / 1493 / 4707 / 85119 | 4576 / 4146 / 29585 / 308099 | `0ec0edb` |
| async | channel | contention | 8 | 3813 / 1432 / 6751 / 18148 | 6738 / 5398 / 552812 / 834320 | `0ec0edb` |
| async | channel | parked | 1 | 14337 / 6170 / 9645 / 33111 | 832 / 180 / 271 / 1593 | `0ec0edb` |
| async | channel | parked | 2 | 26126 / 13801 / 26480 / 55464 | 994 / 220 / 301 / 1903 | `0ec0edb` |
| async | channel | parked | 8 | 95788 / 59821 / 75084 / 120724 | 1878 / 460 / 551 / 2143 | `0ec0edb` |
| async | mutex | cancel | 1 | 21547 / 9815 / 19039 / 67143 | 785 / 180 / 241 / 1672 | `0ec0edb` |
| async | mutex | cancel | 2 | 36798 / 17076 / 34142 / 87333 | 953 / 211 / 270 / 1792 | `0ec0edb` |
| async | mutex | cancel | 8 | 118079 / 58038 / 113663 / 150529 | 1728 / 450 / 521 / 2163 | `0ec0edb` |
| async | mutex | contention | 1 | 2708 / 581 / 2904 / 4006 | 704 / 91 / 150 / 1692 | `0ec0edb` |
| async | mutex | contention | 2 | 2626 / 560 / 4467 / 14442 | 804 / 91 / 161 / 1363 | `0ec0edb` |
| async | mutex | contention | 8 | 2500 / 551 / 1602 / 5028 | 3253 / 200 / 3625 / 7051 | `0ec0edb` |
| async | mutex | parked | 1 | 14335 / 6080 / 10205 / 39800 | 1005 / 280 / 350 / 2063 | `0ec0edb` |
| async | mutex | parked | 2 | 21574 / 9264 / 19069 / 36335 | 899 / 230 / 301 / 1843 | `0ec0edb` |
| async | mutex | parked | 8 | 63184 / 28443 / 36366 / 54843 | 1767 / 471 / 672 / 2093 | `0ec0edb` |
| async | semaphore | cancel | 1 | 19148 / 8413 / 21864 / 51839 | 795 / 170 / 230 / 1733 | `0ec0edb` |
| async | semaphore | cancel | 2 | 30479 / 14251 / 50107 / 65429 | 923 / 191 / 310 / 1733 | `0ec0edb` |
| async | semaphore | cancel | 8 | 96698 / 48324 / 97298 / 140244 | 1744 / 431 / 481 / 2113 | `0ec0edb` |
| async | semaphore | contention | 1 | 2774 / 581 / 2894 / 3876 | 726 / 100 / 141 / 1422 | `0ec0edb` |
| async | semaphore | contention | 2 | 2561 / 561 / 2504 / 3606 | 753 / 100 / 2073 / 2764 | `0ec0edb` |
| async | semaphore | contention | 8 | 2549 / 551 / 1753 / 4537 | 2444 / 3295 / 25679 / 32359 | `0ec0edb` |
| async | semaphore | parked | 1 | 14698 / 6219 / 15023 / 31688 | 809 / 180 / 321 / 1732 | `0ec0edb` |
| async | semaphore | parked | 2 | 21748 / 9334 / 19910 / 44688 | 952 / 211 / 280 / 1853 | `0ec0edb` |
| async | semaphore | parked | 8 | 64684 / 29184 / 41043 / 57697 | 1860 / 461 / 791 / 2134 | `0ec0edb` |
| cps | channel | cancel | 1 | 20136 / 9374 / 15704 / 61133 | 914 / 180 / 221 / 1643 | `0ec0edb` |
| cps | channel | cancel | 2 | 32258 / 15774 / 24227 / 69746 | 1032 / 200 / 320 / 9074 | `0ec0edb` |
| cps | channel | cancel | 8 | 111901 / 56606 / 66120 / 125821 | 1940 / 431 / 681 / 2234 | `0ec0edb` |
| cps | channel | close | 1 | 14688 / 6159 / 14732 / 26801 | 768 / 150 / 230 / 1352 | `0ec0edb` |
| cps | channel | close | 2 | 22440 / 9474 / 18888 / 33371 | 928 / 181 / 260 / 1882 | `0ec0edb` |
| cps | channel | close | 8 | 73180 / 31478 / 46120 / 55104 | 1794 / 431 / 631 / 2103 | `0ec0edb` |
| cps | channel | contention | 1 | 2762 / 601 / 2684 / 8342 | 4016 / 3355 / 6160 / 9244 | `0ec0edb` |
| cps | channel | contention | 2 | 2408 / 561 / 1742 / 7902 | 4578 / 4397 / 20741 / 292775 | `0ec0edb` |
| cps | channel | contention | 8 | 2303 / 521 / 1342 / 8253 | 7526 / 5718 / 574223 / 665943 | `0ec0edb` |
| cps | channel | parked | 1 | 16549 / 7111 / 12910 / 33361 | 840 / 180 / 260 / 1653 | `0ec0edb` |
| cps | channel | parked | 2 | 34966 / 21162 / 31708 / 58769 | 1017 / 231 / 341 / 2203 | `0ec0edb` |
| cps | channel | parked | 8 | 261037 / 215077 / 267397 / 275279 | 1914 / 461 / 781 / 11007 | `0ec0edb` |
| cps | mutex | cancel | 1 | 20704 / 9424 / 26180 / 60251 | 876 / 191 / 311 / 1763 | `0ec0edb` |
| cps | mutex | cancel | 2 | 31813 / 15564 / 30957 / 66331 | 909 / 210 / 310 / 1622 | `0ec0edb` |
| cps | mutex | cancel | 8 | 98820 / 52940 / 61283 / 102506 | 1856 / 461 / 551 / 2173 | `0ec0edb` |
| cps | mutex | contention | 1 | 2273 / 271 / 2284 / 3786 | 815 / 90 / 200 / 1783 | `0ec0edb` |
| cps | mutex | contention | 2 | 2077 / 251 / 2504 / 4446 | 909 / 120 / 1863 / 1983 | `0ec0edb` |
| cps | mutex | contention | 8 | 1898 / 241 / 1322 / 3996 | 1859 / 611 / 17557 / 22234 | `0ec0edb` |
| cps | mutex | parked | 1 | 14525 / 6150 / 18007 / 28473 | 758 / 200 / 300 / 1662 | `0ec0edb` |
| cps | mutex | parked | 2 | 22143 / 9394 / 23446 / 36666 | 947 / 230 / 370 / 6930 | `0ec0edb` |
| cps | mutex | parked | 8 | 65601 / 28624 / 46471 / 53611 | 1763 / 461 / 531 / 1883 | `0ec0edb` |
| cps | semaphore | cancel | 1 | 18947 / 9054 / 17216 / 56816 | 762 / 160 / 201 / 1633 | `0ec0edb` |
| cps | semaphore | cancel | 2 | 30724 / 15193 / 33671 / 113943 | 903 / 191 / 240 / 2084 | `0ec0edb` |
| cps | semaphore | cancel | 8 | 98231 / 52039 / 83436 / 102425 | 1756 / 440 / 651 / 2484 | `0ec0edb` |
| cps | semaphore | contention | 1 | 2310 / 271 / 2634 / 4407 | 668 / 90 / 200 / 1482 | `0ec0edb` |
| cps | semaphore | contention | 2 | 2209 / 251 / 2644 / 4047 | 1066 / 752 / 1743 / 2183 | `0ec0edb` |
| cps | semaphore | contention | 8 | 1864 / 241 / 1172 / 4146 | 5809 / 3064 / 34232 / 56555 | `0ec0edb` |
| cps | semaphore | parked | 1 | 14492 / 6149 / 13060 / 28373 | 794 / 180 / 290 / 1933 | `0ec0edb` |
| cps | semaphore | parked | 2 | 21723 / 9344 / 15213 / 35123 | 909 / 211 / 271 / 1873 | `0ec0edb` |
| cps | semaphore | parked | 8 | 65508 / 28473 / 36907 / 55525 | 1851 / 441 / 611 / 26701 | `0ec0edb` |

**Attribution limits of this fixed-worker rerun.** All limits below apply to every row measured on
`0ec0edb` in §14.6.

- **Fixed cloud worker, separate from the local guanyin campaign.** This rerun ran on worker
  `bench2-01a27fa0` (`europe-west4-a`, `n4d-standard-8`, 8 online CPUs `0-7`, kernel `6.18.64`,
  AMD EPYC 9B45) with `--pin-cpus none`; raw records carry `cores=8`, `pinning=0-7`,
  `kernel=6.18.64`, `cpuPlatform=AMD EPYC 9B45`. The earlier `2e95c3a` campaign in §14.1–§14.5 ran on
  local shared host `guanyin` and remains the indicative/local record; this rerun adds fixed-worker
  records and claims no cross-machine ratio, speedup or comparison against those local rows.
- **Single repeat, 200 or 1000 iterations.** Every selection ran once (`repeats=1`); public and
  matrix rows used `iterations=200` and `ffi` rows used `iterations=1000`. A single reading is one
  sample, not a ratio; no paired ratio or speedup claim is made across rows or invocations.
- **No perfstat counters or profiles.** `perf` is absent on the worker and
  `/proc/sys/kernel/perf_event_paranoid=2`; `--perf-stat` was not used and no PMU counters or
  `perf record` profiles back these rows. No perfstat or profiling claim is made.
- **Worker binary setup (no source change).** The ignored untracked `.lake/build/bin/perfDispatch`
  had its ELF interpreter patched to the resolved Nix store glibc loader, and the two native-sync
  invocations ran under a private `unshare -rm` mount of that loader for the fresh tmpdir-built
  helper; no tracked source, driver or `PerfDispatch` code changed, and the measured commit remains
  `0ec0edb`.
- **Wake modes, tails and native-sync attribution scope.** The wake-mode definitions (`scheduler`,
  `native-poll`, `external` and their `home`/mailbox limitations), the tail construction notes and
  the public versus C-direct scope difference are those stated in §14.5; they apply to the rows
  measured on `0ec0edb` as well, with the fixed-worker device and setup notes above.
- **FFI baselines.** `path=ffi` rows are single-thread public Lean FFI baselines with `workers=1`,
  `streams=1`, `wakeMode=none`; they include Lean/FFI wrapper overhead and no executor wake.
- **Timing rows are printed evidence.** No contract or driver assertion compares elapsed durations,
  percentiles or ratios against a bound; contract checks cover grammar, field order, knob binding,
  counts, percentile ordering and refusal classes only. No runtime timing source changed for this
  campaign (`0ec0edb` was measured as prebuilt).

### 14.7 Public wake/waiter wrapper pass (local paired, measured on `e9f9af5`)

This subsection records the public Lean wake/waiter wrapper reduction pass measured on code commit
`e9f9af5c8d3a1d4276e6dfbb8d44b435d3ebe9bd` (`e9f9af5`) against base
`d881a86cdc12686f1e4464161604eec9bcb9d1fa` (`d881a86`). Raw records are
[`bench/results/native-sync-e9f9af5.txt`](../bench/results/native-sync-e9f9af5.txt),
[`bench/results/native-sync-d881a86.txt`](../bench/results/native-sync-d881a86.txt),
[`bench/results/w219-paired-e9f9af5.txt`](../bench/results/w219-paired-e9f9af5.txt),
[`bench/results/w219-paired-handoff-e9f9af5.txt`](../bench/results/w219-paired-handoff-e9f9af5.txt),
[`bench/results/w219-paired-dispatch-e9f9af5.txt`](../bench/results/w219-paired-dispatch-e9f9af5.txt) and
the full tables, commands and limits are in
[`bench/results/campaign-e9f9af5.md`](../bench/results/campaign-e9f9af5.md).

**Provenance and limits stated up front.** Measured on 2026-12-17 (raw runs 17:00-17:06 UTC) on local shared
host `guanyin`, NixOS 27.05 `20261215.0e38b80` (Axolotl), kernel `6.18.67`, AMD Ryzen 9 7950X3D 16-Core
Processor, 32 online logical CPUs `0-31`; every raw record carries `cores=32`, `pinning=0-31`,
`kernel=6.18.67` and `cpuPlatform=AMD Ryzen 9 7950X3D 16-Core Processor`. This is a different machine from
the fixed B219 worker `bench2-01a27fa0` of §14.6 (`0ec0edb`, 8 online CPUs), so no cross-machine ratio,
speedup or direct comparison against the fixed-worker numbers is claimed, and no cloud worker was
created, reused or deleted. The claimed evidence is the interleaved base-vs-head comparison on this host;
§14.6 rows below are same-shape references only. Host load ranges were: full base native-sync `1.66-1.84 / 3.39-3.52 / 4.53-4.59`, full head
native-sync `1.82-1.92 / 3.56-3.64 / 4.61-4.65`; paired native-sync `1.82-1.99 / 3.18-3.22 / 4.40-4.42`;
paired handoff `1.69-3.43 / 2.66-3.05 / 3.96-4.11`; paired dispatch `4.26-4.80 / 3.27-3.40 / 4.06-4.10`.
All selections used `--pin-cpus none`; paired runs used `iterations=200`, two repeats per arm in
ABBA/BAAB order (four records per side per arm), and the table cells are medians of those four records
for `p50Ns / p99Ns / p999Ns`. These are printed records, not asserted thresholds, and no automated
benchmark cadence was added. The spike probe that motivated the retry-descriptor shape was scratch-only
and is not production evidence.

**Exact commands.** Full native-sync runs (head then base; public and C-direct alternating per selection)
were:

```bash
M=e9f9af5c8d3a1d4276e6dfbb8d44b435d3ebe9bd
B=d881a86cdc12686f1e4464161604eec9bcb9d1fa

# Base binary: built at a d881a86 checkout before the source edits, then preserved at the scratch path.
nix develop -c lake build perfDispatch
cp .lake/build/bin/perfDispatch /tmp/w219-base-perfDispatch
# Head binary: built at an e9f9af5 checkout after the edits landed.
nix develop -c lake build perfDispatch
cp .lake/build/bin/perfDispatch /tmp/w219-head-final-perfDispatch

# Full native-sync runs (head then base; public and C-direct alternating per selection)
for mode in async cps; do
  bash bench/dispatch.sh --scenario native-sync --mode "$mode" --native-path public,c-direct \
    --family channel,mutex,semaphore --case contention,parked,cancel,close --waiters 1,2,8 \
    --iterations 200 --repeats 1 --pin-cpus none --commit "$M" >> bench/results/native-sync-e9f9af5.txt
  bash bench/dispatch.sh --scenario native-sync --mode "$mode" --native-path public,c-direct \
    --family channel,mutex,semaphore --case contention,parked,cancel,close --waiters 1,2,8 \
    --iterations 200 --repeats 1 --pin-cpus none --binary /tmp/w219-base-perfDispatch --commit "$B" \
    >> bench/results/native-sync-d881a86.txt
done
```

Paired native-sync rows invoked the two built `perfDispatch` binaries alternately for each arm and repeat:
`$bin --scenario native-sync --mode $mode --family $fam --case $case --waiters $w --iterations 200
--repeat $rep --commit $sha`; `$bin` was the base `perfDispatch` binary built from `d881a86` (the
`--binary` path created in the command above) or the head `perfDispatch` binary built from `e9f9af5`,
with modes `async,cps`, families
`channel,mutex,semaphore`, cases `parked,cancel,close` (channel also `close`) and `contention` at waiters 8,
and waiters `1,8`. Paired dispatch/lifecycle rows used the same alternation with `dispatch --variant
inline|shared|mailbox --outcome-cell join` and `--variant inline --outcome-cell cell`, plus `lifecycle-join`,
`lifecycle-rawcell`, `lifecycle-outcome` and `lifecycle-spawn-cancel` at `workers=2 streams=4`. Paired
handoff rows used the same alternation with the selected `handoff-dispatch` and `handoff-matrix` arms and
tails listed in the sidecar; the driver built the C-direct helper from the unchanged
`tests/lane-benchmark/native-sync-direct.lean`. Targeted attribution ran `valgrind --tool=callgrind
--separate-threads=yes` on the selected carrier thread for 20 iterations of `cps parked` with 8 waiters
(channel, and mutex for the semaphore/mutex slice) on both binaries.

**Observed paired native-sync results (public path).** Each cell is the median of four interleaved records
per side (`p50Ns / p99Ns / p999Ns`); the last column is head p50 divided by base p50.

| mode | family | case | waiters | base p50 / p99 / p999 (ns) | head p50 / p99 / p999 (ns) | head/base p50 |
| --- | --- | --- | --- | --- | --- | --- |
| async | channel | parked | 1 | 4809 / 10249 / 29120 | 4448 / 8952 / 23489 | 0.93 |
| async | channel | parked | 8 | 44459 / 60755 / 86670 | 34816 / 55250 / 66221 | 0.78 |
| async | channel | close | 8 | 20077 / 31655 / 43623 | 16727 / 28819 / 39239 | 0.83 |
| async | channel | cancel | 8 | 38433 / 76060 / 131260 | 38182 / 54228 / 107730 | 0.99 |
| async | mutex | parked | 8 | 19852 / 35327 / 51738 | 16522 / 27762 / 43122 | 0.83 |
| async | semaphore | parked | 8 | 19943 / 25829 / 46995 | 17077 / 26085 / 40462 | 0.86 |
| cps | channel | parked | 1 | 5581 / 8891 / 21796 | 4764 / 9829 / 21185 | 0.85 |
| cps | channel | parked | 8 | 157004 / 201052 / 246739 | 114438 / 168055 / 197736 | 0.73 |
| cps | channel | close | 1 | 4413 / 9488 / 24522 | 4043 / 8461 / 18195 | 0.92 |
| cps | channel | close | 8 | 21095 / 32547 / 56823 | 18285 / 24942 / 43708 | 0.87 |
| cps | channel | cancel | 8 | 40683 / 70659 / 95341 | 38062 / 57820 / 86820 | 0.94 |
| cps | mutex | parked | 8 | 20594 / 34555 / 50872 | 17218 / 32702 / 41133 | 0.84 |
| cps | semaphore | parked | 8 | 19702 / 31585 / 47550 | 16882 / 27412 / 45692 | 0.86 |
| cps | semaphore | cancel | 8 | 39595 / 77057 / 115424 | 35533 / 53797 / 101783 | 0.90 |

The full 34-arm table (including waiters 2, contention and the remaining cancel rows) is in the sidecar.
The parked/cancel/close rows show reductions in both modes, strongest on the channel parked path (p50
157.0 to 114.4 us, p99 201.1 to 168.1 us, p999 246.7 to 197.7 us at 8 waiters) and about 7-19% on the
other parked/cancel/close rows. `contention` rows have sub-microsecond medians and mixed sign changes;
they are recorded without a reduction claim. The paired dispatch table (sidecar) shows inline-join
dispatch `842 / 4633 / 9443` to `596 / 4734 / 6978`, mailbox-join dispatch
`72042 / 1103467 / 4525089` to `58596 / 203607 / 3477874`, and `lifecycle-rawcell`
`16752 / 29346 / 39551` to `10545 / 21952 / 34515`; shared-join, outcome-cell, lifecycle-join/outcome
and spawn-cancel are flat within local noise under that run's higher load. The paired handoff table
(sidecar) has mixed signs and run-to-run variance as large as the differences (load `1.69-3.43` within
the file; two of 264 invocations produced no record and reran clean individually), so no handoff
reduction claim is made.

**Same-shape reference to the B219 fixed-worker arms (no cross-machine ratio).** The §14.6 rows were
measured on `bench2-01a27fa0` with 8 CPUs on `0ec0edb` (`nsPerOp / p50Ns / p99Ns / p999Ns`); the local
columns are this campaign's paired medians on `guanyin` with 32 CPUs on `e9f9af5`. They are different
machines and loads, so no ratio between the columns is claimed; the local paired base-to-head columns
above carry the reduction claim.

| arm (cps unless noted) | B219 fixed-worker `0ec0edb` | local paired base `d881a86` | local paired head `e9f9af5` |
| --- | --- | --- | --- |
| channel parked 8 | 261037 / 215077 / 267397 / 275279 | 157004 / 201052 / 246739 | 114438 / 168055 / 197736 |
| channel close 8 | 73180 / 31478 / 46120 / 55104 | 21095 / 32547 / 56823 | 18285 / 24942 / 43708 |
| channel cancel 8 | 111901 / 56606 / 66120 / 125821 | 40683 / 70659 / 95341 | 38062 / 57820 / 86820 |
| mutex parked 8 | 65601 / 28624 / 46471 / 53611 | 20594 / 34555 / 50872 | 17218 / 32702 / 41133 |
| semaphore parked 8 | 65508 / 28473 / 36907 / 55525 | 19702 / 31585 / 47550 | 16882 / 27412 / 45692 |
| async channel parked 8 | 95788 / 59821 / 75084 / 120724 | 44459 / 60755 / 86670 | 34816 / 55250 / 66221 |

**Public versus C-direct attribution.** Full runs include both paths with the same selections. Selected
rows (`p50Ns / p99Ns / p999Ns`, single repeat, not paired) were: async channel parked 8 public
`45497 / 70895 / 77778` base to `36560 / 54654 / 94169` head, C-direct `461 / 541 / 1021` to
`561 / 791 / 1363`; cps channel parked 8 public `154234 / 197796 / 210851` to
`127463 / 218907 / 229647`, C-direct `451 / 601 / 1102` to `500 / 642 / 3677`; cps channel close 8
public `20589 / 27102 / 44284` to `17574 / 22603 / 36109`, C-direct `642 / 771 / 1222` to
`461 / 922 / 5460`; cps mutex parked 8 public `19187 / 25789 / 39445` to `16141 / 22684 / 33925`,
C-direct `471 / 762 / 5851` to `481 / 661 / 1493`; cps semaphore parked 8 public
`20129 / 38443 / 54444` to `16051 / 29306 / 48763`, C-direct `461 / 531 / 1533` to
`451 / 841 / 1393`. C-direct is the standalone helper calling the native core with bare wait nodes; it
measures a different scope (no Lean wrapper, task settlement, carrier choreography or harness) and is
not a speedup claim. The public wrapper remains tens to hundreds of times above that bare-node scope.

**Targeted callgrind attribution.** `valgrind --tool=callgrind --separate-threads=yes` on the selected
carrier thread, 20 iterations of `cps parked` with 8 waiters, user-space instruction counts (`Ir`) only;
main-thread Lean initialization (about 168M Ir) is excluded and these are not wall-time measurements.

| arm | base carrier Ir | head carrier Ir | head/base | attribution |
| --- | --- | --- | --- | --- |
| cps channel parked 8 | 32,480,261 | 25,455,717 | 0.78 | `Join.resolveFirst?` inclusive 8.07M (24.85%) to 0.26M (1.00%); `Join.deliver` 5.79M to 0.14M; `wakeAll` 8.93M to 6.02M; `commitSettlement` 5.34M to 4.84M; `LaneProvenance.currentLane?` 1.89M to 1.45M |
| cps mutex parked 8 | 11,200,743 | 9,416,181 | 0.84 | `Join.resolveFirst?` inclusive 1.18M to 0.26M; `Join.deliver` 5.33M to 0.14M; `settleCompleted` 713K to 645K |

On the head channel file the top user-space Ir symbols remain allocation/reference-counting and marking
(`lean_mark_mt` 15.60%, `lean_dec_ref_cold` 14.47%, `mi_free` 7.33%, `lean_alloc_small_object_core`
4.47%, `lean_apply_1` 3.98%), and `LaneProvenance.currentLane?` plus its mutex remain about 6.3% of
instructions on the attributed lane. Callgrind counts user-space instructions on one selected thread and
20 rounds, includes the `perfDispatch` harness gates and handle joins, excludes kernel/futex time and
Lean initialization, and is attribution evidence only; `perf` is not available on this host.

**Decision and limits.** Keep the wrapper reductions for the parked/cancel/close sync paths and the
inline-join/mailbox-join dispatch and `lifecycle-rawcell` shapes; reject any reduction claim for
contention, handoff-dispatch/matrix and the flat lifecycle/spawn-cancel rows, which are noise-dominated
on this shared host. Raw paired records are kept as produced, including the two missing external spsc
drain invocations (3/3 rows in that arm); their transient cause was not isolated. §14.6 remains the
fixed-worker record measured on `0ec0edb` and is not rewritten. A same-shape fixed-worker rerun would
need a separately authorized cloud worker; none was created or deleted for this pass.

### 14.8 Direct-machine fast-path evaluation (local paired, measured on d4669d0)

This subsection records the direct-machine fast-path benchmark evaluation measured on code commit
`d4669d05275809efdb96e38eef7d73c814df4b8f` (`d4669d0`) on 2026-12-17. Raw records are
[`bench/results/machine-fastpath-d4669d0.txt`](../bench/results/machine-fastpath-d4669d0.txt), the
campaign sidecar is [`bench/results/campaign-d4669d0.md`](../bench/results/campaign-d4669d0.md), and
the design and evaluation chapter is
[`docs/design/14-direct-machine-fast-path.md`](../design/14-direct-machine-fast-path.md).

**Provenance and limits stated up front.** Measured on local host `guanyin`, NixOS 27.05, kernel
`6.18.67`, AMD Ryzen 9 7950X3D 16-Core Processor, 32 online logical CPUs; `--pin-cpus none`. The 60
raw records carry `cores=32`, `pinning=0-31`, `kernel=6.18.67`,
`cpuPlatform=AMD Ryzen 9 7950X3D 16-Core Processor`, and load range
`2.92-3.00 / 3.93-3.98 / 4.62-4.64` (1/5/15-minute, `loadBefore`/`loadAfter` equal in each record).
No cloud worker was created, reused or deleted. The scenario is
`perfDispatch --scenario machine-fastpath` with one single-carrier executor, `iterations=1000`,
`repeats=1`, and operators `spawn`, `select`, `channel`, `timer` in modes `async` (current compiled
lowering), `cps` (`EAsync`/awaitable baseline) and `direct` (candidate prototype). Each operation is
sampled between raw `OpSampler.beginOp`/`endOp` clock reads; `p50Ns`/`p99Ns`/`p999Ns` are
nearest-rank percentiles within each 1000-sample invocation, then medians across the 5 interleaved
cycles.

The record was produced by this 5-cycle interleaved loop:

```bash
M=d4669d05275809efdb96e38eef7d73c814df4b8f
out=bench/results/machine-fastpath-d4669d0.txt
: > "$out"
for op in spawn select channel timer; do
  for cycle in 1 2 3 4 5; do
    if (( cycle % 2 == 1 )); then modes=(async cps direct); else modes=(direct cps async); fi
    for mode in "${modes[@]}"; do
      bash bench/dispatch.sh --scenario machine-fastpath --mode "$mode" --operator "$op" \
        --iterations 1000 --repeats 1 --pin-cpus none --binary .lake/build/bin/perfDispatch \
        --commit "$M" >> "$out"
    done
  done
done
```

The scenario shapes and fallbacks are those recorded in `bench/PROTOCOL.md`: `spawn` joins a child
returning `i + 1` (compiled `async def` with `RawCell.await`, `Task.Async.spawn`/`await`, and compiled
`spawnAwait` direct continuation in `async`/`cps`/`direct`); `channel` performs capacity-one
send/recv round trips (compiled `awaitOp`, `Task.Sync.Channel` steps, and hand-written public
`Channel.trySend`/`tryRecv` ready path with send/recv fallback); `select` selects over two
pre-resolved `Task.Join` cells holding 1 and 2 plus an unreached harness timer arm
(`awaitOp` of `Runtime.select`, `Task.EAsync` `Runtime.select`, and hand-written ready-first
`Task.Join.value?` check with `Runtime.select` fallback); `timer` performs N sequential 1 ms virtual
waits on `Runtime.HarnessClock` under `Runtime.runVirtual` and verifies the clock advanced
`N * 1_000_000` ns with no pending timer (compiled `Io.sleepRaw`, `Runtime.Time.sleep`, and a
hand-written `clock.schedule` loop reusing one `Task.Cancel` per invocation).

**Observed medians (median of 5 interleaved cycles, ns).** Each row gives `nsPerOp / p50 / p99 / p999`
in nanoseconds; every row is measured on `d4669d0`.

| operator | mode | nsPerOp (ns) | p50 (ns) | p99 (ns) | p999 (ns) | measured on |
| --- | --- | --- | --- | --- | --- | --- |
| spawn | async | 2769 | 1393 | 2134 | 14418 | `d4669d0` |
| spawn | cps | 5150 | 3606 | 8406 | 27983 | `d4669d0` |
| spawn | direct | 2266 | 1102 | 1834 | 6813 | `d4669d0` |
| select | async | 1798 | 1092 | 4248 | 10109 | `d4669d0` |
| select | cps | 2033 | 962 | 3266 | 6171 | `d4669d0` |
| select | direct | 517 | 40 | 130 | 221 | `d4669d0` |
| channel | async | 1470 | 511 | 3947 | 6773 | `d4669d0` |
| channel | cps | 1385 | 231 | 2254 | 3807 | `d4669d0` |
| channel | direct | 557 | 80 | 151 | 531 | `d4669d0` |
| timer | async | 2591 | 1823 | 2876 | 16582 | `d4669d0` |
| timer | cps | 2645 | 1994 | 3056 | 7364 | `d4669d0` |
| timer | direct | 2166 | 1654 | 2585 | 6071 | `d4669d0` |

**Observation and attribution (measured on `d4669d0`).** On `d4669d0`, direct `spawn` p50 is 1102 ns
against compiled `async` 1393 ns (`nsPerOp` 2266 vs 2769); the direct `spawnAwait` shape removes the
`RawCell`/waiter mutex, and the gain is modest because child start/wake still dominate (`cps` p50
3606 ns). Direct `channel` ready-path p50 is 80 ns against `async` 511 ns (wall `nsPerOp` 557 vs 1470
ns; `cps` p50 231 ns); the direct try path removes the `awaitOp` `Task.Cancel`/synthetic `Task.Ctx`
and `Task.Async` step on each ready send/recv, and per-invocation p50/p99 exclude first-use ring
allocation and outliers. Direct `select` ready-first p50 is 40 ns against `async` 1092 ns (`cps` p50
962 ns); it removes the result `Task.Join`, state mutex, `Cancel.watch` and per-arm cancel tokens,
with two `Task.Join.value?` reads on already-resolved cells. Direct `timer` p50 is 1654 ns against
`async` 1823 ns (`cps` p50 1994 ns; `nsPerOp` 2166 vs 2591); one reused `Task.Cancel` per invocation
versus one per wait gives a modest gain because the virtual clock/driver dominates. The `cps` rows
are 3606 ns (`spawn`), 962 ns (`select`), 231 ns (`channel`) and 1994 ns (`timer`) p50 on `d4669d0`.
Raw samples include first-use allocation and scheduling outliers, visible in the p999 and `nsPerOp`
columns (for example direct `select` p999 221 ns against p50 40 ns measured on `d4669d0`). The
direct prototypes use public API only, omit compiler state-machine dispatch and native waiter
integration, and their channel/select arms measure only the ready fast path; fallbacks keep the
current path, and parked/cancellation paths were not measured in this arm.

**Go/no-go and recommendation (measured on `d4669d0`).** Criterion: GO for an operator when the
direct candidate shows a consistent ≥20% p50 reduction over the current compiled path across the
interleaved medians without adding a new public surface or moving scheduler/cancellation policy out
of Lean; NO-GO for standalone where the difference is within about 10% or noise. On `d4669d0`,
`spawn` (1393 → 1102 ns p50, about 20.9%), `channel` (511 → 80 ns) and `select` (1092 → 40 ns) meet
the criterion and `timer` (1823 → 1654 ns, about 9%) does not. The decision is **GO for a narrowed
#185 follow-up**: select ready-first direct lowering; an in-step ready channel/mutex/semaphore path
with a direct continuation; and collapsing single-use spawn+join to the existing `spawnAwait` direct
continuation. **NO-GO for standalone timer-only lowering** (absorb a shared-token timer arm only
inside the select form). Direct parked channel/sync/select waiter integration — a machine waiter
descriptor on the native sync core — is deferred to the #188 machine-entry substrate work or a
focused follow-up, not a separate public surface. Do not port the lowering to Sealean/zigolean or
move scheduler, cancellation or route policy into native code; CPS stays the reference semantics.
#185 owns the compiler lowering in the existing machine forms, while #188 owns the native
waiter/route integration needed to park a machine continuation without a `Task.Async`/`Join` outcome
cell.

**Limits of this campaign.** Single carrier on local host `guanyin`; no cross-machine ratio or
fixed-worker claim against §14.6 (`0ec0edb`) or §14.7 (`e9f9af5`), and no cloud worker was created,
reused or deleted. The direct prototypes are hand-written public-API shapes, not the compiled
candidate, and their channel/select arms are ready-path-only; parked/cancellation paths and fallbacks
were not measured. The timer arm is on `Runtime.HarnessClock`/`Runtime.runVirtual`; no live timer
wait is measured. Sampling uses raw `beginOp`/`endOp` clock reads and list append per operation, which
is reported beside `nsPerOp` and not separated from it. No `perfstat` counters or callgrind profile
were collected, and kernel/futex time is not separated. Timing values are printed records, never
asserted thresholds; no automated benchmark cadence was added. §14.6 and §14.7 remain the
fixed-worker and local paired parked/cancel/close public-versus-C-direct records and are cited, not
rewritten.

### 14.9 Fixed-worker 0.22 rerun and v0.21 baseline comparison (measured on 4dd7281 and 0ec0edb)

This subsection records the fixed-worker paired rerun of the handoff-dispatch, handoff-matrix,
native-sync, machine-fastpath and pinnedPrivateBench measurements on 0.22 head
`4dd72814632a7da5ac50fe2e0bf93ab411ca4091` (`4dd7281`) and v0.21 baseline
`0ec0edbd2dc7423331813827f5e03fbebed9c181` (`0ec0edb`). Raw records are
[`b222-handoff-dispatch-4dd7281.txt`](../bench/results/b222-handoff-dispatch-4dd7281.txt),
[`b222-handoff-dispatch-0ec0edb.txt`](../bench/results/b222-handoff-dispatch-0ec0edb.txt),
[`b222-handoff-matrix-4dd7281.txt`](../bench/results/b222-handoff-matrix-4dd7281.txt),
[`b222-handoff-matrix-0ec0edb.txt`](../bench/results/b222-handoff-matrix-0ec0edb.txt),
[`b222-native-sync-4dd7281.txt`](../bench/results/b222-native-sync-4dd7281.txt),
[`b222-native-sync-0ec0edb.txt`](../bench/results/b222-native-sync-0ec0edb.txt),
[`b222-machine-fastpath-4dd7281.txt`](../bench/results/b222-machine-fastpath-4dd7281.txt) and
[`b222-pinned-private-bench-4dd7281.txt`](../bench/results/b222-pinned-private-bench-4dd7281.txt);
the full provenance, setup notes, exact commands, coverage, skip notes, load ranges, full
per-selection paired tables (140 handoff-dispatch keys, 267 handoff-matrix keys and 60 native-sync
rows covering 120 paths), hang evidence and limits are in
[`campaign-b222-4dd7281.md`](../bench/results/campaign-b222-4dd7281.md), which also carries the exact
bounded rerun command for the handoff-matrix hang. Record grammar, optional-field
orders, applicability matrices, driver options and attribution limits are in
[`bench/PROTOCOL.md`](../bench/PROTOCOL.md). This docs-only update does not change the measured code
commits `4dd7281` or `0ec0edb`.

**Provenance and limits stated up front.** Measured on 2026-12-17 (preflight `date -u`
`2026-12-17T20:32:26Z`, postflight `2026-12-17T20:42:22Z`; machine-fastpath loop
`20:41:42Z`-`20:41:44Z`; pinned invocation `20:41:52Z`-`20:42:13Z`) on fixed cloud worker
`bench3-01a27fa0` in zone `europe-west4-a`, GCE machine shape `n4d-standard-8` (8 vCPU / 32 GB),
AMD EPYC 9B45, kernel `6.18.64`, NixOS 26.05 (Yarara), 8 online CPUs `0-7` (`nproc` = 8). Every
invocation used `--pin-cpus none`; every raw record carries `cores=8`, `pinning=0-7`,
`kernel=6.18.64` and `cpuPlatform=AMD EPYC 9B45`. The head tree `~/b222` was on branch `dag/0.22` at
`4dd72814632a7da5ac50fe2e0bf93ab411ca4091` and the base tree `~/b222-base` was detached at
`0ec0edbd2dc7423331813827f5e03fbebed9c181`, with `git status --porcelain` empty before and after the
campaign; every raw `bench` record names its side's commit, while the pinnedPrivateBench
`pplmeasure` lines carry no commit field and were measured on `4dd7281`. Host load at
preflight/postflight was `0.16/0.38/0.29` before and `0.74/0.56/0.39` after. Recorded load ranges
(1/5/15-minute) across the listable raw files were: handoff-dispatch
`0.14-0.62 / 0.34-0.43 / 0.28-0.31`, handoff-matrix
`0.01-1.29 / 0.21-0.61 / 0.26-0.38` (`4dd7281` `0.01-0.75 / 0.21-0.47 / 0.26-0.32`, `0ec0edb`
`0.26-1.29 / 0.26-0.61 / 0.28-0.38`), native-sync `1.12-1.30 / 0.47-0.60 / 0.35-0.40` (`4dd7281`
`1.12-1.28 / 0.47-0.60 / 0.35-0.40`, `0ec0edb` `1.13-1.30 / 0.54-0.56 / 0.37-0.38`) and
machine-fastpath `1.18-1.32 / 0.59-0.63 / 0.39-0.41` (all measured on `4dd7281`); pinnedPrivateBench
recorded no load fields and its sidecar capture was `1.22/0.62/0.41` before and `0.87/0.58/0.40`
after. `perf` is absent on the worker and `/proc/sys/kernel/perf_event_paranoid=2`; `--perf-stat` was
not used, so no perfstat counters or `perf record` profiles back these rows and no perfstat or
profiling claim is made. No separate-host echo measurement was run, so no separate-host echo claim is
made. §14.6 remains the fixed `bench2-01a27fa0` worker record on `0ec0edb`, not local guanyin. The
local guanyin records are §14.1-§14.5 (measured on `2e95c3a`), §14.7 (W219, `e9f9af5`) and §14.8
(S220, `d4669d0`), plus the P125 local pinned-lane measurement record in
`tests/pinned-lane-contract.md`; they remain local/indicative and are not rewritten or given
cross-machine ratios. Those local records and the B219 `bench2-01a27fa0` §14.6 rows are different
machines and records from `bench3-01a27fa0`, so no cross-machine ratio, speedup or direct comparison
is claimed against them. Timing rows below are
printed and paired evidence, never asserted thresholds, and no ratio or speedup is claimed across
invocations or between public and C-direct attribution columns. No automated benchmark cadence was
added, and the existing disposable fixed worker was not created, stopped or deleted by this campaign.

**Setup notes and source-level reliability observation (no tracked source change).** The ignored
untracked binaries `~/b222/.lake/build/bin/perfDispatch`, `~/b222-base/.lake/build/bin/perfDispatch`
and `~/b222/.lake/build/bin/pinnedPrivateBench` were patched in place with
`nix develop -c patchelf --set-interpreter /nix/store/h4wfwic161kxrr74jlzla5lsm28hgary-glibc-2.44-25/lib/ld-linux-x86-64.so.2`
because `/lib64/ld-linux-x86-64.so.2` is `stub-ld` on this NixOS worker; `.lake/` is gitignored, so no
tracked source, driver or test changed and both trees stayed clean. For native-sync C-direct rows,
`bench/dispatch.sh` builds the helper fresh in a temporary directory on each invocation; every
native-sync invocation ran inside an unprivileged `unshare -rm` namespace with only that resolved
glibc loader bind-mounted over `/lib64/ld-linux-x86-64.so.2`. Base revision `0ec0edb` has no
`machine-fastpath` scenario and its prepared binary set contained only `perfDispatch`, so
machine-fastpath and pinnedPrivateBench are head-only on `4dd7281`; the `pinnedPrivateBench --measure`
run used the head build against its in-process base-replica reference, not a whole-revision base
binary. During the head handoff-matrix group-1 second ABBA cycle on `4dd7281`, one invocation hung on
`route=shared-to-pinned`, `handoff=spsc`, `workers=4`, `streams=4`, `capacity=64`, `burst=8`,
`contention=0`, `tail=none` (12 threads in `futex_do_wait`/`do_epoll_wait`/`hrtimer_nanosleep`, 2 s
CPU and 0.6% CPU at the 5:32 capture, load 0.01-0.04); the same head group-1 first cycle and both base
cycles completed normally. The hung process was terminated, and the 379-line partial stream and
process evidence were preserved outside the repository at
`~/b222-results/evidence/b222-handoff-matrix-4dd7281-partial-379.txt` and
`~/b222-results/evidence/hang-evidence.txt`; the 123 partial records from that cycle were discarded
from the committed stream. This hang is tracked in issue #229, its root cause is not yet isolated,
and no reliability claim is made for the hung selection (`shared-to-pinned` / handoff `spsc`,
`workers=4`, `streams=4`, `capacity=64`, `burst=8`, `contention=0`, `tail=none`). The exact head
group-1 command was rerun once under `timeout --signal=TERM --kill-after=30s 600` (exact command in
the sidecar), exiting `0` with 256 records and the same selection-key set as cycle 1; the committed
head stream is 256 (cycle 1) + 256 (retry) + 38 (group 2) = 550. The hang is a source-level
reliability observation on `4dd7281`, not a benchmark record.

**Exact commands.** For every command group below the side order was head, base, base, head (ABBA);
head ran from `~/b222` with `--commit 4dd72814632a7da5ac50fe2e0bf93ab411ca4091`, base from
`~/b222-base` with `--commit 0ec0edbd2dc7423331813827f5e03fbebed9c181`, stdout appended to the matching
raw file and stderr to a separate file under `~/b222-results/`. `$SHA` is the side's full commit;
`$repo` is that side's repository root. No invocation passed `--perf-stat`.

```bash
HEAD=4dd72814632a7da5ac50fe2e0bf93ab411ca4091
BASE=0ec0edbd2dc7423331813827f5e03fbebed9c181

# handoff-dispatch groups 1-6
bash bench/dispatch.sh --scenario handoff-dispatch --mode cps --arm spsc,mpsc,channel,home --lane-path public --wake scheduler --capacity 1,8,64,256 --burst 1 --workers 1 --streams 1 --tail none --iterations 200 --repeats 1 --pin-cpus none --commit "$SHA"
bash bench/dispatch.sh --scenario handoff-dispatch --mode cps --arm spsc,mpsc,channel,home --lane-path public --wake scheduler --capacity 64 --burst 1,8 --workers 1,2,4 --streams 1,4,16 --tail none --iterations 200 --repeats 1 --pin-cpus none --commit "$SHA"
bash bench/dispatch.sh --scenario handoff-dispatch --mode cps --arm all --lane-path public --wake all --capacity 8 --burst 1 --workers 2 --streams 4 --tail none --iterations 200 --repeats 1 --pin-cpus none --commit "$SHA"
bash bench/dispatch.sh --scenario handoff-dispatch --mode cps --arm all --lane-path public --wake scheduler --capacity 8 --burst 8 --workers 2 --streams 4 --tail none,close,drain,cancel --iterations 200 --repeats 1 --pin-cpus none --commit "$SHA"
bash bench/dispatch.sh --scenario handoff-dispatch --mode cps --arm spsc,mpsc,channel --lane-path public --wake external --capacity 8 --burst 8 --workers 2 --streams 4 --tail none,close,drain,cancel --iterations 200 --repeats 1 --pin-cpus none --commit "$SHA"
bash bench/dispatch.sh --scenario handoff-dispatch --mode cps --arm spsc,mpsc,channel --lane-path ffi --capacity 1,8,64,256 --burst 1,8 --tail none --iterations 1000 --repeats 1 --pin-cpus none --commit "$SHA"

# handoff-matrix groups 1-2
bash bench/dispatch.sh --scenario handoff-matrix --mode cps --route pinned-to-shared,shared-to-pinned,external --handoff all --capacity 8,64 --burst 1,8 --workers 2,4 --streams 1,4 --contention off,on --tail none --iterations 200 --repeats 1 --pin-cpus none --commit "$SHA"
bash bench/dispatch.sh --scenario handoff-matrix --mode cps --route pinned-to-shared,shared-to-pinned,external --handoff all --capacity 8 --burst 1 --workers 2 --streams 1 --contention off --tail none,close,drain,cancel --iterations 200 --repeats 1 --pin-cpus none --commit "$SHA"

# native-sync async/cps, each invocation inside the unshare loader-bind wrapper
for mode in async cps; do
  unshare -rm bash -c '
    set -e
    mount --bind /nix/store/h4wfwic161kxrr74jlzla5lsm28hgary-glibc-2.44-25/lib/ld-linux-x86-64.so.2 /lib64/ld-linux-x86-64.so.2
    cd "$2"; shift 2; bash bench/dispatch.sh "$@"
  ' bash "$LOADER" "$repo" --scenario native-sync --mode "$mode" --native-path public,c-direct --family channel,mutex,semaphore --case contention,parked,cancel,close --waiters 1,2,8 --iterations 200 --repeats 1 --pin-cpus none --commit "$sha"
done

# head-only machine-fastpath loop, from ~/b222
M=4dd72814632a7da5ac50fe2e0bf93ab411ca4091
for op in spawn select channel timer; do
  for cycle in 1 2 3 4 5; do
    if (( cycle % 2 == 1 )); then modes=(async cps direct); else modes=(direct cps async); fi
    for mode in "${modes[@]}"; do
      bash bench/dispatch.sh --scenario machine-fastpath --mode "$mode" --operator "$op" \
        --iterations 1000 --repeats 1 --pin-cpus none --binary .lake/build/bin/perfDispatch \
        --commit "$M" >> ~/b222-results/b222-machine-fastpath-4dd7281.txt
    done
  done
done

# head-only pinnedPrivateBench direct invocation, from ~/b222
LD_LIBRARY_PATH="$PWD/.lake/build/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}" \
  .lake/build/bin/pinnedPrivateBench --measure \
  > ~/b222-results/b222-pinned-private-bench-4dd7281.txt 2> ~/b222-results/b222-pinned-private-bench-4dd7281.err
```

**Paired comparison method.** Each table row is one exact selection key; for each side the reported
`min nsPerOp / p50 / p99 / p999` is the minimum of that integer field over all records for that key in
that side's raw stream. Distinct keys have two readings per side (two ABBA rounds); 4 handoff-dispatch
keys and 8 handoff-matrix keys selected by overlapping command groups have four readings per side.
Base and head selection-key multisets and order are identical in all three paired scenarios, and
every record's percentiles satisfy `p50Ns <= p99Ns <= p999Ns`. Values are per-side minima of printed
records, not ratios and not asserted thresholds; no ratio column is used. Full per-selection tables
are in the sidecar; the tables below show matched selections and full native-sync rows.

**Observed handoff-dispatch paired results (`b222-handoff-dispatch-0ec0edb.txt` vs
`b222-handoff-dispatch-4dd7281.txt`).** All cells are per-side minima in `nsPerOp / p50 / p99 / p999`
nanoseconds; each column names its measured commit. Settings in the first table are
`workers/streams/capacity/burst` with `tail=none`.

| path / wakeMode / arm | settings (workers/streams/capacity/burst) | base `0ec0edb` min nsPerOp / p50 / p99 / p999 | head `4dd7281` min nsPerOp / p50 / p99 / p999 |
| --- | --- | --- | --- |
| ffi/none/channel | 1/1/1/1 | 219 / 161 / 171 / 481 | 216 / 161 / 171 / 471 |
| ffi/none/mpsc | 1/1/64/1 | 251 / 200 / 231 / 501 | 261 / 200 / 240 / 4217 |
| ffi/none/spsc | 1/1/1/1 | 142 / 80 / 101 / 270 | 138 / 80 / 100 / 320 |
| public/external/channel | 2/4/8/1 | 4904 / 16675 / 35874 / 47772 | 4468 / 14292 / 32760 / 43005 |
| public/external/mpsc | 2/4/8/1 | 9336 / 33852 / 64097 / 70737 | 9210 / 34302 / 63106 / 72560 |
| public/external/spsc | 2/4/8/1 | 8931 / 30005 / 77658 / 114163 | 9025 / 29915 / 61012 / 117578 |
| public/native-poll/channel | 2/4/8/1 | 7891 / 18338 / 58729 / 62384 | 7253 / 16185 / 168005 / 174234 |
| public/native-poll/mpsc | 2/4/8/1 | 9960 / 35224 / 64108 / 71108 | 9998 / 35364 / 76646 / 94553 |
| public/native-poll/spsc | 2/4/8/1 | 7348 / 22975 / 54542 / 89927 | 6981 / 22114 / 58479 / 117829 |
| public/scheduler/channel | 4/4/64/8 | 6953 / 23526 / 54372 / 58229 | 6777 / 22444 / 57177 / 59731 |
| public/scheduler/home | 2/4/8/1 | 14723 / 55294 / 80983 / 84428 | 13762 / 25899 / 695866 / 1387295 |
| public/scheduler/mpsc | 4/4/64/8 | 8477 / 28023 / 59670 / 80332 | 9017 / 27102 / 63336 / 114563 |
| public/scheduler/spsc | 4/4/64/1 | 5170 / 16775 / 45158 / 68644 | 6071 / 18738 / 43436 / 57367 |

**`spsc`, public `scheduler`, capacity sweep (`workers=1, streams=1, burst=1, tail=none`), paired
minima (`0ec0edb` vs `4dd7281`).**

| capacity | base `0ec0edb` min nsPerOp / p50 / p99 / p999 | head `4dd7281` min nsPerOp / p50 / p99 / p999 |
| --- | --- | --- |
| 1 | 10735 / 9675 / 15744 / 36265 | 10478 / 9405 / 19369 / 36486 |
| 8 | 10694 / 9635 / 17397 / 36625 | 10407 / 9314 / 18108 / 36886 |
| 64 | 10846 / 9775 / 16234 / 37667 | 10536 / 9364 / 16856 / 36755 |
| 256 | 10985 / 9785 / 16775 / 38328 | 10316 / 9264 / 14983 / 34572 |

**`external` wake tails (`capacity=8, burst=8, workers=2, streams=4`), paired minima (`0ec0edb` vs
`4dd7281`).**

| arm | tail | base `0ec0edb` min nsPerOp / p50 / p99 / p999 | head `4dd7281` min nsPerOp / p50 / p99 / p999 |
| --- | --- | --- | --- |
| channel | none | 6857 / 23556 / 43356 / 49986 | 5546 / 19019 / 34152 / 44818 |
| channel | close | 26001 / 7221 / 18348 / 22284 | 25835 / 7612 / 21763 / 25128 |
| channel | drain | 12478 / 37877 / 146132 / 342330 | 12022 / 37187 / 54723 / 392405 |
| mpsc | none | 10991 / 40722 / 60391 / 69696 | 11016 / 39771 / 115835 / 128706 |
| mpsc | close | 24179 / 5458 / 18548 / 25800 | 28500 / 5428 / 19269 / 30006 |
| mpsc | drain | 10801 / 40021 / 77457 / 85600 | 10704 / 38479 / 84819 / 100052 |
| spsc | none | 13141 / 37798 / 65159 / 304953 | 12759 / 36956 / 64428 / 319986 |
| spsc | close | 25261 / 4236 / 11417 / 15273 | 25659 / 4167 / 13670 / 17406 |
| spsc | drain | 11317 / 32520 / 58689 / 338924 | 11777 / 33220 / 60732 / 287416 |
| spsc | cancel | 25056 / 4246 / 12569 / 14912 | 26857 / 4427 / 13921 / 18097 |

On these paired minima, head `4dd7281` has a lower `nsPerOp` on 101 of 140 keys (1 equal, 38 higher),
lower `p50Ns` on 99 keys (14 equal, 27 higher) and lower `p99Ns` on 73 keys (5 equal, 62 higher).

**Observed handoff-matrix paired results (`b222-handoff-matrix-0ec0edb.txt` vs
`b222-handoff-matrix-4dd7281.txt`).** All cells are per-side minima in `nsPerOp / p50 / p99 / p999`
nanoseconds; each column names its measured commit. The first table uses the selected `tail=none`
settings with `workers/streams/capacity/burst cont=0`.

| route / handoff | settings (workers/streams/capacity/burst cont) | base `0ec0edb` min nsPerOp / p50 / p99 / p999 | head `4dd7281` min nsPerOp / p50 / p99 / p999 |
| --- | --- | --- | --- |
| external/inline | 2/1/64/1 cont=0 | 5193 / 4427 / 15884 / 42104 | 5330 / 4337 / 14362 / 38268 |
| external/mpsc | 2/4/64/1 cont=0 | 9399 / 33631 / 94714 / 138932 | 8814 / 32608 / 58899 / 64228 |
| external/spsc | 4/4/64/1 cont=0 | 9934 / 31849 / 54613 / 79571 | 10841 / 37565 / 84458 / 116142 |
| pinned-to-shared/inline | 4/4/8/1 cont=0 | 1225 / 180 / 1181 / 4767 | 1239 / 180 / 1272 / 4778 |
| pinned-to-shared/shared | 2/4/8/1 cont=0 | 7133 / 24236 / 38819 / 40081 | 6725 / 24045 / 39128 / 42022 |
| shared-to-pinned/mailbox | 2/1/8/1 cont=0 | 19248 / 17516 / 27391 / 71199 | 16811 / 15493 / 28812 / 57458 |
| shared-to-pinned/mpsc | 2/4/8/1 cont=0 | 13175 / 50537 / 74503 / 76807 | 12983 / 48384 / 67870 / 81541 |
| shared-to-pinned/spsc | 2/4/64/1 cont=0 | 8728 / 29835 / 58960 / 82736 | 8414 / 28322 / 46168 / 114079 |

**Contention comparison (`capacity=64, burst=1, workers=2, streams=1, tail=none`), paired minima
(`0ec0edb` vs `4dd7281`).**

| route | handoff | contention | base `0ec0edb` min nsPerOp / p50 / p99 / p999 | head `4dd7281` min nsPerOp / p50 / p99 / p999 |
| --- | --- | --- | --- | --- |
| external | inline | 0 | 5193 / 4427 / 15884 / 42104 | 5330 / 4337 / 14362 / 38268 |
| external | inline | 1 | 19577 / 18528 / 29816 / 52480 | 19253 / 17816 / 26170 / 84428 |
| external | mpsc | 0 | 13989 / 12779 / 24747 / 70377 | 13958 / 12669 / 29534 / 55312 |
| external | mpsc | 1 | 29273 / 26961 / 54543 / 101534 | 28702 / 26610 / 53341 / 92931 |
| external | spsc | 0 | 16474 / 14151 / 41893 / 67984 | 15917 / 13450 / 28163 / 93108 |
| external | spsc | 1 | 28596 / 26250 / 40221 / 174756 | 28321 / 25949 / 58980 / 92858 |
| pinned-to-shared | inline | 0 | 1241 / 180 / 2484 / 4737 | 1817 / 181 / 2363 / 6250 |
| pinned-to-shared | inline | 1 | 2427 / 1512 / 7081 / 12369 | 2076 / 1372 / 5979 / 11377 |
| pinned-to-shared | shared | 0 | 9686 / 8342 / 19269 / 35884 | 9581 / 7692 / 18689 / 38739 |
| pinned-to-shared | shared | 1 | 7652 / 6389 / 16425 / 43666 | 7641 / 6189 / 22012 / 39610 |
| shared-to-pinned | mailbox | 0 | 19275 / 17547 / 31307 / 61674 | 16781 / 15393 / 28123 / 58096 |
| shared-to-pinned | mailbox | 1 | 19938 / 18498 / 32529 / 76316 | 18143 / 16004 / 58529 / 113012 |
| shared-to-pinned | mpsc | 0 | 14666 / 13220 / 24878 / 45379 | 14031 / 12719 / 24377 / 41831 |
| shared-to-pinned | mpsc | 1 | 27088 / 25729 / 36085 / 48043 | 26740 / 25539 / 38368 / 48844 |
| shared-to-pinned | spsc | 0 | 12710 / 12018 / 21312 / 38328 | 12329 / 11487 / 21423 / 40812 |
| shared-to-pinned | spsc | 1 | 27357 / 26069 / 35544 / 60482 | 26781 / 25337 / 37618 / 61964 |

**Tails (`capacity=8, burst=1, workers=2, streams=1, contention=0`), paired minima (`0ec0edb` vs
`4dd7281`).**

| route | handoff | tail | base `0ec0edb` min nsPerOp / p50 / p99 / p999 | head `4dd7281` min nsPerOp / p50 / p99 / p999 |
| --- | --- | --- | --- | --- |
| external | mpsc | close | 24837 / 2564 / 5358 / 19378 | 23304 / 2544 / 19439 / 21041 |
| external | mpsc | drain | 15624 / 12879 / 67200 / 78427 | 15916 / 13179 / 64856 / 103223 |
| external | spsc | cancel | 25028 / 1933 / 4066 / 17416 | 26907 / 1973 / 7902 / 18347 |
| external | spsc | close | 28043 / 1893 / 9494 / 13861 | 27394 / 1893 / 8483 / 14011 |
| external | spsc | drain | 16557 / 14151 / 36214 / 70505 | 17189 / 13820 / 65147 / 144063 |
| shared-to-pinned | mailbox | close | 38265 / 24606 / 36664 / 74871 | 35100 / 21592 / 38928 / 74561 |
| shared-to-pinned | mpsc | close | 4653 / 2343 / 4807 / 18627 | 4917 / 2313 / 18457 / 33510 |
| shared-to-pinned | mpsc | drain | 14742 / 13110 / 25387 / 50445 | 14175 / 12498 / 36665 / 42203 |
| shared-to-pinned | spsc | cancel | 4492 / 1772 / 3686 / 13080 | 4262 / 1752 / 3536 / 15433 |
| shared-to-pinned | spsc | close | 4219 / 1643 / 3115 / 11927 | 4067 / 1643 / 6750 / 11778 |
| shared-to-pinned | spsc | drain | 12700 / 10896 / 24707 / 58707 | 12608 / 11657 / 23765 / 50555 |

On these paired minima, head `4dd7281` has a lower `nsPerOp` on 183 of 267 keys (84 higher), lower
`p50Ns` on 198 keys (8 equal, 61 higher) and lower `p99Ns` on 131 keys (136 higher).

**Observed native-sync public versus C-direct paired attribution (`b222-native-sync-0ec0edb.txt` vs
`b222-native-sync-4dd7281.txt`).** Every cell is per-side minima in `nsPerOp / p50 / p99 / p999`
nanoseconds; public is the Lean wrapper and machine/carrier choreography, C-direct is the standalone
helper calling the native `np_sync_*` core with bare wait nodes. They measure different scopes and
are attribution rows, not a claimed speedup ratio or asserted threshold. Full 60-row paired table
covering both paths (120 unique path selections):

| mode | family | case | waiters | public base `0ec0edb` min nsPerOp / p50 / p99 / p999 | public head `4dd7281` min nsPerOp / p50 / p99 / p999 | c-direct base `0ec0edb` min nsPerOp / p50 / p99 / p999 | c-direct head `4dd7281` min nsPerOp / p50 / p99 / p999 |
| --- | --- | --- | --- | --- | --- | --- | --- |
| async | channel | contention | 1 | 4310 / 1653 / 6169 / 84836 | 4455 / 1733 / 9274 / 85688 | 4209 / 3345 / 7181 / 13180 | 4319 / 3355 / 6209 / 9525 |
| async | channel | contention | 2 | 4168 / 1522 / 10085 / 85908 | 4245 / 1492 / 4557 / 88842 | 4903 / 4456 / 31036 / 236873 | 4817 / 4437 / 26139 / 355068 |
| async | channel | contention | 8 | 3882 / 1432 / 7071 / 10296 | 3738 / 1422 / 3486 / 10426 | 8027 / 5789 / 314037 / 690968 | 7588 / 5358 / 659619 / 723675 |
| async | channel | parked | 1 | 14922 / 6230 / 16024 / 37866 | 13412 / 5408 / 18277 / 31377 | 900 / 180 / 260 / 1862 | 871 / 181 / 241 / 1703 |
| async | channel | parked | 2 | 26488 / 13941 / 28442 / 56394 | 22845 / 11197 / 28011 / 51186 | 998 / 220 / 301 / 1983 | 1009 / 220 / 380 / 1733 |
| async | channel | parked | 8 | 97256 / 60931 / 75953 / 112728 | 81353 / 46539 / 60299 / 91316 | 1876 / 471 / 661 / 2263 | 1859 / 461 / 711 / 2053 |
| async | channel | cancel | 1 | 20896 / 8643 / 30466 / 56555 | 19044 / 8302 / 24887 / 53720 | 873 / 161 / 220 / 1813 | 880 / 170 / 221 / 1712 |
| async | channel | cancel | 2 | 30578 / 14201 / 29243 / 63865 | 28929 / 13890 / 29825 / 63965 | 1066 / 200 / 330 / 1943 | 1177 / 201 / 430 / 1873 |
| async | channel | cancel | 8 | 95913 / 48352 / 85968 / 134320 | 93613 / 47650 / 75412 / 112407 | 1881 / 431 / 661 / 2073 | 1931 / 440 / 671 / 2003 |
| async | channel | close | 1 | 13653 / 6069 / 17195 / 25638 | 12765 / 5368 / 14272 / 23085 | 803 / 150 / 220 / 1513 | 789 / 150 / 230 / 1732 |
| async | channel | close | 2 | 20551 / 9344 / 17396 / 30375 | 18091 / 7922 / 19529 / 32608 | 947 / 190 / 281 / 1833 | 934 / 181 / 260 / 1642 |
| async | channel | close | 8 | 66006 / 30094 / 45448 / 57395 | 53951 / 24006 / 33700 / 44466 | 1975 / 431 / 661 / 1733 | 1817 / 421 / 641 / 1712 |
| async | mutex | contention | 1 | 2781 / 581 / 2864 / 3946 | 2969 / 611 / 2904 / 4316 | 847 / 91 / 150 / 1572 | 860 / 91 / 160 / 1502 |
| async | mutex | contention | 2 | 2649 / 570 / 2965 / 3886 | 2631 / 571 / 2614 / 3836 | 815 / 91 / 150 / 1452 | 1025 / 100 / 1792 / 2684 |
| async | mutex | contention | 8 | 2606 / 561 / 2804 / 5488 | 2545 / 571 / 2804 / 11768 | 2006 / 911 / 23745 / 26158 | 2675 / 1542 / 40941 / 78938 |
| async | mutex | parked | 1 | 15325 / 6290 / 15874 / 30716 | 13477 / 5268 / 18157 / 28342 | 772 / 200 / 290 / 1632 | 765 / 191 / 240 / 1762 |
| async | mutex | parked | 2 | 22094 / 9434 / 13690 / 36325 | 19244 / 7912 / 13239 / 33910 | 940 / 231 / 331 / 1663 | 907 / 231 / 280 / 1733 |
| async | mutex | parked | 8 | 64691 / 28472 / 41722 / 64405 | 56084 / 23174 / 31286 / 49374 | 1873 / 470 / 741 / 1893 | 1796 / 480 / 551 / 2113 |
| async | mutex | cancel | 1 | 22083 / 9875 / 18558 / 63615 | 20402 / 9064 / 18488 / 59749 | 804 / 180 / 231 / 1572 | 770 / 180 / 280 / 1592 |
| async | mutex | cancel | 2 | 36561 / 16745 / 25518 / 72778 | 33037 / 15423 / 30646 / 70125 | 936 / 210 / 281 / 1752 | 906 / 211 / 290 / 1723 |
| async | mutex | cancel | 8 | 121490 / 59198 / 118927 / 152557 | 104729 / 53349 / 85667 / 167248 | 1756 / 460 / 521 / 1963 | 1824 / 450 / 611 / 1963 |
| async | semaphore | contention | 1 | 2914 / 581 / 3225 / 4106 | 2810 / 601 / 3044 / 4136 | 719 / 91 / 140 / 1592 | 781 / 100 / 160 / 1562 |
| async | semaphore | contention | 2 | 2815 / 561 / 2744 / 18998 | 2658 / 581 / 2774 / 3886 | 661 / 91 / 150 / 1562 | 1048 / 140 / 1893 / 2313 |
| async | semaphore | contention | 8 | 2491 / 561 / 1693 / 4757 | 2635 / 591 / 1873 / 4237 | 2280 / 1161 / 13931 / 51536 | 2469 / 3445 / 34462 / 115842 |
| async | semaphore | parked | 1 | 14437 / 6209 / 15983 / 31577 | 13014 / 5378 / 11316 / 34041 | 790 / 180 / 250 / 1773 | 805 / 190 / 240 / 1693 |
| async | semaphore | parked | 2 | 22884 / 9674 / 24276 / 37997 | 18910 / 7892 / 14281 / 35102 | 945 / 220 / 281 / 1823 | 942 / 211 / 290 / 1792 |
| async | semaphore | parked | 8 | 66533 / 29294 / 38978 / 67811 | 56003 / 23765 / 37827 / 51627 | 1860 / 460 / 721 / 1983 | 1952 / 451 / 762 / 2003 |
| async | semaphore | cancel | 1 | 19256 / 8512 / 18798 / 56604 | 18934 / 8202 / 27821 / 52978 | 786 / 161 / 201 / 1502 | 783 / 160 / 241 / 1903 |
| async | semaphore | cancel | 2 | 30566 / 14231 / 25909 / 65618 | 29254 / 13810 / 40951 / 61842 | 954 / 200 / 361 / 1572 | 913 / 191 / 260 / 1652 |
| async | semaphore | cancel | 8 | 94276 / 47871 / 65017 / 138146 | 89509 / 46490 / 65869 / 93709 | 1935 / 431 / 781 / 2333 | 1854 / 441 / 671 / 1943 |
| cps | channel | contention | 1 | 2905 / 601 / 3495 / 12479 | 2765 / 581 / 2734 / 7661 | 4224 / 3375 / 6169 / 11137 | 4161 / 3345 / 6169 / 9524 |
| cps | channel | contention | 2 | 2435 / 551 / 3455 / 8983 | 2455 / 531 / 2764 / 8032 | 4978 / 4277 / 26880 / 228570 | 4937 / 4327 / 23636 / 406767 |
| cps | channel | contention | 8 | 2255 / 510 / 1612 / 8763 | 2142 / 491 / 1863 / 7161 | 7487 / 5849 / 564691 / 752993 | 7951 / 6189 / 492023 / 739212 |
| cps | channel | parked | 1 | 16377 / 6951 / 19449 / 35823 | 14328 / 5798 / 11136 / 31077 | 851 / 180 / 240 / 1803 | 850 / 180 / 260 / 1893 |
| cps | channel | parked | 2 | 35483 / 21211 / 33860 / 59018 | 28167 / 15964 / 31046 / 49464 | 1023 / 221 / 331 / 1793 | 1019 / 221 / 310 / 1843 |
| cps | channel | parked | 8 | 260643 / 216612 / 236943 / 284103 | 193796 / 154761 / 184705 / 198816 | 1893 / 470 / 641 / 2193 | 1948 / 460 / 701 / 2273 |
| cps | channel | cancel | 1 | 20475 / 9484 / 23244 / 63344 | 18692 / 8893 / 21542 / 59198 | 863 / 161 / 231 / 1592 | 881 / 161 / 211 / 1772 |
| cps | channel | cancel | 2 | 32999 / 15884 / 28031 / 73740 | 29573 / 14942 / 27682 / 68422 | 1041 / 200 / 291 / 1693 | 1004 / 200 / 280 / 1782 |
| cps | channel | cancel | 8 | 110263 / 56154 / 69754 / 113129 | 97648 / 51507 / 61561 / 106108 | 1879 / 441 / 631 / 2153 | 1835 / 441 / 570 / 2163 |
| cps | channel | close | 1 | 14871 / 6019 / 17927 / 26008 | 12863 / 5468 / 7592 / 26479 | 870 / 150 / 230 / 1392 | 775 / 150 / 190 / 1472 |
| cps | channel | close | 2 | 22439 / 9534 / 13190 / 33260 | 19153 / 8222 / 11888 / 30455 | 933 / 181 / 281 / 1592 | 1029 / 181 / 301 / 1563 |
| cps | channel | close | 8 | 74301 / 31217 / 52759 / 59809 | 62098 / 27381 / 40931 / 55183 | 1758 / 421 / 491 / 1923 | 1868 / 421 / 701 / 2244 |
| cps | mutex | contention | 1 | 2415 / 290 / 2494 / 4087 | 2375 / 280 / 2394 / 4487 | 1035 / 90 / 190 / 1422 | 755 / 100 / 151 / 1522 |
| cps | mutex | contention | 2 | 2268 / 260 / 2484 / 4036 | 2197 / 251 / 2544 / 4366 | 801 / 100 / 150 / 1533 | 1089 / 1101 / 1953 / 2904 |
| cps | mutex | contention | 8 | 1972 / 250 / 1592 / 4246 | 1916 / 250 / 1262 / 4207 | 2080 / 1352 / 25418 / 30296 | 3372 / 290 / 10075 / 44005 |
| cps | mutex | parked | 1 | 14842 / 6169 / 18557 / 28333 | 13535 / 5568 / 18157 / 27291 | 770 / 200 / 280 / 1623 | 772 / 200 / 280 / 1623 |
| cps | mutex | parked | 2 | 22135 / 9424 / 20580 / 36354 | 18949 / 8012 / 13800 / 31757 | 906 / 231 / 320 / 1763 | 897 / 231 / 311 / 1732 |
| cps | mutex | parked | 8 | 66196 / 28913 / 37415 / 57736 | 53879 / 23364 / 42313 / 50826 | 1877 / 461 / 561 / 1983 | 1789 / 471 / 581 / 2023 |
| cps | mutex | cancel | 1 | 20080 / 9273 / 27851 / 63185 | 18122 / 8733 / 17807 / 55693 | 813 / 180 / 250 / 8723 | 775 / 180 / 251 / 1563 |
| cps | mutex | cancel | 2 | 32907 / 15834 / 27701 / 71426 | 29044 / 14572 / 24997 / 65617 | 953 / 211 / 360 / 1732 | 948 / 230 / 321 / 1933 |
| cps | mutex | cancel | 8 | 99478 / 53119 / 61101 / 108722 | 90597 / 49383 / 68412 / 107130 | 1740 / 451 / 511 / 2003 | 1798 / 461 / 531 / 2434 |
| cps | semaphore | contention | 1 | 2467 / 280 / 2404 / 4306 | 2575 / 281 / 2684 / 4968 | 823 / 91 / 161 / 1613 | 994 / 100 / 150 / 1422 |
| cps | semaphore | contention | 2 | 2154 / 251 / 2474 / 3916 | 2129 / 251 / 2854 / 4657 | 1110 / 802 / 1793 / 2984 | 645 / 100 / 160 / 1582 |
| cps | semaphore | contention | 8 | 1936 / 241 / 1162 / 4226 | 1971 / 250 / 1322 / 4748 | 2554 / 1432 / 20220 / 47721 | 2844 / 2324 / 35133 / 48352 |
| cps | semaphore | parked | 1 | 14511 / 6119 / 8502 / 29845 | 12577 / 5348 / 12288 / 27711 | 784 / 180 / 240 / 1873 | 796 / 181 / 241 / 2023 |
| cps | semaphore | parked | 2 | 21780 / 9324 / 18788 / 34992 | 18550 / 7882 / 10907 / 32749 | 914 / 211 / 280 / 1783 | 924 / 211 / 350 / 1753 |
| cps | semaphore | parked | 8 | 65171 / 28533 / 41943 / 55372 | 54199 / 23315 / 37395 / 52368 | 1805 / 451 / 621 / 2273 | 1877 / 460 / 741 / 2384 |
| cps | semaphore | cancel | 1 | 19382 / 9094 / 25108 / 58808 | 17953 / 8472 / 21231 / 63865 | 858 / 160 / 320 / 1713 | 782 / 161 / 231 / 1843 |
| cps | semaphore | cancel | 2 | 30310 / 15253 / 22954 / 70164 | 28599 / 14451 / 24546 / 63735 | 909 / 200 / 250 / 1633 | 917 / 191 / 261 / 1842 |
| cps | semaphore | cancel | 8 | 99029 / 52238 / 68352 / 110434 | 88397 / 48652 / 62873 / 98337 | 1761 / 431 / 541 / 2063 | 1785 / 440 / 621 / 1963 |

On the public path, head `4dd7281` has lower `p50Ns` and lower `nsPerOp` on all 18 parked selections,
all 18 cancel selections and all 6 close selections; contention is mixed (7 of 18 lower on `p50Ns`,
11 of 18 lower on `nsPerOp`). No threshold is asserted.

**Machine-fastpath medians (head-only, measured on `4dd7281`,
`b222-machine-fastpath-4dd7281.txt`).** The file has 60 records: 4 operators x 3 modes x 5
interleaved cycles (`iterations=1000`, `repeats=1`, `--pin-cpus none`, single carrier). Each row is
the median of the five per-invocation values for that operator/mode pair in nanoseconds; there is no
base machine-fastpath record on this worker. Direct medians are lower than `async` medians on `p50`
for `select` (60 vs 1032 ns), `channel` (130 vs 421 ns), `spawn` (1382 vs 1733 ns) and `timer`
(1512 vs 1662 ns) on `4dd7281`; `cps` p50 medians are 1062, 221, 4537 and 1832 ns respectively. These
are head-only printed medians, not asserted thresholds and not a cross-machine comparison with §14.8.

| operator | mode | nsPerOp (ns) | p50 (ns) | p99 (ns) | p999 (ns) | measured on |
| --- | --- | --- | --- | --- | --- | --- |
| spawn | async | 2897 | 1733 | 2274 | 13180 | `4dd7281` |
| spawn | cps | 5696 | 4537 | 8473 | 19950 | `4dd7281` |
| spawn | direct | 2556 | 1382 | 1933 | 15743 | `4dd7281` |
| select | async | 1703 | 1032 | 3225 | 10545 | `4dd7281` |
| select | cps | 2000 | 1062 | 3125 | 15613 | `4dd7281` |
| select | direct | 538 | 60 | 91 | 861 | `4dd7281` |
| channel | async | 1178 | 421 | 2654 | 7351 | `4dd7281` |
| channel | cps | 1163 | 221 | 1693 | 6219 | `4dd7281` |
| channel | direct | 601 | 130 | 150 | 231 | `4dd7281` |
| timer | async | 2194 | 1662 | 2524 | 12159 | `4dd7281` |
| timer | cps | 2392 | 1832 | 2704 | 17956 | `4dd7281` |
| timer | direct | 1999 | 1512 | 2293 | 14192 | `4dd7281` |

**pinnedPrivateBench `--measure` multipliers (head-only, measured on `4dd7281`,
`b222-pinned-private-bench-4dd7281.txt`).** The file has 305 lines = 300 pair rows + 5 ratio rows.
The reference side is the harness's in-process base-replica mechanism (a mutex-backed pinned lane
reconstruction), not the base revision or a whole-revision comparison. Each ratio row is in
multiplier units, constructed as the median of 30 same-workload per-pair candidate ns/item divided by
reference ns/item; the raw pairs are preserved unchanged. No timing threshold is asserted.

| workload | metric | unit | construction | value (candidate / reference) | measured on |
| --- | --- | --- | --- | --- | --- |
| owner-continuation | owner | multiplier | median of 30 same-workload per-pair candidate ns/item / reference ns/item | 0.669865 | `4dd7281` |
| foreign-bulk | producer-delivery | multiplier | median of 30 same-workload per-pair candidate ns/item / reference ns/item | 0.301794 | `4dd7281` |
| foreign-bulk | bulk-completion | multiplier | median of 30 same-workload per-pair candidate ns/item / reference ns/item | 0.252488 | `4dd7281` |
| parked-handoff | handoff | multiplier | median of 30 same-workload per-pair candidate ns/item / reference ns/item | 1.021126 | `4dd7281` |
| timer-handoff | handoff | multiplier | median of 30 same-workload per-pair candidate ns/item / reference ns/item | 1.027433 | `4dd7281` |

**Same-shape reference to B219 bench2 (`0ec0edb`) — no cross-machine ratio.** The `bench2` column was
measured on worker `bench2-01a27fa0` on `0ec0edb` (§14.6); the `bench3` columns are this worker's
paired minima on `0ec0edb` (base) and `4dd7281` (head). They are different machines and records, so
**no ratio is claimed between columns**; the table is a same-shape reference only. The bench2 column
is recomputed as the per-selection-key minimum from the B219 bench2 raw files
`bench/results/handoff-dispatch-0ec0edb.txt`, `bench/results/handoff-matrix-0ec0edb.txt` and
`bench/results/native-sync-0ec0edb.txt` (the unprefixed §14.6 files), not from the `b222-` base
streams, using the same method as the bench3 columns, so where a bench2 file has duplicate selection
keys it can differ from a single-row value printed in §14.6.

| selection | bench2 `0ec0edb` min nsPerOp / p50 / p99 / p999 | bench3 base `0ec0edb` min nsPerOp / p50 / p99 / p999 | bench3 head `4dd7281` min nsPerOp / p50 / p99 / p999 |
| --- | --- | --- | --- |
| handoff-dispatch spsc public scheduler cap=1 | 10703 / 9684 / 17816 / 36323 | 10735 / 9675 / 15744 / 36265 | 10478 / 9405 / 19369 / 36486 |
| handoff-dispatch spsc public scheduler cap=8 | 11312 / 9695 / 27301 / 44947 | 10694 / 9635 / 17397 / 36625 | 10407 / 9314 / 18108 / 36886 |
| handoff-dispatch spsc public scheduler cap=64 | 11100 / 9965 / 18207 / 36564 | 10846 / 9775 / 16234 / 37667 | 10536 / 9364 / 16856 / 36755 |
| handoff-dispatch spsc public scheduler cap=256 | 10615 / 9604 / 14451 / 36214 | 10985 / 9785 / 16775 / 38328 | 10316 / 9264 / 14983 / 34572 |
| handoff-dispatch channel external none | 6519 / 22804 / 42223 / 50825 | 6857 / 23556 / 43356 / 49986 | 5546 / 19019 / 34152 / 44818 |
| handoff-dispatch mpsc external none | 10594 / 39889 / 57575 / 100869 | 10991 / 40722 / 60391 / 69696 | 11016 / 39771 / 115835 / 128706 |
| handoff-dispatch spsc external none | 13064 / 38437 / 80809 / 319703 | 13141 / 37798 / 65159 / 304953 | 12759 / 36956 / 64428 / 319986 |
| handoff-dispatch spsc external cancel | 23160 / 4146 / 11958 / 17616 | 25056 / 4246 / 12569 / 14912 | 26857 / 4427 / 13921 / 18097 |
| handoff-dispatch spsc external close | 25029 / 4006 / 12959 / 20030 | 25261 / 4236 / 11417 / 15273 | 25659 / 4167 / 13670 / 17406 |
| handoff-dispatch spsc external drain | 11857 / 32858 / 113137 / 373093 | 11317 / 32520 / 58689 / 338924 | 11777 / 33220 / 60732 / 287416 |
| handoff-matrix external/inline 2/1/64/1 cont=0 | 5091 / 4407 / 15614 / 42204 | 5193 / 4427 / 15884 / 42104 | 5330 / 4337 / 14362 / 38268 |
| handoff-matrix external/mpsc 2/4/64/1 cont=0 | 8994 / 33161 / 79962 / 88896 | 9399 / 33631 / 94714 / 138932 | 8814 / 32608 / 58899 / 64228 |
| handoff-matrix external/spsc 4/4/64/1 cont=0 | 8758 / 30877 / 64458 / 82146 | 9934 / 31849 / 54613 / 79571 | 10841 / 37565 / 84458 / 116142 |
| handoff-matrix pinned-to-shared/inline 4/4/8/1 cont=0 | 1212 / 180 / 1202 / 6469 | 1225 / 180 / 1181 / 4767 | 1239 / 180 / 1272 / 4778 |
| handoff-matrix pinned-to-shared/shared 2/4/8/1 cont=0 | 6754 / 24727 / 39509 / 42683 | 7133 / 24236 / 38819 / 40081 | 6725 / 24045 / 39128 / 42022 |
| handoff-matrix shared-to-pinned/mailbox 2/1/8/1 cont=0 | 19088 / 17676 / 33771 / 69526 | 19248 / 17516 / 27391 / 71199 | 16811 / 15493 / 28812 / 57458 |
| handoff-matrix shared-to-pinned/mpsc 2/4/8/1 cont=0 | 13067 / 49674 / 67560 / 68532 | 13175 / 50537 / 74503 / 76807 | 12983 / 48384 / 67870 / 81541 |
| handoff-matrix shared-to-pinned/spsc 2/4/64/1 cont=0 | 8564 / 28903 / 72237 / 116052 | 8728 / 29835 / 58960 / 82736 | 8414 / 28322 / 46168 / 114079 |
| native-sync cps channel parked waiters=8 public | 261037 / 215077 / 267397 / 275279 | 260643 / 216612 / 236943 / 284103 | 193796 / 154761 / 184705 / 198816 |
| native-sync cps channel close waiters=8 public | 73180 / 31478 / 46120 / 55104 | 74301 / 31217 / 52759 / 59809 | 62098 / 27381 / 40931 / 55183 |
| native-sync cps channel cancel waiters=8 public | 111901 / 56606 / 66120 / 125821 | 110263 / 56154 / 69754 / 113129 | 97648 / 51507 / 61561 / 106108 |
| native-sync cps mutex parked waiters=8 public | 65601 / 28624 / 46471 / 53611 | 66196 / 28913 / 37415 / 57736 | 53879 / 23364 / 42313 / 50826 |
| native-sync cps semaphore parked waiters=8 public | 65508 / 28473 / 36907 / 55525 | 65171 / 28533 / 41943 / 55372 | 54199 / 23315 / 37395 / 52368 |
| native-sync async channel parked waiters=8 public | 95788 / 59821 / 75084 / 120724 | 97256 / 60931 / 75953 / 112728 | 81353 / 46539 / 60299 / 91316 |

**Attribution limits and decision.** All limits in the sidecar apply to every row measured on
`4dd7281` or `0ec0edb` in §14.9: same-worker paired base/head only; §14.6 remains the fixed
`bench2-01a27fa0` worker record on `0ec0edb`, not local guanyin; the local guanyin records are
§14.1-§14.5 (`2e95c3a`), §14.7 (W219, `e9f9af5`) and §14.8 (S220, `d4669d0`), plus the P125 local
pinned-lane measurement record in `tests/pinned-lane-contract.md`, and they remain local/indicative,
are not rewritten and are not given cross-machine ratios; those local records and the B219
`bench2-01a27fa0` §14.6 rows are different machines from `bench3-01a27fa0` and no cross-machine ratio
is claimed; no perf/PMU/perfstat profiles (perf absent, `perf_event_paranoid=2`) and no separate-host
echo claim; base revision `0ec0edb` has no `machine-fastpath` scenario and its prepared binary set
contained only `perfDispatch`, so machine-fastpath and pinnedPrivateBench are head-only on `4dd7281`;
the `pinnedPrivateBench --measure` run used the head build against its in-process base-replica
reference, not a whole-revision base binary; public and C-direct are different attribution scopes and
not a speedup ratio; timing values are printed records, never asserted thresholds; no automated
benchmark cadence was added; and the disposable fixed worker's lifecycle was not changed by
benchmarking. The observed paired minima show lower head `nsPerOp`/`p50Ns` on most handoff-dispatch
and handoff-matrix selections (with mixed `p99Ns`) and on all public native-sync parked/cancel/close
selections (with mixed contention); no ratio or threshold is asserted. The head handoff-matrix hang
is a source-level reliability observation on `4dd7281`, not a timing row, tracked in issue #229 with
root cause not yet isolated and no reliability claim made for the hung selection. The decision is to
keep these fixed-worker records and the v0.21 baseline comparison in this section and
the sidecar, keep §14.6 (the fixed `bench2-01a27fa0` worker record on `0ec0edb`) and the local
guanyin records (§14.1-§14.5, §14.7 W219 `e9f9af5`, §14.8 S220 `d4669d0`, and the P125 local
pinned-lane measurement record in `tests/pinned-lane-contract.md`) unchanged as local/indicative, and
make no runtime, driver, test or timing-threshold change from this campaign.

### 14.10 Fixed-worker 0.22 head echo and executor comparison (measured on 4e97039)

This subsection records the fixed-worker 0.22-head echo-cycle and matched-worker executor-suite
measurement on commit `4e970397351c25c2ffc8672f32f807137ee1e6cd` (`4e97039`), measured on
2026-12-17 on fixed cloud worker `bench4-01a27fa0` (`europe-west4-a`, GCE `n4d-standard-8`, 8 vCPU /
32 GB, AMD EPYC 9B45, kernel `6.18.64`, NixOS 26.05 (Yarara), online CPUs `0-7`) with the compiled
client, Node v24.22.3 and Tokio 1.54.2. The raw stdout streams are
[`b230-executor-4e97039.txt`](../bench/results/b230-executor-4e97039.txt),
[`b230-echo-local-4e97039.txt`](../bench/results/b230-echo-local-4e97039.txt) and
[`b230-echo-two-worker-4e97039.txt`](../bench/results/b230-echo-two-worker-4e97039.txt); full
provenance, setup notes, exact commands, coverage and skip notes, load ranges and limits are in
[`campaign-b230-4e97039.md`](../bench/results/campaign-b230-4e97039.md). Record grammar and driver
options are in [`bench/PROTOCOL.md`](../bench/PROTOCOL.md).

**Provenance and limits stated up front.** The worker repository was on branch `wi/b230` at
`4e970397351c25c2ffc8672f32f807137ee1e6cd`; before and after the campaign `git status --porcelain`
showed only the expected untracked prebuilt artifacts `?? bench/echo-client` and
`?? bench/echo-tokio/target/`, while `git diff --quiet` and `git diff --cached --quiet` each exited
`0` (no tracked or staged change). Preflight `date -u` was `2026-12-17T21:09:00Z` and postflight was
`2026-12-17T21:10:28Z`; host load at those captures was `0.27/0.50/0.24` and `0.73/0.58/0.29`. The
`execsummary|` and metadata `summary|` lines carry `cores=8`, `pinning=0-7`, `kernel=6.18.64` and
`cpuPlatform=AMD EPYC 9B45`; `--pin-cpus` is not a `bench/run.sh` knob and no CPU affinity was
applied. Recorded load ranges (1/5/15-minute) were: executor
`0.22-0.36 / 0.47-0.49 / 0.24-0.25`; local echo `0.33-0.81 / 0.48-0.58 / 0.25-0.29`; same-host
two-worker echo `0.77-0.87 / 0.58-0.60 / 0.29-0.30`. Node was `v24.22.3` and Tokio `1.54.2`.
Before the campaign, `defuncEcho` and `perfBench` were built on the worker with `nix develop -c lake
build defuncEcho perfBench`, and all five binaries (the prebuilt `bench/echo-client`, `echo-tokio`
and `tokio-exec` plus those two) were patched in place with `nix develop -c patchelf
--set-interpreter /nix/store/h4wfwic161kxrr74jlzla5lsm28hgary-glibc-2.44-25/lib/ld-linux-x86-64.so.2`
because the worker's `/lib64/ld-linux-x86-64.so.2` is `stub-ld`; preflight at 21:09 UTC confirmed
all five interpreters resolved to that loader, and no tracked source, driver or test changed. Limits: the
two-worker cycle is a same-host separate-process `--serve`/`--server-host` run, not a separate-host
measurement, and **no true separate-host echo was run**; `perf` was not used, so there is no
perfstat/PMU/`perf record` claim; no cross-machine ratio is claimed against B213 (`b4c4a0a`), B222
(`4dd7281`/`0ec0edb`), the local guanyin records or any other record; §13 and §14.6–§14.9 remain
unchanged historical records; LeanIn `timer` uses the virtual `HarnessClock` while Tokio and Node
use live ~1 ms timers, so no timer `execpair|` is emitted; timing rows are printed records, not
asserted thresholds; no automated benchmark cadence was added; and the fixed worker was not created,
stopped or deleted by this measurement.

**Exact commands.** Full build/interpreter-patch, preflight, interpreter-check, two-worker
lifecycle and postflight commands are in
[`campaign-b230-4e97039.md`](../bench/results/campaign-b230-4e97039.md); the three
measurement commands ran from the worker repository root under `nix shell nixpkgs#nodejs_24 nixpkgs#python3` with
`LD_LIBRARY_PATH="$PWD/.lake/build/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"`:

```bash
nix shell nixpkgs#nodejs_24 nixpkgs#python3 -c bash -c \
  'node --version >&2; bash bench/run.sh --suite executor --peer-carriers 1,2,4,8 --iterations 1000'
nix shell nixpkgs#nodejs_24 nixpkgs#python3 -c bash -c \
  'ROUNDS=9 CONNS=8 REQS=10000 PAYLOAD=1024 bash bench/run.sh --client compiled --lean-workers 2 --tokio-flavor multi_thread --tokio-workers 2'
# same-host two-worker serve/client cycle:
bash bench/run.sh --serve --bind-host 0.0.0.0 --lean-workers 2 --tokio-workers 2
ROUNDS=3 CONNS=8 REQS=10000 PAYLOAD=1024 bash bench/run.sh --server-host 127.0.0.1 \
  --client compiled --lean-workers 2 --tokio-flavor multi_thread --tokio-workers 2
```

**Coverage and skip notes.** `b230-executor-4e97039.txt` has 85 lines: 54 `exec|`, 25 `execpair|`
and 6 `execsummary|`; every `execsummary|` line carries commit `4e97039`, `cores=8`, `pinning=0-7`,
`kernel=6.18.64`, `cpuPlatform=AMD EPYC 9B45`, Node `v24.22.3` and Tokio `1.54.2`.
`b230-echo-local-4e97039.txt` has 75 lines:
36 `session|`, 27 `pair|`, 11 `summary|` and 1 `order|` (local loopback, 3 paired cycles per mode).
`b230-echo-two-worker-4e97039.txt` has 34 lines: 12 `session|`, 9 `pair|`, 11 `summary|`, 1
`order|` and 1 `serve|` (same-host two-worker, 1 paired cycle per mode). Combined echo counts are 48
`session|`, 36 `pair|`, 22 `summary|`, 2 `order|` and 1 `serve|`. Every LeanIn `exec|` row satisfies
`p50Ns <= p99Ns <= p999Ns`; no `exec-failure|`, `setup-error|` or `status=incomplete` line appears.
Executor stderr (kept outside the repository on the worker) has 45 `skipped|` notes plus the Node
version line: 4 `cross-worker-wake` at `carriers=1` (all peers), 18 Tokio `current_thread` at
`carriers=2/4/8`, 18 Node `single_thread` at `carriers=2/4/8`, 2 Node `mutex`/`semaphore` at
`carriers=1` (`shape-unsupported`), and 3 `timer-clock-mismatch` notes (Tokio `current_thread`,
Tokio `multi_thread`, Node `single_thread`); reason totals are `carrier-count-unsupported` 40,
`shape-unsupported` 2 and `timer-clock-mismatch` 3. Timer `exec|` rows exist for all peers, but no
timer `execpair|` row is emitted. Local and two-worker stderr were empty.

**Matched-worker executor suite (`b230-executor-4e97039.txt`).** All rows below are the single
`iterations=1000` invocation for that selection (`min nsPerOp` is the printed `nsPerOp`), measured on
`4e97039`, device `bench4-01a27fa0 / n4d-standard-8 / EPYC 9B45`, with the row's recorded load
(1/5/15-minute). LeanIn rows are `flavor=cps` with `workers=carriers=P`; Tokio `multi_thread` runs
at matched `P`; Tokio `current_thread` and Node `single_thread` run only at `P=1`; Node runs only
spawn-join, channel and timer; `cross-worker-wake` requires `P>=2`.

| shape | workers/carriers | peer | flavor | min nsPerOp | p50/p99/p999 ns | load (1/5/15) | measured on | device |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| `spawn-join` | 1/1 | `leanin` | `cps` | 5731 | 4627/6299/15944 | 0.26/0.48/0.24 | `4e97039` | bench4-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `spawn-join` | 1/1 | `tokio` | `current_thread` | 602 | na/na/na | 0.26/0.48/0.24 | `4e97039` | bench4-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `spawn-join` | 1/1 | `tokio` | `multi_thread` | 8643 | na/na/na | 0.26/0.48/0.24 | `4e97039` | bench4-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `spawn-join` | 1/1 | `node` | `single_thread` | 324 | na/na/na | 0.26/0.48/0.24 | `4e97039` | bench4-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `channel` | 1/1 | `leanin` | `cps` | 1442 | 231/2324/6931 | 0.26/0.48/0.24 | `4e97039` | bench4-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `channel` | 1/1 | `tokio` | `current_thread` | 78 | na/na/na | 0.26/0.48/0.24 | `4e97039` | bench4-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `channel` | 1/1 | `tokio` | `multi_thread` | 77 | na/na/na | 0.26/0.48/0.24 | `4e97039` | bench4-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `channel` | 1/1 | `node` | `single_thread` | 497 | na/na/na | 0.26/0.48/0.24 | `4e97039` | bench4-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `mutex` | 1/1 | `leanin` | `cps` | 1372 | 170/2314/3596 | 0.26/0.48/0.24 | `4e97039` | bench4-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `mutex` | 1/1 | `tokio` | `current_thread` | 57 | na/na/na | 0.26/0.48/0.24 | `4e97039` | bench4-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `mutex` | 1/1 | `tokio` | `multi_thread` | 39 | na/na/na | 0.26/0.48/0.24 | `4e97039` | bench4-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `semaphore` | 1/1 | `leanin` | `cps` | 1375 | 170/2453/16045 | 0.26/0.48/0.24 | `4e97039` | bench4-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `semaphore` | 1/1 | `tokio` | `current_thread` | 50 | na/na/na | 0.26/0.48/0.24 | `4e97039` | bench4-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `semaphore` | 1/1 | `tokio` | `multi_thread` | 36 | na/na/na | 0.26/0.48/0.24 | `4e97039` | bench4-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `timer` | 1/1 | `leanin` | `cps` | 2472 | 1913/2854/11577 | 0.26/0.48/0.24 | `4e97039` | bench4-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `timer` | 1/1 | `tokio` | `current_thread` | 2095970 | na/na/na | 0.26/0.48/0.24 → 0.24/0.47/0.24 | `4e97039` | bench4-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `timer` | 1/1 | `tokio` | `multi_thread` | 2121708 | na/na/na | 0.24/0.47/0.24 | `4e97039` | bench4-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `timer` | 1/1 | `node` | `single_thread` | 1100481 | na/na/na | 0.24/0.47/0.24 | `4e97039` | bench4-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `spawn-join` | 2/2 | `leanin` | `cps` | 5722 | 4637/7441/17106 | 0.24/0.47/0.24 | `4e97039` | bench4-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `spawn-join` | 2/2 | `tokio` | `multi_thread` | 7140 | na/na/na | 0.24/0.47/0.24 → 0.22/0.47/0.24 | `4e97039` | bench4-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `cross-worker-wake` | 2/2 | `leanin` | `cps` | 27564 | 24777/45649/139933 | 0.22/0.47/0.24 | `4e97039` | bench4-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `cross-worker-wake` | 2/2 | `tokio` | `multi_thread` | 7467 | na/na/na | 0.22/0.47/0.24 | `4e97039` | bench4-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `channel` | 2/2 | `leanin` | `cps` | 1508 | 271/2684/8112 | 0.22/0.47/0.24 | `4e97039` | bench4-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `channel` | 2/2 | `tokio` | `multi_thread` | 69 | na/na/na | 0.22/0.47/0.24 | `4e97039` | bench4-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `mutex` | 2/2 | `leanin` | `cps` | 1308 | 170/2314/3606 | 0.22/0.47/0.24 | `4e97039` | bench4-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `mutex` | 2/2 | `tokio` | `multi_thread` | 39 | na/na/na | 0.22/0.47/0.24 | `4e97039` | bench4-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `semaphore` | 2/2 | `leanin` | `cps` | 1350 | 180/2283/3435 | 0.22/0.47/0.24 | `4e97039` | bench4-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `semaphore` | 2/2 | `tokio` | `multi_thread` | 37 | na/na/na | 0.22/0.47/0.24 | `4e97039` | bench4-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `timer` | 2/2 | `leanin` | `cps` | 2639 | 2063/3175/12069 | 0.22/0.47/0.24 | `4e97039` | bench4-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `timer` | 2/2 | `tokio` | `multi_thread` | 2115646 | na/na/na | 0.22/0.47/0.24 | `4e97039` | bench4-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `spawn-join` | 4/4 | `leanin` | `cps` | 5709 | 4607/8313/15593 | 0.22/0.47/0.24 | `4e97039` | bench4-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `spawn-join` | 4/4 | `tokio` | `multi_thread` | 8007 | na/na/na | 0.22/0.47/0.24 | `4e97039` | bench4-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `cross-worker-wake` | 4/4 | `leanin` | `cps` | 30200 | 26290/96006/223631 | 0.22/0.47/0.24 | `4e97039` | bench4-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `cross-worker-wake` | 4/4 | `tokio` | `multi_thread` | 8413 | na/na/na | 0.22/0.47/0.24 | `4e97039` | bench4-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `channel` | 4/4 | `leanin` | `cps` | 1447 | 251/2834/11698 | 0.22/0.47/0.24 | `4e97039` | bench4-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `channel` | 4/4 | `tokio` | `multi_thread` | 78 | na/na/na | 0.22/0.47/0.24 | `4e97039` | bench4-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `mutex` | 4/4 | `leanin` | `cps` | 1378 | 180/2344/11617 | 0.22/0.47/0.24 | `4e97039` | bench4-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `mutex` | 4/4 | `tokio` | `multi_thread` | 43 | na/na/na | 0.22/0.47/0.24 | `4e97039` | bench4-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `semaphore` | 4/4 | `leanin` | `cps` | 1385 | 190/2354/8172 | 0.22/0.47/0.24 | `4e97039` | bench4-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `semaphore` | 4/4 | `tokio` | `multi_thread` | 53 | na/na/na | 0.22/0.47/0.24 | `4e97039` | bench4-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `timer` | 4/4 | `leanin` | `cps` | 2680 | 2064/3145/17958 | 0.22/0.47/0.24 | `4e97039` | bench4-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `timer` | 4/4 | `tokio` | `multi_thread` | 2120484 | na/na/na | 0.22/0.47/0.24 | `4e97039` | bench4-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `spawn-join` | 8/8 | `leanin` | `cps` | 5897 | 4717/10767/25228 | 0.22/0.47/0.24 → 0.36/0.49/0.25 | `4e97039` | bench4-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `spawn-join` | 8/8 | `tokio` | `multi_thread` | 7512 | na/na/na | 0.36/0.49/0.25 | `4e97039` | bench4-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `cross-worker-wake` | 8/8 | `leanin` | `cps` | 42665 | 38779/86872/230461 | 0.36/0.49/0.25 | `4e97039` | bench4-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `cross-worker-wake` | 8/8 | `tokio` | `multi_thread` | 7964 | na/na/na | 0.36/0.49/0.25 | `4e97039` | bench4-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `channel` | 8/8 | `leanin` | `cps` | 1480 | 240/2514/11077 | 0.36/0.49/0.25 | `4e97039` | bench4-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `channel` | 8/8 | `tokio` | `multi_thread` | 81 | na/na/na | 0.36/0.49/0.25 | `4e97039` | bench4-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `mutex` | 8/8 | `leanin` | `cps` | 1414 | 180/2344/5488 | 0.36/0.49/0.25 | `4e97039` | bench4-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `mutex` | 8/8 | `tokio` | `multi_thread` | 43 | na/na/na | 0.36/0.49/0.25 | `4e97039` | bench4-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `semaphore` | 8/8 | `leanin` | `cps` | 1397 | 171/2304/8192 | 0.36/0.49/0.25 | `4e97039` | bench4-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `semaphore` | 8/8 | `tokio` | `multi_thread` | 41 | na/na/na | 0.36/0.49/0.25 | `4e97039` | bench4-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `timer` | 8/8 | `leanin` | `cps` | 2744 | 2124/3094/17937 | 0.36/0.49/0.25 | `4e97039` | bench4-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `timer` | 8/8 | `tokio` | `multi_thread` | 2122209 | na/na/na | 0.36/0.49/0.25 | `4e97039` | bench4-01a27fa0 / n4d-standard-8 / EPYC 9B45 |

Same-cycle `execpair|` ratios (peer ns/op ÷ LeanIn ns/op from the same cycle; never a
cross-invocation multiplier): `spawn-join` Tokio `current_thread` `0.105`, Tokio `multi_thread`
`1.248–1.508` (P=1/2/4/8: 1.508/1.248/1.403/1.274), Node `0.057`; `channel` Tokio
`current_thread` `0.054`, Tokio `multi_thread` `0.046–0.055` (0.053/0.046/0.054/0.055 at
P=1/2/4/8), Node `0.345`; `cross-worker-wake` Tokio `multi_thread` `0.187–0.279`
(0.271/0.279/0.187 at P=2/4/8); `mutex` Tokio `current_thread` `0.042`, Tokio `multi_thread`
`0.028–0.031` (0.028/0.030/0.031/0.030 at P=1/2/4/8); `semaphore` Tokio `current_thread` `0.036`,
Tokio `multi_thread` `0.026–0.038` (0.026/0.027/0.038/0.029 at P=1/2/4/8); `timer` has no
`execpair|` row. `execsummary|` minima (all commit `4e97039`, `cores=8`, `pinning=0-7`,
`node=v24.22.3`, `tokio=1.54.2`, `cpuPlatform=AMD EPYC 9B45`):

| peer | flavor | workers/carriers | minLeaninNsPerOp | minPeerNsPerOp | measured on | device |
| --- | --- | --- | --- | --- | --- | --- |
| `tokio` | `current_thread` | 1/1 | 1372 | 50 | `4e97039` | bench4-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `tokio` | `multi_thread` | 1/1 | 1372 | 36 | `4e97039` | bench4-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `node` | `single_thread` | 1/1 | 1442 | 324 | `4e97039` | bench4-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `tokio` | `multi_thread` | 2/2 | 1308 | 37 | `4e97039` | bench4-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `tokio` | `multi_thread` | 4/4 | 1378 | 43 | `4e97039` | bench4-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `tokio` | `multi_thread` | 8/8 | 1397 | 41 | `4e97039` | bench4-01a27fa0 / n4d-standard-8 / EPYC 9B45 |

**Echo cycles (`b230-echo-local-4e97039.txt`, `b230-echo-two-worker-4e97039.txt`).** Local cycle:
compiled client, `ROUNDS=9 CONNS=8 REQS=10000 PAYLOAD=1024`, `rounds=80000` per session, three
paired cycles per mode (`pairs=3`), LeanIn 2/2, Tokio `multi_thread` 2/2, Node 1/1, ceiling 1/1,
loopback `127.0.0.1`, commit `4e97039`, device `bench4-01a27fa0 / n4d-standard-8 / EPYC 9B45`.
Minima are selections within the mode's paired cycles; ratio ranges are the same-cycle peer/LeanIn
rps ratios emitted in `pair|` rows (above 1 means LeanIn is slower), never cross-invocation ratios.

| topology | mode | pairs | LeanIn min rps (2/2) | Node min rps (1/1) / ratio range | Tokio min rps (2/2) / ratio range | ceiling min rps (1/1) / ratio range | load (1/5/15) | measured on | device |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| `local` | `async` | 3 | 76917.2 | 141870.4 / 1.844–2.029 | 367484.8 / 4.585–4.806 | 752082.7 / 9.463–9.922 | 0.33–0.62/0.48–0.54/0.25–0.27 | `4e97039` | bench4-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `local` | `cps` | 3 | 39683.8 | 141419.6 / 2.749–3.996 | 372027.2 / 7.232–9.617 | 710444.4 / 13.811–19.740 | 0.33–0.81/0.48–0.58/0.25–0.29 | `4e97039` | bench4-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `local` | `vm` | 3 | 70579.9 | 147204.6 / 2.047–2.185 | 367299.5 / 5.106–5.396 | 772520.7 / 10.712–11.046 | 0.47–0.81/0.51–0.58/0.26–0.29 | `4e97039` | bench4-01a27fa0 / n4d-standard-8 / EPYC 9B45 |

Same-host two-worker cycle: started `bench/run.sh --serve --bind-host 0.0.0.0 --lean-workers 2
--tokio-workers 2` and then ran `--server-host 127.0.0.1 --client compiled --lean-workers 2
--tokio-flavor multi_thread --tokio-workers 2` with `ROUNDS=3 CONNS=8 REQS=10000 PAYLOAD=1024`. The
serve line is
`serve|host=0.0.0.0|ports=8391,8395,8396,8392,8393,8394|commit=4e97039|leanWorkers=2|leanCarriers=2|tokioFlavor=multi_thread|tokioWorkers=2|nodeWorkers=1|bindHost=0.0.0.0|topology=two-worker`.
The `0.0.0.0` bind maps to IPv6 dual-stack `::` in `Runtime.Listener.bind`; the client connected to
loopback `127.0.0.1`. `ROUNDS=3` gave one paired cycle per mode (`pairs=1`); the summary records
`node=unobserved` and `topology=two-worker`. This is a separate server/client process pair on the
same worker, not two hosts; **true separate-host echo was not run**. Ratios are that cycle's
same-invocation `pair|` ratios (peer/LeanIn rps). The serve line carries `commit=4e97039`,
`bindHost=0.0.0.0` and `topology=two-worker`; the metadata summary line carries `commit=4e97039`,
`cores=8`, `pinning=0-7`, `cpuPlatform=AMD EPYC 9B45`.

| topology | mode | pairs | LeanIn min rps (2/2) | Node min rps (1/1) / ratio | Tokio min rps (2/2) / ratio | ceiling min rps (1/1) / ratio | load (1/5/15) | measured on | device |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| `two-worker` (same host) | `async` | 1 | 79422.2 | 164512.9 / 2.071 | 383581.0 / 4.830 | 782872.5 / 9.857 | 0.77/0.58/0.29 | `4e97039` | bench4-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `two-worker` (same host) | `cps` | 1 | 56197.8 | 165761.8 / 2.950 | 380409.8 / 6.769 | 772040.0 / 13.738 | 0.77/0.58/0.29 | `4e97039` | bench4-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `two-worker` (same host) | `vm` | 1 | 72388.2 | 163371.7 / 2.257 | 379710.8 / 5.245 | 757408.5 / 10.463 | 0.77–0.87/0.58–0.60/0.29–0.30 | `4e97039` | bench4-01a27fa0 / n4d-standard-8 / EPYC 9B45 |

**Coverage, skip notes and file index.** `b230-executor-4e97039.txt` has 54 `exec|` (18 at P=1, 12
each at P=2/4/8), 25 `execpair|` (10 at P=1, 5 each at P=2/4/8) and 6 `execsummary|`; by peer
`exec|` rows are LeanIn 23, Tokio 28 and Node 3. `b230-echo-local-4e97039.txt` has 36 `session|`, 27
`pair|`, 11 `summary|` and 1 `order|`; `b230-echo-two-worker-4e97039.txt` has 12 `session|`, 9
`pair|`, 11 `summary|`, 1 `order|` and 1 `serve|`; combined echo counts are 48 `session|`, 36
`pair|`, 22 `summary|`, 2 `order|` and 1 `serve|`. Executor stderr (kept outside the repository on
the worker) has 45 `skipped|` notes plus the Node version line, with reason totals
`carrier-count-unsupported` 40, `shape-unsupported` 2 and `timer-clock-mismatch` 3; zero
`exec-failure|`. Load ranges are recorded per stream above and per row in the sidecar.

| file | producer | contents |
| --- | --- | --- |
| [`b230-executor-4e97039.txt`](../bench/results/b230-executor-4e97039.txt) | `bench/run.sh --suite executor` | 85 lines: 54 `exec\|`, 25 `execpair\|`, 6 `execsummary\|`, commit `4e97039`, `cores=8`, `pinning=0-7`, load `0.22–0.36 / 0.47–0.49 / 0.24–0.25` |
| [`b230-echo-local-4e97039.txt`](../bench/results/b230-echo-local-4e97039.txt) | `bench/run.sh` local echo cycle | 75 lines: 36 `session\|`, 27 `pair\|`, 11 `summary\|`, 1 `order\|`, commit `4e97039`, load `0.33–0.81 / 0.48–0.58 / 0.25–0.29` |
| [`b230-echo-two-worker-4e97039.txt`](../bench/results/b230-echo-two-worker-4e97039.txt) | `bench/run.sh --serve` + `--server-host` client | 34 lines: 1 `serve\|`, 1 `order\|`, 12 `session\|`, 9 `pair\|`, 11 `summary\|`, commit `4e97039`, load `0.77–0.87 / 0.58–0.60 / 0.29–0.30` |
| [`campaign-b230-4e97039.md`](../bench/results/campaign-b230-4e97039.md) | campaign sidecar | provenance, setup notes, commands, coverage and skip notes, load ranges, observed results, limits and file index; external stderr and preflight/postflight captures stay outside the repository |

**Limits and decision.** These are printed fixed-worker records for commit `4e97039` on
`bench4-01a27fa0 / n4d-standard-8 / EPYC 9B45`: same-host two-worker only, no true separate-host
echo, no perfstat/PMU/`perf record` claim, no cross-machine ratio against B213, B222, the local
guanyin records or any other record, and no timer `execpair|` because of the timer clock mismatch.
The decision is to keep these raw streams and the sidecar as printed evidence for `4e97039` and to
make no runtime, driver, test or timing-threshold change; §13 and §14.6–§14.9 and their raw files
remain unchanged historical records, no automated benchmark cadence was added, and the fixed
worker's lifecycle was not changed by this measurement.

### 14.11 Separate-host two-worker echo and software perfstat (measured on c5c452f)

This subsection records a two-worker echo measurement with the server process on
`bench5-01a27fa0` (`10.164.16.18`) and the client process on `bench6-01a27fa0`
(`10.164.16.19`), plus software-only perfstat counter runs on `bench6-01a27fa0`, measured on
2026-12-17 on commit `c5c452f13c26fd0a7a6dfbd9ce07f7698bb87ff0` (`c5c452f`); the raw files,
sidecar and this subsection were recorded in a later documentation/records-only commit, so the
measured code commit stays `c5c452f13c26fd0a7a6dfbd9ce07f7698bb87ff0`. Both workers are GCE
`n4d-standard-8` (8 vCPU / 32 GB) in `europe-west4-a` with AMD EPYC 9B45, kernel `6.18.64`,
NixOS 26.05 (Yarara), online CPUs `0-7` (`nproc` 8) and Nix 2.34.9. The raw streams are
[`b213f-echo-separate-host-c5c452f.txt`](../bench/results/b213f-echo-separate-host-c5c452f.txt),
[`b213f-runtime-perfstat-c5c452f.txt`](../bench/results/b213f-runtime-perfstat-c5c452f.txt),
[`b213f-dispatch-perfstat-c5c452f.txt`](../bench/results/b213f-dispatch-perfstat-c5c452f.txt) and
[`b213f-perfstat-c5c452f.txt`](../bench/results/b213f-perfstat-c5c452f.txt); full provenance,
setup notes, exact commands, coverage, load ranges, observed rows and limitations are in
[`campaign-b213f-c5c452f.md`](../bench/results/campaign-b213f-c5c452f.md). Record grammar and
driver options are in [`bench/PROTOCOL.md`](../bench/PROTOCOL.md).

**Transport and limits stated up front.** Direct VPC-internal connectivity between the workers
was blocked by `bench5-01a27fa0`'s NixOS host firewall, which was active and accepted only tcp 22;
a temporary GCE ingress rule for tcp 8391–8396 between `10.164.16.18/32` and
`10.164.16.19/32` did not overcome the host firewall and was removed. A preliminary direct
attempt timed out from `bench6-01a27fa0` on `10.164.16.18:8391–8396` and produced no accepted raw
stream. The recorded echo therefore ran the server process on `bench5-01a27fa0` and the client
process on `bench6-01a27fa0` over an IAP SSH loopback tunnel from the local workstation: local
`ssh -L 127.0.0.1:18391–18396 → bench5 127.0.0.1:8391–8396` and local `ssh -R bench6
127.0.0.1:8391–8396 → 127.0.0.1:18391–18396`, both through `gcloud --configuration=agents compute
start-iap-tunnel`. The client used `--server-host 127.0.0.1`, so the client `summary|` lines
record `serverHost=127.0.0.1` while the `serve|` line from `bench5-01a27fa0` records
`bindHost=0.0.0.0`. The driver labels the rows `topology=two-worker`; the separate hosts are
established by the server and client processes and the `serve|`/`summary|` fields plus the
documented tunnel chain, **not by direct VPC-internal connectivity**, and no true separate-host
VPC-internal echo is claimed. Tunnel throughput probes on `bench6-01a27fa0` measured 383.1 rps for
8 connections × 100 rounds and 45.0 rps for 1 connection × 20 rounds (about 22 ms per roundtrip);
a preliminary tunneled client invocation with `ROUNDS=3 CONNS=8 REQS=10000 PAYLOAD=1024` and
`CLIENT_TIMEOUT=600` completed the first async cycle (8 lines) in about 14 minutes and was
aborted at about 17 minutes elapsed because the full 12-session run would take about 42 minutes
and risk the worker lease (partial output archived outside the repository, no accepted stream).
The recorded client invocation used
`ROUNDS=3 CONNS=8 REQS=1000 PAYLOAD=1024 CLIENT_TIMEOUT=180` (rounds=8000 per session, about
21 s at 383.1 rps), keeping all client flags unchanged; throughput (~380 rps) is bottlenecked by
the IAP SSH loopback tunnel round-trip latency, not by a VPC-internal network or server capacity.
Both worker clones were at
`c5c452f13c26fd0a7a6dfbd9ce07f7698bb87ff0` with empty `git status --porcelain` before and after,
and `--pin-cpus none` produced `cores=8` and `pinning=0-7`; no CPU affinity was applied.
Preflight/postflight load, capture times and process/port checks are in the sidecar. Software
perfstat ran on `bench6-01a27fa0` at 22:42 UTC before the tunnel echo run, with no echo server or
client process running on either worker (the preliminary direct-attempt server had been stopped),
using `perf` 7.3.5 from nix and `perf_event_paranoid=2`; the `cycles` probe failed with `No
supported events found. The cycles:u event is not supported.` (exit 1) while the
`task-clock,context-switches,page-faults` probe succeeded (exit 0). `rssKb=na` is recorded because
`/usr/bin/time` is absent on the bare worker.

**Exact commands.** Full staging, build, interpreter-patch, preflight, tunnel, cleanup and
postflight commands are in
[`campaign-b213f-c5c452f.md`](../bench/results/campaign-b213f-c5c452f.md). The two local tunnel
processes ran the exact `ssh` commands recorded there (worker key, known-hosts, IAP
`ProxyCommand`, the six `-L` forwards to bench5 and six `-R` forwards from bench6 above, and
`ExitOnForwardFailure=yes`). The measurement commands ran from the worker repository roots with
`LD_LIBRARY_PATH` prefixed by `$PWD/.lake/build/lib`:

```bash
# bench5 server
bash bench/run.sh --serve --bind-host 0.0.0.0 --lean-workers 2 --tokio-workers 2

# bench6 client over the tunnel (bounded REQS=1000)
ROUNDS=3 CONNS=8 REQS=1000 PAYLOAD=1024 CLIENT_TIMEOUT=180 bash bench/run.sh \
  --server-host 127.0.0.1 --client compiled --lean-workers 2 \
  --tokio-flavor multi_thread --tokio-workers 2

# bench6 perfstat (ran inside `nix shell nixpkgs#perf -c bash -c`, with LD_LIBRARY_PATH
# prefixed by $PWD/.lake/build/lib; perfstat lines appended to the worker results file)
M=c5c452f13c26fd0a7a6dfbd9ce07f7698bb87ff0
bash bench/runtime.sh --scenario wake-cross-worker --mode cps --carriers 2 --waiters 1 \
  --stage full --iterations 200 --repeats 1 --pin-cpus none --commit "$M" \
  --perf-stat --perf-stat-mode software \
  --perf-stat-out ~/b213f-results/perfstat-c5c452f.txt \
  > ~/b213f-results/runtime-perfstat-c5c452f.txt 2> ~/b213f-results/runtime-perfstat.err
bash bench/dispatch.sh --scenario dispatch --mode cps --workers 1 --streams 1 \
  --variant inline --outcome-cell join --iterations 200 --repeats 1 --pin-cpus none \
  --commit "$M" --perf-stat --perf-stat-mode software \
  --perf-stat-out ~/b213f-results/perfstat-c5c452f.txt \
  >> ~/b213f-results/dispatch-perfstat-c5c452f.txt 2>> ~/b213f-results/dispatch-perfstat.err
bash bench/dispatch.sh --scenario lifecycle-join --mode cps --workers 1 --streams 1 \
  --iterations 200 --repeats 1 --pin-cpus none --commit "$M" \
  --perf-stat --perf-stat-mode software \
  --perf-stat-out ~/b213f-results/perfstat-c5c452f.txt \
  >> ~/b213f-results/dispatch-perfstat-c5c452f.txt 2>> ~/b213f-results/dispatch-perfstat.err
bash bench/runtime.sh --scenario calibration --mode cps --iterations 200 --repeats 1 \
  --pin-cpus none --commit "$M" --perf-stat --perf-stat-mode hardware \
  --perf-stat-out ~/b213f-results/perfstat-c5c452f.txt \
  >> ~/b213f-results/mode-checks.out 2>> ~/b213f-results/mode-checks.err
bash bench/dispatch.sh --scenario lifecycle-join --mode cps --workers 1 --streams 1 \
  --iterations 200 --repeats 1 --pin-cpus none --commit "$M" --perf-stat \
  --perf-stat-mode hardware --perf-stat-out ~/b213f-results/perfstat-c5c452f.txt \
  >> ~/b213f-results/mode-checks.out 2>> ~/b213f-results/mode-checks.err
bash bench/runtime.sh --scenario calibration --mode cps --iterations 200 --repeats 1 \
  --pin-cpus none --commit "$M" --perf-stat --perf-stat-mode auto \
  --perf-stat-out ~/b213f-results/perfstat-c5c452f.txt \
  >> ~/b213f-results/mode-checks.out 2>> ~/b213f-results/mode-checks.err
bash bench/dispatch.sh --scenario lifecycle-join --mode cps --workers 1 --streams 1 \
  --iterations 200 --repeats 1 --pin-cpus none --commit "$M" --perf-stat \
  --perf-stat-mode auto --perf-stat-out ~/b213f-results/perfstat-c5c452f.txt \
  >> ~/b213f-results/mode-checks.out 2>> ~/b213f-results/mode-checks.err
```

**Two-worker echo over the IAP loopback tunnel (`b213f-echo-separate-host-c5c452f.txt`).**
The bench5 server ran `bench/run.sh --serve --bind-host 0.0.0.0 --lean-workers 2
--tokio-workers 2` and emitted exactly one
`serve|host=0.0.0.0|ports=8391,8395,8396,8392,8393,8394|commit=c5c452f|leanWorkers=2|leanCarriers=2|tokioFlavor=multi_thread|tokioWorkers=2|nodeWorkers=1|bindHost=0.0.0.0|topology=two-worker`.
The bench6 client ran `ROUNDS=3 CONNS=8 REQS=1000 PAYLOAD=1024 CLIENT_TIMEOUT=180 bash
bench/run.sh --server-host 127.0.0.1 --client compiled --lean-workers 2 --tokio-flavor
multi_thread --tokio-workers 2`. `ROUNDS=3` gave one paired cycle per mode (`pairs=1`); every
session reports `rounds=8000`, `client=compiled`, `bindHost=127.0.0.1` and `topology=two-worker`.
The metadata `summary|` line records `commit=c5c452f`, `node=unobserved`, `kernel=6.18.64`,
`tokio=1.54.2`, `client=compiled`, `serverHost=127.0.0.1`, `leanWorkers=2`, `leanCarriers=2`,
`tokioFlavor=multi_thread`, `tokioWorkers=2`, `nodeWorkers=1`, `bindHost=127.0.0.1`,
`topology=two-worker`, `cores=8`, `pinning=0-7` and `cpuPlatform=AMD EPYC 9B45`.
`topology=two-worker` is the driver's label; the server process and `serve|` line are on
`bench5-01a27fa0` and the client process is on `bench6-01a27fa0` across the IAP loopback tunnel
(`serverHost=127.0.0.1`), not direct VPC connectivity. Minima are the mode's single paired
session values; ratios are the same-invocation `pair|` ratios (peer rps ÷ LeanIn rps, as
printed), never cross-invocation or cross-host ratios. Load is the bench6 client host load
(1/5/15-minute) from the mode's session load fields; bench5 server load is in the sidecar
preflight/postflight captures.

| topology | mode | pairs | LeanIn min rps (2/2) | Node min rps (1/1) / ratio | Tokio min rps (2/2) / ratio | ceiling min rps (1/1) / ratio | load (1/5/15) bench6 | measured on | device (server + client) |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| `two-worker` (tunnel; `serverHost=127.0.0.1`) | `async` | 1 | 364.7 | 366.4 / 1.005 | 367.1 / 1.007 | 363.9 / 0.998 | 0.02–0.09/0.04–0.05/0.04–0.05 | `c5c452f` | bench5-01a27fa0 + bench6-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `two-worker` (tunnel; `serverHost=127.0.0.1`) | `cps` | 1 | 352.4 | 370.5 / 1.051 | 364.6 / 1.035 | 357.2 / 1.014 | 0.06–0.12/0.05–0.07/0.04–0.05 | `c5c452f` | bench5-01a27fa0 + bench6-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| `two-worker` (tunnel; `serverHost=127.0.0.1`) | `vm` | 1 | 362.2 | 350.9 / 0.969 | 376.9 / 1.041 | 372.9 / 1.030 | 0.03–0.12/0.05–0.07/0.04–0.05 | `c5c452f` | bench5-01a27fa0 + bench6-01a27fa0 / n4d-standard-8 / EPYC 9B45 |

**Software perfstat and hardware/auto honesty (`b213f-runtime-perfstat-c5c452f.txt`,
`b213f-dispatch-perfstat-c5c452f.txt`, `b213f-perfstat-c5c452f.txt`).** The four
`--perf-stat-mode software` selections ran on `bench6-01a27fa0` with `--iterations 200 --repeats
1 --pin-cpus none --commit c5c452f13c26fd0a7a6dfbd9ce07f7698bb87ff0`; every `bench|` record
carries the full commit, `cores=8`, `pinning=0-7`, `kernel=6.18.64`, `cpuPlatform=AMD EPYC 9B45`
and load `0.00/0.11/0.15`. Software `perfstat|` lines record `cycles=na`, `instructions=na`,
decimal `taskClockMs`, integer `contextSwitches` and `pageFaults`, and `rssKb=na` (`/usr/bin/time`
is absent on the worker); every line has `mode=cps` (the scenario mode, not the perfstat mode) and
`repeat=1`. Rows 1–4 are the `--perf-stat-mode software` runs (line 1 runtime calibration, line 2
runtime `wake-cross-worker`, line 3 dispatch `dispatch`, line 4 dispatch `lifecycle-join`). Rows
5–6 are `--perf-stat-mode hardware` honesty runs (runtime calibration, dispatch `lifecycle-join`):
`status=unavailable|reason=perf-failed` with `cycles=na`, `instructions=na`, `contextSwitches=na`,
`pageFaults=na`, `rssKb=na`; no hardware counter is claimed. Rows 7–8 are `--perf-stat-mode auto`
honesty runs (same selections): `status=software` via the software fallback, with
`cycles=na|instructions=na` (no `cycles`/`instructions` value is claimed). Load for rows 5–8
comes from `mode-checks.out`, kept outside the repository with the worker captures.

| # | run | scenario | mode | status / reason | taskClockMs | contextSwitches | pageFaults | rssKb | load (1/5/15) | measured on | device |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| 1 | runtime `--perf-stat-mode software` | `calibration` | `cps` | `status=software` | 24.83 | 0 | 1813 | na | 0.00/0.11/0.15 | `c5c452f` | bench6-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| 2 | runtime `--perf-stat-mode software` | `wake-cross-worker` | `cps` | `status=software` | 32.84 | 0 | 3139 | na | 0.00/0.11/0.15 | `c5c452f` | bench6-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| 3 | dispatch `--perf-stat-mode software` | `dispatch` | `cps` | `status=software` | 25.91 | 0 | 2634 | na | 0.00/0.11/0.15 | `c5c452f` | bench6-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| 4 | dispatch `--perf-stat-mode software` | `lifecycle-join` | `cps` | `status=software` | 25.77 | 0 | 2578 | na | 0.00/0.11/0.15 | `c5c452f` | bench6-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| 5 | runtime `--perf-stat-mode hardware` | `calibration` | `cps` | `status=unavailable` / `reason=perf-failed` | na | na | na | na | 0.00/0.11/0.15 | `c5c452f` | bench6-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| 6 | dispatch `--perf-stat-mode hardware` | `lifecycle-join` | `cps` | `status=unavailable` / `reason=perf-failed` | na | na | na | na | 0.00/0.11/0.15 | `c5c452f` | bench6-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| 7 | runtime `--perf-stat-mode auto` | `calibration` | `cps` | `status=software` | 24.86 | 0 | 1809 | na | 0.00/0.11/0.15 | `c5c452f` | bench6-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| 8 | dispatch `--perf-stat-mode auto` | `lifecycle-join` | `cps` | `status=software` | 25.93 | 0 | 2575 | na | 0.00/0.11/0.15 | `c5c452f` | bench6-01a27fa0 / n4d-standard-8 / EPYC 9B45 |

**Coverage, skip notes and file index.** `b213f-echo-separate-host-c5c452f.txt` has 34 lines: 1
`serve|`, 1 `order|`, 12 `session|`, 9 `pair|` and 11 `summary|`; one paired cycle per mode
(`pairs=1`), every session `rounds=8000` (`CONNS` 8 × `REQS` 1000), load (bench6)
`0.02–0.12 / 0.04–0.07 / 0.04–0.05`. No `setup-error|`, `exec-failure|`, `contract-failure|`,
`status=incomplete` or `forced-kill|` line appears in any stdout or stderr; serve and client
stderr captures are empty. `b213f-runtime-perfstat-c5c452f.txt` has 2 `bench|` lines (`calibration`,
`wake-cross-worker`) and `b213f-dispatch-perfstat-c5c452f.txt` has 2 `bench|` lines (`dispatch`,
`lifecycle-join`), each with the full commit, `cores=8`, `pinning=0-7` and load
`0.00/0.11/0.15`. `b213f-perfstat-c5c452f.txt` has 8 `perfstat|` lines: 6 `status=software` (4
software mode, 2 auto mode) and 2 `status=unavailable|reason=perf-failed` (hardware mode); every
line is `mode=cps` with the full commit in `command=` and no numeric `cycles`/`instructions`.
Perfstat stderr captures are empty. The four hardware/auto `bench|` stdout records
(`mode-checks.out`) are kept outside the repository; the preliminary direct attempt and the
aborted `REQS=10000` tunneled client attempt are archived outside the repository and not
committed. Cleanup confirmed no benchmark processes and no listeners on ports 8391–8396 on either
worker.

| file | producer | contents |
| --- | --- | --- |
| [`b213f-echo-separate-host-c5c452f.txt`](../bench/results/b213f-echo-separate-host-c5c452f.txt) | bench5 `bench/run.sh --serve` + bench6 `bench/run.sh --server-host 127.0.0.1` over the IAP loopback tunnel | 34 lines: 1 `serve\|`, 1 `order\|`, 12 `session\|`, 9 `pair\|`, 11 `summary\|`; commit `c5c452f`, `serverHost=127.0.0.1`, `cores=8`, `pinning=0-7`, `cpuPlatform=AMD EPYC 9B45`; bench6 load `0.02–0.12/0.04–0.07/0.04–0.05`; `ROUNDS=3`, `CONNS=8`, `REQS=1000`, `PAYLOAD=1024`, `CLIENT_TIMEOUT=180` |
| [`b213f-runtime-perfstat-c5c452f.txt`](../bench/results/b213f-runtime-perfstat-c5c452f.txt) | `bench/runtime.sh --scenario wake-cross-worker` with software perfstat | 2 `bench\|` lines: calibration and `wake-cross-worker`; commit `c5c452f13c26fd0a7a6dfbd9ce07f7698bb87ff0`, `cores=8`, `pinning=0-7`, load `0.00/0.11/0.15` |
| [`b213f-dispatch-perfstat-c5c452f.txt`](../bench/results/b213f-dispatch-perfstat-c5c452f.txt) | `bench/dispatch.sh` `dispatch` and `lifecycle-join` with software perfstat | 2 `bench\|` lines: `dispatch` (`variant=inline`, `outcomeCell=join`) and `lifecycle-join`; commit `c5c452f13c26fd0a7a6dfbd9ce07f7698bb87ff0`, `cores=8`, `pinning=0-7`, load `0.00/0.11/0.15` |
| [`b213f-perfstat-c5c452f.txt`](../bench/results/b213f-perfstat-c5c452f.txt) | `--perf-stat` sidecar output, software plus hardware/auto honesty runs | 8 `perfstat\|` lines: 6 `status=software` (`cycles=na`, `instructions=na`, decimal `taskClockMs`, integer `contextSwitches`/`pageFaults`, `rssKb=na`) and 2 `status=unavailable\|reason=perf-failed` (hardware mode, all counters `na`); every line `mode=cps` and command carries the full commit |
| [`campaign-b213f-c5c452f.md`](../bench/results/campaign-b213f-c5c452f.md) | campaign sidecar | provenance, transport notes, setup, exact commands, coverage, observed rows, limits and file index; worker-side stderr, preflight/postflight and two-worker metadata stay outside the repository |

**Limits and decision.** These are printed records for commit
`c5c452f13c26fd0a7a6dfbd9ce07f7698bb87ff0` on `bench5-01a27fa0` (server) and `bench6-01a27fa0`
(client and perfstat), both `n4d-standard-8 / EPYC 9B45`: the echo transport is the IAP SSH
loopback tunnel and `serverHost=127.0.0.1`, not direct VPC-internal connectivity, so no true
separate-host VPC-internal echo is claimed; no cross-machine, cross-host or cross-campaign ratio
is claimed against B213, B230, B222 or any other record; only this cycle's same-invocation
`pair|` ratios are recorded. No hardware counter or PMU claim is made where hardware counters
are unavailable (`hardware` produced `status=unavailable|reason=perf-failed` with all counters
`na`, `auto` produced `status=software` without claiming `cycles`/`instructions`, and `rssKb=na`
records the absent `/usr/bin/time`). Timing rows are printed records, not asserted thresholds;
the bounded `REQS=1000` workload and `CLIENT_TIMEOUT=180` are tunnel-latency accommodations while
`ROUNDS=3 CONNS=8 PAYLOAD=1024` and all client flags stayed unchanged; historical records
and §13 and §14.1–§14.10 remain byte-unchanged; no runtime, driver, test or timing-threshold
change was made beyond the slice-1 perfstat mode in `c5c452f`; no automated benchmark cadence was
added; workers were not created, stopped or deleted, and no firewall rule was changed during the
recorded campaign.

### 14.12 True VPC-internal separate-host echo (measured on 6936d5a)

This subsection records a true VPC-internal two-worker echo measurement with the server process
on `bench-b213g-server-01a27fa0` (`10.164.16.40`) and the client load-generator process on
`bench-b213g-client-01a27fa0` (`10.164.16.41`), both in project `agentic-resources`, network
`agentic-workers` (subnet `agentic-workers-europe-west4`) and zone `europe-west4-a`, measured on
2026-12-18 on commit `6936d5ab8acc90e71f6daf75169c6920aeffe2fa` (`6936d5a`); the raw stream,
sidecar and this subsection were recorded in a later documentation/records-only commit, so the
measured code commit remains `6936d5ab8acc90e71f6daf75169c6920aeffe2fa`. Both workers are GCE
`n4d-standard-8` (8 vCPU / 32 GB, on-demand `STANDARD`, preemptible false, lease `2h`) built from
image-family `nixos-x86-64` in image-project `agentic-resources`, with AMD EPYC 9B45, kernel
`6.18.64`, NixOS 26.05 (Yarara), online CPUs `0-7` (`nproc` 8), Nix 2.34.9, no external IPv4,
tag `bench-b213g-echo`, `peer-ip` metadata set to the other worker, and service account
`agentic-worker-metrics@agentic-resources.iam.gserviceaccount.com`. The raw stream is
[`b213g-echo-vpc-internal-6936d5a.txt`](../bench/results/b213g-echo-vpc-internal-6936d5a.txt);
full provenance, setup notes, exact commands, load ranges, coverage, observed rows and
limitations are in [`campaign-b213g-6936d5a.md`](../bench/results/campaign-b213g-6936d5a.md).
Record grammar and driver options are in [`bench/PROTOCOL.md`](../bench/PROTOCOL.md).

**Transport, topology and connectivity stated up front.** The server process ran on
`bench-b213g-server-01a27fa0` (`10.164.16.40`) and the client process ran on
`bench-b213g-client-01a27fa0` (`10.164.16.41`) over direct VPC-internal connectivity; no IAP
tunnel and no SSH `-L`/`-R` forwarding was used. The server ran `bench/run.sh --serve
--bind-host 0.0.0.0 --lean-workers 2 --tokio-workers 2` (started `2026-12-18T10:25:17Z`), and
the client ran `bench/run.sh --server-host 10.164.16.40 --client compiled --lean-workers 2
--tokio-flavor multi_thread --tokio-workers 2` from `2026-12-18T10:25:23Z` to
`2026-12-18T10:25:32Z`. The client metadata `summary|` line records `serverHost=10.164.16.40`;
the `serve|` line records `bindHost=0.0.0.0`. `bindHost=127.0.0.1` in the client
`session|`/`summary|` rows is the driver's default metadata, not the connection target. A direct
connectivity probe from the client at `2026-12-18T10:25:42Z` to `10.164.16.40` opened all six
ports 8391–8396. The stock `gce-worker-base` NixOS firewall accepted only tcp 22; a
benchmark-specific boot startup-script inserted only the peer `/32` rule on tcp 8391:8396 into
`nixos-fw` (the first script attempt failed because `google-startup-scripts` lacked `curl` in
`PATH` and the backend is iptables, not nft; the corrected script was applied via
`metadata-from-file` and instances reset, producing the server/client markers). A temporary
source-restricted GCE ingress rule `bench-b213g-echo` (tcp 8391–8396 from `10.164.16.40/32` and
`10.164.16.41/32`, target tag `bench-b213g-echo`, priority 1000) was created for the workers
and deleted after the measurement; the GCE rule and both workers were deleted
with exit 0 and an absence check at `2026-12-18T10:26:57Z` showed empty instance and firewall
lists. The host firewall rule existed only on the ephemeral workers' boot disks and was removed
with them. Details, commands and verbatim cleanup output are in the sidecar.

**Devices, provenance and load.** Both worker clones were detached at
`6936d5ab8acc90e71f6daf75169c6920aeffe2fa` with empty `git status --porcelain` and clean diff
checks in preflight and postflight; `.git/info/exclude` recorded `bench/echo-client` and
`bench/echo-tokio/target/`. The client metadata records `node=unobserved`, `tokio=1.54.2`,
`cores=8`, `pinning=0-7` and `cpuPlatform=AMD EPYC 9B45`; the server fetched/built Node
`24.22.3` on its first serve start (setup stderr 6612 bytes) and was restarted after caching so
the final serve stderr was 0 bytes. No CPU affinity was applied and `bench/run.sh` has no
`--pin-cpus` knob. Preflight/postflight load (1/5/15-minute) was server `1.56/0.83/0.33` at
`2026-12-18T10:24:46Z` to `0.49/0.66/0.30` at `2026-12-18T10:25:59Z`, and client
`0.75/0.69/0.30` at `2026-12-18T10:24:56Z` to `0.41/0.60/0.29` at `2026-12-18T10:25:53Z`.
Client session `loadBefore`/`loadAfter` ranged `0.49–0.57 / 0.63–0.65 / 0.29–0.30`; per-mode
client session loads were `async` `0.49–0.53/0.63–0.64/0.29–0.30`, `cps` `0.53/0.64/0.30`, and
`vm` `0.53–0.57/0.64–0.65/0.30`. Loads include residual setup-build load and are recorded as
observed, not asserted idle-zero.

**Exact commands.** Full staging, build, interpreter-patch, preflight, firewall, cleanup and
postflight commands are in
[`campaign-b213g-6936d5a.md`](../bench/results/campaign-b213g-6936d5a.md). The measurement
commands ran from the worker repository roots with `LD_LIBRARY_PATH` prefixed by
`$PWD/.lake/build/lib`:

```bash
# server (bench-b213g-server-01a27fa0)
bash bench/run.sh --serve --bind-host 0.0.0.0 --lean-workers 2 --tokio-workers 2

# client (bench-b213g-client-01a27fa0)
ROUNDS=3 CONNS=8 REQS=10000 PAYLOAD=1024 CLIENT_TIMEOUT=300 bash bench/run.sh \
  --server-host 10.164.16.40 --client compiled --lean-workers 2 \
  --tokio-flavor multi_thread --tokio-workers 2
```

**Two-worker echo over direct VPC-internal connectivity (`b213g-echo-vpc-internal-6936d5a.txt`).**
The server emitted exactly one `serve|` line:
`serve|host=0.0.0.0|ports=8391,8395,8396,8392,8393,8394|commit=6936d5a|leanWorkers=2|leanCarriers=2|tokioFlavor=multi_thread|tokioWorkers=2|nodeWorkers=1|bindHost=0.0.0.0|topology=two-worker`.
`ROUNDS=3` gave one paired cycle per mode (`pairs=1`); every session reports `rounds=80000`
(`CONNS` 8 × `REQS` 10000), `client=compiled`, `bindHost=127.0.0.1` and `topology=two-worker`.
The metadata `summary|` line records `commit=6936d5a`, `node=unobserved`, `kernel=6.18.64`,
`tokio=1.54.2`, `client=compiled`, `serverHost=10.164.16.40`, `leanWorkers=2`, `leanCarriers=2`,
`tokioFlavor=multi_thread`, `tokioWorkers=2`, `nodeWorkers=1`, `bindHost=127.0.0.1`,
`topology=two-worker`, `cores=8`, `pinning=0-7` and `cpuPlatform=AMD EPYC 9B45`. Minima are the
mode's single paired session values; ratios are the same-invocation `pair|` ratios (peer rps ÷
LeanIn rps, as printed), never cross-invocation, cross-host or cross-campaign ratios. Load is
the client host load (1/5/15-minute) from the mode's session load fields; server host load is in
the sidecar preflight/postflight captures.

| transport | mode | pairs | LeanIn min rps (2/2) | Node min rps (1/1) / ratio | Tokio min rps (2/2) / ratio | ceiling min rps (1/1) / ratio | load (1/5/15) client | measured on | device (server + client) |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| direct VPC-internal (`serverHost=10.164.16.40`; no tunnel) | `async` | 1 | 80514.6 | 135032.2 / 1.677 | 142815.9 / 1.774 | 176013.2 / 2.186 | 0.49–0.53/0.63–0.64/0.29–0.30 | `6936d5a` | bench-b213g-server-01a27fa0 + bench-b213g-client-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| direct VPC-internal (`serverHost=10.164.16.40`; no tunnel) | `cps` | 1 | 61962.4 | 158958.7 / 2.565 | 136350.8 / 2.201 | 164351.2 / 2.652 | 0.53/0.64/0.30 | `6936d5a` | bench-b213g-server-01a27fa0 + bench-b213g-client-01a27fa0 / n4d-standard-8 / EPYC 9B45 |
| direct VPC-internal (`serverHost=10.164.16.40`; no tunnel) | `vm` | 1 | 81119.9 | 135695.9 / 1.673 | 142983.2 / 1.763 | 147975.7 / 1.824 | 0.53–0.57/0.64–0.65/0.30 | `6936d5a` | bench-b213g-server-01a27fa0 + bench-b213g-client-01a27fa0 / n4d-standard-8 / EPYC 9B45 |

**Coverage, skip notes and file index.** `b213g-echo-vpc-internal-6936d5a.txt` has 34 lines:
1 `serve|`, 1 `order|`, 12 `session|`, 9 `pair|` and 11 `summary|`; one paired cycle per mode
(`pairs=1`), every session `rounds=80000`, client session load
`0.49–0.57 / 0.63–0.65 / 0.29–0.30`. No `setup-error|`, `exec-failure|`, `contract-failure|`,
`status=incomplete`, `forced-kill|` or `blocked|` line appears in any stdout or stderr; final
serve and client stderr captures are 0 bytes. Worker-side captures stay outside the repository.
Details are in [`campaign-b213g-6936d5a.md`](../bench/results/campaign-b213g-6936d5a.md).

| file | producer | contents |
| --- | --- | --- |
| [`b213g-echo-vpc-internal-6936d5a.txt`](../bench/results/b213g-echo-vpc-internal-6936d5a.txt) | server `bench/run.sh --serve --bind-host 0.0.0.0` + client `bench/run.sh --server-host 10.164.16.40` over direct VPC-internal connectivity | 34 lines: 1 `serve\|`, 1 `order\|`, 12 `session\|`, 9 `pair\|`, 11 `summary\|`; commit `6936d5a`, `serverHost=10.164.16.40`, `cores=8`, `pinning=0-7`, `cpuPlatform=AMD EPYC 9B45`; client load `0.49–0.57/0.63–0.65/0.29–0.30`; `ROUNDS=3`, `CONNS=8`, `REQS=10000`, `PAYLOAD=1024`, `CLIENT_TIMEOUT=300` |
| [`campaign-b213g-6936d5a.md`](../bench/results/campaign-b213g-6936d5a.md) | campaign sidecar | provenance, transport and topology, boot firewall and GCE rule setup, cleanup verification, exact commands, load ranges, coverage, observed rows, limits and file index; worker-side captures stay outside the repository |

**Limits and decision.** These are printed records for commit
`6936d5ab8acc90e71f6daf75169c6920aeffe2fa` on `bench-b213g-server-01a27fa0` (server) and
`bench-b213g-client-01a27fa0` (client), both `n4d-standard-8 / EPYC 9B45`; timing rows are
printed records, not asserted thresholds. Only this cycle's same-invocation `pair|` ratios are
recorded; no cross-machine, cross-host or cross-campaign ratio is claimed against B213, B219,
B222, B230, B213F or any other record. No perfstat or PMU claim is made. No CPU affinity was
applied (`cores=8`, `pinning=0-7`; `bench/run.sh` has no `--pin-cpus` knob). Historical raw
records under `bench/results` and `docs/PERFORMANCE.md` §13 and §14.1–§14.11 remain
byte-unchanged; no runtime, driver, test or threshold change was made by this campaign, and no
automated benchmark cadence was added. Workers and the temporary GCE rule were deleted and
cleanup was verified (absence check at `2026-12-18T10:26:57Z`); the host firewall rule existed
only on the ephemeral workers' boot disks and was removed with them; worker-side captures stay
outside the repository.

## 15. Echo and await allocation, refcount and GC reductions (measured on `bfe8522`)

### 15.1 Provenance, workload and method

These rows were measured on 2026-12-18 on local host `guanyin`, NixOS 27.05, kernel `6.18.67`,
AMD Ryzen 9 7950X3D 16-Core Processor, 32 online logical CPUs. No cloud worker was created,
reused or deleted. The reference tree is base commit
`3be602b21f7d10d2a78233ca5ae209bdd40fc63e` and the measured tree is commit
`bfe8522bdd3d173012b2c9a163ab560107e80e12` (`bfe8522`) on branch `wi/a243`; the three code
commits on that branch are `e9f9c33`, `872a165` and `bfe8522`. The changes are confined to
`LeanIn/Task/Basic.lean`; no public API, generated async family shape, `Runtime/Io.lean`,
`Sched/Executor.lean`, `LeanIn/Exe/DefuncEcho.lean` or benchmark protocol was changed.

The callgrind rows use `defuncEcho --workers 2` in modes `async` and `cps` with 1 connection ×
1,000 rounds and with 8 connections × 125 rounds (1,000 rounds total), payload 1,024 bytes,
and `callgrind` instrumentation enabled only for the client phase:

```text
valgrind --tool=callgrind --instr-atstart=no --callgrind-out-file=<scratch>/<shape>.cg \
  <defuncEcho-binary> <port> <mode> --workers 2
# after the server listens and before the client starts:
callgrind_control -i on <pid>
echo-client 127.0.0.1 <port> <connections> <rounds> 1024
callgrind_control -i off <pid>
callgrind_control --dump client <pid>
```

The single-worker control uses the same command with `--workers 1` for the 1-connection shape.
The eight `callgrind` load samples (1/5/15-minute) ranged from `13.03–17.67 / 14.07–14.89 /
11.49–11.75`; the single-worker samples ranged from `9.02–10.36 / 12.90–13.40 / 11.30–11.42`.
Load was high and shared, so run-to-run scheduler and event-loop work is a limit on
instruction totals. The raw callgrind files and paired throughput streams were kept as
external scratch evidence and are not committed under `bench/results` (outside the task layer
this change touched, `LeanIn/Task/Basic.lean`). The "memory/refcount/GC sum" below is the
self-instruction sum of the
eight symbols `lean_dec_ref_cold`, `lean_mark_mt`, `mi_free`,
`lean_alloc_small_object_core`, `lean_free_object`, `lean_dec_ref_known`, `mi_malloc` and
`lean_alloc_object`.

### 15.2 Callgrind: instruction share and allocation/refcount call counts

| workload | workers | total Ir base → head | memory/refcount/GC Ir sum base → head | share base → head | observed note |
| --- | --- | ---: | ---: | ---: | --- |
| `async`, 1 conn × 1,000 | 2 | 82,161,861 → 74,687,731 | 25,504,266 → 22,545,491 | 31.04% → 30.19% | single run; event-loop work moved the total (see single-worker control) |
| `cps`, 1 conn × 1,000 | 2 | 105,248,367 → 102,091,051 | 39,080,268 → 36,308,673 | 37.13% → 35.56% | delete/refcount and small-object allocations reduced |
| `async`, 8 conns × 125 | 2 | 38,096,133 → 37,627,807 | 13,105,298 → 12,765,588 | 34.40% → 33.93% | modest reduction on the compiled async shape |
| `cps`, 8 conns × 125 | 2 | 83,596,504 → 80,666,969 | 35,750,509 → 33,039,402 | 42.77% → 40.96% | delete/refcount and small-object allocations reduced |
| `async`, 1 conn × 1,000 | 1 | 40,688,954 → 40,750,294 | 12,098,649 → 12,117,282 | 29.73% → 29.74% | total within +0.15%; owned `Item.cancelled` allocations fell 2,003 → 0 |
| `cps`, 1 conn × 1,000 | 1 | 96,072,832 → 93,161,932 | 37,980,030 → 35,299,536 | 39.53% → 37.89% | confirms the cps reduction without the second carrier |

| workload | allocation / refcount function calls (base → head) | observed change |
| --- | --- | --- |
| `cps`, 1 conn, workers 2 | `alloc_small` 275,849 → 255,122; `alloc_object` 86,448 → 83,999; `dec_ref_cold` 606,430 → 589,402; `mi_free` 366,309 → 343,133 | small-object calls −7.5%, object calls −2.8%, cold decrefs −2.8% |
| `cps`, 8 conns, workers 2 | `alloc_small` 228,951 → 208,704; `alloc_object` 70,099 → 68,075; `dec_ref_cold` 478,041 → 461,864; `mi_free` 303,146 → 280,875 | small-object calls −8.8%, object calls −2.9%, cold decrefs −3.4% |
| `cps`, 1 conn, workers 1 | `alloc_small` 266,593 → 246,603; `alloc_object` 85,173 → 83,186; `dec_ref_cold` 514,036 → 498,073; `mi_free` 355,778 → 333,800 | small-object calls −7.5%, object calls −2.3%, cold decrefs −3.1% |
| `async`, 8 conns, workers 2 | `alloc_small` 102,312 → 99,534; `alloc_object` 27,945 → 27,633; `dec_ref_cold` 185,874 → 179,532; `mi_free` 130,322 → 127,231 | owned `Item.cancelled` calls removed; remaining async budget dominated by other sites |

Within the task layer on the 1-connection `cps` profile, the Task-owned allocation calls fell
from 48,091 to 32,068 `lean_alloc_small_object_core` calls (−33.3%) and from 16,029 to 14,026
`lean_alloc_object` calls (−12.5%). On the 1-connection `async` profile, Task-owned small
allocations fell from 4,036 to 2,027, with `Item.cancelled` going from 2,003 calls to zero while
`Item.ofAction` stayed at 2,001 calls. The implemented changes are: inline the item cancellation
check in `Item.fireWith` (removing the `Item.cancelled` IO-result wrapper on the common path),
let `Async.await` go directly to `Join.onReady` (one acquire/register read), store `Join` waiters
as one private linked node with an encoded watch id and construct deferred delivery items
directly, store `Cancel` wait nodes as one private linked list with single-read/single-write
table updates, and reuse unchanged owner-state and owner-stop options in `Ctx.rebind`.

### 15.3 Paired same-host throughput

Two paired invocations ran on the same host, each alternating `base head` and `head base`
cycle order in one invocation with `defuncEcho --workers 2`, 8 connections, 1,024-byte payload.
The first used 5,000 rounds per connection × 6 cycles; the second used 10,000 rounds per
connection × 6 cycles. Load (1/5/15) was `11.55–13.84 / 12.52–12.98 / 10.37–10.57` for the first
invocation and `11.50–15.01 / 10.92–11.39 / 10.71–10.85` for the second.

| invocation | mode | same-invocation head/base rps ratios per cycle | median | range |
| --- | --- | --- | ---: | ---: |
| 8 conns × 5,000 × 6 | `async` | 0.854, 0.994, 1.130, 1.321, 1.143, 0.877 | 1.062 | 0.854–1.321 |
| 8 conns × 5,000 × 6 | `cps` | 1.178, 0.585, 0.575, 1.147, 0.718, 0.858 | 0.788 | 0.575–1.178 |
| 8 conns × 10,000 × 6 | `async` | 1.047, 0.948, 1.140, 1.084, 1.115, 1.069 | 1.077 | 0.948–1.140 |
| 8 conns × 10,000 × 6 | `cps` | 0.977, 1.380, 0.735, 1.759, 1.387, 0.889 | 1.178 | 0.735–1.759 |

A separate 1-connection throughput attempt was not used: runs on both binaries showed
1-connection stalls (two `cps` runs took 114 s and 152 s for 10,000 rounds) while 8-connection
runs completed normally; the attempt is excluded from the throughput record.

### 15.4 Decision, residual and limits

**Keep** the task-layer allocation/refcount reductions: the `cps` await profile shows a
7.06–7.58% reduction in the memory/refcount/GC instruction sum (7.1% in the single-worker
control), lower total instructions, and 7.5–8.8% fewer `lean_alloc_small_object_core` calls.
The compiled `async` shape changed only at `Item.fireWith` in this scope: the
`Item.cancelled` allocations it removes are gone, but the overall compiled-`async` memory share
remains dominated by event-loop/scheduler allocations and by the `Runtime/Io.lean`
raw-delivery path (`Conn.deliverOn` constructing a `Task.Item.ofAction` wrapper closure plus
the `Item` record), outside the task layer this change touched. Generated `amEcho` state and
continuation allocations are also unchanged because the generated `.St`/`.step` shapes are
pinned by the machine contracts. The raw-delivery finding is deferred to the L244 work in
`Runtime/Io.lean`; no edit was made to `Runtime/Io.lean`, `Sched/Executor.lean`, `Async.lean`
code generation or `DefuncEcho.lean`.

Throughput is reported, not asserted: host load was high, the async medians were near 1.06–1.08
with ranges crossing 1, and the `cps` medians differed between the two invocations (0.788 and
1.178) with broad within-invocation ranges. No timing threshold is set, and no stable speedup
percentage is claimed. Historical sections §1–§14 remain unchanged.

### 15.5 Exact invocations and raw records

Both server binaries were built from the corresponding source trees with
`nix develop -c lake build defuncEcho` (base `3be602b` and measured head `bfe8522`) and copied
to the scratch paths shown in the invocations below. The callgrind script invoked from the
checkout for each shape was:

```text
/tmp/a243-profile2.sh async 19211 1 1000 /tmp/a243-final-base-async1.cg /tmp/a243-base-defuncEcho 2
/tmp/a243-profile2.sh cps   19212 1 1000 /tmp/a243-final-base-cps1.cg /tmp/a243-base-defuncEcho 2
/tmp/a243-profile2.sh async 19213 8 125  /tmp/a243-final-base-async8.cg /tmp/a243-base-defuncEcho 2
/tmp/a243-profile2.sh cps   19214 8 125  /tmp/a243-final-base-cps8.cg /tmp/a243-base-defuncEcho 2
/tmp/a243-profile2.sh async 19211 1 1000 /tmp/a243-final-after-async1.cg /tmp/a243-head-defuncEcho 2
/tmp/a243-profile2.sh cps   19212 1 1000 /tmp/a243-final-after-cps1.cg /tmp/a243-head-defuncEcho 2
/tmp/a243-profile2.sh async 19213 8 125  /tmp/a243-final-after-async8.cg /tmp/a243-head-defuncEcho 2
/tmp/a243-profile2.sh cps   19214 8 125  /tmp/a243-final-after-cps8.cg /tmp/a243-head-defuncEcho 2
```

The profile script ran `valgrind --tool=callgrind --instr-atstart=no --dump-instr=yes
--callgrind-out-file=<out> <binary> <port> <mode> --workers <workers>`, waited for the port with
a Python connect probe, slept 0.2 s, ran `callgrind_control -i on <pid>`, ran the compiled
echo client, then `callgrind_control -i off <pid>`, slept 0.1 s, ran
`callgrind_control --dump=<mode> <pid>`, slept 0.1 s and terminated the server. The client
command was:

```text
/tmp/a243-echo-client 127.0.0.1 <port> <conns> <rounds> 1024
```

The single-worker controls used the same script with `--workers 1`; their callgrind output
paths and the raw captures were:

```text
/tmp/a243-final-w1-base-async.cg  ->  /tmp/a243-final-w1-base-async.cg.1
/tmp/a243-final-w1-after-async.cg ->  /tmp/a243-final-w1-after-async.cg.1
/tmp/a243-final-w1-base-cps.cg    ->  /tmp/a243-final-w1-base-cps.cg.1
/tmp/a243-final-w1-after-cps.cg   ->  /tmp/a243-final-w1-after-cps.cg.1
/tmp/a243-final-{base,after}-{async1,cps1,async8,cps8}.cg.1
```

Those captures were retained as external scratch evidence rather than committed under
`bench/results`.

The two paired throughput invocations were run as:

```text
MODES="async cps" CONNS=8 ROUNDS=5000  PAYLOAD=1024 CYCLES=6 /tmp/a243-paired.sh \
  /tmp/a243-base-defuncEcho /tmp/a243-head-defuncEcho /tmp/a243-paired.txt
MODES="async cps" CONNS=8 ROUNDS=10000 PAYLOAD=1024 CYCLES=6 /tmp/a243-paired2.sh \
  /tmp/a243-base-defuncEcho /tmp/a243-head-defuncEcho /tmp/a243-paired2.txt
```

Both scripts ran the same compiled echo client against alternating base/head servers with
`--workers 2`, recorded `/proc/loadavg` before and after each run, and kept the raw streams
named in the commands above. Every raw run (rps, order and same-invocation head/base ratio)
is:

| invocation | mode | cycle | order | base rps | head rps | head/base |
| --- | --- | ---: | --- | ---: | ---: | ---: |
| 5,000 × 6 | `async` | 1 | base head | 92099.8 | 78640.7 | 0.854 |
| 5,000 × 6 | `async` | 2 | head base | 79274.0 | 78794.4 | 0.994 |
| 5,000 × 6 | `async` | 3 | base head | 68753.6 | 77704.5 | 1.130 |
| 5,000 × 6 | `async` | 4 | head base | 67149.4 | 88705.7 | 1.321 |
| 5,000 × 6 | `async` | 5 | base head | 29642.6 | 33871.2 | 1.143 |
| 5,000 × 6 | `async` | 6 | head base | 50886.9 | 44638.1 | 0.877 |
| 5,000 × 6 | `cps` | 1 | base head | 28108.3 | 33099.3 | 1.178 |
| 5,000 × 6 | `cps` | 2 | head base | 37196.5 | 21762.3 | 0.585 |
| 5,000 × 6 | `cps` | 3 | base head | 44435.0 | 25549.4 | 0.575 |
| 5,000 × 6 | `cps` | 4 | head base | 27911.9 | 32008.0 | 1.147 |
| 5,000 × 6 | `cps` | 5 | base head | 45947.7 | 33005.6 | 0.718 |
| 5,000 × 6 | `cps` | 6 | head base | 46213.8 | 39665.2 | 0.858 |
| 10,000 × 6 | `async` | 1 | base head | 53321.6 | 55845.7 | 1.047 |
| 10,000 × 6 | `async` | 2 | head base | 65972.2 | 62536.8 | 0.948 |
| 10,000 × 6 | `async` | 3 | base head | 58111.8 | 66236.2 | 1.140 |
| 10,000 × 6 | `async` | 4 | head base | 61422.6 | 66582.7 | 1.084 |
| 10,000 × 6 | `async` | 5 | base head | 62759.3 | 69986.7 | 1.115 |
| 10,000 × 6 | `async` | 6 | head base | 76339.5 | 81626.4 | 1.069 |
| 10,000 × 6 | `cps` | 1 | base head | 51262.0 | 50088.7 | 0.977 |
| 10,000 × 6 | `cps` | 2 | head base | 29085.4 | 40129.3 | 1.380 |
| 10,000 × 6 | `cps` | 3 | base head | 45160.8 | 33208.1 | 0.735 |
| 10,000 × 6 | `cps` | 4 | head base | 26571.8 | 46745.6 | 1.759 |
| 10,000 × 6 | `cps` | 5 | base head | 38567.3 | 53485.9 | 1.387 |
| 10,000 × 6 | `cps` | 6 | head base | 46452.0 | 41281.5 | 0.889 |

The complete allocation/refcount/GC function call counts (base → head) for each callgrind
workload are below. Counts are Callgrind call-arc counts where the profile records a call
arc; where Callgrind folds or omits an arc (for example through symbol folding or inlined
allocation entry points), the count is the sum of the receiver's caller-arc entries and
entry-execution counts, matching the printed caller tree used by `callgrind_annotate`.

| workload | alloc_small | alloc_object | mark_mt | free_object | dec_ref_cold | dec_ref_known | mi_malloc | mi_free |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `async`, 1 conn, workers 2 | 210,536 → 193,806 | 59,321 → 52,762 | 40,259 → 36,146 | 167,702 → 156,302 | 461,978 → 413,292 | 46,846 → 44,581 | 59,329 → 52,770 | 269,866 → 246,575 |
| `cps`, 1 conn, workers 2 | 275,849 → 255,122 | 86,448 → 83,999 | 48,293 → 48,157 | 180,615 → 179,703 | 606,430 → 589,402 | 52,358 → 52,169 | 90,460 → 88,011 | 366,309 → 343,133 |
| `async`, 8 conns, workers 2 | 102,312 → 99,534 | 27,945 → 27,633 | 15,254 → 14,978 | 64,722 → 64,429 | 185,874 → 179,532 | 6,272 → 6,188 | 28,009 → 27,697 | 130,322 → 127,231 |
| `cps`, 8 conns, workers 2 | 228,951 → 208,704 | 70,099 → 68,075 | 32,574 → 32,574 | 116,011 → 116,006 | 478,041 → 461,864 | 20,901 → 20,901 | 74,195 → 72,171 | 303,146 → 280,875 |
| `async`, 1 conn, workers 1 | 111,421 → 111,593 | 36,126 → 36,182 | 24,096 → 24,141 | 97,335 → 97,492 | 137,638 → 137,883 | 21,083 → 21,129 | 36,129 → 36,185 | 147,550 → 147,777 |
| `cps`, 1 conn, workers 1 | 266,593 → 246,603 | 85,173 → 83,186 | 48,118 → 48,129 | 167,395 → 167,433 | 514,036 → 498,073 | 35,086 → 35,096 | 89,185 → 87,198 | 355,778 → 333,800 |

## 16. Echo-path mutex and waiter-registration reductions (measured on `07e170e`)

This section records the L244 echo-path lock/waiter reduction on the 0.25.0 branch
(`07e170eaa446632d9f3150dc39f1c060a310afe7`, base `3be602b21f7d10d2a78233ca5ae209bdd40fc63e`),
measured on 2026-12-18 on the shared workstation AMD Ryzen 9 7950X3D. Workloads were two-worker
`defuncEcho` with the client instrumented only during the client phase (1,000 rounds x 1,024 B
per connection). Raw callgrind captures were retained as external scratch evidence
(`/tmp/l244-base-*.cg`, `/tmp/l244-s3g-*.cg`), not committed under `bench/results/`.

### 16.1 Callgrind instruction and lock-call counts

| workload | base Ir | final Ir | base pthread locks | final pthread locks | base uv locks | final uv locks |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| `async`, 1 conn, workers 2 | 80,259,517 | 56,835,261 (-29.2%) | 150,122 | 68,142 (-54.6%) | 74,846 | 41,377 (-44.7%) |
| `cps`, 1 conn, workers 2 | 102,488,128 | 88,792,606 (-13.4%) | 135,193 | 71,173 (-47.4%) | 66,174 | 35,079 (-47.0%) |
| `vm`, 1 conn, workers 2 | 82,032,194 | 70,047,587 (-14.6%) | 147,434 | 78,845 (-46.5%) | 75,167 | 44,349 (-41.0%) |
| `async`, 8 conns, workers 2 | 37,594,454 | 30,658,752 (-18.4%) | 66,023 | 42,481 (-35.7%) | 42,353 | 28,842 (-31.9%) |

`ctx_acquire` call counts also fell (`async` 1c `20,754 → 17,793`, `cps` 1c `17,043 → 13,026`,
`vm` 1c `20,306 → 18,118`, `async` 8c `13,909 → 13,620`). Names reported by ICF-folded
symbols (`ProcessWaits.register`, `OwnerToken.mint`) were checked with `objdump`; the
deterministic instruction/lock counts are the primary evidence.

### 16.2 Paired same-host throughput and limits

Interleaved base/final arms on the same loaded workstation (fresh server per arm, compiled echo
client, no timing threshold):

| workload | cycles | median final/base ratio | observed range | decision |
| --- | ---: | ---: | ---: | --- |
| `async`, 1 conn, 5,000 x 1,024 | 7 | 0.891 | 0.279-3.642 | noisy; no throughput claim |
| `async`, 8 conns, 2,000 x 1,024 | 7 | 1.175 | 0.861-1.476 | noisy; no throughput claim |
| `vm`, 1 conn, 1,000 x 1,024 | 7 | 1.275 | 0.185-6.144 | noisy; no throughput claim |
| `cps`, 1 conn, 1,000 x 1,024 | 5 | degenerate (host outliers) | 0.0010-248.0 | no throughput claim |

The host was loaded and the cps paired arm contained isolated 24-28 s host-outlier cycles; the
paired ratios do not support a timing claim. The direct echo binary sanity run was clean
(1 conn x 5,000 x 1,024: `26,771.8 rps`; 8 conns x 2,000 x 1,024: `96,604.7 rps`), and the
pre-existing base failures (`#247` stop-drain SD18T/SD18TN/SD24/SD11 and `#248`
native-registration NR8-timeout/NR9/NR13/NR24-NR26) were reproduced on base and left tracked,
not attributed to this change. S2 owner-origin await fast path was evaluated and left deferred:
the focused evidence did not show it as the dominant remaining cost.

## 17. Single-owner machine-direct connections and VM no-scope/`runAsync` cost (measured on `ec36dfc`)

### 17.1 Provenance, workloads and method

These rows were measured on 2026-12-18 (primary records 17:55:52Z–17:57:19Z, repeat echo/H1
records 17:57:49Z–17:58:09Z) on local host `guanyin`, kernel `6.18.67`, AMD Ryzen 9 7950X3D
16-Core Processor, 32 online logical CPUs. The measured tree is head commit
`ec36dfca916b078aa665c71fa188296276a4e02e` (`ec36dfc`; runtime includes `a7db89f`, `9e74ee3`,
`39c9f16`, `444ee15`, and the contract at `ec36dfc`) against base commit
`86ff04b280e12ec58fec810054a1bd214aacf4ec` (`86ff04b`), unpacked as an isolated archive outside
the repository. No cloud worker was created, reused or deleted.

The two connection workloads are local loopback only, one server process and one deterministic
client, 1 connection × 1,000 rounds × 1,024-byte payload. `echo` is the old-style raw loopback
echo (`recvStallRaw`/`sendAllRaw`/`closeRaw`): base serves it through `Runtime.serveShared` with a
general raw-resume body, head through `Runtime.serveSingleOwner` with the direct body. Both echo
sides use the loop's normal wheel reading with a 60,000 ms `recvStallRaw` deadline (no
`HarnessClock`; the 60 s timeout never fires on either side). `h1` is an H1-shaped compiled
`Op.Interface` body (a 1-byte read per round and a fixed 1,024-byte response), base through
`Runtime.serveShared` with the general route and head through `Runtime.serveSingleOwner` with
`Op.leanIn c clock`. Both H1 sides create a `HarnessClock` and arm a 60,000 ms harness timer on the
loop before serving, using `{ hcClock with swept := true }` (virtual wheel 0, same deterministic
setup on both sides). The fixture is not the `sc-http-lean` H1 codec; H1 codec/parser cost remains
separate in `sc-http-lean` (#141/#142/#143).

The VM rows use whole-process callgrind (instrumentation on from process start, 1,000 iterations):
`runK` is a no-scope `recvE`/`sendE` loop over a pipe pair, `runAsync` runs a leaf machine,
`pure-attempt` runs `VM.runAsync (VM.attempt (pure (1 : Nat)))`, and `scoped` is a
`VM.withScope`/`runAsyncScoped` control. Whole-process Ir includes startup, executor and loop
scaffolding common to both sides; the deltas, lock counts and symbol counts are the evidence, not
an absolute per-iteration cost.

For the server workloads, callgrind is enabled only for the client exchange
(`callgrind_control -i on` before the client, `callgrind_control -i off` after it, then
`callgrind_control --dump`), and the server only is measured. The `locks` column is the sum of the
`pthread_mutex_lock` and `pthread_mutex_unlock` rows in `callgrind_annotate`.

Primary load snapshots (1/5/15-minute, before/after): echo base `3.53,5.04,7.89` /
`3.41,4.99,7.86` and head `3.41,4.99,7.86` / `3.45,4.97,7.83`; h1 base `4.94,5.26,7.91` /
`5.35,5.33,7.92` and head `5.35,5.33,7.92` / `5.56,5.38,7.92`; VM base `5.44–5.68 / 5.36–5.41 /
7.87–7.92` and head `5.28–5.51 / 5.34–5.38 / 7.76–7.84`. Repeat echo/H1 snapshots ranged across
`4.86–6.16 / 5.22–5.50 / 7.62–7.66`.

### 17.2 Callgrind: echo and H1-shaped fixture

| workload | side | commit | Ir (primary) | locks (primary) | Ir (repeat) | locks (repeat) |
| --- | --- | --- | ---: | ---: | ---: | ---: |
| `echo` | base | `86ff04b` | 53,502,425 | 4,159,332 | 53,519,958 | 4,159,332 |
| `echo` | head | `ec36dfc` | 40,878,202 | 2,048,790 | 40,907,575 | 2,051,704 |
| `h1` | base | `86ff04b` | 62,095,412 | 4,595,998 | 62,062,890 | 4,593,553 |
| `h1` | head | `ec36dfc` | 49,794,961 | 2,545,472 | 49,786,744 | 2,545,472 |

Primary deltas head against base: echo Ir −12,624,223 (−23.6%), locks −2,110,542 (−50.7%); h1 Ir
−12,300,451 (−19.8%), locks −2,050,526 (−44.6%). In the echo primary record, base shows
`np_ctx_raw_register_t=222,111` and `np_ctx_raw_take_t=190,000` with no `np_ctx_direct_` row; head
shows `np_ctx_raw_register_t=n/a`, `np_ctx_raw_take_t=n/a` and a `np_ctx_direct_` symbol-class sum
of `702,004` self Ir (the symbol classes differ, so this is not a same-symbol delta).

### 17.3 Callgrind: VM `runK`, `runAsync`, `pure-attempt` and scoped control (whole-process)

| arm | side | commit | Ir | locks | RawCell Ir | VmCell/`vm_cell` Ir |
| --- | --- | --- | ---: | ---: | ---: | ---: |
| `runK` (no scope, recv/send loop) | base | `86ff04b` | 216,444,456 | 2,808,048 | 268,131 | n/a |
| `runK` | head | `ec36dfc` | 207,757,441 | 2,560,048 | n/a | n/a |
| `runAsync` (leaf machine) | base | `86ff04b` | 184,911,068 | 320,918 | 658,931 | n/a |
| `runAsync` | head | `ec36dfc` | 178,956,663 | 0 | n/a | 123,000 |
| `pure-attempt` (`attempt (pure 1)`) | base | `86ff04b` | 182,545,742 | 128,384 | 486,921 | n/a |
| `pure-attempt` | head | `ec36dfc` | 175,168,725 | 0 | n/a | n/a |
| `scoped` (`withScope` `runK`) | base | `86ff04b` | 222,731,669 | 3,304,110 | 512,131 | n/a |
| `scoped` | head | `ec36dfc` | 223,303,007 | 3,304,110 | 512,000 | n/a |

- `runK`: Ir −8,687,015 (−4.0%), locks −248,000 (−8.8%). The head still uses the raw registry
  (`np_ctx_raw_register_t=222,000`, `np_ctx_raw_take_t=190,000`, unchanged from base); the
  reduction is the per-leaf `Std.Mutex` delivery-vs-cancellation gate and retirement locks removed
  only for `scope = none`.
- `runAsync`: Ir −5,954,405 (−3.2%), locks −320,918 to 0 (all pthread mutex rows gone); base
  `RawCell` 658,931 → head `np_vm_cell_*` self Ir 123,000 (42,000 new + 31,000 await + 21,000
  resolve + other matching symbol rows; the annotate output is the source of truth).
- `pure-attempt`: Ir −7,377,017 (−4.0%), locks −128,384 to 0; no cell allocation on head. The
  earlier scratch single-process microbenchmark of `attempt (pure 1)` (10,542,688 base vs
  10,770,681 head before pure-body normalization) used a different instrument and is not an
  official row here; the official MEASURE whole-process row is 182,545,742 → 175,168,725 Ir.
- `scoped` control: locks `3,304,110` and `RawCell` `~512,000` identical base/head; head Ir
  +571,338 (+0.3%, within host/noise). The guarded scoped path is retained unchanged.

### 17.4 Paired same-host throughput, decision, residual and limits

Paired interleaved throughput is supporting evidence only: 6 cycles, 1 connection × 1,000 rounds ×
1,024 bytes, base `86ff04b` against head `ec36dfc`, order alternating `base,head` / `head,base`,
load snapshot `5.42,5.37,7.76` constant.

| cycle | order | base rps | head rps | head/base |
| ---: | --- | ---: | ---: | ---: |
| 1 | base head | 19,996.80 | 24,322.02 | 1.2163 |
| 2 | head base | 25,409.09 | 26,828.35 | 1.0559 |
| 3 | base head | 25,744.00 | 25,374.91 | 0.9857 |
| 4 | head base | 26,204.76 | 26,607.77 | 1.0154 |
| 5 | base head | 26,567.48 | 26,082.42 | 0.9817 |
| 6 | head base | 25,324.79 | 25,658.13 | 1.0132 |

Head/base ratios are 1.2163, 1.0559, 0.9857, 1.0154, 0.9817, 1.0132 (median ~1.0143; range
0.9817–1.2163). With concurrent host work and first-cycle warmup/noise, the paired decision is
`inconclusive; no throughput claim`; callgrind instruction/lock counts are the primary evidence
and no timing threshold or guaranteed speedup ratio is asserted. The measured `ec36dfc` fixture
printed a stale prior-cycle `baseRps`/`ratio` on head-first per-side records; the table derives
each ratio from the same-cycle recorded base and head rps rows, and the accompanying
`measure_paired` repair resets per-cycle rate state for future runs.

**Decision:** keep the opt-in single-owner direct serving path and the VM no-scope/pure-body/
lock-free `runAsync` paths: callgrind shows the intended raw-registry/direct-wrapper lock and
symbol work reduced or removed, while default `serveShared`/group/pinned/`Conn`/`Op.Interface`/
public `RawCell` and scoped paths remain unchanged.

**Limits and residuals.** The connection rows are local loopback only, and the H1-shaped fixture
is not the `sc-http-lean` codec (H1 codec/parser cost remains separate in `sc-http-lean`,
#141/#142/#143). The direct route is opt-in only and falls back to the general ticketed path for
default context, `serveShared`/group/pinned connections, cross-thread calls, an occupied
same-direction slot, withdrawable/timeout/control forms, unswept deadlined reads, awaited
`Conn.*` and `sleepRaw`/`acceptRaw`; overlapping reads on one connection are unsupported (the C
shim has one native read slot), overlapping same-direction writes queue through the fallback,
`Conn.setDelivery` is refused on a direct view, and `directOpCounts` counts raw leaves only
(`closeRaw` is uncounted; awaited `Conn.*` general-path calls are not counted). Per-connection
accept, `ServeBodySlot` and `OwnerStop` registration/commit remain on the `serveSingleOwner`
path and are not eliminated by the raw fast path; direct `recvStallRaw` deadline expiry is not
exercised by the contract. VM numbers are whole-process counts, not per-operation costs; the
lock-free cell still allocates one native cell per non-pure machine that reaches `runAsync`, and
`pureBody?` covers `.pure`, `.tryE` and `.tryAbortE` over a pure body only. Raw callgrind files,
annotate output and `records.txt` were kept as external scratch evidence and are not committed
under `bench/results/`.

### 17.5 Exact invocations and raw records

Primary (from the worktree at `ec36dfc`, all exit 0):

```text
nix develop -c bash tests/machine-direct-connection-contract.sh MEASURE --workload echo --side base --tree /tmp/f246-base --out /tmp/f246-measure --commit 86ff04b280e12ec58fec810054a1bd214aacf4ec --conns 1 --rounds 1000 --payload 1024
nix develop -c bash tests/machine-direct-connection-contract.sh MEASURE --workload echo --side head --tree . --out /tmp/f246-measure --conns 1 --rounds 1000 --payload 1024
nix develop -c bash tests/machine-direct-connection-contract.sh MEASURE --workload h1 --side base --tree /tmp/f246-base --out /tmp/f246-measure --commit 86ff04b280e12ec58fec810054a1bd214aacf4ec --conns 1 --rounds 1000 --payload 1024
nix develop -c bash tests/machine-direct-connection-contract.sh MEASURE --workload h1 --side head --tree . --out /tmp/f246-measure --conns 1 --rounds 1000 --payload 1024
nix develop -c bash tests/machine-direct-connection-contract.sh MEASURE --workload vm --side base --tree /tmp/f246-base --out /tmp/f246-measure --commit 86ff04b280e12ec58fec810054a1bd214aacf4ec --iterations 1000
nix develop -c bash tests/machine-direct-connection-contract.sh MEASURE --workload vm --side head --tree . --out /tmp/f246-measure --iterations 1000
nix develop -c bash tests/machine-direct-connection-contract.sh MEASURE --workload paired --tree . --base-tree /tmp/f246-base --out /tmp/f246-measure --commit 86ff04b280e12ec58fec810054a1bd214aacf4ec --conns 1 --rounds 1000 --payload 1024 --cycles 6
```

Repeat echo/H1 in a second scratch output directory (same arguments, with the base-side commit
named in the commands below):

```text
nix develop -c bash tests/machine-direct-connection-contract.sh MEASURE --workload echo --side base --tree /tmp/f246-base --out /tmp/f246-measure-rep --commit 86ff04b280e12ec58fec810054a1bd214aacf4ec --conns 1 --rounds 1000 --payload 1024
nix develop -c bash tests/machine-direct-connection-contract.sh MEASURE --workload echo --side head --tree . --out /tmp/f246-measure-rep --conns 1 --rounds 1000 --payload 1024
nix develop -c bash tests/machine-direct-connection-contract.sh MEASURE --workload h1 --side base --tree /tmp/f246-base --out /tmp/f246-measure-rep --commit 86ff04b280e12ec58fec810054a1bd214aacf4ec --conns 1 --rounds 1000 --payload 1024
nix develop -c bash tests/machine-direct-connection-contract.sh MEASURE --workload h1 --side head --tree . --out /tmp/f246-measure-rep --conns 1 --rounds 1000 --payload 1024
```

Raw records and profiles (external scratch, not committed):

```text
/tmp/f246-measure/records.txt
/tmp/f246-measure-rep/records.txt
/tmp/f246-measure/echo-base.annotate.txt
/tmp/f246-measure/echo-head.annotate.txt
/tmp/f246-measure/h1-base.annotate.txt
/tmp/f246-measure/h1-head.annotate.txt
/tmp/f246-measure/vm-base-runK.annotate.txt
/tmp/f246-measure/vm-head-runK.annotate.txt
/tmp/f246-measure/vm-base-runAsync.annotate.txt
/tmp/f246-measure/vm-head-runAsync.annotate.txt
/tmp/f246-measure/vm-base-pure-attempt.annotate.txt
/tmp/f246-measure/vm-head-pure-attempt.annotate.txt
/tmp/f246-measure/vm-base-scoped.annotate.txt
/tmp/f246-measure/vm-head-scoped.annotate.txt
```

## 18. Ordinary serveShared single-owner direct delivery and pinned-body-await S2 profile (measured on 8b87d04)

### 18.1 Provenance, workloads and method

These rows were measured on 2026-12-18 on local host `guanyin`, kernel `6.18.67`, AMD Ryzen 9
7950X3D 16-Core Processor, 32 online logical CPUs. The base is v0.25.0 commit
`b79cb0d482c651a50b30d4999c8f9fa90b429cb0` (`b79cb0d`), unpacked as an isolated archive outside
the repository; the head is runtime commit
`8b87d0446c545754fee124801a657053519d0288` (`8b87d04`), measured on that clean commit; head rows
are labeled with `--commit 8b87d0446c545754fee124801a657053519d0288`. Measurements are local
loopback only, one server process and one deterministic client. No cloud worker was created,
reused or deleted.

The isolated base archive is created from the repository root (the v0.25.0 commit `b79cb0d` is
code-identical to `c4373a6`, differing only in `ROADMAP.md`):

```bash
mkdir -p /tmp/d254-base-v025 && git archive b79cb0d482c651a50b30d4999c8f9fa90b429cb0 | tar -x -C /tmp/d254-base-v025
```

The head commands using `--tree . --commit 8b87d0446c545754fee124801a657053519d0288` were run from
a clean checkout at `8b87d04`. For single-side commands, `--commit` is a label for the recorded row
and is not validated against `--tree`; reproducing the recorded executable bytes therefore
requires running at `8b87d04` or an archive of it (for paired-ordinary, `--commit` supplies the
base archive's commit label and the head commit is read from `--tree`). After `8b87d04`, the only
later change on this path is a doc comment on `Io.directViewPlan`; `8b87d04` remains the measured
runtime commit and executable behavior is unchanged.

The two connection workloads both serve through ordinary `Runtime.serveShared` with a
`Shared.ofEAsync` body on base and head, 1 connection × 1,000 rounds × 1,024-byte payload.
`ordinary-echo` is the raw loopback echo (`recvStallRaw`/`sendAllRaw`/`closeRaw`) with a 60,000 ms
`recvStallRaw` deadline on the loop's normal wheel (no `HarnessClock`; the timeout never fires).
`ordinary-h1` is an H1-shaped compiled `Op.Interface` body (a 1-byte read per round and a fixed
1,024-byte response) over `Op.leanIn c clock`; both sides create a `HarnessClock` and arm a
60,000 ms harness timer on the loop before serving, using `{ hcClock with swept := true }`
(virtual wheel 0, same deterministic setup on both sides). The fixture is not the `sc-http-lean`
H1 codec; H1 codec/parser cost remains separate in `sc-http-lean` (#141/#142/#143). Base serves
both workloads through the general ticketed route; head selects the direct view automatically on
the qualified single-owner `serveShared` shape.

For the server workloads, callgrind is enabled only for the client exchange
(`callgrind_control -i on` before the client, `callgrind_control -i off` after it, then
`callgrind_control --dump`), and the server only is measured. The `locks` column is the sum of the
`pthread_mutex_lock` and `pthread_mutex_unlock` rows in `callgrind_annotate`; callgrind Ir and lock
counts are deterministic and are the primary evidence.

Primary load snapshots (1/5/15-minute, before/after): echo base `10.58,12.88,12.14` /
`11.02,12.93,12.16` and head `11.02,12.93,12.16` / `10.62,12.82,12.13`; h1 base
`10.25,12.71,12.10` / `10.55,12.73,12.11` and head `10.55,12.73,12.11` / `9.94,12.57,12.06`.

### 18.2 Callgrind: ordinary serveShared echo and H1-shaped fixture

| workload | side | commit | Ir | locks |
| --- | --- | --- | ---: | ---: |
| `ordinary-echo` | base | `b79cb0d` | 54,131,056 | 4,158,154 |
| `ordinary-echo` | head | `8b87d04` | 40,920,003 | 2,051,235 |
| `ordinary-h1` | base | `b79cb0d` | 62,781,067 | 4,592,526 |
| `ordinary-h1` | head | `8b87d04` | 50,472,238 | 2,549,998 |

Head against base: `ordinary-echo` Ir −13,211,053 (−24.4%) and locks −2,106,919 (−50.7%);
`ordinary-h1` Ir −12,308,829 (−19.6%) and locks −2,042,528 (−44.5%).

Key symbol counts in those records:

| workload | side | `np_ctx_raw_register_t` | `np_ctx_raw_take_t` | `np_ctx_direct_` self Ir |
| --- | --- | ---: | ---: | ---: |
| `ordinary-echo` | base | 222,111 | 190,000 | n/a |
| `ordinary-echo` | head | n/a | n/a | 702,004 |
| `ordinary-h1` | base | 222,111 | 190,000 | n/a |
| `ordinary-h1` | head | n/a | n/a | 702,004 |

The raw-registry entries report `n/a` on head and the direct-leaf symbol-class sum is
reported on head; these are different symbol classes, so the count is not a same-symbol delta.

**Decision:** keep automatic direct delivery for ordinary `Runtime.serveShared` on the qualified
single-owner shape. Callgrind shows the intended raw-registry and direct-wrapper work reduced and
the direct slot table accounting for the raw leaves; no timing threshold or speedup ratio is
asserted.

### 18.3 Paired same-host throughput, decision, residual and limits

Paired interleaved throughput is supporting evidence only: 6 cycles, 1 connection × 5,000 rounds ×
1,024 bytes, ordinary `serveShared` echo, base `b79cb0d` against head `8b87d04`, order alternating
`base,head` / `head,base`. Load snapshot started at `10.19,12.57,12.06` and held at
`10.19,12.57,12.06` through cycle 5, moving to `9.69,12.43,12.02` at cycle 6.

| cycle | order | base rps | head rps | head/base |
| ---: | --- | ---: | ---: | ---: |
| 1 | base head | 44,865.18 | 48,839.57 | 1.0886 |
| 2 | head base | 46,645.27 | 48,803.82 | 1.0463 |
| 3 | base head | 46,467.11 | 42,217.96 | 0.9086 |
| 4 | head base | 47,544.34 | 46,792.38 | 0.9842 |
| 5 | base head | 46,967.32 | 47,629.03 | 1.0141 |
| 6 | head base | 47,165.81 | 48,516.84 | 1.0286 |

Head/base ratios are 1.0886, 1.0463, 0.9086, 0.9842, 1.0141, 1.0286 (sorted 0.9086, 0.9842,
1.0141, 1.0286, 1.0463, 1.0886; median ~1.021; range 0.9086–1.0886). The paired measurements ran
on the clean commit `8b87d04`. With concurrent host work and run-to-run noise, the paired decision
is `inconclusive; no throughput claim`; no timing threshold or ratio bound is asserted. Callgrind
instruction and lock counts are the primary evidence.

**Limits and residuals.** The connection rows are local loopback only, and the H1-shaped fixture
is not the `sc-http-lean` codec (H1 codec/parser cost remains separate in `sc-http-lean`,
#141/#142/#143). Per-connection accept, `ServeBodySlot` and `OwnerStop` registration/commit remain
on the general accounting path; direct `recvStallRaw` deadline expiry is not exercised by the
contract; `Conn.setDelivery` is refused on a direct view; and `directOpCounts` counts raw leaves
only (`closeRaw` is uncounted; awaited `Conn.*` general-path calls are not counted). Raw callgrind
files, annotate output and `records.txt` were kept as external scratch evidence and are not
committed under `bench/results/`.

### 18.4 Post-v0.25 CPU-time profile (perf cpu-clock)

Software-event profile of the server only with a perf 7.3.8 binary executed from a local scratch
copy outside the checkout (the Nix perf 7.3.8 wrapper store binary copied to the scratch path; if
that store path is GC'd, a perf 7.x build is needed for a fresh profile), `perf record -e cpu-clock
-F 999` under `perf_event_paranoid=2`, user-space self-time symbols and no callgraph. `ordinary-echo`
ran 1 connection × 100,000 rounds × 1,024 bytes; `ordinary-h1` ran 1 connection × 50,000 rounds ×
1,024 bytes.

The four server executables (the ordinary-echo base/head and ordinary-h1 base/head binaries named
in the command block below) were compiled from the same ordinary `serveShared` echo/H1 bodies
embedded in the `MEASURE` `ordinary-echo`/`ordinary-h1` sources, against the base and head trees,
using the same temporary-caller compile and link steps as `MEASURE`: in each tree, `lake build
controls`, filter `controls.rsp` to drop the controls export, compile the generated source with
`lake env lean --stdin -c`, and link with `lake env leanc -o` and `@rsp`.

The literal commands below materialize the two ordinary sources outside the repository and build
the four executables from the base archive and the head checkout:

```bash
nix develop -c bash tests/machine-direct-connection-contract.sh SOURCE --workload ordinary-echo --side head --out /tmp/d254-echo.lean
nix develop -c bash tests/machine-direct-connection-contract.sh SOURCE --workload ordinary-h1 --side head --out /tmp/d254-h1.lean

nix develop -c bash -c '
build_d254_server() {
  local tree="$1" src="$2" exe="$3"
  local dir cfile rsp
  dir="$(mktemp -d)" || return 1
  cfile="$dir/server.c"
  rsp="$dir/link.rsp"
  (cd "$tree" && lake build controls) || return 1
  (cd "$tree" && grep -v "LeanIn/Exe/Controls\.c\.o\.export" .lake/build/bin/controls.rsp) >"$rsp" || return 1
  (cd "$tree" && lake env lean --stdin -c "$cfile") <"$src" || return 1
  (cd "$tree" && lake env leanc -o "$exe" "$cfile" "@$rsp") || return 1
  rm -rf "$dir"
}

build_d254_server /tmp/d254-base-v025 /tmp/d254-echo.lean /tmp/d254-echo-base
build_d254_server /tmp/d254-base-v025 /tmp/d254-h1.lean /tmp/d254-h1-base
build_d254_server . /tmp/d254-echo.lean /tmp/d254-echo-head
build_d254_server . /tmp/d254-h1.lean /tmp/d254-h1-head
'
```

The Nix perf 7.3.8 wrapper binary is copied to the scratch path before the recorded invocations (if
the store path is GC'd, a perf 7.x build is needed for a fresh profile):

```bash
cp /nix/store/qkg6ilbi5dvhyygm6hizg9hhy8yw3qwl-perf-linux-7.3.8/bin/perf /tmp/d254-perf-real
```

Create the CPU-profile output directory before the recorded invocations:

```bash
mkdir -p /tmp/d254-r2-cpu-profile
```

The actual profiled invocations were:

```text
/tmp/d254-perf-real record -e cpu-clock -F 999 -o /tmp/d254-r2-cpu-profile/echo-base.perf.data -- /tmp/d254-echo-base /tmp/d254-r2-cpu-profile/echo-base.port 1 100000 1024 base
/tmp/d254-perf-real record -e cpu-clock -F 999 -o /tmp/d254-r2-cpu-profile/echo-head.perf.data -- /tmp/d254-echo-head /tmp/d254-r2-cpu-profile/echo-head.port 1 100000 1024 head
/tmp/d254-perf-real record -e cpu-clock -F 999 -o /tmp/d254-r2-cpu-profile/h1-base.perf.data -- /tmp/d254-h1-base /tmp/d254-r2-cpu-profile/h1-base.port 1 50000 1024 base
/tmp/d254-perf-real record -e cpu-clock -F 999 -o /tmp/d254-r2-cpu-profile/h1-head.perf.data -- /tmp/d254-h1-head /tmp/d254-r2-cpu-profile/h1-head.port 1 50000 1024 head
```

A `python3` echo-protocol client ran against the announced port of each server. Each profile was
reported with `perf report -i <data> --stdio --no-children --percent-limit 0.5 --sort symbol`.

| workload | side | samples | event count (approx., ns) | load before/after |
| --- | --- | ---: | ---: | --- |
| `ordinary-echo` | base | 1,016 (header 1K) | 1,017,017,016 | `21.51,15.37,13.14` / `21.31,15.43,13.17` |
| `ordinary-echo` | head | 953 | 953,953,953 | `21.31,15.43,13.17` / `21.31,15.43,13.17` |
| `ordinary-h1` | base | 556 | 556,556,556 | `20.32,15.32,13.15` / `20.32,15.32,13.15` |
| `ordinary-h1` | head | 518 | 518,518,518 | `20.32,15.32,13.15` / `20.38,15.42,13.19` |

Head against base: `ordinary-echo` −63,063,063 ns (−6.2%); `ordinary-h1` −38,038,038 ns
(−6.8%).

Top user-space self-time symbol changes in the raw reports: `ordinary-echo` base
`pthread_mutex_lock` 1.57% → head 1.26%, `lean_dec_ref_cold` 4.33% → 5.25%,
`lp_leanin_LeanIn_Runtime_Io_CarrierLoop_driveOnce` 2.17% → 1.99%,
`lean_alloc_small_object_core` 4.72% → 2.94%; `ordinary-h1` base `pthread_mutex_lock` 2.34% →
head 1.35%, `lean_dec_ref_cold` 7.73% → 5.02%, `driveOnce` 1.98% → 2.12%,
`lean_alloc_small_object_core` 5.04% → 4.44%. The host was heavily loaded (load ~20–21), the
samples are coarse single readings, and these are not paired ratios; callgrind counts above are
the primary evidence and no timing threshold is asserted.

### 18.5 Pinned-body-await S2 profile, disposition and commands

The pinned-body-await workload is on the head tree (`8b87d04`) only: 1 connection, 16-byte payload,
callgrind enabled for the client phase (server only), measuring a pinned-body await/owner-origin
commit loop (`PinnedConn.recvAsync`/`sendAsync` through `Async.awaitOp`). Rounds 100 against
rounds 200:

| rounds | total Ir | pthread mutex lock-sum |
| ---: | ---: | ---: |
| 100 | 21,724,455 | 782,440 |
| 200 | 43,431,344 | 1,574,800 |

Delta per 100 rounds: 21,706,889 Ir / 792,360 lock-sum = 217,068.89 Ir/round, with 2 awaits per
round = 108,534.44 Ir/await, and 7,923.6 lock-sum calls/round.

Symbol self-Ir deltas per 100 rounds (from `callgrind_annotate` labels):

| symbol | self Ir / 100 rounds | per round | per await |
| --- | ---: | ---: | ---: |
| `PinnedConn.pinnedAwaitOp` | 38,400 | 384 | 192 |
| `PinnedConn.commitCallerItem` | 13,400 | 134 | 67 |
| `OwnerStop.commit` | 18,400 | 184 | 92 |
| `OwnerStop.register` | 14,800 | 148 | 74 |
| `OwnerStop.identifies` | 14,600 | 146 | 73 |

Their sum is 99,600 self-Ir/100 rounds = 996/round = 498/await, approximately 0.46% of the
per-await total Ir.

**Disposition:** non-material after the ordinary direct-path work. #232 S2 remains deferred/closed
as a separate implementation item; no second await fast path was added, and `LeanIn/Async.lean`
and `LeanIn/Exe/DefuncEcho.lean` are unchanged. #232 remains the tracking issue and no separate
implementation item is opened.

**Limits.** Local loopback only; the callgrind annotate labels are proxy labels for the
owner-origin commit and owner-stop work; no timing threshold or ratio bound is asserted.

Primary ordinary callgrind (from the worktree at `8b87d04`, all exit 0):

```text
nix develop -c bash tests/machine-direct-connection-contract.sh MEASURE --workload ordinary-echo --side base --tree /tmp/d254-base-v025 --commit b79cb0d482c651a50b30d4999c8f9fa90b429cb0 --out /tmp/d254-r2-measure --conns 1 --rounds 1000 --payload 1024
nix develop -c bash tests/machine-direct-connection-contract.sh MEASURE --workload ordinary-echo --side head --tree . --commit 8b87d0446c545754fee124801a657053519d0288 --out /tmp/d254-r2-measure --conns 1 --rounds 1000 --payload 1024
nix develop -c bash tests/machine-direct-connection-contract.sh MEASURE --workload ordinary-h1 --side base --tree /tmp/d254-base-v025 --commit b79cb0d482c651a50b30d4999c8f9fa90b429cb0 --out /tmp/d254-r2-measure --conns 1 --rounds 1000 --payload 1024
nix develop -c bash tests/machine-direct-connection-contract.sh MEASURE --workload ordinary-h1 --side head --tree . --commit 8b87d0446c545754fee124801a657053519d0288 --out /tmp/d254-r2-measure --conns 1 --rounds 1000 --payload 1024
```

Paired ordinary throughput (scratch output directory outside the checkout):

```text
nix develop -c bash tests/machine-direct-connection-contract.sh MEASURE --workload paired-ordinary --tree . --base-tree /tmp/d254-base-v025 --commit b79cb0d482c651a50b30d4999c8f9fa90b429cb0 --out /tmp/d254-r2-paired --conns 1 --rounds 5000 --payload 1024 --cycles 6
```

Pinned-body-await S2 profile (head only):

```text
nix develop -c bash tests/machine-direct-connection-contract.sh MEASURE --workload pinned-await --side head --tree . --commit 8b87d0446c545754fee124801a657053519d0288 --out /tmp/d254-r2-s2 --conns 1 --rounds 100 --payload 16
nix develop -c bash tests/machine-direct-connection-contract.sh MEASURE --workload pinned-await --side head --tree . --commit 8b87d0446c545754fee124801a657053519d0288 --out /tmp/d254-r2-s2 --conns 1 --rounds 200 --payload 16
```

The CPU-time profile is recorded in §18.4 as the software-event `perf record -e cpu-clock -F 999`
instrument over the same server workloads for 100,000 (`ordinary-echo`) and 50,000 (`ordinary-h1`)
rounds with a 1,024-byte payload. Raw callgrind files, annotate output, perf data and
`records.txt` were kept as external scratch evidence and are not committed under `bench/results/`.

## 19. Lock/executor hot-path owner-direct and fallback fast paths (measured on 14a0ea4)

This section records the L256 reductions on the 0.26.0 roadmap item (`#256`), measured on
2026-12-18 (UTC) on the shared workstation `guanyin` (NixOS 27.05, kernel `6.18.68`, AMD Ryzen
9 7950X3D 16-Core, 32 online logical CPUs). The reference tree is base commit
`c4373a601aeeeda8db413209c01520cfdc202e79` (`c4373a6`, v0.25.0 plus roadmap), and the measured
final tree is `14a0ea4db97f4f99762118013ded8914520e82e8` (`14a0ea4`) on branch `wi/l256`. The
source changes are four commits (`efd1a48` Executor occupancy mirrors and focused controls,
`f2d3566` default-context lease/loop mirrors, `4bd6504` raw-registry liveness mirrors and
bound-owner context cache, `14a0ea4` contract base-observation prose); the measured binary was
built from the same source bytes before the prose-only correction. No public API, C ABI signature,
wire/protocol, pinned-cell, `c/sync_core.c`, D254 direct-delivery or A255 allocation/codegen
surface changed, and historical sections §1–§17 are untouched.

The focused behavior contract is `tests/lock-executor-hotpath-contract.{md,sh}` driven through
`lake exe controls --lock-hotpath <LH1|LH2|LH3|LH4>`; it pins owner-direct queue cycles and
completion (`LH1`), foreign local/shared completion waking a parked owner (`LH2`), stop/close/
admission refusal and typed close settlement (`LH3`), and default-context driver lease owner
reentrancy and foreign serialization (`LH4`). Raw measurement records are committed as
`bench/results/lock-hotpath-14a0ea4.txt` with the campaign sidecar
`bench/results/campaign-lock-hotpath-14a0ea4.md`; raw `.cg` and perf `.data` files stayed in
external scratch.

### 19.1 Provenance, workload and method

The final `14a0ea4` and base `c4373a6` `defuncEcho` binaries were built with
`nix develop -c lake build defuncEcho controls` (base in an isolated `git archive` extraction);
the compiled client was built with `rustc -O bench/echo-client.rs`. Workloads were the compiled
`async` echo, 1024-byte payload, local loopback.

Callgrind was run with instrumentation enabled only around the client phase:

```text
valgrind --tool=callgrind --instr-atstart=no --dump-instr=yes --callgrind-out-file=<scratch>/<label>.cg \
  <defuncEcho> <port> async --workers <N>
callgrind_control -i on <pid>
<echo-client> 127.0.0.1 <port> <conns> <rounds> 1024
callgrind_control -i off <pid>
callgrind_control --dump=<label> <pid>
```

Shapes: 1 connection × 1,000 rounds at workers 1 and 2, and 8 connections × 125 rounds at workers
2 and 1. Load (1/5/15-minute) during the callgrind runs was `7.15–11.09 / 13.96–14.59 /
12.31–12.46`. CPU-time profiles used software `perf record -e cpu-clock -F 999` (perf 7.3.9 from
`nix shell nixpkgs#linuxPackages.perf`, `perf_event_paranoid=2`, user-space self time) on
`defuncEcho async --workers 1` and `--workers 2` with 8 connections × 40,000 rounds × 1024 B;
load was `13.26–15.59 / 12.04–12.37 / 7.33–7.35`. Paired throughput used fresh servers per arm,
alternating `base, head` / `head, base` in one invocation, compiled client, 8 connections ×
1,024-byte payload, 6 cycles at 5,000 and 10,000 rounds (workers 2) and 5,000 rounds (workers 1),
under load `11.74–12.69 / 11.80–11.98 / 7.34–7.43`.

### 19.2 Callgrind: instruction and lock-call totals

Deterministic single-run counts (`callgrind_annotate --inclusive=yes` and `--tree=caller`) on
base `c4373a6` vs final `14a0ea4`:

| workload | base Ir | final Ir | base pthread locks | final pthread locks | base uv locks | final uv locks |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| `async`, 1c × 1000, workers 1 | 34,384,030 | 24,884,788 (−27.6%) | 44,111 | 18,054 (−59.1%) | 16,028 | 10,018 (−37.5%) |
| `async`, 1c × 1000, workers 2 | 65,993,671 | 50,632,554 (−23.3%) | 75,910 | 33,278 (−56.2%) | 43,001 | 19,401 (−54.9%) |
| `async`, 8c × 125, workers 2 | 31,049,331 | 26,570,129 (−14.4%) | 42,582 | 25,151 (−40.9%) | 28,870 | 16,447 (−43.0%) |
| `async`, 8c × 125, workers 1 | 12,757,122 | 11,345,392 (−11.1%) | 14,662 | 9,507 (−35.2%) | 10,890 | 8,359 (−23.2%) |

The pthread-lock column sums direct calls to `pthread_mutex_lock` through `std::__1::mutex::lock()`
and `uv_mutex_lock`; the uv-lock column is `uv_mutex_lock`. `pthread_mutex_lock` inclusive Ir
fell `1,543,885 → 631,890` (workers 1), `2,664,550 → 1,177,363` (workers 2) and
`1,490,930 → 880,635` (8c, workers 2); `std::__1::mutex::lock()` calls fell `28,083 → 8,036`,
`32,909 → 13,877`, `13,712 → 8,704` and `3,772 → 1,148`.

### 19.3 Callgrind: inclusive hot-symbol callchains

Base `c4373a6` → final `14a0ea4` inclusive Ir and calls (`callgrind_annotate --inclusive=yes`
and `--tree=caller`; caller trees in `lock-hotpath-14a0ea4.txt` §1.3):

| symbol | 1c workers 1 base → final | 1c workers 2 base → final | 8c workers 2 base → final |
| --- | ---: | ---: | ---: |
| `takeOrdinary` | 3,731,215 → 391,851 | 20,385,017 → 6,538,100 | 8,314,809 → 4,703,368 |
| `takeOrdinaryReport` | 2,038,067 → absent | 7,060,597 → absent | 2,374,314 → absent |
| `stealInto` | n/a (single worker) | 5,302,903 → 1,687,806 | 1,798,962 → 614,063 |
| `popInject` closure | 800,478 / 752,334 (2,006 calls) → 1,292 / 1,225 (1 call) | 4,262,871 (6,922 calls) → wrapper 3,811,354 | 2,872,540 → wrapper 3,709,317 |
| `withDefaultLease` | 27,854,161 → 21,692,590 | n/a (per-carrier loops) | n/a |
| `acquireDefaultLease` | 2,082,776 → 1,587,438 | n/a | n/a |
| `releaseDefaultLease` | 958,491 → 704,985 | n/a | n/a |
| `sweepDue` | 1,455,336 → 255,734 | n/a | n/a |
| `np_uv_ctx_poll_status` | 575,455 → 207,671 | 1,337,343 → 470,315 | 125,718 → 44,337 |
| `np_ctx_raw_register_t` | 606,408 → 400,143 | 904,562 → 643,197 | 913,246 → 521,763 |
| `np_ctx_raw_take_t` | 462,312 → 499,221 | 759,642 → 619,539 | 771,008 → 613,979 |
| `ctx_acquire` + `ctx_admit_affine` | 121,165 + 50,125 → inlined + `ctx_owner_check` 54,108 | 2,309,133 + 393,414 → 1,306,530 + 80,124 + `ctx_owner_check` 350,028 | 1,693,670 + 47,160 → 907,334 + 8,580 + `ctx_owner_check` 210,290 |

The single-worker `popInject` fast path removed the empty-pop mutex closure (2,006 calls → 1),
`takeOrdinaryReport`'s owner-cell lock is skipped on exact empty occupancy, and the default-loop
live hooks bypass `timerPending`/`wheelRef`/`stallRef`/table locks on proven-zero mirrors
(`defaultLoopMirrors` 400,104 Ir and `defaultPopWheelDue` 138,414 Ir appear as the new mirror
read paths while `sweepDue` and lease lock work fell). `np_ctx_raw_take_t` pays the publication
store on taken entries; net `np_ctx_raw_register_t` + `np_ctx_raw_take_t` fell from 1,068,720 to
899,364 Ir.

Two-worker `ctx_acquire`/`ctx_admit_affine` dropped from 2,702,547 to 1,386,654 Ir before the new
`ctx_owner_check` path (350,028 Ir on locked misses), a 35.7% net reduction, and the 8-connection
workers-2 profile fell from 1,740,830 to 915,914 Ir before `ctx_owner_check` (210,290 Ir). Caller
counts for `np_ctx_raw_register_t` (2,001/2,008) and `np_ctx_raw_take_t` (2,001/2,008) are
unchanged, confirming exact ticket/registry operation counts. ICF folds generic
`Std.Mutex.atomically` bodies: the rows named `OwnerToken_mint_spec` (1,225,750 → 1,539 Ir) and
`ProcessWaits_register` (9,918,973 + 657,721 → 2,704,343 Ir) are those folded generic bodies,
not per-operation owner-token or process-wait calls; `OwnerToken.mint` is untouched.

### 19.4 CPU-time profile delta

Software `perf` `cpu-clock:u` self-time shares on base `c4373a6` vs final `14a0ea4` (not paired
ratios; host load and sample counts differ):

| workload | base `c4373a6` samples / rps | final `14a0ea4` samples / rps | observed top self-time base → final |
| --- | ---: | ---: | --- |
| 8c × 40,000 × 1024 B, workers 1 | 674 / 142,395.3 | 581 / 117,146.8 | `__syscall_cancel_arch_end` 21.96% → 24.96%; `syscall` 9.50% → 11.53%; `mi_free` 6.38% → 2.75%; `pthread_mutex_lock` 2.67% → 2.24%; `uv__io_poll` 1.48% → 2.24% |
| 8c × 40,000 × 1024 B, workers 2 | 2,309 / 93,452.4 | 2,624 / 80,456.9 | selected rows and top-12 extracts in `lock-hotpath-14a0ea4.txt` §2 |

Sample counts move with the short run window and shared load; syscall/scheduler and allocation
self-time dominate both profiles, while the deterministic callgrind lock and operation counts are
the primary evidence for the lock/executor reductions. No profile threshold or paired speedup is
claimed.

### 19.5 Paired throughput, wake-elision reversal and final sanity

Paired same-host throughput (fresh server per arm, compiled client, load `11.7–12.7 / 11.8–12.0
/ 7.3–7.4`) is recorded as supporting evidence only and crosses 1:

| invocation | cycles | head/base RPS multipliers per paired cycle | median | range |
| --- | ---: | --- | ---: | ---: |
| 8c × 5,000 × 1024, workers 2 | 6 | 0.9619, 0.9536, 0.8227, 0.9626, 0.8203, 0.8639 | 0.909 | 0.820–0.963 |
| 8c × 10,000 × 1024, workers 2 | 6 | 1.0161, 0.8310, 1.1079, 0.9594, 1.1300, 0.8269 | 0.988 | 0.827–1.130 |
| 8c × 5,000 × 1024, workers 1 | 6 | 1.1844, 1.2118, 0.8939, 1.1547, 0.9471, 0.8973 | 1.051 | 0.894–1.212 |

**Wake-elision reversal.** An intermediate implementation skipped `uv_async_send` for owner-thread
default-driver `SUB_READ`/`SUB_WRITE`/`SUB_WRITEV` submissions and added
`np_uv_default_driver_enter`/`np_uv_default_driver_leave` C TLS exports plus `Runtime/Io.lean`
lease hooks. Echo 1 connection × 2,000 rounds measured on base `c4373a6` at ~28–32 ms against
that intermediate head at ~333 ms (workers 1) / ~132 ms (workers 2), with `strace` showing
`UV_RUN_ONCE` `epoll_pwait` reaching the 100 ms wheel cap. That experiment was completely
reverted: final `14a0ea4` has no TLS driver flag, no such C exports, no `Runtime/Io.lean` wake
hooks, and every submission wake site (`push_submit`, `np_uv_ctx_writev_t` and every other wake)
keeps its existing `uv_async_send`. Final `14a0ea4` callgrind submission counts match base
`c4373a6` exactly: `push_submit` 1,002/1,002 (1c workers 1 and 2) and 1,016/1,016 (8c workers 2
and 1); `uv_async_send` 2,003/2,003, 6,006/6,006, 6,048/6,048 and 2,024/2,024.

Final wake sanity on `14a0ea4` vs `c4373a6` (same-session alternating arms, 1 connection ×
2,000 rounds × 1024 B payload): first 3-rep session workers 1 base `31,426–33,848 µs` vs final
`32,642–36,966 µs`; workers 2 base `33,592–44,581 µs` vs final `133,527–243,334 µs` in that short
session. A 16-rep alternating workers-2 sample gave base upper-middle sample (9th of 16 sorted)
`36,272 µs` (range `29,254–235,228 µs`; three >130 ms samples) and final upper-middle sample
`38,288 µs` (range `30,047–143,442 µs`; five >130 ms samples): both commits show the pre-existing
intermittent ~100 ms poll-timeout outliers, while the final upper-middle sample stays in the base
range and no systematic ~333 ms / ~132 ms regression returns. Raw per-arm streams with load are in
`lock-hotpath-14a0ea4.txt` §4.

### 19.6 Decision, residuals and limits

**Keep** the lock/executor hot-path reductions: deterministic callgrind counts show 11–28% lower
total instructions, 35–59% fewer pthread-mutex lock calls and 23–55% fewer `uv_mutex_lock` calls
across the four async-echo shapes, with the focused contract (`PARSER`, LH1–LH4) and the existing
owner-lane/stop/no-lost-wake/pinned/runtime contracts green on `14a0ea4` (`NETUV_RAW_CHECK=1`
raw-registry self-test green; pre-existing `#247` stop-drain selectors SD18T/SD18TN/SD24 time out
on both base `c4373a6` and final `14a0ea4` and SD11 fails on both — exit 1 at base and watchdog
exit 124 on final — while `#248` native-registration NR8-timeout/NR13/NR24/NR25/NR26 exit 2 and
NR9 times out on both; see raw record §5). No public API, protocol, direct-delivery (D254) or
allocation/codegen (A255) surface changed.

**Residuals and limits.** Callgrind totals are single runs; host load was high and shared, and
pre-existing ~100 ms poll-timeout outliers move `uv__async_io`/poll-wake row counts. Paired
throughput is noisy (ratios cross 1) and no throughput claim or timing threshold is asserted;
perf self-time shares are not paired ratios. `ctx_release` ordering is unchanged and remains a
measured residual; no pinned-active fast path or carrier-loop-registry snapshot was added;
`np_ctx_raw_take_t` carries the new publish store on taken entries; `ctx_owner_check` is paid on
owner-cache locked misses while bound-owner hits skip `g_ctx_lock`. ICF attribution for
`OwnerToken.mint`/`ProcessWaits.register` is documented above. Raw `.cg` and perf `.data` files
and the base extraction stayed external scratch and are not committed; the parameterized harness
is committed at `bench/results/lock-hotpath-harness-14a0ea4.sh`, and the committed raw record
carries the exact commands and extracts.

### 19.7 Exact invocations and raw records

Run the literal setup below from the final repository root in the pinned development shell; choose
an empty external scratch directory to replace `$scratch`.

```text
scratch=<scratch>
repo_root="$(pwd)"
mkdir -p "$scratch/base-src" "$scratch/cg" "$scratch/perf"
git archive c4373a601aeeeda8db413209c01520cfdc202e79 | tar -x -C "$scratch/base-src"
(cd "$scratch/base-src" && nix develop -c lake build defuncEcho controls)
cp "$scratch/base-src/.lake/build/bin/defuncEcho" "$scratch/base-defuncEcho"
(cd "$repo_root" && nix develop -c lake build defuncEcho controls)
cp "$repo_root/.lake/build/bin/defuncEcho" "$scratch/head-defuncEcho"
rustc -O "$repo_root/bench/echo-client.rs" -o "$scratch/echo-client"
perf_bin="$(nix build nixpkgs#linuxPackages.perf --no-link --print-out-paths)/bin/perf"

# callgrind shapes (all exit 0; see lock-hotpath-14a0ea4.txt §1.1 for ports/loads/client lines)
bash bench/results/lock-hotpath-harness-14a0ea4.sh callgrind base-async1w1 19510 1 1000 "$scratch/base-defuncEcho" 1 "$scratch/cg/base-async1w1.cg" "$scratch/echo-client"
bash bench/results/lock-hotpath-harness-14a0ea4.sh callgrind head-async1w1 19511 1 1000 "$scratch/head-defuncEcho" 1 "$scratch/cg/head-async1w1.cg" "$scratch/echo-client"
bash bench/results/lock-hotpath-harness-14a0ea4.sh callgrind base-async1w2 19512 1 1000 "$scratch/base-defuncEcho" 2 "$scratch/cg/base-async1w2.cg" "$scratch/echo-client"
bash bench/results/lock-hotpath-harness-14a0ea4.sh callgrind head-async1w2 19513 1 1000 "$scratch/head-defuncEcho" 2 "$scratch/cg/head-async1w2.cg" "$scratch/echo-client"
bash bench/results/lock-hotpath-harness-14a0ea4.sh callgrind base-async8w2 19514 8 125  "$scratch/base-defuncEcho" 2 "$scratch/cg/base-async8w2.cg" "$scratch/echo-client"
bash bench/results/lock-hotpath-harness-14a0ea4.sh callgrind head-async8w2 19515 8 125  "$scratch/head-defuncEcho" 2 "$scratch/cg/head-async8w2.cg" "$scratch/echo-client"
bash bench/results/lock-hotpath-harness-14a0ea4.sh callgrind base-async8w1 19516 8 125  "$scratch/base-defuncEcho" 1 "$scratch/cg/base-async8w1.cg" "$scratch/echo-client"
bash bench/results/lock-hotpath-harness-14a0ea4.sh callgrind head-async8w1 19517 8 125  "$scratch/head-defuncEcho" 1 "$scratch/cg/head-async8w1.cg" "$scratch/echo-client"

# software CPU-time profiles (perf 7.3.9; see lock-hotpath-14a0ea4.txt §2)
bash bench/results/lock-hotpath-harness-14a0ea4.sh perf base-perf-async8w1 19601 "$scratch/base-defuncEcho" 1 8 40000 "$scratch/perf" "$perf_bin" "$scratch/echo-client"
bash bench/results/lock-hotpath-harness-14a0ea4.sh perf head-perf-async8w1 19602 "$scratch/head-defuncEcho" 1 8 40000 "$scratch/perf" "$perf_bin" "$scratch/echo-client"
bash bench/results/lock-hotpath-harness-14a0ea4.sh perf base-perf-async8w2 19603 "$scratch/base-defuncEcho" 2 8 40000 "$scratch/perf" "$perf_bin" "$scratch/echo-client"
bash bench/results/lock-hotpath-harness-14a0ea4.sh perf head-perf-async8w2 19604 "$scratch/head-defuncEcho" 2 8 40000 "$scratch/perf" "$perf_bin" "$scratch/echo-client"

# paired interleaved throughput (see lock-hotpath-14a0ea4.txt §3)
bash bench/results/lock-hotpath-harness-14a0ea4.sh paired 2 8 5000  6 19700 "$scratch/base-defuncEcho" "$scratch/head-defuncEcho" "$scratch/echo-client"
bash bench/results/lock-hotpath-harness-14a0ea4.sh paired 2 8 10000 6 19720 "$scratch/base-defuncEcho" "$scratch/head-defuncEcho" "$scratch/echo-client"
bash bench/results/lock-hotpath-harness-14a0ea4.sh paired 1 8 5000  6 19740 "$scratch/base-defuncEcho" "$scratch/head-defuncEcho" "$scratch/echo-client"

# wake sanity (see lock-hotpath-14a0ea4.txt §4)
bash bench/results/lock-hotpath-harness-14a0ea4.sh wake 1 3 19800 "$scratch/base-defuncEcho" "$scratch/head-defuncEcho" "$scratch/echo-client"
bash bench/results/lock-hotpath-harness-14a0ea4.sh wake 2 3 19810 "$scratch/base-defuncEcho" "$scratch/head-defuncEcho" "$scratch/echo-client"
bash bench/results/lock-hotpath-harness-14a0ea4.sh wake 2 16 19900 "$scratch/base-defuncEcho" "$scratch/head-defuncEcho" "$scratch/echo-client"

# focused contract and existing checks
nix develop -c bash tests/lock-executor-hotpath-contract.sh all
NETUV_RAW_CHECK=1 nix develop -c lake exe controls --raw-registry
```

Raw record and harness files committed with this section:

```text
bench/results/lock-hotpath-14a0ea4.txt
bench/results/campaign-lock-hotpath-14a0ea4.md
bench/results/lock-hotpath-harness-14a0ea4.sh
```

## 20. 64-connection and multi-worker saturation profile (measured on 3bd6967)

### 20.1 Provenance, host shape and measured revision

These rows were measured on 2026-12-19 UTC on shared host `guanyin`, kernel `6.18.68`,
NixOS 27.05 (Axolotl), AMD Ryzen 9 7950X3D 16-Core Processor, 32 online logical CPUs
(`0-31`), 124 GiB RAM, no CPU pinning (`Cpus_allowed_list 0-31`), loopback `127.0.0.1`.
The measured code revision is commit
`3bd69674583395742d9953d97a94a9b7fa814949` (`3bd6967`, merge of the v0.26.1 patch into
release/0.27.0; includes the v0.26.1 raw-registry slice A) with only the documentation
and measurement records under `docs/PERFORMANCE.md` and `bench/results/` uncommitted.
The measurement changed no runtime source (`LeanIn/`, `c/`), `README.md`, `bench/run.sh`,
`bench/PROTOCOL.md` or existing `bench/results/` files; the follow-up PERFORMANCE layout
integration updates only the section-pin tests `tests/echo-allocation-contract.md`/`.sh`
and `tests/machine-direct-connection-contract.md`/`.sh` (raw measurement records unchanged).
No cloud worker was
created, reused or deleted; no separate host was used.

Record metadata

```text
measuredCommit=3bd69674583395742d9953d97a94a9b7fa814949
measuredShort=3bd6967
date=2026-12-19
host=guanyin (shared)
kernel=6.18.68
os=NixOS 27.05 (Axolotl)
cpu=AMD Ryzen 9 7950X3D 16-Core Processor
onlineLogicalCpus=0-31 (32)
ram=124 GiB
pinning=none (Cpus_allowed_list 0-31)
network=loopback 127.0.0.1
cloudWorker=none created, reused or deleted
measuredCodeRevision=3bd6967 with only docs/PERFORMANCE.md and bench/results/ edits uncommitted
echoWindow=2026-12-19T15:56:52Z..15:59:44Z
callgrindWindow=2026-12-19T16:02:15Z..16:03:30Z
perfWindow=2026-12-19T16:03:51Z..16:08:13Z
cpuProbeWindow=between the perf and client-ceiling profile measurements (no separate UTC timestamp recorded)
perf=7.3.9 /nix/store/vc6vmrbd28j9hwq4gqr6f9dbz9nyv0w5-perf-linux-7.3.9/bin/perf
valgrind=3.27.1
perf_event_paranoid=2
node=v24.22.3
tokio=1.54.2
```

The window breakdown is: echo w1 15:56:52–15:57:26Z, w2 15:57:26–15:58:08Z, w4
15:58:08–15:58:56Z, w8 15:58:56–15:59:44Z; callgrind main async w1/w2/w4/w8, cps-w1 and
vm-w1 16:02:15–16:02:52Z, async repeat w1/w2/w4/w8 16:03:07–16:03:30Z; perf server
profiles async-w1/w2/w4/w8, cps-w1, cps-w8 and vm-w1 16:03:51–16:04:49Z,
client-async-w8 16:05:48–16:05:59Z, ceiling-server 16:07:47Z and client-ceiling
16:08:12–16:08:13Z. The CPU-time probe ran between the perf and client-ceiling profile
measurements; its raw stream is committed as
[`cpu-c275-3bd6967.txt`](../bench/results/cpu-c275-3bd6967.txt) and its load snapshots
are listed below.

Build state: before the sweep, `nix develop -c lake build defuncEcho perfBench`
completed 129 jobs with exit 0, `rustc -O bench/echo-client.rs -o bench/echo-client`
built the compiled client, and `cargo build --release --manifest-path
bench/echo-tokio/Cargo.toml` built the Tokio peer (release profile, 2.84 s in the
external scratch build log); the worktree `.lake/` was retained and warmed across the
subsequent measurements (no build-directory removal occurred between profiles) and was
removed afterward; the prebuilt artifacts `bench/echo-client` and
`bench/echo-tokio/target/` stayed untracked during the measurements and were removed
afterward.
The shared host ran other jobs throughout; load averages (1/5/15-minute) were:

| measurement | load 1/5/15-minute |
| --- | --- |
| echo w1 (raw `session\|` before/after) | 7.95–15.99 / 9.85–11.58 / 11.39–11.92 |
| echo w2 | 14.72–20.20 / 11.58–12.94 / 11.92–12.35 |
| echo w4 | 20.20–27.64 / 12.94–15.97 / 12.35–13.41 |
| echo w8 | 20.14–26.55 / 15.75–16.00 / 13.40–13.51 |
| echo sweep (all four) | 7.95–27.64 / 9.85–16.00 / 11.39–13.51 |
| callgrind (main and repeat) | 11.71–21.00 / 13.91–16.24 / 13.15–14.01 |
| perf cpu-clock (all profiles) | 14.15–17.09 / 15.18–15.89 / 13.78–14.36 |
| CPU-time probe | 14.18–14.57 / 15.13–15.23 / 13.85–13.88 |

### 20.2 Exact commands and raw file index

Recorded commands, run from the repository worktree on `3bd6967` (the scratch runner and
raw scratch outputs live in external scratch outside the repository; the committed
`bench/results/c275-profile-harness-3bd6967.sh` is the parameterized copy of the runner
with the same `cg`, `perf` and `perfclient` arguments):

```bash
export LD_LIBRARY_PATH="$PWD/.lake/build/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"

# builds (performed before the measurements)
nix develop -c lake build defuncEcho perfBench
nix shell nixpkgs#rustc nixpkgs#cargo -c bash -c '
  rustc -O bench/echo-client.rs -o bench/echo-client
  cargo build --release --manifest-path bench/echo-tokio/Cargo.toml
'

# 64-connection paired echo sweep (one invocation per worker count; ROUNDS=9 -> 3 paired cycles per mode)
nix shell nixpkgs#nodejs_24 nixpkgs#python3 -c bash -c '
  export LD_LIBRARY_PATH="$PWD/.lake/build/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
  ROUNDS=9 CONNS=64 REQS=2000 PAYLOAD=1024 bash bench/run.sh --client compiled --lean-workers 1 --tokio-workers 1
  ROUNDS=9 CONNS=64 REQS=2000 PAYLOAD=1024 bash bench/run.sh --client compiled --lean-workers 2 --tokio-workers 2
  ROUNDS=9 CONNS=64 REQS=2000 PAYLOAD=1024 bash bench/run.sh --client compiled --lean-workers 4 --tokio-workers 4
  ROUNDS=9 CONNS=64 REQS=2000 PAYLOAD=1024 bash bench/run.sh --client compiled --lean-workers 8 --tokio-workers 8
'

# callgrind server profiles (main + repeat; 64 conns x 32 rounds x 1024 B = 2048 requests)
mkdir -p /tmp/c275-repro-cg
nix develop -c bash bench/results/c275-profile-harness-3bd6967.sh cg async-w1     19801 64 32 1 async .lake/build/bin/defuncEcho bench/echo-client /tmp/c275-repro-cg
nix develop -c bash bench/results/c275-profile-harness-3bd6967.sh cg async-w2     19802 64 32 2 async .lake/build/bin/defuncEcho bench/echo-client /tmp/c275-repro-cg
nix develop -c bash bench/results/c275-profile-harness-3bd6967.sh cg async-w4     19804 64 32 4 async .lake/build/bin/defuncEcho bench/echo-client /tmp/c275-repro-cg
nix develop -c bash bench/results/c275-profile-harness-3bd6967.sh cg async-w8     19808 64 32 8 async .lake/build/bin/defuncEcho bench/echo-client /tmp/c275-repro-cg
nix develop -c bash bench/results/c275-profile-harness-3bd6967.sh cg cps-w1       19811 64 32 1 cps   .lake/build/bin/defuncEcho bench/echo-client /tmp/c275-repro-cg
nix develop -c bash bench/results/c275-profile-harness-3bd6967.sh cg vm-w1        19812 64 32 1 vm    .lake/build/bin/defuncEcho bench/echo-client /tmp/c275-repro-cg
nix develop -c bash bench/results/c275-profile-harness-3bd6967.sh cg async-w1-rep 19821 64 32 1 async .lake/build/bin/defuncEcho bench/echo-client /tmp/c275-repro-cg
nix develop -c bash bench/results/c275-profile-harness-3bd6967.sh cg async-w2-rep 19822 64 32 2 async .lake/build/bin/defuncEcho bench/echo-client /tmp/c275-repro-cg
nix develop -c bash bench/results/c275-profile-harness-3bd6967.sh cg async-w4-rep 19824 64 32 4 async .lake/build/bin/defuncEcho bench/echo-client /tmp/c275-repro-cg
nix develop -c bash bench/results/c275-profile-harness-3bd6967.sh cg async-w8-rep 19828 64 32 8 async .lake/build/bin/defuncEcho bench/echo-client /tmp/c275-repro-cg

# perf cpu-clock server profiles (999 Hz, user-space self-time, no callgraph; full report per label)
PERF="$(nix shell nixpkgs#perf -c sh -c 'command -v perf')"
mkdir -p /tmp/c275-repro-perf
nix shell nixpkgs#python3 -c bash bench/results/c275-profile-harness-3bd6967.sh perf async-w1 19901 64 8000 1 async .lake/build/bin/defuncEcho bench/echo-client "$PERF" /tmp/c275-repro-perf
nix shell nixpkgs#python3 -c bash bench/results/c275-profile-harness-3bd6967.sh perf async-w2 19902 64 8000 2 async .lake/build/bin/defuncEcho bench/echo-client "$PERF" /tmp/c275-repro-perf
nix shell nixpkgs#python3 -c bash bench/results/c275-profile-harness-3bd6967.sh perf async-w4 19904 64 8000 4 async .lake/build/bin/defuncEcho bench/echo-client "$PERF" /tmp/c275-repro-perf
nix shell nixpkgs#python3 -c bash bench/results/c275-profile-harness-3bd6967.sh perf async-w8 19908 64 8000 8 async .lake/build/bin/defuncEcho bench/echo-client "$PERF" /tmp/c275-repro-perf
nix shell nixpkgs#python3 -c bash bench/results/c275-profile-harness-3bd6967.sh perf cps-w1   19911 64 4000 1 cps   .lake/build/bin/defuncEcho bench/echo-client "$PERF" /tmp/c275-repro-perf
nix shell nixpkgs#python3 -c bash bench/results/c275-profile-harness-3bd6967.sh perf cps-w8   19918 64 4000 8 cps   .lake/build/bin/defuncEcho bench/echo-client "$PERF" /tmp/c275-repro-perf
nix shell nixpkgs#python3 -c bash bench/results/c275-profile-harness-3bd6967.sh perf vm-w1    19912 64 8000 1 vm    .lake/build/bin/defuncEcho bench/echo-client "$PERF" /tmp/c275-repro-perf

# perf client and ceiling profiles (server arguments match the recorded runs)
nix shell nixpkgs#python3 -c bash bench/results/c275-profile-harness-3bd6967.sh perfclient client-async-w8 19941 64 8000 8 async .lake/build/bin/defuncEcho bench/echo-client "$PERF" /tmp/c275-repro-perf
nix shell nixpkgs#python3 -c bash bench/results/c275-profile-harness-3bd6967.sh perf       ceiling-server  19943 64 8000 0 server "bench/echo-client --serve" bench/echo-client "$PERF" /tmp/c275-repro-perf
nix shell nixpkgs#python3 -c bash bench/results/c275-profile-harness-3bd6967.sh perfclient client-ceiling   19944 64 8000 0 server "bench/echo-client --serve" bench/echo-client "$PERF" /tmp/c275-repro-perf

# CPU-time probe (64 conns x 2000 rounds per connection = 128000 requests x 1024 B)
nix shell nixpkgs#python3 -c bash -c '
  python3 bench/results/c275-cpu-probe.py async-w1 19921 64 2000 1024 1 async .lake/build/bin/defuncEcho bench/echo-client
  python3 bench/results/c275-cpu-probe.py async-w2 19922 64 2000 1024 2 async .lake/build/bin/defuncEcho bench/echo-client
  python3 bench/results/c275-cpu-probe.py async-w4 19924 64 2000 1024 4 async .lake/build/bin/defuncEcho bench/echo-client
  python3 bench/results/c275-cpu-probe.py async-w8 19928 64 2000 1024 8 async .lake/build/bin/defuncEcho bench/echo-client
  python3 bench/results/c275-cpu-probe.py cps-w1   19931 64 2000 1024 1 cps   .lake/build/bin/defuncEcho bench/echo-client
  python3 bench/results/c275-cpu-probe.py cps-w8   19938 64 2000 1024 8 cps   .lake/build/bin/defuncEcho bench/echo-client
  python3 bench/results/c275-cpu-probe.py vm-w1    19932 64 2000 1024 1 vm    .lake/build/bin/defuncEcho bench/echo-client
  python3 bench/results/c275-cpu-probe.py ceiling  19933 64 2000 1024 0 server bench/echo-client bench/echo-client
'
```

The recorded scratch runner used the same arguments as
`bench/results/c275-profile-harness-3bd6967.sh`; the shipped harness writes the same
`CG|`, `PERF|` and `PERFCLIENT|` records, writes the full perf report to
`<outdir>/<label>.report.txt`, checks every instrumentation, dump, data-file and
report step, and fails with `PROFILE-ERROR|label=...|stage=...` context on any
failure. Measured host versions were perf 7.3.9, valgrind 3.27.1, Node v24.22.3 and
Tokio 1.54.2; the displayed commands resolve tools through Nix rather than pinning a
store path. The callgrind annotation and bucket commands were:

Recorded scratch annotation commands (the raw `.cg.1` dumps are external scratch and not
shipped; the committed bucket parser regenerates the ten bucket files with
`UNACCOUNTED_IR=0` on every label):

```text
nix develop -c callgrind_annotate --inclusive=no --auto=no --threshold=100 <outdir>/<label>.cg.1 > <outdir>/<label>.self.txt
nix develop -c callgrind_annotate --inclusive=yes --tree=both --auto=no --threshold=100 <outdir>/<label>.cg.1 > <outdir>/<label>.tree.txt
nix shell nixpkgs#python3 -c python3 bench/results/c275-buckets.py cg <outdir>/<label>.self.txt <outdir>/<label>.tree.txt > <outdir>/<label>.buckets.txt
```

```bash
nix shell nixpkgs#python3 -c python3 bench/results/c275-buckets.py perf bench/results/profile-c275-async-w1.txt
```

The perf report command for each label is `perf report --stdio --no-children
--percent-limit 0 --sort symbol -i <outdir>/<label>.data >
<outdir>/<label>.report.txt`; the shipped profile files contain that full symbol
report, and no separate 0.05% summary is used. The committed `c275-buckets.py perf`
reproduces the shipped profile bucket rows, and its `cg` mode regenerated all ten
bucket files from the raw `self`/`tree` annotations with `UNACCOUNTED_IR=0` on every
label.

Raw file index (all under `bench/results/`; links are relative to this document):

| file | contents |
| --- | --- |
| [`echo-c275-3bd6967-w1.txt`](../bench/results/echo-c275-3bd6967-w1.txt) | 75 lines: 1 `order\|`, 36 `session\|`, 27 `pair\|`, 11 `summary\|`; commit `3bd6967`; 64 conns × 2000 rounds × 1024 B; workers 1; 3 paired cycles per mode; no blank or error lines; stderr empty, rc=0 |
| [`echo-c275-3bd6967-w2.txt`](../bench/results/echo-c275-3bd6967-w2.txt) | same at workers 2 (75 lines; commit `3bd6967`; stderr empty, rc=0) |
| [`echo-c275-3bd6967-w4.txt`](../bench/results/echo-c275-3bd6967-w4.txt) | same at workers 4 (75 lines; commit `3bd6967`; stderr empty, rc=0) |
| [`echo-c275-3bd6967-w8.txt`](../bench/results/echo-c275-3bd6967-w8.txt) | same at workers 8 (75 lines; commit `3bd6967`; stderr empty, rc=0) |
| [`cpu-c275-3bd6967.txt`](../bench/results/cpu-c275-3bd6967.txt) | 29 lines: measured commit/full/short, date, host shape, exact probe commands and 64-connection × 2000-round × 1024 B note, followed by the eight raw `CPU\|` rows exactly as captured (async w1/w2/w4/w8, cps w1/w8, vm w1, ceiling) |
| [`callgrind-c275-3bd6967.txt`](../bench/results/callgrind-c275-3bd6967.txt) | 3761 lines: metadata, commands, load snapshots, bucket classification rules, run records, main+repeat totals, full per-bucket tables with `UNACCOUNTED_IR=0` completeness, top self/by-bucket symbols and caller extracts for async w1/w2/w4/w8, cps-w1, vm-w1 (2048 requests each) |
| [`profile-c275-async-w1.txt`](../bench/results/profile-c275-async-w1.txt), [`-w2`](../bench/results/profile-c275-async-w2.txt), [`-w4`](../bench/results/profile-c275-async-w4.txt), [`-w8`](../bench/results/profile-c275-async-w8.txt) | server `perf record -e cpu-clock -F 999` summaries for `defuncEcho async --workers 1/2/4/8`, 64×8000×1024 (512000 requests), full symbol report |
| [`profile-c275-cps-w1.txt`](../bench/results/profile-c275-cps-w1.txt), [`profile-c275-cps-w8.txt`](../bench/results/profile-c275-cps-w8.txt) | server profiles for `defuncEcho cps --workers 1/8`, 64×4000×1024 (256000 requests), full symbol report |
| [`profile-c275-vm-w1.txt`](../bench/results/profile-c275-vm-w1.txt) | server profile for `defuncEcho vm --workers 1`, 64×8000×1024 (512000 requests), full symbol report |
| [`profile-c275-client-async-w8.txt`](../bench/results/profile-c275-client-async-w8.txt) | compiled `bench/echo-client` profiled against async workers 8, 64×8000×1024, full symbol report |
| [`profile-c275-client-ceiling.txt`](../bench/results/profile-c275-client-ceiling.txt), [`profile-c275-ceiling-server.txt`](../bench/results/profile-c275-ceiling-server.txt) | compiled client and Rust ceiling peer (`bench/echo-client --serve`) profiles, 64×8000×1024, full symbol report |
| [`campaign-c275-3bd6967.md`](../bench/results/campaign-c275-3bd6967.md) | campaign metadata sidecar: provenance, load ranges, setup notes, commands, coverage/file index, observed results summary, decision note, limits |
| [`c275-profile-harness-3bd6967.sh`](../bench/results/c275-profile-harness-3bd6967.sh) | parameterized `cg`/`perf`/`perfclient` measurement harness |
| [`c275-cpu-probe.py`](../bench/results/c275-cpu-probe.py) | parameterized server/client CPU-time probe |
| [`c275-buckets.py`](../bench/results/c275-buckets.py) | combined callgrind (`cg`) and perf (`perf`) bucket classifier |

External scratch outside the repository (not committed) holds the raw callgrind dumps
and annotations, perf data files, the echo metadata/stderr captures and the scratch
harness/helper scripts (the CPU probe raw stream is committed as
[`cpu-c275-3bd6967.txt`](../bench/results/cpu-c275-3bd6967.txt)):

```text
/tmp/c275/cg-final/<label>.{cg.1,self.txt,tree.txt,buckets.txt,run.txt,server.log}
/tmp/c275/perf-final/<label>.{data,report.txt,full.txt,run.txt,buckets.txt,server.log,client.log}
/tmp/c275-repro-cg/<label>.{cg,cg.1,self.txt,tree.txt,buckets.txt,run.txt,server.log}
/tmp/c275-repro-perf/<label>.{data,report.txt,server.log} (full symbol report in report.txt)
/tmp/c275-echo-w{1,2,4,8}.{meta,err}
external scratch helper scripts (not committed; committed copies in bench/results/)
```

### 20.3 Paired 64-connection echo saturation

Each echo invocation ran 64 connections × 2000 rounds per connection (`rounds=128000`
per session) × 1024 bytes with the compiled Rust client on loopback `127.0.0.1`, in
the A/B/C/D order LeanIn (`async`/`cps`/`vm`) / Node / Tokio / ceiling. `ROUNDS=9`
produced 3 paired cycles per mode (`pairs=3`). LeanIn ran `leanWorkers=N` with
`leanCarriers=N`; Node ran single-threaded (`nodeWorkers=1`); Tokio ran
`multi_thread` with `tokioWorkers=N`; the ceiling arm ran the compiled Rust echo
client as the server (`bench/echo-client --serve`) driven by the same compiled
client. Table 20.3a gives medians of the 3 paired cycles with the LeanIn 3-cycle
range; Table 20.3b gives the same-cycle `pair|` ratio ranges (peer rps ÷ LeanIn rps
from the same invocation; above 1 means the peer is faster). No cross-run ratio is
used.

**Table 20.3a — paired echo medians (rps; LeanIn median with 3-cycle min–max range).**

| workers | mode | pairs | LeanIn median (range) | Node median | Tokio median | ceiling median |
| ---: | --- | ---: | ---: | ---: | ---: | ---: |
| 1 | async | 3 | 122419.7 (121753.1–135452.5) | 114265.4 | 164403.1 | 1261601.7 |
| 1 | cps | 3 | 57612.6 (56576.6–58182.2) | 109648.0 | 170046.3 | 1244660.0 |
| 1 | vm | 3 | 135636.4 (115904.4–140822.1) | 111856.5 | 145007.6 | 1122220.6 |
| 2 | async | 3 | 76571.8 (76130.5–79858.2) | 114734.1 | 272550.2 | 1287070.1 |
| 2 | cps | 3 | 34055.7 (32733.9–34539.8) | 112253.9 | 277032.3 | 1317424.9 |
| 2 | vm | 3 | 73974.6 (67514.3–83170.1) | 112247.8 | 252328.3 | 1140490.4 |
| 4 | async | 3 | 52325.8 (49642.9–57672.2) | 99073.1 | 333224.0 | 888046.7 |
| 4 | cps | 3 | 26290.5 (24316.0–26575.3) | 100686.1 | 423534.1 | 1119941.9 |
| 4 | vm | 3 | 57735.1 (53226.3–70101.7) | 87857.4 | 321991.8 | 1015442.8 |
| 8 | async | 3 | 50315.3 (48997.2–53056.1) | 114096.5 | 574110.7 | 1326574.6 |
| 8 | cps | 3 | 23772.1 (22995.3–25322.2) | 120478.9 | 576130.8 | 1408929.0 |
| 8 | vm | 3 | 50369.0 (48064.1–55484.6) | 117989.9 | 586251.8 | 1407984.7 |

**Table 20.3b — same-cycle `pair|` ratio ranges (peer/LeanIn rps; never a cross-run ratio).**

| workers | mode | Node/LeanIn | Tokio/LeanIn | ceiling/LeanIn | ceiling control reading |
| ---: | --- | ---: | ---: | ---: | --- |
| 1 | async | 0.874–0.935 | 1.316–1.343 | 9.597–10.362 | ceiling 9.6–10.4× LeanIn; not client/ceiling-limited |
| 1 | cps | 1.203–2.092 | 2.226–3.006 | 20.385–22.765 | ceiling 20.4–22.8× LeanIn; not client/ceiling-limited |
| 1 | vm | 0.747–0.965 | 1.048–1.251 | 7.969–9.411 | ceiling 8.0–9.4× LeanIn; not client/ceiling-limited |
| 2 | async | 1.437–1.591 | 3.109–3.568 | 14.702–18.937 | ceiling 14.7–18.9× LeanIn |
| 2 | cps | 3.296–3.373 | 8.021–8.660 | 34.946–38.684 | ceiling 34.9–38.7× LeanIn |
| 2 | vm | 0.699–1.617 | 2.655–3.589 | 9.236–16.151 | ceiling 9.2–16.2× LeanIn |
| 4 | async | 1.506–1.996 | 3.554–7.087 | 13.258–19.370 | ceiling 13.3–19.4× LeanIn |
| 4 | cps | 3.830–4.293 | 15.937–16.678 | 39.372–50.346 | ceiling 39.4–50.3× LeanIn |
| 4 | vm | 1.522–1.632 | 4.343–6.394 | 15.610–17.588 | ceiling 15.6–17.6× LeanIn |
| 8 | async | 2.172–2.319 | 7.055–11.410 | 22.835–26.620 | ceiling 22.8–26.6× LeanIn |
| 8 | cps | 4.727–5.068 | 23.936–24.236 | 56.801–59.268 | ceiling 56.8–59.3× LeanIn |
| 8 | vm | 2.127–2.420 | 10.799–12.197 | 27.304–28.268 | ceiling 27.3–28.3× LeanIn |

Across the sweep, LeanIn `async` median rps is 122.4k at 1 carrier and 50.3k at 8
carriers; the same-cycle ceiling control is 0.89–1.41M rps and its ratio to LeanIn
rises from 9.60–10.36 at w1 to 22.84–26.62 at w8. Node stays roughly 99–120k rps
across the sweep; Tokio `multi_thread` moves from 164.4k rps at w1 to 574.1k at w8.
Those numbers are medians of separate worker-count invocations on the shared host and
same-cycle pair ratios; they are not a speedup claim, and the ceiling row is recorded
beside every LeanIn row so no LeanIn-vs-Node ratio is read as server capacity without
the ceiling control. Limits for this table: shared host load 8–27 with other jobs
active, loopback colocation, Node single-threaded vs LeanIn/Tokio N workers, and the
ceiling arm is the Rust echo instrument rather than LeanIn.

### 20.4 Server capacity vs client/ceiling separation

**Table 20.4a — process CPU-time probe (64 conns × 2000 rounds per connection =
128000 requests × 1024 B; raw stream [`cpu-c275-3bd6967.txt`](../bench/results/cpu-c275-3bd6967.txt);
server CPU from `/proc/<pid>/task/*/stat`, client CPU from `RUSAGE_CHILDREN` delta;
µs/request divides CPU seconds by 128000).**

| label | mode | workers | wall s | server CPU s | client CPU s | server µs/req | client µs/req | rps | load before → after (1/5/15) |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | --- |
| async-w1 | async | 1 | 1.066 | 0.680 | 0.864 | 5.31 | 6.75 | 120185.0 | 14.57 15.23 13.88 → 14.57 15.23 13.88 |
| async-w2 | async | 2 | 1.648 | 1.820 | 0.850 | 14.22 | 6.64 | 77739.0 | 14.57 15.23 13.88 → 14.28 15.16 13.86 |
| async-w4 | async | 4 | 1.868 | 3.020 | 0.830 | 23.59 | 6.48 | 68560.5 | 14.28 15.16 13.86 → 14.28 15.16 13.86 |
| async-w8 | async | 8 | 2.428 | 5.670 | 0.855 | 44.30 | 6.68 | 52737.0 | 14.28 15.16 13.86 → 14.18 15.13 13.85 |
| cps-w1 | cps | 1 | 2.321 | 1.910 | 0.904 | 14.92 | 7.06 | 55175.9 | 14.18 15.13 13.85 → 14.18 15.13 13.85 |
| cps-w8 | cps | 8 | 5.777 | 14.080 | 1.001 | 110.00 | 7.82 | 22160.4 | 14.18 15.13 13.85 → 14.43 15.15 13.88 |
| vm-w1 | vm | 1 | 1.951 | 1.050 | 1.097 | 8.20 | 8.57 | 65744.7 | 14.43 15.15 13.88 → 14.43 15.15 13.88 |
| ceiling | server (Rust echo) | 0 | 0.186 | 0.000 (not sampled) | 0.745 | — | 5.82 | 694526.3 | 14.43 15.15 13.88 → 14.43 15.15 13.88 |

Async server CPU per request grows from 5.31 µs at w1 to 44.30 µs at w8 (server CPU
0.680 s → 5.670 s) while client CPU stays 0.830–0.864 s across all four async worker
counts. The ceiling row runs at 0.186 s wall (0.745 s client CPU across 64 client
threads) with `rps=694526.3`; its per-connection Rust threads exit before the
`/proc` sampling point, so `server_cpu_s=0.000` is not a measured server cost and is
carried as a limit. The ceiling control in the paired echo (0.89–1.41M rps;
ceiling/LeanIn 9.60–10.36 at w1, 14.70–18.94 at w2, 13.26–19.37 at w4 and 22.84–26.62
at w8 for async) sits far above LeanIn at every shape, and the `client-async-w8` and
`client-ceiling` perf profiles are syscall-bound (locks/syscalls 86.13% and 89.77%,
`__syscall_cancel_arch_end` 73.21% and 82.48%) with flat client CPU. The 64-connection
multi-worker degradation is therefore separated to the LeanIn server side at these
shapes, not the client or ceiling side; the ceiling arm is the Rust echo instrument
and its server profile (`ceiling-server`: `__syscall_cancel_arch_end` 87.50%,
locks/syscalls 94.32%) is a control, not a target measurement.

### 20.5 Callgrind deterministic bucket and symbol counts

Method: server-only `valgrind --tool=callgrind --instr-atstart=no --dump-instr=yes
--callgrind-out-file=<label>.cg .lake/build/bin/defuncEcho <port> <mode> --workers <n>`
with instrumentation enabled only for the client phase (`callgrind_control -i on`
before `bench/echo-client 127.0.0.1 <port> 64 32 1024`, 2048 requests, `-i off` and
`--dump` after). Shapes: async workers 1, 2, 4, 8 main and repeat; cps workers 1; vm
workers 1. Full per-label outputs (self Ir, share, calls, top symbols, top by bucket
and caller extracts) are in [`callgrind-c275-3bd6967.txt`](../bench/results/callgrind-c275-3bd6967.txt).
The parser captures full symbol names including spaces (for example
`lean::lean_del_core_other(...)`, `_mi_malloc_generic(...)`, `operator new(...)`) and
strips the file prefix once in both self and tree rows; every label prints
`SELF_IR`, `UNACCOUNTED_IR` and `COMPLETENESS`, and all ten main/repeat labels have
`UNACCOUNTED_IR=0` (`COMPLETENESS=ok`) with self sum equal to `TOTAL_IR`. Bucket
rules are: **heap/refcount/GC** (`lean_dec_ref*`, `lean_mark*`, `lean_alloc*`,
`lean_free*`, `lean_st_ref*`, `mi_*`, `_mi_*`, `lean::lean_del_core*`, malloc/free
family and space-containing allocator/refcount symbols);
**locks/syscalls** (`pthread_mutex*`, `pthread_cond*`, `lll_lock*`, `futex*`, libc
syscall/read/write/epoll names, `__syscall_cancel_arch*`, names containing `mutex` or
`np_atomic_`); **scheduler/executor** (LeanIn `Sched`/`Task`/`Async`,
`Runtime.Driver`/`Runtime.Basic`, `OwnerCell`, `Wake`/`wake`); **loop/libuv/FFI**
(`uv_*`, `uv__*`, `np_uv_*`, `np_ctx_*`, `LeanIn_Runtime_Io`/`Net`, `netuv`, `np_*`,
`ctx_*`, `apply_submits`, `push_submit`, `drain_events`, `ensure_loop`,
`peer_snapshot`, `run_once`); **other** is the residual (`lean_apply*`, memory
intrinsics, `operator new(...)`, `lean::fix_args(...)`, application symbols).

**Table 20.5a — main and repeat totals (2048 requests per label).**

| label | workers | mode | total Ir main | Ir/request main | repeat total Ir | repeat Ir/request |
| --- | ---: | --- | ---: | ---: | ---: | ---: |
| async-w1 | 1 | async | 21910508 | 10698.5 | 21889587 | 10688.3 |
| async-w2 | 2 | async | 54281242 | 26504.5 | 55375309 | 27038.7 |
| async-w4 | 4 | async | 58894569 | 28757.1 | 58905905 | 28762.6 |
| async-w8 | 8 | async | 69350330 | 33862.5 | 69213298 | 33795.6 |
| cps-w1 | 1 | cps | 212380177 | 103701.3 | — | — |
| vm-w1 | 1 | vm | 23738156 | 11590.9 | — | — |

**Table 20.5b — main bucket self Ir (share of total, caller-arc calls).**

| shape | heap/refcount/GC | locks/syscalls | scheduler/executor | loop/libuv/FFI | other |
| --- | ---: | ---: | ---: | ---: | ---: |
| async-w1 | 6,887,421 (31.43%, 367,761) | 1,945,170 (8.88%, 118,431) | 309,712 (1.41%, 6,150) | 9,060,069 (41.35%, 149,679) | 3,708,136 (16.92%, 108,998) |
| async-w2 | 22,797,676 (42.00%, 955,445) | 6,169,131 (11.37%, 364,316) | 5,780,964 (10.65%, 96,760) | 12,864,931 (23.70%, 247,180) | 6,668,540 (12.29%, 178,791) |
| async-w4 | 23,019,385 (39.09%, 966,511) | 7,550,426 (12.82%, 453,022) | 5,934,347 (10.08%, 98,778) | 15,575,514 (26.45%, 315,603) | 6,814,897 (11.57%, 198,356) |
| async-w8 | 23,745,678 (34.24%, 1,006,399) | 10,558,744 (15.23%, 641,860) | 6,420,167 (9.26%, 105,717) | 21,489,725 (30.99%, 459,279) | 7,136,016 (10.29%, 238,332) |
| cps-w1 | 113,797,484 (53.58%, 3,662,262) | 11,186,839 (5.27%, 666,054) | 34,686,762 (16.33%, 569,551) | 21,406,008 (10.08%, 356,342) | 31,303,084 (14.74%, 588,016) |
| vm-w1 | 7,405,378 (31.20%, 409,324) | 1,945,130 (8.19%, 118,428) | 309,712 (1.30%, 6,150) | 9,070,344 (38.21%, 151,659) | 5,007,592 (21.10%, 142,680) |

**Table 20.5c — repeat bucket shares for async w1/w2/w4/w8.**

| shape | repeat total Ir | Ir/req | heap/refcount/GC | locks/syscalls | scheduler/executor | loop/libuv/FFI | other |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| async-w1-rep | 21889587 | 10688.3 | 31.43% (6,879,701) | 8.87% (1,942,581) | 1.41% (308,224) | 41.35% (9,052,265) | 16.93% (3,706,816) |
| async-w2-rep | 55375309 | 27038.7 | 42.21% (23,374,056) | 11.27% (6,240,141) | 10.81% (5,986,993) | 23.55% (13,039,745) | 12.16% (6,734,374) |
| async-w4-rep | 58905905 | 28762.6 | 39.07% (23,013,180) | 12.81% (7,548,764) | 10.13% (5,965,944) | 26.42% (15,564,299) | 11.57% (6,813,718) |
| async-w8-rep | 69213298 | 33795.6 | 34.26% (23,711,469) | 15.24% (10,548,200) | 9.24% (6,395,480) | 30.96% (21,427,904) | 10.30% (7,130,245) |

Async per-request instructions rise from 10,698.5 at w1 to 33,862.5 at w8 (repeat
10,688.3 to 33,795.6), with scheduler/executor share 1.41% → 9.26%, locks/syscalls
8.88% → 15.23%, heap/refcount/GC 31.43% → 34.24% and loop/libuv/FFI 41.35% → 30.99%
(absolute self Ir 9.06M → 21.49M, repeat 9.05M → 21.43M). cps-w1 is dominated by
heap/refcount/GC (53.58%) and scheduler/executor (16.33%); vm-w1 stays close to
async-w1 (11,590.9 Ir/req, heap 31.20%, locks 8.19%, loop 38.21%).
The space-containing heap/refcount/GC symbols now captured are led by
`lean::lean_del_core_other(lean_object*, unsigned char, lean_object*)` (802,175 self
Ir / 3.66% / 14,243 calls at async-w1; 1,813,445 / 3.34% / 30,743 at w2; 1,820,814 /
3.09% / 30,895 at w4; 1,853,923 / 2.67% / 31,585 at w8; 4,431,680 / 2.09% / 87,341 at
cps-w1; 714,495 / 3.01% / 12,259 at vm-w1) and
`_mi_malloc_generic(mi_theap_s*, unsigned long, unsigned long, mi_page_s**)`
(190,689 / 0.87% at async-w1 rising to 417,126 / 0.60% at w8), while
`lean::fix_args(...)` adds 443,072–449,152 self Ir in `other`. These rows account for
the difference from a parser that drops symbols containing spaces; the self sum now
equals `TOTAL_IR` on every label (`UNACCOUNTED_IR=0`).

**Table 20.5d — key symbol self Ir (calls), main runs.**

| symbol | async-w1 | async-w2 | async-w4 | async-w8 | cps-w1 | vm-w1 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| `lean_dec_ref_cold` | 754,860 (34,549) | 5,382,632 (251,150) | 5,417,142 (254,432) | 5,569,432 (266,150) | 35,551,473 (1,287,056) | 727,724 (34,613) |
| `lean_mark_mt` | 265,783 (903) | 5,296,412 (9,563) | 5,309,550 (9,628) | 5,409,975 (10,100) | 36,040,745 (58,260) | 265,783 (903) |
| `mi_free` | 1,676,886 (83,637) | 3,906,513 (195,325) | 3,931,271 (196,590) | 4,032,668 (201,930) | 14,897,164 (744,828) | 1,897,686 (94,261) |
| `lean_alloc_small_object_core` | 948,629 (55,741) | 2,396,360 (140,460) | 2,416,991 (141,455) | 2,489,824 (145,900) | 10,326,117 (606,293) | 1,056,681 (62,077) |
| `lean::lean_del_core_other(lean_object*, unsigned char, lean_object*)` | 802,175 (14,243) | 1,813,445 (30,743) | 1,820,814 (30,895) | 1,853,923 (31,585) | 4,431,680 (87,341) | 714,495 (12,259) |
| `_mi_malloc_generic(mi_theap_s*, unsigned long, unsigned long, mi_page_s**)` | 190,689 (2,882) | 361,346 (5,403) | 432,662 (6,435) | 417,126 (6,209) | 661,545 (9,754) | 204,795 (3,086) |
| `pthread_mutex_lock@@GLIBC_2.2.5` | 650,825 (18,595) | 1,827,433 (52,211) | 2,422,321 (69,203) | 3,678,358 (105,086) | 2,808,750 (80,250) | 650,825 (18,595) |
| `__pthread_mutex_unlock_usercnt` | 446,280 (18,595) | 1,256,508 (52,341) | 1,672,062 (69,610) | 2,548,520 (106,052) | 1,926,000 (80,250) | 446,280 (18,595) |
| `uv_mutex_lock` / `uv_mutex_unlock` (each) | 121,009 (17,287) | 240,254 (34,322) | 358,743 (51,249) | 606,186 (86,598) | 121,933 (17,419) | 121,009 (17,287) |
| `np_ctx_raw_take_t` | 457,600 (4,160) | 478,400 (4,160) | 478,400 (4,160) | 478,400 (4,160) | — | 457,600 (4,160) |
| `np_ctx_raw_register_t` | 416,000 (4,160) | 445,120 (4,160) | 445,120 (4,160) | 445,120 (4,160) | — | 416,000 (4,160) |
| `ctx_acquire.part.0.constprop.0` | — | 1,115,802 (23,319) | 2,166,715 (31,792) | 4,615,433 (49,358) | — | — |
| `ctx_owner_check` | — | 387,924 (6,483) | 1,032,300 (14,961) | 2,377,320 (32,658) | — | — |
| `ctx_release.part.0` | — | 398,718 (23,454) | 542,742 (31,926) | 841,347 (49,491) | — | — |
| `np_uv_ctx_wheel_wake` | — | 722,304 (12,672) | 1,296,768 (21,120) | 2,486,457 (38,646) | — | — |
| `lean_st_ref_get` | 111,088 (6,939) | 373,322 (23,080) | 382,687 (23,830) | 412,069 (26,004) | 1,292,619 (81,216) | 111,088 (6,939) |
| `lean_st_ref_swap` | 12,096 (576) | 190,264 (9,064) | 192,534 (9,182) | 204,714 (9,802) | 946,407 (45,067) | 12,096 (576) |
| `popInject` lam | 13,248 (64) | 887,616 (4,288) | 889,674 (4,302) | 891,291 (4,313) | — | 13,248 (64) |
| `tryPushInjectRaw` lam | 11,648 (64) | 788,532 (4,288) | 788,992 (4,288) | 788,992 (4,288) | — | 11,648 (64) |
| `stealInto` | — | 267,000 (4,450) | 269,940 (4,499) | 282,480 (4,708) | — | — |
| `carrierShift` repeat loop | — | 833,714 (0*) | 841,865 (0*) | 884,839 (0*) | — | — |
| `LeanIn_Sched_Executor.removeStopHook` | — | — | — | — | 8,288,828 (42,215) | — |

\* The `carrierShift` repeat-loop symbol has nonzero self Ir and `calls=0` in the
extracted caller-arc table because its loop body has no distinct incoming caller arc
in the annotation; its self Ir is included in the scheduler/executor bucket. In the
caller-arc table below, `—` means the arc is absent from that shape's recorded top-15
caller extract (the full caller lists, including arcs beyond the top 15, are in
[`callgrind-c275-3bd6967.txt`](../bench/results/callgrind-c275-3bd6967.txt)).

**Caller arcs and allocation-site attribution (main runs).** The multi-carrier shapes
add per-item executor and Deque allocation/free work that is absent or tiny at one
carrier:

| target <- caller arc | async-w1 | async-w2 | async-w4 | async-w8 | cps-w1 |
| --- | ---: | ---: | ---: | ---: | ---: |
| `lean_dec_ref_cold` <- `popInject` (w1 redArg; w2+ lam) | 469 | 17,152 | 17,180 | 17,202 | — |
| `lean_dec_ref_cold` <- `tryPushInjectRaw` lam boxed | — | 17,152 | 17,152 | 17,152 | — |
| `lean_dec_ref_cold` <- `tryPushInjectRaw` lam | — | 12,864 | 12,864 | 12,864 | — |
| `lean_dec_ref_cold` <- `Conn_deliverOn` | 4,160 | 12,480 | 12,480 | 12,480 | — |
| `lean_dec_ref_cold` <- `Conn_specImpl` lam boxed | — | 10,560 | 10,560 | 10,560 | — |
| `lean_dec_ref_cold` <- `stealInto` | — | 8,900 | 8,998 | 9,416 | — |
| `lean_alloc_small_object_core` <- `recvRawTicket` | — | 14,784 | 14,784 | 14,784 | — |
| `lean_alloc_small_object_core` <- `freshTicket` | 12,672 | 12,672 | 12,672 | 12,672 | 12,864 |
| `lean_alloc_small_object_core` <- `Deque.pop` | — | 12,663 | 12,651 | 12,569 | — |
| `lean_alloc_small_object_core` <- `attemptPinned` | 398 | 8,900 | 8,998 | 9,479 | 13,202 |
| `lean_alloc_small_object_core` <- `popInject` lam | — | 8,576 | 8,590 | 8,601 | — |
| `lean_alloc_small_object_core` <- `Deque.push` | — | 8,576 | 8,576 | 8,576 | — |
| `lean_alloc_small_object_core` <- `np_route_cell_acquire` | 4,288 | 8,448 | 8,448 | 8,448 | 8,576 |
| `lean_alloc_object` <- `recvRawTicket` | 2,112 | 10,560 | 10,560 | 10,560 | — |
| `lean_alloc_object` <- `stealInto` | — | 4,450 | 4,499 | 4,708 | — |
| `lean_alloc_object` <- `popInject` | — | 4,288 | 4,302 | 4,313 | — |
| `lean_alloc_object` <- `tryPushInjectRaw` | — | 4,288 | 4,288 | 4,288 | — |
| `lean_alloc_object` <- `Task.Item_ofAction` | — | 4,160 | 4,160 | 4,160 | — |
| `lean_mark_mt` <- `lean_st_ref_swap` | 576 | 9,044 | 9,110 | 9,520 | 45,067 |
| `mi_free` <- `lean::lean_del_core_other(...)` | 14,243 | 30,743 | 30,895 | 31,585 | 87,341 |
| `pthread_mutex_lock` <- `uv_mutex_lock` | 17,287 | 34,322 | 51,249 | 86,598 | 17,419 |
| `pthread_mutex_lock` <- `std::__1::mutex::lock()` | 1,308 | 17,889 | 17,954 | 18,488 | 62,831 |
| `np_ctx_raw_take_t` <- `readDone` / `rawResume` | 2,112 / 2,048 | 2,112 / 2,048 | 2,112 / 2,048 | 2,112 / 2,048 | — |
| `np_ctx_raw_register_t` <- `tryRegisterRawCtx` | 4,160 | 4,160 | 4,160 | 4,160 | — |
| `read` <- `pthread_mutex_unlock` | 18,595 | 52,211 | 69,203 | 105,086 | 80,250 |
| `read` <- `ctx_owner_check` | — | 8,600 | 25,558 | 60,954 | — |
| `write` <- `uv__stream_io` / `uv__write` (w1, cps); `uv_try_write2` (w2–w8) | 4,096 / 4,096 | 4,096 | 4,096 | 4,096 | 4,224 / 4,096 |

The raw take/register chain is constant at 4,160 calls each from w1 through w8. At
w8 the new executor/context costs (`ctx_acquire` 4,615,433 self Ir / 49,358 calls,
`ctx_owner_check` 2,377,320 / 32,658, `ctx_release` 841,347 / 49,491,
`np_uv_ctx_wheel_wake` 2,486,457 / 38,646, `popInject` lam 891,291 / 4,313,
`tryPushInjectRaw` lam 788,992 / 4,288, `stealInto` 282,480 / 4,708) and the
`popInject`/`tryPushInjectRaw`/`stealInto`/`Deque` allocation and `lean_dec_ref_cold`
caller arcs appear; `mi_free` receives 14,243 caller arcs from
`lean::lean_del_core_other(...)` at w1, 30,743 at w2, 30,895 at w4, 31,585 at w8 and
87,341 at cps-w1, and `lean_mark_mt` is called from `lean_st_ref_swap` 9,520 times at
w8 (576 at w1). cps-w1's `removeStopHook` has 173,084 `lean_dec_ref_cold` caller arcs and
46,439 `lean_alloc_small_object_core` caller arcs, and `l_List_reverseAux___redArg`
has 184,107 `lean_dec_ref_cold` and 184,107 `lean_alloc_small_object_core` caller
arcs; its main stop/cancel symbols total about 6.6% of self Ir (removeStopHook alone
3.90%). Async stop/cancel symbols are each below 0.1% of total self Ir (combined
0.13–0.32% across w1–w8).

### 20.6 Perf cpu-clock profiles

Software `cpu-clock` at 999 Hz with `perf_event_paranoid=2`, user-space self-time
symbols only, no callgraph and no kernel stacks (`perf record -e cpu-clock -F 999`;
perf 7.3.9). Server profiles use 64 connections × 8000 rounds per connection
(512000 requests) × 1024 bytes for async w1/w2/w4/w8 and vm w1; cps w1/w8 use 64 ×
4000 rounds per connection (256000 requests). Client and ceiling profiles use 64 ×
8000 rounds per connection. Each profile file carries the measured commit, exact
command, load before/after, client record, event/sample header and the full symbol
report (`perf report --stdio --no-children --percent-limit 0 --sort symbol`).
`perf-record-rc=130` on server profiles is the SIGINT stop after the client completed
(`client-rc=0`). The table below gives the bucket shares of the listed symbol rows
(each profile's `buckets` extract; the listed total is 99.66–100.14% of the sampled
event count).

**Table 20.6a — profile summary and bucket shares (self-time %).**

| target (file) | samples | client rps | heap/refcount/GC | locks/syscalls | scheduler/executor | loop/libuv/FFI | other | load before → after (1/5/15) |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | --- |
| async w1 ([`profile-c275-async-w1.txt`](../bench/results/profile-c275-async-w1.txt)) | 757 | 124940.5 | 25.77% | 31.16% | 1.04% | 30.38% | 11.59% | 16.03 15.59 13.85 → 15.54 15.50 13.83 |
| async w2 ([`-w2`](../bench/results/profile-c275-async-w2.txt)) | 4828 | 78314.5 | 39.48% | 22.64% | 8.93% | 17.77% | 11.01% | 15.54 15.50 13.83 → 15.26 15.44 13.82 |
| async w4 ([`-w4`](../bench/results/profile-c275-async-w4.txt)) | 8803 | 65074.3 | 34.36% | 25.91% | 13.23% | 18.06% | 8.38% | 15.16 15.42 13.82 → 14.98 15.38 13.82 |
| async w8 ([`-w8`](../bench/results/profile-c275-async-w8.txt)) | 15747 | 51737.2 | 31.27% | 27.77% | 16.27% | 17.31% | 7.47% | 14.98 15.38 13.82 → 14.17 15.18 13.78 |
| cps w1 ([`profile-c275-cps-w1.txt`](../bench/results/profile-c275-cps-w1.txt)) | 2905 | 52996.8 | 49.56% | 11.77% | 13.66% | 10.69% | 13.98% | 14.17 15.18 13.78 → 14.80 15.29 13.82 |
| cps w8 ([`profile-c275-cps-w8.txt`](../bench/results/profile-c275-cps-w8.txt)) | 23597 | 20804.8 | 40.87% | 12.03% | 17.14% | 11.68% | 18.12% | 14.80 15.29 13.82 → 15.35 15.41 13.88 |
| vm w1 ([`profile-c275-vm-w1.txt`](../bench/results/profile-c275-vm-w1.txt)) | 848 | 123831.0 | 24.07% | 33.04% | 0.24% | 29.51% | 13.28% | 15.35 15.41 13.88 → 15.32 15.40 13.89 |
| client async-w8 ([`profile-c275-client-async-w8.txt`](../bench/results/profile-c275-client-async-w8.txt)) | 418 | 48203.4 | 0.00% | 86.13% | 0.00% | 0.00% | 13.87% | 17.09 15.71 14.07 → 17.04 15.77 14.12 |
| client-ceiling ([`profile-c275-client-ceiling.txt`](../bench/results/profile-c275-client-ceiling.txt)) | 645 | 1323384.5 | 0.00% | 89.77% | 0.00% | 0.00% | 10.26% | 14.15 15.54 14.28 → 14.15 15.54 14.28 |
| ceiling-server ([`profile-c275-ceiling-server.txt`](../bench/results/profile-c275-ceiling-server.txt)) | 616 | 1415587.1 | 0.00% | 94.32% | 0.00% | 0.00% | 5.69% | 15.46 15.89 14.36 → 15.46 15.89 14.36 |

**Table 20.6b — top self-time symbols per profile (as printed in the profile files).**

| profile | top self-time symbols |
| --- | --- |
| async w1 | `__syscall_cancel_arch_end` 23.12%; `mi_free` 3.83%; `apply_submits` 3.70%; `__memmove_avx512_unaligned_erms` 3.57%; `lean_alloc_small_object_core` 3.43%; `mi_malloc` 3.17%; `lean_free_object` 2.91%; `np_uv_ctx_writev_t` 2.91%; `pthread_mutex_lock` 2.51% |
| async w2 | `lean_dec_ref_cold` 7.39%; `pthread_mutex_lock` 5.34%; `mi_free` 5.03%; `lean_st_ref_get` 4.54%; `__syscall_cancel_arch_end` 4.41%; `mi_free_block_mt` 4.33%; `mi_page_thread_collect_to_local` 3.89%; `ctx_release.part.0` 3.58%; `lean_mark_mt` 3.48% |
| async w4 | `lean_dec_ref_cold` 7.40%; `__GI___lll_lock_wake` 5.36%; `lean_st_ref_get` 4.50%; `mi_free` 4.42%; `pthread_mutex_lock` 4.13%; `lean_alloc_small_object_core` 3.25%; `__syscall_cancel_arch_end` 2.77%; `carrierShift` repeat loop 2.77%; `mi_free_block_mt` 2.74% |
| async w8 | `lean_dec_ref_cold` 7.06%; `__GI___lll_lock_wake` 5.51%; `lean_st_ref_get` 4.55%; `pthread_mutex_lock` 4.25%; `mi_free` 3.85%; `carrierShift` repeat loop 3.65%; `popInject` 3.18%; `lean_alloc_small_object_core` 2.94%; `mi_free_block_mt` 2.81% |
| cps w1 | `lean_dec_ref_cold` 18.83%; `lean_mark_mt` 9.09%; `l_List_reverseAux___redArg` 7.13%; `lean_alloc_small_object_core` 6.09%; `mi_free` 6.09%; `syscall` 4.10%; `__syscall_cancel_arch_end` 3.58%; `LeanIn_Sched_Executor.removeStopHook` 3.51% |
| cps w8 | `lean_dec_ref_cold` 12.25%; `l_List_reverseAux___redArg` 11.06%; `lean_alloc_small_object_core` 5.41%; `lean_mark_mt` 5.24%; `mi_free` 3.61%; `mi_page_thread_collect_to_local` 3.08%; `lean_st_ref_get` 2.81%; `LeanIn_Task.Ctx.rebind` 1.97%; `syscall` 1.92% |
| vm w1 | `__syscall_cancel_arch_end` 24.88%; `apply_submits` 3.54%; `lean_alloc_small_object_core` 3.54%; `__memmove_avx512_unaligned_erms` 3.42%; `mi_free` 3.18%; `lean_free_object` 3.07%; `lean_apply_1` 2.83%; `mi_malloc` 2.83%; `push_submit` 2.71% |
| client async-w8 | `__syscall_cancel_arch_end` 73.21%; `send` 7.89%; `TcpStream::write_all` 5.50%; `echo_client::run_connection` 4.78%; `recv` 4.55%; `TcpStream::write` 2.39% |
| client-ceiling | `__syscall_cancel_arch_end` 82.48%; `recv` 4.65%; `echo_client::run_connection` 3.26%; `__memcmp_evex_movbe` 2.95%; `send` 2.48%; `TcpStream::write_all` 1.24% |
| ceiling-server | `__syscall_cancel_arch_end` 87.50%; `recv` 3.90%; `send` 2.76%; `TcpStream::read` 1.79%; `TcpStream::write_all` 1.79%; `echo_client::echo_connection` 1.14% |

The space-containing heap/refcount/GC symbols appear in the perf profiles as well:
`async w1` lists `_mi_malloc_generic(...)` 1.85%, `lean::fix_args(...)` 0.66% and
`lean::lean_del_core_other(...)` 0.53%; `async w8` lists
`lean::lean_del_core_other(...)` 1.47% and `_mi_malloc_generic(...)` 0.37%; `cps w1`
lists `lean::lean_del_core_other(...)` 1.45% and `_mi_malloc_generic(...)` 0.52%.
The perf self-time shares are not paired ratios. Async profiles show heap/refcount/GC
rising from 25.77% at w1 to 39.48% at w2, 34.36% at w4 and 31.27% at w8, scheduler/executor
rising from 1.04% to 16.27%, and locks/syscalls moving from 31.16% at w1 (dominated
by `__syscall_cancel_arch_end` 23.12%) to 27.77% at w8 with `__GI___lll_lock_wake`
5.51% and `pthread_mutex_lock` 4.25% plus `lean_dec_ref_cold` 7.06% and `ctx_*`/loop
symbols; cps profiles are heap/refcount/GC-dominated (49.56% at w1, 40.87% at w8) with
scheduler/executor 13.66% at w1 and 17.14% at w8. The client and ceiling profiles are
syscall-bound (locks/syscalls 86.13–94.32%) and include no LeanIn target symbols;
`ceiling-server` is the Rust echo instrument used as the ceiling control, not LeanIn.

### 20.7 Decision note

Choose **another bounded optimization** before #261 slice B or #188: target the
multi-carrier shared-executor dispatch/wake path — `Executor.popInject` /
`tryPushInjectRaw` / `stealInto` per-item ST-ref/mark_mt and allocation/Deque churn,
and cross-carrier loop-context handoff (`ctx_acquire` / `ctx_owner_check` /
`np_uv_ctx_wheel_wake` / `ctx_release`), with owner-affinity / batching / lower
per-item state where feasible; bound the scope and preserve existing contracts.

Rationale from the recorded evidence (all on `3bd6967`): at 64 connections LeanIn
`async` is 122.4k rps at 1 carrier and 50.3k rps at 8 carriers (medians of the paired
sweeps), while the same-cycle ceiling control is 0.89–1.41M rps and Tokio
`multi_thread` moves from 164.4k to 574.1k rps across the sweep; server CPU per
request grows 5.31 → 44.30 µs while client CPU stays flat at 0.830–0.864 s; callgrind
per-request Ir grows 10,698 → 33,862 with scheduler/executor 1.41% → 9.26%,
locks/syscalls 8.88% → 15.23%, heap/refcount/GC 31.43% → 34.24% (including
`lean::lean_del_core_other(...)` 802,175 → 1,853,923 self Ir) and loop/libuv/FFI
41.35% → 30.99% (absolute 9.06M → 21.49M self Ir) with `ctx_acquire` 4,615,433 self
Ir / 49,358 calls, `ctx_owner_check` 2,377,320 / 32,658, `np_uv_ctx_wheel_wake`
2,486,457 / 38,646 and `ctx_release` 841,347 / 49,491 at w8, plus per-item
`popInject`/`tryPushInjectRaw` `lean_mark_mt`/`lean_dec_ref_cold` and Deque/Task
allocation callers. `#261 slice B` targets per-awaited-raw-op stop/cancel/IO.Ref
churn: async stop/cancel symbols are each <0.1% of total self Ir (combined 0.13–0.32%)
and the raw take/register chain is constant at 4,160 calls each across w1–w8, while
cps-w1 has its main stop/cancel symbols at about 6.6% (removeStopHook alone 3.90%) and
cps-w8 scheduler/executor is 17.14%, so slice B remains relevant to CPS/H2 served paths
but does not explain the 64-connection multi-worker degradation. `#188` is the deeper
design-first machine-entry executor substrate (prerequisites #185/#186) and is not
next while a bounded dispatch/wake/owner-affinity optimization directly targets the
measured cost; revisit #188 if the bounded change leaves the penalty or when
trusted-base alignment becomes the priority. No throughput threshold or cross-run
speedup claim is made. The full decision note is repeated in
[`campaign-c275-3bd6967.md`](../bench/results/campaign-c275-3bd6967.md).

### 20.8 Limits

- **Shared host and single host.** All measurements ran on the shared host `guanyin`
  with other jobs active (load 8–27 during echo; 11.71–21.00 callgrind; 14.15–17.09
  perf; 14.18–14.57 CPU probe) and no CPU pinning (`Cpus_allowed_list 0-31`). All
  traffic was loopback `127.0.0.1`; no separate host, second machine or cloud worker
  was used. Absolute throughput and CPU-time rows are conditional on that shared load;
  no cross-run or cross-machine comparison is made.
- **Server vs client/ceiling separation.** The ceiling arm is the compiled Rust echo
  instrument (`bench/echo-client --serve`) driven by the same compiled client, not
  LeanIn; it bounds the client/ceiling side only and is not a server-capacity
  measurement of LeanIn. The CPU probe's ceiling `server_cpu_s=0.000` is not sampled
  (per-connection threads exit before sampling), not a zero cost. Node and Tokio are
  peer arms; every LeanIn row is read beside its same-cycle ceiling row rather than
  from a LeanIn-vs-peer ratio alone.
- **Callgrind.** Multi-worker carrier scheduling is nondeterministic: repeat totals and
  caller-arc counts vary a few percent across carriers (async w2 total Ir 54,281,242
  vs repeat 55,375,309; async w8 69,350,330 vs 69,213,298). Callgrind counts
  instructions, not wall time; it profiles the server process only (client
  unprofiled) at 2048 requests (64 connections × 32 rounds); cps-w1 and vm-w1 have
  main runs only; shares and Ir/request are instruction shares, not throughput ratios.
- **Perf cpu-clock.** `perf_event_paranoid=2` restricted sampling to software
  `cpu-clock` at 999 Hz, user-space self-time symbols only, with no callgraph and no
  kernel stacks. Sample counts are modest for shorter profiles (418–848 samples for
  client-async-w8, ceiling-server, async-w1, vm-w1); self-time percentages are not
  paired ratios and carry sampling noise. cps profiles use 4000 rounds per connection
  (256000 requests) while async/vm use 8000 (512000 requests). `perf-record-rc=130`
  is the graceful SIGINT stop after the client completed (`client-rc=0`).
- **Bucket classification.** Callgrind and perf bucket rules are the exact classifier
  rules in [`c275-buckets.py`](../bench/results/c275-buckets.py); `other` is a
  residual bucket containing `lean_apply*`, memory intrinsics, `operator new(...)`,
  `lean::fix_args(...)` and application symbols, and Rust client symbols classify into
  `locks/syscalls` or `other` in the client and ceiling profiles. The callgrind parser
  captures full symbol names including spaces and strips the file prefix once in both
  self and tree rows; every label reports `SELF_IR` and `UNACCOUNTED_IR=0`
  (`COMPLETENESS=ok`), so the bucket self Ir sums equal `TOTAL_IR` on all ten main and
  repeat runs. Bucket shares depend on those rules; the full per-label tables and
  caller extracts are recorded in
  [`callgrind-c275-3bd6967.txt`](../bench/results/callgrind-c275-3bd6967.txt).
- **No thresholds or cross-run ratios.** Every timing value and ratio above is a
  printed record from these raw streams/profiles, not an asserted threshold. Ratios
  are same-invocation `pair|` ratios (peer/LeanIn) or same-cycle observations; no
  cross-run speedup is claimed. Runtime source, `bench/run.sh`, `bench/PROTOCOL.md` and
  existing `bench/results/` files are unchanged; only the PERFORMANCE section-pin tests
  `tests/echo-allocation-contract.md`/`.sh` and
  `tests/machine-direct-connection-contract.md`/`.sh` are updated by the follow-up layout
  integration, and historical record sections retain their content.

## A261: raw-registry overflow fast-out and settled-withdrawal skip (measured on `6f0499f`)

### A261.1 Provenance and method

These rows were measured on 2026-12-19 in the UTC window 14:28:13Z–14:31:00Z
on shared host `guanyin`, kernel `6.18.68`, AMD Ryzen 9 7950X3D 16-Core
Processor, 32 online logical CPUs, in the nix dev shell with Lean `4.35.0`.
Both sides are isolated archives: the base was base commit
`8e75510b78165c89c7d1f1207c4e1de42dc093f8` (`8e75510`) at
`/tmp/r261a-final2-base`; the head was commit
`6f0499f8d2e4801a15ccf531b66223f741053acd` (`6f0499f`) at
`/tmp/r261a-final2-head`. Both sides are deterministic callgrind instruction
counts from the same workload shape.

The runtime change removes redundant work on the raw ticketed registry path.
The registry tracks overflow occupancy under `raw_lock`, and
`np_ctx_raw_take_t` skips the `raw_extra` scan when the primary slot misses
and overflow is empty. Withdrawable raw operations set a synchronous settled
marker before queued delivery (`beforeDeliver` hook on `recvRawTicket`) and
their returned withdrawal action skips the exact-ticket native lookup when
that marker is set; stall and timeout withdrawals preserve claim ordering:
take the claim first, then erase the stall slot or cancel and retire the
timer, with only native withdrawal gated on the claim winning and `settled==0`.

Workload shape: compiled pinned-body echo over `PinnedConn` through
`serveGroupCarriers` on a one-worker executor and one carrier over local
loopback, with `conns=1`, `rounds=200` and `payload=16` (200 echo requests
over one connection). Commands, with base commit `8e75510` and head commit
`6f0499f`:

```text
rm -rf /tmp/r261a-final2-base /tmp/r261a-final2-head /tmp/r261a-final2-measure
mkdir -p /tmp/r261a-final2-base /tmp/r261a-final2-head /tmp/r261a-final2-measure
git archive 8e75510b78165c89c7d1f1207c4e1de42dc093f8 | tar -x -C /tmp/r261a-final2-base
git archive 6f0499f8d2e4801a15ccf531b66223f741053acd | tar -x -C /tmp/r261a-final2-head
nix develop -c bash tests/machine-direct-connection-contract.sh MEASURE --workload pinned-await --side base --tree /tmp/r261a-final2-base --out /tmp/r261a-final2-measure --commit 8e75510b78165c89c7d1f1207c4e1de42dc093f8 --conns 1 --rounds 200 --payload 16
nix develop -c bash tests/machine-direct-connection-contract.sh MEASURE --workload pinned-await --side head --tree /tmp/r261a-final2-head --out /tmp/r261a-final2-measure --commit 6f0499f8d2e4801a15ccf531b66223f741053acd --conns 1 --rounds 200 --payload 16
```

Shared-host load averages (1/5/15-minute), before and after: base `8e75510`
`21.16,16.01,10.75` before and `21.16,16.01,10.75` after; head `6f0499f`
`15.99,16.09,11.65` before and `15.35,15.96,11.63` after. Lock symbol for the
lock-count row: `pthread_mutex_lock+pthread_mutex_unlock`. Counts were read from
the raw callgrind dumps at `/tmp/r261a-final2-measure/pinned-await-base.cg.base`
and `/tmp/r261a-final2-measure/pinned-await-head.cg.head`, and self instruction
counts from `callgrind_annotate --inclusive=no` on those dumps.

### A261.2 Observed results

All rows carry their commit; deltas are head `6f0499f` against base `8e75510`.

| quantity (callgrind client phase) | base `8e75510` | head `6f0499f` | delta |
| --- | --- | --- | --- |
| total Ir (callgrind client phase) | 40683145 | 29329567 | -11353578 (-27.91% change vs base total client-phase Ir) |
| locks (`pthread_mutex_lock+pthread_mutex_unlock`) | 1070616 | 1039120 | -31496 |
| `np_ctx_raw_take_t` self Ir (callgrind_annotate --inclusive=no; share of total client-phase Ir) | 11548400 (28.39% share) | 46000 (0.16% share) | -11502400 |
| `np_ctx_raw_take_t` calls | 800 | 400 | -400 |
| `withdrawRawCtx` calls | 400 | 0 | -400 |

`np_ctx_raw_take_t` call breakdown: base `8e75510` 800 = `withdrawRawCtx` 400
+ `rawResume` 200 + `readDone` 200; head `6f0499f` 400 = `withdrawRawCtx` 0 +
`rawResume` 200 + `readDone` 200. The `keyCounts` fields were unchanged on the
measured workload except two: at base `8e75510` `pinnedAwaitOp=86793`,
`commitCallerItem=26800`, `OwnerStop_register=29637`, `OwnerStop_commit=36846`
and `OwnerStop_identifies=29565`, against the same values at head `6f0499f`;
`recvAsync` read 852195 at base `8e75510` and 858795 at head `6f0499f`, and
`sendAsyncCore` read 761200 at base `8e75510` and 774800 at head `6f0499f`.
That small `recvAsync`/`sendAsyncCore` rise comes from the per-operation
settlement flag wrapper; total Ir is still lower.

### A261.3 Decision and limits

Decision: keep. The raw-registry path stops scanning an empty `raw_extra`
overflow list and skips the exact-ticket native lookup for a settled
withdrawal, so the deterministic `total Ir (callgrind client phase)` row at
`docs/PERFORMANCE.md:4516` (40683145 at base `8e75510` vs 29329567 at head
`6f0499f`), the `locks (pthread_mutex_lock+pthread_mutex_unlock)` row at
`docs/PERFORMANCE.md:4517` (1070616 vs 1039120), the `np_ctx_raw_take_t`
self Ir row at `docs/PERFORMANCE.md:4518` (11548400 vs 46000, measured by
`callgrind_annotate --inclusive=no`), the `np_ctx_raw_take_t` calls row at
`docs/PERFORMANCE.md:4519` (800 vs 400), and the `withdrawRawCtx` calls row
at `docs/PERFORMANCE.md:4520` (400 vs 0) are lower at head `6f0499f`.

Remeasurement trigger: re-measure the headline rows using the A261.1
`MEASURE --workload pinned-await` commands on a fresh clean base/head archive
pair whenever raw-registry occupancy accounting (`raw_extra_count` in
`c/netuv.c`, `np_ctx_raw_register_t`, or the `np_ctx_raw_take_t` fast-out),
the `recvRawTicket` delivery/settlement path (`beforeDeliver` and the
withdrawable completion markers in `LeanIn/Runtime/Io.lean`), or the
withdrawable raw-operation settlement/claim guards (`recvWithdrawable`,
`sendWithdrawable`, `sendAllWithdrawable`, `recvStallWithdrawable`,
`recvTimeoutWithdrawable`) change; these rows describe only measured revision
`6f0499f`.

The settled marker is set synchronously when the raw callback enters Lean
before queued delivery; a concurrent withdrawal in the residual interval
between native take returning a registration and Lean executing that marker
can still observe 0 and perform one exact-ticket take that misses (safe under
exact-ticket validation and the fast-out). The interval is not eliminated;
closing it needs C-side state.

Limits: local loopback, one-worker executor and one carrier, compiled
pinned-body echo under callgrind's client phase; the evidence is deterministic
instruction attribution only. No timing or throughput threshold is set and no
timing or throughput claim is made. Raw callgrind dumps, annotation files and
logs (`/tmp/r261a-final2-measure/pinned-await-base.cg.base`,
`/tmp/r261a-final2-measure/pinned-await-head.cg.head`,
`/tmp/r261a-final2-measure/pinned-await-base.annotate.txt`,
`/tmp/r261a-final2-measure/pinned-await-head.annotate.txt`,
`/tmp/r261a-final2-base.log`, `/tmp/r261a-final2-head.log`) are external scratch
outside the repository and are not committed.

## E276: shared-executor and multi-carrier wake optimization (measured on `eece6363` and `425a9b5`)

### E276.1 Provenance and method

These rows were measured on 2026-12-19 UTC on shared host `guanyin` (kernel `6.18.68`,
NixOS 27.05 Axolotl, AMD Ryzen 9 7950X3D 16-Core Processor, 32 online logical CPUs,
124.9 GiB RAM, loopback `127.0.0.1`, no CPU pinning). The measured base is commit
`eece6363d6dd409ccc8e9bb8f1b3285662d9a9ea` (`eece6363`). The final head rows were
measured before commit `425a9b5edae01535ca92dbdefef3fde411e2c034` (`425a9b5`) existed,
on source bytes identical to the committed blobs; the committed blobs at `425a9b5`
match the measured source SHA-256 hashes: `LeanIn/Runtime/Basic.lean`
`3c97eaf5702b46c70ecd63f1c637432c4d15bae6116e2bab2e4013d1618c4ede`,
`LeanIn/Runtime/Io.lean`
`288711b623858339d95bf095e70fc42f67216f1f16281c3bafe6e96a800330e2`,
`LeanIn/Sched/Executor.lean`
`40bf39c734556a69b8e33f702cb6de475398bb316631b1fa2ea0c88e73bf0968` (byte-identical to
base), `LeanIn/Test/Control.lean`
`f79fe8c2bd6cdf696932c41d91cc2f5476f3620bb5b75c34f7a8a61f7d5964fb`,
`LeanIn/Exe/Controls.lean`
`b34cf6caef6db5c2b4a949cfb0d372368b5fdbc524612a3fbcbea7cce22af547`, and the contract
files `tests/lock-executor-hotpath-contract.md`
`b71bb98a277c959865af829b8bda4b0f1ed225e7a06c0c9a3ca91ccea37f8d01` and
`tests/lock-executor-hotpath-contract.sh`
`336286c05b692fd580476594d840efb68aea4685e738bc112c5471f2b9614269`.

- **Build state and binary identities:** the base was built fresh from an archive of
  `eece6363` with no `.lake` before build (`nix develop -c lake build defuncEcho
  perfBench controls` -> `Build completed successfully (152 jobs)`); base binary
  `defuncEcho` SHA-256
  `62c179b022b449515ac7fc4f6f624e5f1cd96e26ea09431ef0f51825ced94874`. The base clean
  measurements are retained unchanged because the base source and binary are unchanged.
  The final head was built fresh from a clean snapshot of the final head source excluding
  `.git`, `.lake`, `bench/echo-client` and `bench/echo-tokio/target`, with no `.lake` or
  `.git` before build (`Build completed successfully (152 jobs)`); head binary
  `defuncEcho` SHA-256
  `f7c362e8a882560acdd50e5ee4dd0474fb5cac4e48bd185024bea1c90a92bce3`, built with the
  carrier teardown-depth guard and the Io pre-poll accept-resolution drain fix. The
  compiled echo client SHA-256 is
  `64fc33d14596816489011eba4769f25f0302d84ad251b3fe65831f6f0b228f41` (RUNPATH carries
  nix-store libraries only). `LeanIn/Test/Control.lean` is test-only and
  `LeanIn/Exe/Controls.lean` changes only a documentation comment; neither affects the
  `defuncEcho` binary. No warmed `.lake` result is cited.
- **Toolchain:** `rustc 1.103.0-nightly (f80689d74 2026-12-18)`, `cargo 1.103.0-nightly
  (7eba9fe95 2026-12-11)`, `perf 7.3.9` (`perf_event_paranoid=2`), `valgrind-3.27.1`
  with `callgrind_annotate-3.27.1`, Lean 4.35.0 (`leanprover/lean4:v4.35.0`), Node
  v24.22.3 and Tokio 1.54.2 (`multi_thread`).
- **Measurement windows (UTC):** base clean snapshot 21:47:49Z-21:58:28Z (callgrind base
  rows 21:52:14Z-21:53:00Z; perf base rows 21:53:41Z-21:54:13Z); final head clean
  snapshot 22:58:45Z-23:06:24Z (callgrind head rows 23:01:14Z-23:02:00Z; perf head rows
  23:02:00Z-23:02:29Z); CPU-time probe between the final head perf rows and the paired
  sweep; paired base/head echo sweep 23:02:36Z-23:03:49Z; head same-session
  Node/Tokio/ceiling sweep 23:03:49Z-23:06:24Z.
- **Load ranges (1/5/15-minute `/proc/loadavg`, shared host with other jobs active):**
  callgrind base `8.48-12.60 / 11.88-12.67 / 14.87-15.10`; callgrind final head
  `11.96-16.49 / 13.57-14.50 / 9.61-10.05`; perf base `9.18-12.07 / 11.63-12.12 /
  14.53-14.67`; perf final head `13.61-16.13 / 14.01-14.45 / 10.03-10.06`; CPU-time
  probe base `10.00-10.44 / 11.62-11.73 / 14.40-14.45`; CPU-time probe final head
  `12.84-13.61 / 13.84-14.01 / 10.01-10.04`; paired echo `11.68-15.60 / 13.54-14.46 /
  9.97-10.50`; head same-session sweep `12.95-26.27 / 13.97-17.48 / 10.49-12.29`.
- **Where the cost was:** at base `eece6363`, the 8-worker async callgrind tree shows
  `Runtime.sharedPush` (4,224 calls, 24,764,935 inclusive Ir) calling
  `Driver.wakeOwnerLoops` (16,829,007 inclusive Ir) and `Io.wakeCarrierLoops` (16,509,829
  inclusive Ir, 4,288 calls), which iterates every registered carrier loop and issues
  `np_uv_ctx_wheel_wake` (38,656 calls, 2,487,104 self Ir). At 8 workers, about 4,160 of
  the 4,224 `sharedPush` calls come from a listener-loop dispatch on a same-executor
  lane, where the driver loop's next `takeFor` already rechecks the shared inject before
  native poll or park, so the all-loop native wake is redundant there.
- **Change measured:** `Runtime.sharedPush` skips `wakeOwnerLoops` only for an accepted
  push from a thread on a lane of the same executor (`LaneProvenance.currentLane?`
  instance equals `Sched.Executor.ownerInstanceId e`) while carrier teardown depth is
  zero; off-lane callers, active teardown (`launchCarrier` rebinds the lane around
  `shutdownAndFree`), a missing depth cell (default 1) and every refused push keep the
  existing wake/refusal behavior. `CarrierLoop.drainAcceptRegs` reports immediate
  accept/error resolutions and `CarrierLoop.driveOnce` returns before native poll setup
  when one resolved, so the carrier loop's `takeFor` drains the shared continuation
  before polling. `LeanIn/Sched/Executor.lean` stays byte-identical to base; no public
  API, C, extern, raw-registry or model/proof file changes.
- **Measurement methods:** callgrind client-phase instrumentation of the compiled
  `defuncEcho async` server at 64 connections x 32 rounds x 1024 bytes = 2,048 requests
  per label, workers 1/2/4/8, with main and repeat labels, using
  `bench/results/c275-profile-harness-3bd6967.sh cg` then
  `callgrind_annotate --inclusive=no --auto=no --threshold=100`,
  `callgrind_annotate --inclusive=yes --tree=both --auto=no --threshold=100` and
  `python3 bench/results/c275-buckets.py cg`; every label reports `UNACCOUNTED_IR=0` and
  `COMPLETENESS=ok`. Perf profiles are software `cpu-clock` samples at 999 Hz
  (`perf record -e cpu-clock -F 999`) over 64 x 8000 x 1024 = 512,000 requests per label
  with `perf report --stdio --no-children --percent-limit 0 --sort symbol`. The CPU-time
  probe runs 64 x 2000 x 1024 = 128,000 requests and reads server CPU from
  `/proc/<pid>/task/*/stat`. The paired echo runs 64 x 2000 x 1024 = 128,000 requests
  per arm for 5 cycles per worker, alternating base-head on odd cycles and head-base on
  even cycles with a fresh server per arm, through
  `bench/results/lock-hotpath-harness-14a0ea4.sh paired`. The same-session control sweep
  runs the compiled client against LeanIn, Node v24.22.3, Tokio `multi_thread` and the
  compiled Rust client ceiling in A/B/C/D order, 9 rounds = 3 sessions per mode per arm
  (async/cps/vm), through `bench/run.sh --client compiled --lean-workers N
  --tokio-workers N`.
- **Raw records:** all exact setup, replay, command, load and provenance blocks are in
  [`bench/results/campaign-e276-eece6363.md`](../bench/results/campaign-e276-eece6363.md);
  callgrind totals/attribution in
  [`bench/results/callgrind-e276-eece6363.txt`](../bench/results/callgrind-e276-eece6363.txt);
  perf symbol tables in `bench/results/profile-e276-base-async-w{1,2,4,8}.txt` and
  `bench/results/profile-e276-head-async-w{1,2,4,8}.txt`; CPU rows in
  [`bench/results/cpu-e276-eece6363.txt`](../bench/results/cpu-e276-eece6363.txt); paired
  and same-session streams in
  [`bench/results/echo-e276-paired.txt`](../bench/results/echo-e276-paired.txt); the
  clean-tree verification receipt in
  [`bench/results/e276-clean-verify.txt`](../bench/results/e276-clean-verify.txt); and the
  formal-impact disposition in
  [`bench/results/e276-formal-impact.md`](../bench/results/e276-formal-impact.md). Raw
  callgrind dumps, annotations, perf `.data` files, server logs and scratch outputs stayed
  outside the repository; the measured scratch roots were:

```text
/tmp/e276-clean
/tmp/e276-final-head
```

### E276.2 Callgrind instruction counts and attribution

Each row is one label of 2,048 requests; `Ir/req` divides the label total by 2,048.
`Main %` and `Repeat %` are computed per row as `% = (head − base) / base × 100` on
main Ir and repeat Ir respectively. Base rows are retained from the clean base build
(base binary `62c179b0...`); head rows are from the final clean head build (head binary
`f7c362e8...`).

| Worker | Base main Ir | Base main Ir/req | Base repeat Ir | Base repeat Ir/req | Head main Ir | Head main Ir/req | Head repeat Ir | Head repeat Ir/req | Main % | Repeat % | Unit / construction |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | --- |
| w1 | 21,889,475 | 10,688.2 | 21,889,530 | 10,688.2 | 21,912,649 | 10,699.5 | 22,045,882 | 10,764.6 | +0.11% | +0.71% | % = (head − base) / base × 100 on main Ir / repeat Ir |
| w2 | 55,276,676 | 26,990.6 | 54,456,655 | 26,590.2 | 52,906,381 | 25,833.2 | 54,637,008 | 26,678.2 | -4.29% | +0.33% | % = (head − base) / base × 100 on main Ir / repeat Ir |
| w4 | 58,620,412 | 28,623.2 | 58,618,643 | 28,622.4 | 53,706,693 | 26,224.0 | 53,263,748 | 26,007.7 | -8.38% | -9.14% | % = (head − base) / base × 100 on main Ir / repeat Ir |
| w8 | 68,788,590 | 33,588.2 | 67,197,797 | 32,811.4 | 54,287,493 | 26,507.6 | 54,060,802 | 26,396.9 | -21.08% | -19.55% | % = (head − base) / base × 100 on main Ir / repeat Ir |

- **Repeated-run ranges:** w1 base 21,889,475-21,889,530 vs head 21,912,649-22,045,882;
  w2 base 54,456,655-55,276,676 vs head 52,906,381-54,637,008; w4 base
  58,618,643-58,620,412 vs head 53,263,748-53,706,693; w8 base 67,197,797-68,788,590 vs
  head 54,060,802-54,287,493.
- **Key w8 attribution (main, repeat in parentheses):** `Runtime.sharedPush` inclusive
  24,764,935 -> 11,356,006 (24,741,752 -> 11,365,897); `wakeOwnerLoops` inclusive
  16,829,007 -> 11,519 in 2 remaining boxed calls (repeat 7,502 in 1 call);
  `wakeCarrierLoops` inclusive 16,509,829 / 4,288 calls -> 8,467 / 2 calls (repeat 4,584
  / 1 call); `np_uv_ctx_wheel_wake` self 2,487,104 / 38,656 calls -> 1,294 / 20 calls
  (repeat 647 / 10 calls); `ctx_acquire` self 4,552,692 / 49,317 calls -> 540,811 /
  14,920 calls; `ctx_owner_check` self 2,365,636 / 32,503 calls -> 92,276 / 2,591 calls;
  `ctx_release` self 840,616 / 49,448 calls -> 255,884 / 15,052 calls; `uv_once` self
  244,524 / 34,932 calls -> 5,131 / 733 calls; `pthread_mutex_lock` self 3,669,486 /
  104,838 calls -> 1,251,590 / 35,752 calls.
- **Lane-predicate cost and residual shared-inject work (w8):**
  `LaneProvenance.currentLane?` is absent from the base attribution and adds inclusive
  2,466,564 (4,224 calls, self 118,272) in the head (repeat inclusive 2,465,561); the Io
  pre-poll guard reads `CarrierLoop.drainAcceptRegs` self 16,854 -> 11,832 (inclusive
  827,205 -> 27,781) and `CarrierLoop.driveOnce` self 134,389 -> 111,674 (inclusive
  38,705,740 -> 25,021,697). Residual shared-inject work remains in `tryPushInjectRaw`
  (inclusive 7,956,114 -> 7,934,952) and `popInject` (inclusive 7,928,515 -> 7,909,260).
  The teardown-depth guard's atomic operations are not separately named symbols in the
  w8 attribution.
- **w1 overhead:** the single-carrier rows show the lane predicate and pre-poll guard on
  a flat workload: main 21,889,475 -> 21,912,649 (+23,174 Ir, +0.11%) and repeat
  21,889,530 -> 22,045,882 (+156,352 Ir, +0.71%).

### E276.3 Perf cpu-clock shares and CPU-time probe

Perf shares are user-space self-time percentages from `perf report --stdio --no-children
--percent-limit 0 --sort symbol` (software `cpu-clock` at 999 Hz, 512,000 requests per
label); they are not paired ratios. Full symbol tables are in the `profile-e276-*` files.

| Worker | Side | Samples | heap/refcount/GC | locks/syscalls | scheduler/executor | loop/libuv/FFI | other |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: |
| w1 | base | 705 | 18.02% | 39.99% | 0.57% | 32.19% | 9.20% |
| w1 | head | 728 | 24.59% | 37.92% | 0.28% | 29.12% | 8.13% |
| w2 | base | 4K | 39.71% | 23.89% | 8.80% | 17.36% | 10.08% |
| w2 | head | 3K | 40.27% | 23.73% | 9.14% | 16.89% | 10.06% |
| w4 | base | 7K | 34.67% | 25.80% | 13.44% | 17.83% | 8.19% |
| w4 | head | 6K | 34.03% | 30.01% | 13.59% | 14.70% | 8.02% |
| w8 | base | 15K | 31.86% | 28.01% | 15.38% | 17.46% | 7.41% |
| w8 | head | 13K | 32.85% | 28.56% | 16.99% | 14.01% | 7.61% |

The CPU-time probe runs 128,000 requests per row and reads server CPU from
`/proc/<pid>/task/*/stat`; `server us/request = server CPU s / 128,000 requests × 10^6`
and `requests/s = 128,000 requests / client elapsed time`. These are single-session
probe rows, not paired ratios and not a throughput claim.

| Worker | Side | wall (s) | server CPU (s) | server us/request | client CPU (s) | requests/s |
| --- | --- | ---: | ---: | ---: | ---: | ---: |
| w1 | base | 0.747 | 0.490 | 3.83 | 0.634 | 171,672.4 |
| w1 | head | 1.004 | 0.640 | 5.00 | 0.768 | 127,629.9 |
| w2 | base | 1.117 | 1.170 | 9.14 | 0.674 | 114,764.7 |
| w2 | head | 1.188 | 1.290 | 10.08 | 0.722 | 107,831.2 |
| w4 | base | 1.403 | 2.390 | 18.67 | 0.664 | 91,333.6 |
| w4 | head | 1.585 | 2.820 | 22.03 | 0.722 | 80,822.6 |
| w8 | base | 1.879 | 4.610 | 36.02 | 0.669 | 68,160.9 |
| w8 | head | 1.716 | 4.280 | 33.44 | 0.722 | 74,655.1 |

### E276.4 Paired echo and same-session controls

Paired base/head echo runs 5 cycles per worker at 64 connections x 2,000 rounds x 1,024
bytes = 128,000 requests per arm in alternating base-head/head-base order with a fresh
server per arm. `headOverBase` is dimensionless (`×`) and equals `head RPS / base RPS per
cycle`; its median and range are over the five cycle multipliers. Base and head RPS
medians and ranges are in requests/s and are computed from the raw pair arms. The w8 pair
reports `5` cycles: `0.8284, 0.7403, 1.2001, 0.9490, 1.1819`.

| Worker | headOverBase cycles | Median headOverBase | Range headOverBase | Base RPS median [range] | Head RPS median [range] | Unit / construction |
| --- | --- | ---: | --- | --- | --- | --- |
| w1 | 0.9787, 0.9708, 1.0231, 0.9650, 0.9968 | 0.9787 | 0.9650-1.0231 | 168,026.1 [159,894.8-169,725.4] | 163,589.7 [157,216.1-169,188.2] | ×; head RPS / base RPS per cycle |
| w2 | 0.5941, 1.3598, 1.3352, 0.8647, 0.8141 | 0.8647 | 0.5941-1.3598 | 88,302.9 [55,805.8-118,523.1] | 76,355.7 [70,415.7-106,703.3] | ×; head RPS / base RPS per cycle |
| w4 | 0.8181, 0.8810, 1.0820, 0.8556, 0.9945 | 0.8810 | 0.8181-1.0820 | 67,993.3 [61,165.3-80,677.0] | 66,181.1 [57,861.0-69,026.0] | ×; head RPS / base RPS per cycle |
| w8 | 0.8284, 0.7403, 1.2001, 0.9490, 1.1819 | 0.9490 | 0.7403-1.2001 | 60,737.2 [51,154.2-67,671.4] | 57,030.4 [48,374.3-71,785.3] | ×; head RPS / base RPS per cycle |

All four paired medians are below 1 on the shared host and every range crosses 1; the w8
head RPS median `57,030.4` replaces the earlier provisional warm-build `56,488.4` and
pre-fix clean `68,422.3`. The paired sweep is not a timing threshold and no throughput
speedup is claimed from it.

Head same-session controls (async mode medians and ranges in requests/s; 3 sessions per
arm from the final head clean snapshot; Node runs single-threaded, Tokio runs
`multi_thread` at the same worker count, and the ceiling arm is the compiled Rust echo
client acting as server and client). The cps and vm modes are recorded in
`bench/results/echo-e276-paired.txt`.

| Worker | LeanIn median [range] | Node median [range] | Tokio median [range] | Ceiling median [range] |
| --- | --- | --- | --- | --- |
| w1 | 158,207.5 [140,675.4-170,364.2] | 127,889.0 [114,911.7-151,214.6] | 199,635.2 [158,590.7-204,542.2] | 1,048,472.1 [1,001,819.3-1,160,449.0] |
| w2 | 82,210.7 [77,588.3-102,980.2] | 115,022.3 [83,331.2-120,227.5] | 279,950.0 [115,064.6-288,693.6] | 1,061,120.2 [432,146.8-1,138,383.2] |
| w4 | 66,767.4 [66,718.8-77,524.8] | 119,496.6 [115,477.9-126,941.8] | 452,509.1 [448,268.4-462,255.4] | 1,075,405.0 [1,047,595.9-1,327,087.0] |
| w8 | 51,432.5 [49,617.9-59,726.3] | 123,968.9 [120,259.0-140,986.5] | 563,410.9 [496,779.9-568,975.8] | 1,076,850.4 [817,278.5-1,175,490.2] |

These are same-session controls, not cross-run ratios.

### E276.5 Semantics, formal impact and verification

- **Preserved semantics:** accepted shared pushes still append under `tryPushInjectRaw`'s
  mutex with the parked `cv.notifyOne` protocol, pending mirror and flush/overflow
  accounting; refused pushes still wake nothing. The native all-loop wake is skipped only
  for an accepted push on a same-executor driving lane at teardown depth 0; the active
  lane's next `takeFor` rechecks the shared inject before native poll or park (pinned and
  ordinary work first; any carrier may take the shared item), and an immediate foreign
  accept resolution makes `CarrierLoop.driveOnce` return true before native poll setup so
  `takeFor` drains the shared continuation first. Off-lane threads, active carrier
  teardown and a missing teardown-depth cell force `wakeOwnerLoops`. `LeanIn/Sched/Executor.lean`
  is byte-identical to base (`40bf39c7...`): no new exported declaration, and lane
  membership is computed in `Runtime.Basic` from existing `LaneProvenance.currentLane?`
  and public `Sched.Executor.ownerInstanceId`.
- **Focused check scope:** `LH5` in `tests/lock-executor-hotpath-contract.sh` is a focused
  regression check of public shared-route delivery/refusal/residue (off-lane and on-lane
  delivery, stopped admission, `heldAfter=0`, `parkedAfter=0`); it does not assert native
  wake emission. The internal wake elision and its instruction-cost effect are established
  by source review and the callgrind/perf records above.
- **Formal-impact disposition:**
  [`bench/results/e276-formal-impact.md`](../bench/results/e276-formal-impact.md) carries
  five `semantics preserved + matching controls` rows for `LeanIn/Runtime/Io.lean` on
  mapped surfaces `raw-registry-withdraw`, `wake-waiter`, `owner-stop-close-drain`,
  `ownership` and `loop-ffi`, plus explicit prose for unmapped
  `LeanIn/Runtime/Basic.lean` with matching controls `LH5`/`LH2`, `PWC4`/`PWC3`,
  caller-loop, `LI1`/`LI2`, `CMS1`/`CMS2`, `SC17`/`SC18`/`SC22`, `SD42` and `TO1`. No C
  export, Lean extern, primitive, raw-registry entry or model/proof file changed.
  `tests/formal-impact-contract.sh FI1`, `FI2` and `dispose` over the changed paths
  (including this documentation change; mappedPairs=5, all other changed paths
  unrelated) are accepted.
- **Clean-tree verification:** `bench/results/e276-clean-verify.txt` records the final
  clean head snapshot (no `.git` and no `.lake` before the 152-job build) and 82
  clean-tree steps, each in a separate `systemd-run --user --scope -p MemoryMax=16G
  -p MemorySwapMax=0` scope, all exit 0: no-git `SCOPE` (protected hashes, `c/netuv.c`
  `uv_async_send` count 23, removed-driver-hook absence); `PARSER`, `LH5`, `all`;
  `PWC3`/`PWC4`/`all`; `CL1`/`CL2`/`CL4`; `LI1`/`LI2` plus appended `LI3`-`LI5`;
  `CMS1`/`CMS2`; `SC2`/`SC17`/`SC18`/`SC22`/`SC31`; per-carrier `SC28`/`SC29`/`SC31`;
  `SD1`/`SD8`/`SD8T`/`SD9`/`SD12`-`SD15`/`SD17`/`SD18`/`SD42`; `tests/multi-carrier.sh`;
  `tests/timer-wheel-wake.sh`; `NETUV_RAW_CHECK=1 lake exe controls --raw-registry`;
  pinned-recv `PR-a`-`PR-i` (9); machine-await `MA1`-`MA17` (17); pinned-await-owner
  `PA1`-`PA4` (4); `TO1`; refusal-message `RM1`-`RM6` (6); worker-observation
  `WO1`-`WO6`. The per-carrier `tests/per-carrier-loop-contract.sh SC29` is green in the
  receipt (two distinct owner-bound loop rows); it is distinct from
  `tests/executor-contract.sh SC29`, a pre-existing intermittent `conn7` last-exchange
  hang on both base and head (stress runs: base 7/12 pass, head 5/12 pass; not in the
  receipt). Known base-identical failures not rerun or recorded in the final receipt:
  `LI8`, `PA-api` (`PA1`-`PA7`, loader link missing `np_spsc_arm`), `CL3` arm B
  (`taken=none`), `SD27`, `SD11`/`SD18T`/`SD18TN`/`SD24`. With `.git` metadata present,
  `SCOPE` exits 1 at the pre-existing historical allowlist path identically on base and
  head; the no-git `SCOPE` passes.

### E276.6 Decision, remeasurement trigger and limits

**Decision: keep.** The deterministic callgrind totals fall across the multi-carrier
rows: w2 main 55,276,676 -> 52,906,381 (-4.29%; repeat 54,456,655 -> 54,637,008, +0.33%,
flat), w4 main 58,620,412 -> 53,706,693 (-8.38%) and repeat 58,618,643 -> 53,263,748
(-9.14%), w8 main 68,788,590 -> 54,287,493 (-21.08%) and repeat 67,197,797 -> 54,060,802
(-19.55%). The w1 rows are nearly flat (+0.11% main, +0.71% repeat: +23,174 Ir and
+156,352 Ir); that delta is accepted as tiny single-carrier lane-check overhead and is
not a rollback trigger. The paired medians are all below 1 with wide ranges crossing 1 on
the shared host, so no throughput speedup, regression threshold or single-session timing
claim is made; the keep decision rests on the deterministic instruction reduction.

**Remeasurement trigger:** re-measure the E276 rows on a fresh clean base/head pair
whenever `Runtime.sharedPush`, `Runtime.wakeOwnerLoops`, `Io.wakeCarrierLoops`,
`CarrierLoop.driveOnce` or `CarrierLoop.drainAcceptRegs`, the lane-provenance lookup or
the carrier teardown-depth guard, or the async echo path changes, and before adopting
scaling changes that rely on these rows. These rows describe only measured base
`eece6363` and head source bytes at `425a9b5`.

**Limits.** Measurements ran on shared host `guanyin` with other jobs active; load
ranges overlap across arms and no CPU pinning was used. Network traffic is local loopback
only (no separate host and no cloud worker). Callgrind covers 2,048 requests per label in
the client phase only; multi-carrier callgrind scheduling is nondeterministic across
carriers, so repeat totals and caller arc counts vary by a few percent, and instruction
shares are not wall timing. Perf cpu-clock samples are user-space self-time symbols only
(999 Hz, no callgraph, no kernel stacks) and their shares are not paired ratios. The
CPU-time probe rows are single-session readings at 128,000 requests, not paired ratios.
The paired echo sweep uses 5 cycles per worker and reports ranges; no cross-run ratio is
computed, no single-session speedup is claimed and no timing threshold is asserted. The
clean build state is described in E276.1 (no warmed `.lake` cited). Residual shared-inject
cost remains in `tryPushInjectRaw`/`popInject`, the teardown-depth guard's atomic
operations are not separately named symbols in the w8 attribution, and the w1 rows are
slightly higher in total instructions because of the lane predicate and pre-poll guard.

## P280: shared-executor inject-cell hot/cold split (measured on `f6d09da` and `de2c552`)

### P280.1 Provenance and method

These rows were measured on 2026-12-20 UTC on shared host `guanyin` (kernel
`6.18.68`, NixOS 27.05 Axolotl, AMD Ryzen 9 7950X3D 16-Core Processor, 32 online
logical CPUs, 124.9 GiB RAM, loopback `127.0.0.1`, no CPU pinning). The measured base
is commit `f6d09dae536d347972850f9231f586212bb702a4` (`f6d09da`); the measured head
is commit `de2c552881bf11df27de983cfa6626356fb74a2c` (`de2c552`, `perf: split shared
executor inject cell into hot and cold state`). Both sides are clean archives with no
`.git` and no `.lake` before build; the measured source hashes match the committed
blobs at those commits: `LeanIn/Runtime/Basic.lean`
`3c97eaf5702b46c70ecd63f1c637432c4d15bae6116e2bab2e4013d1618c4ede` (same both sides),
`LeanIn/Runtime/Io.lean`
`805baafa93fb66cf8334aca69ffb90f4f61219bd27dc406725d0d1f8aeaf6c1e` (same both sides),
`LeanIn/Sched/Executor.lean` base
`be4a92f3e6b07254d79567a212fdbe3d09532256150eec2ab51f0e7aaacdf5c7` and head
`5e1ffca5b03088e672adf0a8bafa56ff8b94622e849858a999acd2d28fde253f`,
`LeanIn/Test/Control.lean` base
`f79fe8c2bd6cdf696932c41d91cc2f5476f3620bb5b75c34f7a8a61f7d5964fb` and head
`90a34a468dcc96986b0f956c53817c1768a165347694856e29d9f824b416dcb8` (test-only),
`LeanIn/Exe/Controls.lean` base
`b34cf6caef6db5c2b4a949cfb0d372368b5fdbc524612a3fbcbea7cce22af547` and head
`b7a3c3c7c5140deb26353fa19fa4255c315630bdc3a9049155f8cca22ba69825`
(documentation-only comment).

- **Change measured:** `LeanIn/Sched/Executor.lean` partitions the shared inject
  cell's private state into `InjectHot` (`items`, `parked`, `stopping`, `served`,
  `wakes`) and `InjectCold` (`total`, `finished`, `pinnedBroadcasts`, `stopHooks`,
  `stopHookNext`, `pollItems`, `pollSessions`, `pollNext`, `pollClosed`), held as two
  `IO.Ref`s behind one existing `Std.BaseMutex` in a private `InjectCell`, with private
  helpers mirroring `Std.Mutex.atomically` and `atomicallyOnce`. Every existing
  transaction stays under that one lock with the same mirror-store and wake ordering.
  The public `InjectState` structure stays declared unchanged; every public declaration
  and signature is unchanged; no C export, Lean extern, primitive, model or proof file
  changed. `LeanIn/Runtime/Basic.lean` and `LeanIn/Runtime/Io.lean` are unchanged.
- **Build state and binary identities:** base built fresh from an archive of `f6d09da`
  with no `.git` or `.lake` before build (`nix develop -c lake build defuncEcho
  controls` -> `Build completed successfully (149 jobs)`); base binary `defuncEcho`
  SHA-256 `329a860d461845467e4d74c0f6706ae4f2fbe9bd13ac96c33850243c2d0551e4`. Head
  built fresh from an archive of `de2c552` with no `.git` or `.lake` before build
  (`Build completed successfully (149 jobs)`); head binary `defuncEcho` SHA-256
  `3edfce3b73989caf0d1c3f5187a1039370d35aa29a4ca356be5b6c5bd7735898`. The compiled
  echo client SHA-256 is
  `f3acef582dedf49b1c1903e9a59cf8d85e4929967c39102a5ff9b08c33a3dd62` (built from base
  `bench/echo-client.rs`, source SHA-256
  `35d2ccab3641976d118a780a939d8c93cc6ecf54a0da0321e235f1e957e2d118`, with the pinned
  `rustc`; RUNPATH carries nix-store libraries only). No warmed `.lake` result is cited.
- **Toolchain:** `rustc 1.103.0-nightly (f80689d74 2026-12-18)`, `perf 7.3.9`
  (`perf_event_paranoid=2`), `valgrind-3.27.1` with `callgrind_annotate-3.27.1`,
  Lean 4.35.0 (`leanprover/lean4:v4.35.0`), `nix 2.35.6`, Python 3.13.18. No Node or
  Tokio same-session echo sweep was run for P280.
- **Measurement windows (UTC, 2026-12-20):** clean builds closed 01:00:22Z (base) and
  01:14:49Z (head); client built 01:14:53Z. Callgrind: base main 01:15:05Z-01:15:30Z,
  base repeat 01:15:32Z-01:15:57Z, head main 01:15:58Z-01:16:21Z, head repeat
  01:16:22Z-01:16:44Z. Perf: base 01:17:09Z-01:17:49Z, head 01:17:51Z-01:18:23Z.
  CPU-time probe: 01:18:29Z-01:18:44Z. Paired echo: 01:18:48Z-01:20:04Z (w1
  01:18:48Z-01:19:00Z, w2 01:19:00Z-01:19:21Z, w4 01:19:21Z-01:19:41Z, w8
  01:19:41Z-01:20:04Z).
- **Load ranges (1/5/15-minute `/proc/loadavg`, shared host with other jobs active; no
  CPU pinning):** callgrind base main `10.07-12.08 / 12.11-12.45 / 13.28-13.37`, base
  repeat `11.83-17.37 / 12.38-13.57 / 13.34-13.72`, head main
  `16.15-17.37 / 13.55-13.65 / 13.71-13.74`, head repeat
  `15.30-16.46 / 13.54-13.70 / 13.70-13.75`; perf base
  `15.11-22.14 / 13.76-15.61 / 13.77-14.39`, perf head
  `18.44-22.13 / 15.44-15.72 / 14.38-14.43`; CPU probe base
  `16.06-16.68 / 15.06-15.16 / 14.27-14.30`, CPU probe head
  `14.98-16.06 / 14.86-15.06 / 14.21-14.27`; paired echo
  `13.18-16.81 / 14.47-15.29 / 14.10-14.39`.
- **Measurement methods:** callgrind client-phase instrumentation of the compiled
  `defuncEcho async` server at 64 connections x 32 rounds x 1024 bytes = 2,048 requests
  per label, workers 1/2/4/8, main and repeat labels (base main/repeat ports
  29101-29108, head main/repeat ports 29109-29116), using
  `bench/results/c275-profile-harness-3bd6967.sh cg`,
  `callgrind_annotate --inclusive=no --auto=no --threshold=100`,
  `callgrind_annotate --inclusive=yes --tree=both --auto=no --threshold=100` and
  `python3 bench/results/c275-buckets.py cg`; every label reports `UNACCOUNTED_IR=0`
  and `COMPLETENESS=ok`. Perf profiles are software `cpu-clock` samples at 999 Hz
  (`perf record -e cpu-clock -F 999`) over 64 x 8000 x 1024 = 512,000 requests per
  label (ports 29201-29208) through `bench/results/c275-profile-harness-3bd6967.sh
  perf`, `perf report --stdio --no-children --percent-limit 0 --sort symbol` and
  `c275-buckets.py perf`. The CPU-time probe runs 64 x 2000 x 1024 = 128,000 requests
  per row (ports 29301-29308) through `bench/results/c275-cpu-probe.py`, reading server
  CPU from `/proc/<pid>/task/*/stat` and client CPU from
  `resource.getrusage(RUSAGE_CHILDREN)`. The paired echo runs 64 x 2000 x 1024 =
  128,000 requests per arm for 5 cycles per worker (ports 29500/29520/29540/29560),
  alternating base-head on odd cycles and head-base on even cycles with a fresh server
  per arm, through `bench/results/lock-hotpath-harness-14a0ea4.sh paired`. No
  Node/Tokio/ceiling same-session sweep was run here.
- **Raw records:** setup/replay recipe, load ranges, commands and provenance are in
  [`bench/results/campaign-p280-f6d09da.md`](../bench/results/campaign-p280-f6d09da.md);
  callgrind totals, per-label attribution, caller arcs and complete bucket extracts in
  [`bench/results/callgrind-p280-f6d09da.txt`](../bench/results/callgrind-p280-f6d09da.txt);
  perf symbol tables and bucket lines in
  `bench/results/profile-p280-base-async-w{1,2,4,8}.txt` and
  `bench/results/profile-p280-head-async-w{1,2,4,8}.txt`; CPU rows in
  [`bench/results/cpu-p280-f6d09da.txt`](../bench/results/cpu-p280-f6d09da.txt); paired
  streams in [`bench/results/echo-p280-paired.txt`](../bench/results/echo-p280-paired.txt);
  formal-impact disposition in
  [`bench/results/p280-formal-impact.md`](../bench/results/p280-formal-impact.md); and
  the clean-tree verification receipt at
  [`bench/results/p280-clean-verify.txt`](../bench/results/p280-clean-verify.txt), which
  exists and records the clean no-git/no-`.lake` snapshot verification on the final
  reviewed bytes with 48 serial verification/selector steps (all exit 0), separate from
  this measurement capture. Raw callgrind
  dumps/annotations, perf `.data` files, logs and clean archives stayed in external
  scratch outside the repository:

```text
/home/maren/.omp/wt/dag-0.27.1-5e824a3-run/scratch/P280/base-f6d09da
/home/maren/.omp/wt/dag-0.27.1-5e824a3-run/scratch/P280/head-de2c552
/home/maren/.omp/wt/dag-0.27.1-5e824a3-run/scratch/P280/echo-client
/home/maren/.omp/wt/dag-0.27.1-5e824a3-run/scratch/P280/cg
/home/maren/.omp/wt/dag-0.27.1-5e824a3-run/scratch/P280/perf
/home/maren/.omp/wt/dag-0.27.1-5e824a3-run/scratch/P280/cpu
/home/maren/.omp/wt/dag-0.27.1-5e824a3-run/scratch/P280/echo
```

### P280.2 Callgrind profile and before/after instruction counts

The post-E276 base profile on `f6d09da` (main and repeat, 2,048 requests per label;
base binary `329a860d…`) is:

| Worker | Run | Total Ir | Ir/req | heap/refcount/GC | locks/syscalls | scheduler/executor | loop/libuv/FFI | other |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| w1 | main | 21,916,799 | 10,701.6 | 31.48% | 8.85% | 1.45% | 41.28% | 16.95% |
| w1 | repeat | 21,911,245 | 10,698.9 | 31.47% | 8.85% | 1.45% | 41.28% | 16.95% |
| w2 | main | 52,839,166 | 25,800.4 | 45.11% | 9.41% | 12.08% | 20.02% | 13.38% |
| w2 | repeat | 52,847,472 | 25,804.4 | 45.12% | 9.42% | 12.08% | 20.05% | 13.33% |
| w4 | main | 53,274,403 | 26,012.9 | 44.94% | 9.51% | 12.18% | 20.02% | 13.34% |
| w4 | repeat | 55,045,284 | 26,877.6 | 44.92% | 9.54% | 12.68% | 19.79% | 13.07% |
| w8 | main | 54,274,592 | 26,501.3 | 44.64% | 9.70% | 12.64% | 19.80% | 13.22% |
| w8 | repeat | 54,294,972 | 26,511.2 | 44.55% | 9.70% | 12.78% | 19.73% | 13.24% |

Base `f6d09da` w8 main attribution (self Ir unless noted; inclusive Ir from the tree
annotation): `lean_dec_ref_cold` 5,752,480 raw exact self (bucket row 5,759,392 =
5,752,480 plus 6,912 `lean_dec_ref_cold'2`; 10.61% bucket share), `lean_mark_mt`
5,323,984 (9.81%), `mi_free` 4,285,703 (7.90%), `lean_alloc_small_object_core`
2,644,893 (4.87%), `pthread_mutex_lock@@GLIBC_2.2.5` 1,246,092 (2.30%),
`popInject` lambda 888,792 (1.64%), `tryPushInjectRaw` lambda 788,992 (1.45%),
`tryPushInjectRaw` redArg inclusive 7,952,457 and `popInject` redArg inclusive
7,917,604, `lean_st_ref_swap` inclusive 5,521,798, `LaneProvenance.currentLane?`
inclusive 2,350,915 (4.33% of base total), `ctx_acquire` self 531,267,
`ctx_owner_check` 80,752, `ctx_release` 255,833 and `np_uv_ctx_wheel_wake` 647.
`UNACCOUNTED_IR=0` and `COMPLETENESS=ok` hold on every label; bucket shares are
instruction shares, not wall timing.

**Before/after deterministic callgrind table (base `f6d09da` vs head `de2c552`; 2,048
requests per label; `Ir/req` divides total Ir by 2,048; `% = (head - base) / base ×
100` on main Ir / repeat Ir):**

| Worker | Base main Ir | Base main Ir/req | Base repeat Ir | Base repeat Ir/req | Head main Ir | Head main Ir/req | Head repeat Ir | Head repeat Ir/req | Main % | Repeat % | Unit / construction |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | --- |
| w1 | 21,916,799 | 10,701.6 | 21,911,245 | 10,698.9 | 21,901,159 | 10,693.9 | 21,906,280 | 10,696.4 | -0.07% | -0.02% | % = (head − base) / base × 100 on main Ir / repeat Ir |
| w2 | 52,839,166 | 25,800.4 | 52,847,472 | 25,804.4 | 52,012,013 | 25,396.5 | 52,180,628 | 25,478.8 | -1.57% | -1.26% | % = (head − base) / base × 100 on main Ir / repeat Ir |
| w4 | 53,274,403 | 26,012.9 | 55,045,284 | 26,877.6 | 52,507,892 | 25,638.6 | 52,541,253 | 25,654.9 | -1.44% | -4.55% | % = (head − base) / base × 100 on main Ir / repeat Ir |
| w8 | 54,274,592 | 26,501.3 | 54,294,972 | 26,511.2 | 53,347,574 | 26,048.6 | 53,767,747 | 26,253.8 | -1.71% | -0.97% | % = (head − base) / base × 100 on main Ir / repeat Ir |

- **Repeated-run ranges (total Ir, main–repeat):** w1 base 21,911,245–21,916,799 vs
  head 21,901,159–21,906,280; w2 base 52,839,166–52,847,472 vs head
  52,012,013–52,180,628; w4 base 53,274,403–55,045,284 vs head
  52,507,892–52,541,253; w8 base 54,274,592–54,294,972 vs head 53,347,574–53,767,747.
  All eight head labels are lower than both corresponding base labels in their worker
  pair.
- **Key w8 attribution changes (`f6d09da` -> `de2c552`, main):** `lean_mark_mt` self
  5,323,984 -> 4,123,259 (-22.55%); `lean_dec_ref_cold` self 5,752,480 -> 5,256,621
  (-8.62%); `tryPushInjectRaw` lambda self 788,992 -> 531,586 (-32.62%);
  `popInject` lambda self 888,792 -> 660,550 (-25.68%); `tryPushInjectRaw` redArg
  inclusive 7,952,457 -> 7,536,007; `popInject` redArg inclusive 7,917,604 ->
  7,524,923; `lean_st_ref_swap` inclusive 5,521,798 -> 4,320,998 (-21.75%);
  `lean_st_ref_get` self 462,759 -> 461,475; `Deque.push` 295,221 -> 294,914,
  `Deque.pop` 522,050 -> 521,768, `stealInto` 271,380 -> 270,060. The head adds the
  named private helpers `InjectCell.withLock` self 116,910 (inclusive 7,026,977, 4,337
  calls), `InjectCell.atomicallyOnceHot` self 2,379 (46 calls) and
  `InjectCell.atomicallyBoth` self 150 (3 calls); the base's
  `Std_Mutex_atomically` `pushItems` (235,895 self) and `OwnerToken_mint` (308,495
  self) wrappers are replaced. Bucket totals at w8 main move from heap/refcount/GC
  24,227,672 -> 22,913,905, locks/syscalls 5,264,244 -> 4,679,531, scheduler/executor
  6,861,389 -> 6,643,493, loop/libuv/FFI 10,746,442 -> 10,766,799 and other 7,174,845
  -> 8,343,846; the `other` rise is the private lock-wrapper call overhead
  (`lean_apply_1`, `lean::fix_args`), while total Ir falls. `LaneProvenance.currentLane?`
  remains inclusive 2,350,915 -> 2,316,169 at w8 main (4.34% of head total; self
  118,244, 4,223 calls), and `ctx_acquire`/`ctx_owner_check`/`ctx_release` are
  531,267 -> 534,108, 80,752 -> 84,296 and 255,833 -> 255,918 self.
- **Decision (keep):** the deterministic instruction totals fall for all workers, so
  keep the hot/cold split. The paired outcomes below are printed with their ranges and
  no throughput or wall-clock speedup is claimed; the decision rests on deterministic
  instruction reduction, not timing. All labels report `UNACCOUNTED_IR=0` and
  `COMPLETENESS=ok`.

### P280.3 Perf cpu-clock shares and CPU-time probe

Perf shares are user-space self-time percentages from `perf report --stdio
--no-children --percent-limit 0 --sort symbol` (software `cpu-clock` at 999 Hz,
512,000 requests per label); they are not paired ratios. Full symbol tables and bucket
lines are in the eight `profile-p280-*` files.

| Worker | Side | Samples (server log exact; report print) | heap/refcount/GC | locks/syscalls | scheduler/executor | loop/libuv/FFI | other |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: |
| w1 | base | 710 | 26.48% | 35.49% | 0.00% | 30.65% | 7.30% |
| w1 | head | 794 | 19.91% | 37.29% | 0.64% | 30.82% | 11.49% |
| w2 | base | 4519 (4K) | 39.89% | 24.28% | 9.77% | 15.72% | 10.21% |
| w2 | head | 4916 (4K) | 43.01% | 18.90% | 11.43% | 15.99% | 10.53% |
| w4 | base | 7028 (7K) | 37.07% | 25.00% | 10.92% | 16.96% | 9.95% |
| w4 | head | 6997 (6K) | 34.24% | 25.94% | 15.75% | 14.92% | 8.98% |
| w8 | base | 13839 (13K) | 32.83% | 28.52% | 14.44% | 16.32% | 7.96% |
| w8 | head | 11617 (11K) | 30.94% | 28.10% | 18.90% | 14.77% | 7.36% |

Top self-time symbols at w8 are `lean_dec_ref_cold` 6.66% base -> 7.19% head,
`__GI___lll_lock_wake` 6.25% -> 6.63%, `syscall` 4.60% -> 4.61%, `lean_st_ref_get`
4.21% -> 4.36%, `mi_free` 4.26% -> 3.95%, `pthread_mutex_lock@@GLIBC_2.2.5` 2.23% ->
3.60%, the `carrierShift` repeat loop 2.91% -> 3.49%, `popInject` redArg 2.29% ->
3.44%, `lean_alloc_small_object_core` 4.64% -> 3.34% and `__GI___lll_lock_wait`
2.96% -> 3.18%. Perf profiles are user-space self-time samples only (no callgraph, no
kernel stacks) with `perf_event_paranoid=2`; shares are illustrative and are not paired
ratios.

The CPU-time probe runs 128,000 requests per row and reads server CPU from
`/proc/<pid>/task/*/stat`; `server us/request = server CPU s / 128,000 requests × 10^6`
and `requests/s = 128,000 requests / client elapsed time`. These are single-session
probe rows, not paired ratios and not a throughput claim.

| Worker | Side | wall (s) | server CPU (s) | server us/request | client CPU (s) | requests/s |
| --- | --- | ---: | ---: | ---: | ---: | ---: |
| w1 | base | 0.880 | 0.570 | 4.45 | 0.733 | 145,569.1 |
| w1 | head | 0.822 | 0.540 | 4.22 | 0.694 | 155,873.7 |
| w2 | base | 1.370 | 1.470 | 11.48 | 0.765 | 93,478.9 |
| w2 | head | 1.309 | 1.320 | 10.31 | 0.795 | 97,854.7 |
| w4 | base | 1.581 | 2.570 | 20.08 | 0.801 | 80,986.7 |
| w4 | head | 1.463 | 2.390 | 18.67 | 0.775 | 87,529.6 |
| w8 | base | 1.988 | 4.780 | 37.34 | 0.802 | 64,429.7 |
| w8 | head | 2.246 | 5.160 | 40.31 | 0.925 | 57,005.5 |

The head w8 CPU probe row is above base on that single session (40.31 vs 37.34
µs/request) while the deterministic callgrind Ir is lower; it is a single-session
shared-host reading, not a paired ratio or threshold.

### P280.4 Paired interleaved echo

Paired base/head echo runs 5 cycles per worker at 64 connections x 2,000 rounds x
1,024 bytes = 128,000 requests per arm in alternating base-head/head-base order with a
fresh server per arm, base binary `f6d09da` against head binary `de2c552`.
`headOverBase` is dimensionless (`×`) and equals `head RPS / base RPS per cycle`; its
median and range are over the five cycle multipliers. Base and head RPS medians and
ranges are in requests/s from the raw pair arms.

| Worker | headOverBase cycles | Median headOverBase | Range headOverBase | Base RPS median [range] | Head RPS median [range] | Unit / construction |
| --- | --- | ---: | --- | --- | --- | --- |
| w1 | 0.7027, 0.7750, 1.1750, 0.8355, 1.2681 | 0.8355 | 0.7027–1.2681 | 146,013.3 [121,011.6–157,396.3] | 123,316.5 [110,595.0–153,454.3] | ×; head RPS / base RPS per cycle |
| w2 | 0.9958, 1.6826, 1.2789, 0.7886, 1.1947 | 1.1947 | 0.7886–1.6826 | 79,246.7 [43,862.9–86,257.9] | 73,804.0 [62,497.7–98,214.9] | ×; head RPS / base RPS per cycle |
| w4 | 0.9661, 1.2433, 1.0620, 0.9642, 1.2701 | 1.0620 | 0.9642–1.2701 | 67,652.0 [59,938.1–76,304.4] | 73,575.4 [64,667.1–85,752.5] | ×; head RPS / base RPS per cycle |
| w8 | 1.0908, 1.0201, 0.9260, 1.0484, 1.0271 | 1.0271 | 0.9260–1.0908 | 62,422.3 [52,425.9–69,732.7] | 64,113.1 [57,184.4–66,123.9] | ×; head RPS / base RPS per cycle |

Every range crosses 1 on the shared host; the paired sweep is not a timing threshold and
no throughput or wall-clock speedup is claimed from it. No Node/Tokio/ceiling
same-session echo sweep was run for P280.

### P280.5 Semantics, formal impact and focused controls

- **Preserved semantics and formal impact:** the change is private to
  `LeanIn/Sched/Executor.lean` (`5e1ffca5…`): the public `InjectState` structure remains
  declared unchanged, every public declaration and signature is unchanged, and no C
  export, Lean extern, native primitive, model declaration or proof file changed. The
  hot/cold partition uses one `Std.BaseMutex` per shared cell, keeping the single
  critical section and lock order; every push/pop/wake/park/stop/owner-poll/completion/
  snapshot transaction and every mirror store, `notifyOne`/`notifyAll`, pinned-cell call
  and installed `carrierWake` call keeps its existing position. The formal-impact
  disposition in [`bench/results/p280-formal-impact.md`](../bench/results/p280-formal-impact.md)
  has three `semantics preserved + matching controls` rows for `LeanIn/Sched/Executor.lean`
  on `wake-waiter`, `owner-stop-close-drain` and `handoff`, with the mapped scenario
  evidence tokens; unmapped test, contract, documentation and measurement paths
  (`LeanIn/Test/Control.lean`, `LeanIn/Exe/Controls.lean`, the lock-executor-hotpath
  and dogfood-census contract files, `docs/PERFORMANCE.md` and the P280
  `bench/results/` records) carry no row.
- **Focused checks run for this record (all serial through `systemd-run --user --scope -p
  MemoryMax=16G -p MemorySwapMax=0`):**
  - `nix develop -c bash tests/formal-impact-contract.sh FI1` — exit 0;
    `fi1` affirmative, map-closure (`surfaces=6`, `obligations=8`,
    `modelDeclarations=2975`, `contractRefs=27`), primitive-registry
    (`cPrimitives=241`, `leanPrimitives=233`, `registryRows=241`, `exactEquality=1`)
    and negative/acceptance controls accepted.
  - `nix develop -c bash tests/formal-impact-contract.sh FI2` — exit 0;
    `fi2|role=summary|controls=27|status=accepted|done=1`.
  - `nix develop -c bash tests/formal-impact-contract.sh dispose --changed <each
    changed path from the base diff and new bench/results records> --disposition
    bench/results/p280-formal-impact.md` — exit 0; `mappedPairs=3` for
    `LeanIn/Sched/Executor.lean` on `wake-waiter`, `owner-stop-close-drain` and
    `handoff`, all other changed paths accepted as `unrelated`.
  - `nix develop -c bash tests/lock-executor-hotpath-contract.sh EVIDENCE` — exit 0;
    `EVIDENCE: Then holds — evidence pin checked bench/results/lock-hotpath-14a0ea4.txt,
    bench/results/campaign-lock-hotpath-14a0ea4.md,
    bench/results/lock-hotpath-harness-14a0ea4.sh and docs/PERFORMANCE.md`.
  - `nix develop -c bash tests/echo-allocation-contract.sh EA1` — exit 0;
    `echo-allocation-contract: EA1 ok: numberedSections=20/20 heading=A255 metadata=12/12
    subsections=6/6 asyncRows=12/12 asyncSymbolTables=3/3 awaitMetrics=6/6
    awaitSymbols=10/10 perAwait=12/12 pairedCycles=6/6 pairedLoads=6/6 residualRows=12/12
    commands=17/17 rawFiles=31/31`.
  - `nix develop -c bash tests/machine-direct-connection-contract.sh MD7` — exit 0;
    `MD7 Then holds - docs/interface io rows and direct/VM contracts,
    async-guide/spec/07 surfaces, cancellation scoped wording, PERFORMANCE §1-§20
    structure, §17 and §18 metadata/tables/invocations/decision/limits, §19
    heading/subsection order and §20 heading/order pinned by text identity`.
- **Recorded observations on the `de2c552` production/control bytes:** the focused
  lock-path controls recorded on those bytes were green: `PARSER` exit 0 (6 canonical
  records plus PWC4 accepted, 58 near-misses rejected), `LH1`–`LH6` via `all` exit 0,
  `LH6` exit 0, no-git `SCOPE` exit 0, `tests/carrier-snapshot-contract.sh CS3` exit 0
  and `tests/dogfood-census-contract.sh DC1` exit 0 (`M1=209 M2=199 M3a=675 M3b=429`).
  The full serial clean-tree selector sweep on the final reviewed bytes — covering
  `LH1`–`LH6`, `SD9`/`SD18`, `PWC3`/`PWC4`, lane-integration `LI1`/`LI2`,
  caller-multicarrier `CMS1`/`CMS2`, executor `SC17`/`SC18`/`SC22`, `TO1`, carrier
  snapshot `CS1`–`CS3`, formal-impact `FI1`/`FI2`/`dispose`, dogfood census `DC1`–`DC5`,
  echo allocation `EA1` and machine-direct `MD7` — is recorded in the clean-tree
  verification receipt [`bench/results/p280-clean-verify.txt`](../bench/results/p280-clean-verify.txt)
  (48 serial selector/verification steps, all exit 0, on the final reviewed bytes),
  separate from this measurement capture; the six focused checks listed as run above are
  the measurement-record checks. Checks not listed as run in the receipt or above are
  not claimed here.

### P280.6 Required prior evidence, decision, next-bottleneck note, trigger and limits

- **Required prior-evidence citations and scope:** C275, measured on `3bd6967`, records
  w8 async server CPU `5.31→44.30 µs/request` and callgrind Ir `10,698→33,862`
  Ir/request (C275 §20.4–§20.5). E276, measured on base `eece6363` and head source at
  `425a9b5`, records w8 caller Ir main `−21.08%` / repeat `−19.55%` and w4
  `−8.38%` / `−9.14%`, with no wall-clock claim. External downstream context from
  `sc-http-lean` `h2-shared-n` reports medians `23.3k` at n=1, `29.4k` at n=2, `28.7k`
  at n=4 and `13.4k` at n=8; that is reported external downstream context only — its
  commit, host and measurement conditions are not available in this repository and it
  was not locally re-measured here, so no local commit attribution or cross-run
  comparison is made for those medians.
- **Decision:** keep the hot/cold split. Every deterministic callgrind label is lower at
  head `de2c552` than base `f6d09da` (w1 -0.07%/-0.02%, w2 -1.57%/-1.26%, w4
  -1.44%/-4.55%, w8 -1.71%/-0.97% main/repeat; table in P280.2), with the largest
  absolute reduction w8 main -927,018 Ir and the expected `lean_mark_mt` /
  `lean_dec_ref_cold` / lambda reductions. The paired medians and ranges in P280.4 are
  printed as observed and all ranges cross 1 on the shared host; no throughput speedup,
  wall-clock claim or timing threshold is made. The keep decision rests on the
  deterministic instruction reduction.
- **Next-bottleneck decision note (head `de2c552` measurements):** at head w8 the
  named residual costs are the per-push `LaneProvenance.currentLane?` global
  `Std.Mutex (List LaneEntry)` lookup (inclusive 2,316,169 Ir / 4.34% of 53,347,574;
  self 118,244, 4,223 calls; its lambda/boxed/mutex helper symbols total 798,147
  self Ir, 916,391 including the entry symbol), residual shared-inject work
  (`tryPushInjectRaw` redArg inclusive 7,536,007;
  `popInject` redArg inclusive 7,524,923; lambda self 531,586 and 660,550), per-item
  refcount/marking/allocation (`lean_mark_mt` self 4,123,259 / 7.73%,
  `lean_dec_ref_cold` self 5,256,621 / 9.85%, `mi_free` 4,450,072 / 8.34%,
  `lean_alloc_small_object_core` 2,635,639 / 4.94%, `lean_alloc_object` 606,411,
  `Deque.push` 294,914, `Deque.pop` 521,768, `stealInto` 270,060) and the
  cross-carrier loop-context handoff residual (`ctx_acquire` self 534,108 / inclusive
  588,270, 14,922 calls; `ctx_owner_check` 84,296 / 87,356; `ctx_release` 255,918 /
  255,918; `np_uv_ctx_wheel_wake` 1,941 / 15,757; `CarrierLoop.driveOnce` self 108,227 /
  inclusive 24,466,540; `carrierShift` 842,604). **Chosen next target:** reduce or avoid
  the per-push `LaneProvenance.currentLane?` global mutex lookup on the
  `Runtime.sharedPush` path, then bound the residual shared-inject per-item
  refcount/marking and Deque/Task allocation work. C275's `#261` slice B (per-awaited
  raw-op stop/cancel/IO.Ref churn) remains relevant to CPS/H2 served paths — async
  stop/cancel symbols are each <0.1% of total self Ir (combined 0.13–0.32%) and the raw
  take/register chain stays at 4,160 calls each across w1–w8, while cps-w1 main
  stop/cancel symbols are about 6.6% and cps-w8 scheduler/executor is 17.14% — and
  `#188` remains the deeper design-first machine-entry executor substrate follow-up;
  revisit `#188` if the bounded lane-lookup and per-item slices leave the penalty or
  when trusted-base alignment becomes the priority. No next-target code is changed in
  this record.
- **Remeasurement trigger:** re-measure these P280 rows on a fresh clean base/head
  archive pair whenever `LeanIn/Sched/Executor.lean` shared-cell fields or
  transactions, the private `InjectCell` helpers, `Std.BaseMutex`/`IO.Ref` usage,
  Deque/inject mirror paths, `LaneProvenance` or `Runtime.sharedPush`, `defuncEcho`
  async/echo paths, or the committed harnesses change, and before adopting changes
  that rely on these rows. These rows describe only measured base `f6d09da` and head
  `de2c552` bytes.
- **Limits:** measurements ran on shared host `guanyin` with other jobs active (load
  ranges in P280.1 overlap across arms) and no CPU pinning; all traffic is loopback
  `127.0.0.1`; no cloud worker or second host was used. Callgrind covers 2,048 requests
  per label in the client phase only (client excluded), multi-carrier scheduling is
  nondeterministic across carriers (repeat totals and caller-arc counts vary a few
  percent; base w4 repeat 55,045,284 vs main 53,274,403), instruction shares are not
  wall timing, and inclusive Ir spans overlap callees and are not additive. The bucket
  extractor merges callgrind `'2` suffix aliases in its TOP_SELF/TOP_BY_BUCKET/CALLERS
  rows (base w8 `lean_dec_ref_cold` bucket self 5,759,392 includes 6,912 from
  `lean_dec_ref_cold'2`; raw exact self in the per-symbol attribution is 5,752,480).
  Perf cpu-clock samples are user-space self-time symbols only (999 Hz, no callgraph,
  no kernel stacks, `perf_event_paranoid=2`) and shares are not paired ratios. CPU-time
  probe rows are single-session readings at 128,000 requests, not paired ratios; the
  head w8 row is above base on that single session. Paired echo uses 5 cycles per
  worker and reports ranges; all ranges cross 1 on this host, no cross-run ratio is
  computed, no single-session speedup is claimed and no timing threshold is asserted;
  no Node/Tokio/ceiling same-session sweep was run here. The head w1 rows are lower by
  only 0.07% main / 0.02% repeat; that tiny delta is not treated as a speedup claim.

## P292: pinned owner-lane measurement campaign (measured on `2119db6`, bases `260dfda` and `d90ca0e`)

### P292.1 Provenance, sources, instruments and build shape

The measured code commit is `2119db604f0b520f0bc17d962f4838e32d46fd28` (`2119db6`).
The S1/C2 base is `260dfda1988fcfa342b0ff178bab494389675663` (`260dfda`); the
S2/C4 base is `d90ca0e3f1e9e9a5de3e66c8f8b666367389c473` (`d90ca0e`). The
measurements were taken on 2026-12-21 UTC (campaign 02:54Z–03:22Z; clean builds
02:24Z–02:50Z) on shared host x86_64 Linux, 32 CPUs, valgrind 3.27.1
(`callgrind_annotate` 3.27.1) and Lean 4.35.0. Host load average ranges were S1
1.63–2.06, S2 1.52–2.02, S3 2.02–7.39 and S4 1.97–2.93.

Clean base and head archives were extracted with `git archive` under external
scratch with no warm `.lake`; measurement sources were copied into each archive
before a clean build. All builds, compiles and measurement chunks ran under the
single lock `flock -x /tmp/maren-heavy-build.lock` with one `nix develop` shell
per series and the lock released between chunks. The measurement sources
committed alongside this record are
`tests/pinned-owner-lane/OWN1-measure.lean`,
`tests/pinned-owner-lane/OWN2-measure.lean`,
`tests/pinned-owner-lane/OWN5-measure.lean` and
`tests/pinned-owner-cell/OC-measure.lean`. Raw `.cg` and `.annot` files were
external scratch and are not committed; temporary archives, scratch binaries and
objects under the external scratch directory were removed after the runs. Every
reported measurement run exited 0 and printed its expected single record line.

Build and compile shape (base archives built `controls`; head built
`controls LeanIn:static pinned_cell` and compiled all four measurement sources):

```bash
git -C <worktree> archive <commit> | tar -x -C <archive>
flock -x /tmp/maren-heavy-build.lock bash -c 'cd <archive> && nix develop -c lake build controls'
flock -x /tmp/maren-heavy-build.lock bash -c 'cd <archive> && nix develop -c bash -c "set -e; lake build controls LeanIn:static pinned_cell
  bash <compile-send.sh> <archive> <source> <tag> <tag>-own <peer>
  bash <compile-oc.sh> <archive> <source> <tag>-oc"'
```

`compile-send.sh` builds `lp-atomic.so` from `AtomicUInt64.c.o.export`,
`libnetuv.a` and `-luv`, prepares a link response from `controls.rsp`
(excluding `LeanIn/Exe/Controls.c.o.export`, appending the standard 13
runtime/sched exported objects when absent), compiles the source with
`lake env lean --load-dynlib=<lp-atomic.so> --stdin -c`, and links with
`lake env leanc` plus `OWN1-peer.o` where used; `base260` OWN1 links without a
peer object because that pre-S1 archive has no `OWN1-peer.c`. `compile-oc.sh`
compiles `OC-driver.c` with `cc -c -O2 -fPIC -pthread`, compiles the Lean source
with `lake env lean --stdin -c`, and links with `lake env leanc -L .lake/build/lib
-lleanin_LeanIn -lpinned_cell -lnetuv...` following the
`pinned-owner-cell-contract.sh` recipe.

Instruction runs used whole-process callgrind in the exact shape
`valgrind --tool=callgrind --quiet --callgrind-out-file=<out> <binary> measure ...`,
followed by `callgrind_annotate --auto=no --threshold=100 <file.cg> > <file.annot`;
S4 additionally ran `callgrind_annotate --auto=no --threshold=100 --inclusive=yes`
to produce `.incl.annot`. Ir totals are the first `PROGRAM TOTALS` row of the
annotated file; call-arc counts are the `calls=` records of the `.cg` file;
function self/inclusive rows are read from the annotated files. Symbol matching
in tables is labelled (`Std_Mutex*`, `Std_Condvar*`) because mangled/helper
symbols with those substrings include runtime helpers; exact primary API symbols
are named where quoted.

### P292.2 S1/C2 — Pinned combinator inlining (base `260dfda` vs head `2119db6`)

Head `2119db6` then carried `@[inline]` on the `Pinned` helpers. This is the
evaluated-only historical record: the paired measurement observed an increase,
the attributes were rejected, and this change removes them, so final
`LeanIn/Runtime/Net.lean` carries no `@[inline]` on `ofRun`, `run`, `ret`,
`bind`, `fail` or `handle` and matches base `260dfda` attributes. No threshold
or ratio claim is asserted beyond the observed paired samples.

Command shape per pair (three callgrind pairs, each under one lock hold; all
N=0/N=10000 runs in the ordered sequence below; the wall measurement was five
alternating base/head direct runs at N=10000 in one host chunk):

```bash
for pair in 1 2 3; do
  for n in 0 10000; do
    for side in base head; do
      valgrind --tool=callgrind --quiet --callgrind-out-file=<out>/s1/${side}-${n}-${pair}.cg \
        <scratch>/${side}-own1 measure $n
    done
  done
  for n in 0 10000; do for side in base head; do
    callgrind_annotate --auto=no --threshold=100 <out>/s1/${side}-${n}-${pair}.cg \
      > <out>/s1/${side}-${n}-${pair}.annot
  done; done
done
```

Raw callgrind totals and slopes (all three pairs):

| pair | side | Ir(0) | Ir(10000) | slope Ir/step | `Pinned_bind` calls/step | `Pinned_ret` calls/step | `alloc_closure`/step | `alloc_small`/step |
|---|---|---:|---:|---:|---:|---:|---:|---:|
| 1 | base | 3,728,934 | 26,003,813 | 2227.49 | 1.000 | 1.000 | 1.000 | 1.0004 |
| 1 | head | 3,730,132 | 47,949,232 | 4421.91 | 0.000 | 0.000 | 3.000 | 1.0045 |
| 2 | base | 3,728,934 | 26,006,568 | 2227.76 | 1.000 | 1.000 | 1.000 | 1.0005 |
| 2 | head | 3,733,244 | 47,933,839 | 4420.06 | 0.000 | 0.000 | 3.000 | 1.0004 |
| 3 | base | 3,728,934 | 26,003,385 | 2227.45 | 1.000 | 1.000 | 1.000 | 1.0004 |
| 3 | head | 3,730,132 | 47,930,727 | 4420.06 | 0.000 | 0.000 | 3.000 | 1.0004 |

- Base `Pinned_bind`/`Pinned_ret` call arcs are primary
  `...Pinned_bind___redArg` 1/step and `...Pinned_ret___redArg` 1/step; at head
  both symbols are absent/folded (0 arcs; inlined into the workload's recursive
  chain). `lean_alloc_closure` rises from 1/step base to 3/step head;
  `lean_alloc_small_object_core` is about 1.00/step both sides (base
  10,004–10,005 per 10,000, head 10,004–10,045 per 10,000).
- Head slope is about 4420–4422 Ir/step (`4420.06–4421.91`) versus base about
  2227–2228 Ir/step (`2227.45–2227.76`), about 1.98× in this instrument. The
  head instrument records also carry larger `ns` inside callgrind (base N=10000
  about 136–138 ms versus head about 222–234 ms), consistent with more
  instructions, but callgrind is not a wall-time instrument.

Wall measurement (five alternating base/head pairs, N=10000, same host chunk):

| pair | base ns | head ns | head−base ns |
|---:|---:|---:|---:|
| 1 | 4,386,373 | 11,407,274 | +7,020,901 |
| 2 | 4,520,279 | 9,778,984 | +5,258,705 |
| 3 | 5,384,775 | 10,201,438 | +4,816,663 |
| 4 | 3,969,329 | 10,877,786 | +6,908,457 |
| 5 | 5,236,713 | 9,674,815 | +4,438,102 |

- **Decision (reject; removed):** the observed head codegen increased
  whole-process Ir/step (about 1.98×) and wall time (about 2.2×;
  base 3.97–5.38 ms versus head 9.67–11.41 ms at N=10000) on the defined
  recursive `Pinned.bind`/`Pinned.ret` chain workload, and the `@[inline]`
  attribute folded `Pinned_bind`/`Pinned_ret` symbols but raised
  `lean_alloc_closure` from 1 to 3 per step in this binary. The attributes are
  rejected and removed in this change; the final code has none. This is
  evaluated-only and inconclusive for other `Pinned` shapes, with no threshold,
  ratio or cross-invocation claim asserted.
- **Limits:** shared-host load 1.63–2.06; whole-process Ir includes process
  startup and loop/executor scaffolding; callgrind serialization and no cache
  model; wall samples are paired in one host chunk only.

### P292.3 S2/C4 — no-controls receive fast path (base `d90ca0e` vs head `2119db6`)

Command chunk per pair (exact order per pair: default N=0 base/head, default
N=1000 base/head, armed N=1000 head/base):

```bash
for pair in 1 2 3; do
  for n in 0 1000; do for side in base head; do
    valgrind --tool=callgrind --quiet --callgrind-out-file=<out>/s2/${side}-default-${n}-${pair}.cg \
      <scratch>/${side}-own2 measure $n default
  done; done
  for side in head base; do
    valgrind --tool=callgrind --quiet --callgrind-out-file=<out>/s2/${side}-armed-1000-${pair}.cg \
      <scratch>/${side}-own2 measure 1000 armed
  done
  for f in <out>/s2/*-${pair}.cg; do
    callgrind_annotate --auto=no --threshold=100 "$f" > "${f%.cg}.annot"
  done
done
```

Raw `PROGRAM TOTALS` Ir:

| pair | base default 0 | base default 1000 | head default 0 | head default 1000 | head armed 1000 | base armed 1000 |
|---:|---:|---:|---:|---:|---:|---:|
| 1 | 169,710,387 | 244,964,964 | 169,711,952 | 229,406,876 | 261,288,089 | 261,916,441 |
| 2 | 169,771,686 | 244,967,393 | 169,777,507 | 229,403,983 | 261,354,553 | 261,913,819 |
| 3 | 169,706,123 | 245,030,302 | 169,715,062 | 229,337,049 | 261,362,901 | 261,913,448 |

Default paired slopes: pair 1 base 75,254.58 versus head 59,694.92 Ir/request
(delta −15,559.66); pair 2 base 75,195.71 versus head 59,626.48
(delta −15,569.23); pair 3 base 75,324.18 versus head 59,621.99
(delta −15,702.19).

Default symbol slopes per request (call-arc delta /1000; the self Ir column is
the total self Ir change of annotated rows naming `PinnedConn_recvWith_x3f`
helpers):

| pair | side | `Std_Mutex_new` | `Std_Condvar*` rows | `lean_io_condvar_new` | `lean_io_basemutex_new` | `pthread_mutex_lock` | `alloc_closure` | `alloc_small` | `recvWith?` helper self Ir |
|---|---|---:|---:|---:|---:|---:|---:|---:|---:|
| 1 | base | 3.000 | 2.000 | 1.000 | 3.000 | 49.001 | 2.000 | 168.005 | 4305.99 |
| 1 | head | 2.000 | 0.000 | 0.000 | 2.000 | 36.001 | 2.000 | 140.006 | 56.00 |
| 2 | base | 3.000 | 2.000 | 1.000 | 3.000 | 49.004 | 2.000 | 168.027 | 4305.99 |
| 2 | head | 2.000 | 0.000 | 0.000 | 2.000 | 36.001 | 2.000 | 140.005 | 56.00 |
| 3 | base | 3.000 | 2.000 | 1.000 | 3.000 | 49.001 | 2.000 | 168.006 | 4305.99 |
| 3 | head | 2.000 | 0.000 | 0.000 | 2.000 | 36.001 | 2.000 | 140.004 | 56.00 |

- Attribution from `.cg` call arcs (pair 1): base has
  `PinnedConn_recvWith_x3f___lam__31 -> l_Std_Mutex_new___redArg` 1,000 calls
  and 1 fresh New/request with general arbitration rows; head has 0
  `Std_Mutex_new`/`Std_Condvar` calls from `recvWith?`, and 1,000 calls to
  `PinnedConn_fastControlledRecv` and its helper rows. The remaining 2.000
  `Std_Mutex_new` and 2.000 `lean_io_basemutex_new` per request in head (and 2
  of 3 in base) are `Task.Cancel.mint -> l_Std_Mutex_new___redArg` 2,000 calls
  from the compiled machine `route.awaitOp` scaffold, present on both sides.
  Base `Std_Condvar*` rows (2,000 arcs/1000 = 1 wait pair/request) and
  `lean_io_condvar_new` 1,000/1000 are absent in head.

Armed raw counts at N=1000 (no armed N=0 run in the defined instrument;
per-request raw is approximately count/1000; subtract the same-side default N=0
floor for an approximate per-request slope):

| pair | side | Ir | `Std_Mutex_new` | `Std_Condvar*` rows | `lean_io_condvar_new` | `lean_io_basemutex_new` | `pthread_mutex_lock` | `alloc_closure` | `alloc_small` |
|---|---|---:|---:|---:|---:|---:|---:|---:|---:|
| 1 | head | 261,288,089 | 5056 | 2000 | 1005 | 5058 | 57246 | 2008 | 540880 |
| 1 | base | 261,916,441 | 5056 | 2000 | 1005 | 5058 | 57249 | 2008 | 540903 |
| 2 | head | 261,354,553 | 5056 | 2000 | 1005 | 5058 | 57246 | 2008 | 540880 |
| 2 | base | 261,913,819 | 5056 | 2000 | 1005 | 5058 | 57246 | 2008 | 540881 |
| 3 | head | 261,362,901 | 5056 | 2000 | 1005 | 5058 | 57249 | 2008 | 540903 |
| 3 | base | 261,913,448 | 5056 | 2000 | 1005 | 5058 | 57249 | 2008 | 540902 |

- Default N=0 floor: 53 `Std_Mutex_new`, 55 `lean_io_basemutex_new`, 245
  `pthread_mutex_lock`, 8 `alloc_closure`, about 330,855 `alloc_small`. Armed
  N=1000 has about 5.056 `Std_Mutex_new` raw per request (about 5.00 after
  floor), 2.000 `Std_Condvar*` wait rows/request and 1.000
  `lean_io_condvar_new`/request on both sides, confirming the armed control
  exercises the general mutex/condvar path non-vacuously and that head rows for
  that control differ negligibly.
- **Decision (keep):** the no-controls fast path is beneficial on this
  workload: head default reduces Ir/request by about 15.56k (about 20.7% of the
  base default slope) and removes the per-request `recvWith?` fresh
  mutex/condvar (1 `Std_Mutex_new`, 1 `lean_io_condvar_new`, 2 `Std_Condvar*`
  wait rows, 1 `lean_io_basemutex_new`, about 13 `pthread_mutex_lock` and about
  28 `lean_alloc_small_object_core` per request). Outcomes were identical
  `.ok (some (some [byte]))` ×N and `received=N` for every run; armed remains
  non-vacuous with fresh lock/condvar work both sides. No threshold asserted.
- **Limits:** shared-host load 1.52–2.02; no armed N=0 run was taken (armed
  N=1000 raw counts are reported against the default N=0 floor); compiled
  `route.awaitOp` adds 2 `Task.Cancel.mint` mutex creations and 2
  `alloc_closure` per request on both sides (the remaining 2 `Std_Mutex_new`
  per request are harness scaffold, present both sides), so table slopes are
  whole-process rather than pure receive-engine cost; callgrind serialization;
  the instrument is instruction counts, not time.

### P292.4 S3/C5 — direct owner-lane send vs awaited send (head `2119db6`)

Command chunk per pair (mode order per `(pair,n)` group: `direct-byte
pinned-byte machine-byte direct-vector pinned-vector machine-vector`):

```bash
for pair in 1 2 3; do
  for n in 0 1000; do
    for mode in direct-byte pinned-byte machine-byte direct-vector pinned-vector machine-vector; do
      valgrind --tool=callgrind --quiet --callgrind-out-file=<out>/s3/${mode}-${n}-${pair}.cg \
        <scratch>/head-own5 measure $n $mode
    done
  done
  for f in <out>/s3/*-${pair}.cg; do
    callgrind_annotate --auto=no --threshold=100 "$f" > "${f%.cg}.annot"
  done
done
```

Raw `PROGRAM TOTALS` Ir and slopes (all N=1000-send runs completed
`sent=1000|done=1`; N=0 runs `sent=0|done=1`):

| pair | mode | Ir(0) | Ir(1000) | slope Ir/send |
|---|---|---:|---:|---:|
| 1 | direct-byte | 170,084,549 | 234,140,855 | 64,056.31 |
| 1 | pinned-byte | 170,015,947 | 222,896,184 | 52,880.24 |
| 1 | machine-byte | 170,052,845 | 247,005,703 | 76,952.86 |
| 1 | direct-vector | 170,014,267 | 233,696,543 | 63,682.28 |
| 1 | pinned-vector | 170,084,445 | 222,929,755 | 52,845.31 |
| 1 | machine-vector | 170,119,437 | 246,506,173 | 76,386.74 |
| 2 | direct-byte | 170,017,596 | 234,185,254 | 64,167.66 |
| 2 | pinned-byte | 170,084,948 | 222,891,580 | 52,806.63 |
| 2 | machine-byte | 170,049,881 | 247,068,065 | 77,018.18 |
| 2 | direct-vector | 170,079,860 | 233,661,457 | 63,581.60 |
| 2 | pinned-vector | 170,019,141 | 222,988,148 | 52,969.01 |
| 2 | machine-vector | 170,057,626 | 246,562,666 | 76,505.04 |
| 3 | direct-byte | 170,073,107 | 234,221,171 | 64,148.06 |
| 3 | pinned-byte | 170,083,175 | 222,959,463 | 52,876.29 |
| 3 | machine-byte | 170,046,832 | 247,010,112 | 76,963.28 |
| 3 | direct-vector | 170,013,244 | 233,630,385 | 63,617.14 |
| 3 | pinned-vector | 170,081,886 | 222,926,997 | 52,845.11 |
| 3 | machine-vector | 170,052,253 | 246,497,483 | 76,445.23 |

Per-message symbol slopes at pair 1 (call counts/request; primary API call
counts are 1,000 per 1,000 sends = 1.000/request for every mode in every pair;
pairs 2–3 symbol slopes are identical within ±0.1/request except where noted):

| mode | `Std_Mutex*` calls | `Std_Condvar*` calls | `lean_io_basemutex_new` | `pthread_mutex_lock` | `alloc_closure` | `alloc_small` | primary API calls (N=1000) | I/O send call (N=1000) | other attributed |
|---|---:|---:|---:|---:|---:|---:|---|---|---|
| direct-byte | 27.293 | 2.000 | 1.000 | 36.586 | 5.000 | 126.591 | `sendOnDeliverRoute`=1000 | `Io_sendWithdrawable`=1000 | `PinnedConn.sendAsync` absent as wrapper; `sendAsyncCore` shared; no Join rows |
| pinned-byte | 15.253 | 0.000 | 1.000 | 21.506 | 5.000 | 113.511 | `PinnedConn.send`=1000 | 0 | `Io_send`=1/req; `Join_new`/`resolveFirst`/`onReady`/`deliver` rows ≈1/req |
| machine-byte | 31.330 | 2.000 | 3.000 | 44.660 | 2.000 | 164.664 | `PinnedConn.sendAsync`=1000 | `Io_sendWithdrawable`=1000 | `PinnedConn.route`=1/req; wait-withdrawable rows; no Join cells |
| direct-vector | 27.299 | 2.000 | 1.000 | 34.598 | 5.000 | 126.602 | `sendAllOnDeliverRoute`=1000 | `Io_sendAllWithdrawable`=1000 | `np_uv_ctx_writev_t`=1/req; no Join rows |
| pinned-vector | 16.256 | 0.000 | 1.000 | 20.512 | 5.000 | 115.516 | `PinnedConn.sendAll`=1000 | 0 | `Io_sendAll`=1/req; `Io_sendAllWithRefusal`=1/req; `np_uv_ctx_writev_t`=1/req; Join rows ≈1/req |
| machine-vector | 31.334 | 2.000 | 3.000 | 42.668 | 2.000 | 164.673 | `PinnedConn.sendAllAsync`=1000 | `Io_sendAllWithdrawable`=1000 | `PinnedConn.route`=1/req; `np_uv_ctx_writev_t`=1/req |

- Pair-1 `Std_Mutex*` / `pthread_mutex_lock` / `alloc_small` slopes over pairs
  1–3: direct-byte 27.271–27.319 / 36.542–36.638 / 126.546–126.642;
  pinned-byte 15.250–15.253 / 21.500–21.506 / 113.503–113.511; machine-byte
  31.328–31.337 / 44.656–44.673 / 164.660–164.677; direct-vector 27.257–27.299 /
  34.513–34.598 / 126.517–126.602; pinned-vector 16.252–16.256 / 20.504–20.512 /
  115.507–115.516; machine-vector 31.325–31.334 / 42.650–42.668 /
  164.654–164.673.
- Direct modes avoid the awaited `Join` cell/await rows as observed and use
  `sendOnDeliverRoute`/`sendAllOnDeliverRoute` with
  `Io.sendWithdrawable`/`Io.sendAllWithdrawable` (pair 1 calls:
  `sendOnDeliverRoute`=1000 with `Io_sendWithdrawable`=1000, and
  `sendAllOnDeliverRoute`=1000 with `Io_sendAllWithdrawable`=1000), while
  pinned modes use `Io.send`/`Io.sendAll`/`Io.sendAllWithRefusal` with `Join`
  rows. Direct modes nevertheless show more per-send mutex/Condvar/pthread-lock
  and `alloc_small` rows than pinned modes (machine modes highest).
- **Decision (reject as an Ir improvement; inconclusive):** all modes produced
  identical outcomes (`sent=N`) and exact fixed 64-byte payload/chunk bytes at
  the peer (64-byte payload / chunks 32, empty, 32). On this loopback workload
  total Ir/send is higher for direct byte/vector (about 63.6–64.2k versus pinned
  about 52.8–53.0k; machine about 76.4–77.0k), so the measurement does not
  support a direct-path Ir/send reduction on this workload; it is a
  reject-as-Ir-improvement/inconclusive result for other workloads, with no
  threshold or ratio asserted. The direct surfaces
  (`sendOnDeliverRoute`, `sendAllOnDeliverRoute`) are kept for their typed
  contract/API value with explicit limits.
- **Limits:** shared-host load 2.02–7.39 (pair 1 high load 6.62→7.39, pairs 2–3
  lower at 3.27→2.57 and 2.44→2.02; callgrind Ir is deterministic instruction
  counting but host load affects wall only); whole-process Ir includes the
  `head-own5` peer reader thread/startup; the route handler/machine scaffolding
  and loopback kernel copy are shared; callgrind serialization; no wall-time or
  threshold claim.

### P292.5 S4/C6 — owner-lane non-MT cell (head `2119db6`)

Command chunk per pair; pairs 1 and 3 use mode order `owner-swap io-ref-set
owner-published-swap owner-mark-on-publish owner-new-destroy`; pair 2 uses the
reversed order `owner-new-destroy owner-mark-on-publish owner-published-swap
io-ref-set owner-swap` to spread host drift:

```bash
for pair in 1 2 3; do
  for n in 0 1000; do
    for mode in <forward or reversed order above>; do
      valgrind --tool=callgrind --quiet --callgrind-out-file=<out>/s4/${mode}-${n}-${pair}.cg \
        <scratch>/head-oc measure $n $mode
    done
  done
  for f in <out>/s4/*-${pair}.cg; do
    callgrind_annotate --auto=no --threshold=100 "$f" > "${f%.cg}.annot"
    callgrind_annotate --auto=no --threshold=100 --inclusive=yes "$f" > "${f%.cg}.incl.annot"
  done
done
```

Raw `PROGRAM TOTALS` Ir and slopes:

| pair | mode | Ir(0) | Ir(1000) | slope Ir/op |
|---|---|---:|---:|---:|
| 1 | owner-swap | 168,730,704 | 170,440,599 | 1,709.89 |
| 1 | io-ref-set | 168,794,586 | 170,656,606 | 1,862.02 |
| 1 | owner-published-swap | 168,793,790 | 170,624,772 | 1,830.98 |
| 1 | owner-mark-on-publish | 168,727,051 | 171,621,559 | 2,894.51 |
| 1 | owner-new-destroy | 168,724,007 | 171,451,955 | 2,727.95 |
| 2 | owner-swap | 168,727,594 | 170,509,266 | 1,781.67 |
| 2 | io-ref-set | 168,729,031 | 170,656,606 | 1,927.58 |
| 2 | owner-published-swap | 168,793,788 | 170,624,780 | 1,830.99 |
| 2 | owner-mark-on-publish | 168,789,494 | 171,621,559 | 2,832.07 |
| 2 | owner-new-destroy | 168,727,117 | 171,455,067 | 2,727.95 |
| 3 | owner-swap | 168,730,706 | 170,506,154 | 1,775.45 |
| 3 | io-ref-set | 168,725,919 | 170,725,273 | 1,999.35 |
| 3 | owner-published-swap | 168,731,347 | 170,624,780 | 1,893.43 |
| 3 | owner-mark-on-publish | 168,789,494 | 171,624,679 | 2,835.18 |
| 3 | owner-new-destroy | 168,727,119 | 171,520,622 | 2,793.50 |

Deterministic `lean_mark_mt` call counts and self/inclusive Ir per op (identical
across all three pairs; N=0 includes about 6,692 runtime-startup mark calls,
removed by the slope; N=0 raw counts are 6693 owner-swap, 6693 io-ref-set, 6694
owner-published-swap, 6692 owner-mark-on-publish and 6692 owner-new-destroy):

| mode | `lean_mark_mt` calls/op | self Ir/op | inclusive Ir/op |
|---|---:|---:|---:|
| owner-swap | 0.000 | 0.00 | 0.00 |
| io-ref-set | 1.000 | 85.00 | 176.32 |
| owner-published-swap | 1.000 | 85.00 | 168.00 |
| owner-mark-on-publish | 2.000 | 170.00 | 336.00 |
| owner-new-destroy | 1.000 | 85.00 | 180.45 |

`owner-mark-on-publish` minus `owner-new-destroy` is exactly 1 `lean_mark_mt`
call per `markOnPublish` call (2/op versus 1/op; the shared shell/payload
creation mark accounts for the baseline 1/op), 85.00 self Ir/op and 155.55
inclusive Ir/op (336.00 − 180.45).

Other symbol call deltas (N=1000 minus N=0; per pair identical for direct
symbols):

| mode | `np_owner_lane_cell_new` | `cell_get` | `cell_swap` | `cell_set` | `cell_mark_on_publish` | `cell_destroy` | `lean_st_ref_swap` | `Std_Mutex*`/op | `basemutex_new`/op | `pthread_lock`/op | `alloc_closure`/op | `alloc_small`/op |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| owner-swap | 0 | 0 | 1000 | 0 | 0 | 0 | 0 | 0.000 | 0.000 | 0.000 | 0.000 | 3.003–3.005 |
| io-ref-set | 0 | 0 | 0 | 0 | 0 | 0 | 1000 | 0.000 | 0.000 | 0.000 | 0.000 | 3.003 |
| owner-published-swap | 0 | 0 | 1000 | 0 | 0 | 0 | 0 | 0.000 | 0.000 | 0.000 | 0.000 | 3.003–3.004 |
| owner-mark-on-publish | 1000 | 1000 | 0 | 0 | 1000 | 1000 | 0 | 0.000 | 0.000 | 0.002 | 0.000 | 5.003–5.005 |
| owner-new-destroy | 1000 | 1000 | 0 | 0 | 0 | 1000 | 0 | 0.000 | 0.000 | 0.002 | 0.000 | 5.004 |

- Qualitatively: `owner-swap` has 0 `lean_mark_mt` calls/swap; `io-ref-set` 1/set;
  `owner-published-swap` 1/swap (plus one fixed pre-loop `markOnPublish`
  reflected in N=0 calls 6694 versus 6693); populated
  `np_owner_lane_cell_swap` is 1.000/swap in `owner-swap` and
  `owner-published-swap`; `np_owner_lane_cell_mark_on_publish` is 1.000/op in
  `owner-mark-on-publish`; `lean_st_ref_swap` is 1.000/op in `io-ref-set` and
  absent in the owner-cell swap modes. No fresh lock/condvar/basemutex/lock
  symbols per op except 0.002 `pthread_mutex_lock`/op in the create/destroy pair
  (startup floor variation). All runtime checks passed in every mode
  (`ops=1000|done=1` and N=0 for all runs).
- **Decision (keep):** keep the unpublished owner-lane cell and explicit
  mark-on-publish behavior as meeting the expected qualitative mark counts
  (`owner-swap` 0, `io-ref-set` 1, `owner-published-swap` 1 per swap,
  `mark-on-publish` +1 over `new-destroy`), with observed lower total Ir/op for
  unpublished `owner-swap` (about 1.71–1.78k) versus `io-ref-set` (about
  1.86–2.00k) and `owner-published-swap` (about 1.83–1.89k). No threshold or
  ratio claim.
- **Limits:** shared-host load 1.97–2.93; pair 2 reversed mode order; whole-process
  Ir includes about 168.7M fixed startup floor and pair-to-pair total Ir
  variation of a few hundred k (e.g. `owner-mark-on-publish` N=0 varied 62k
  across pairs while `lean_mark_mt` call counts and self/inclusive Ir deltas
  were deterministic); callgrind serialization; no wall-time measurement for
  S4; `IO.Ref` shell/ref retention and GC/finalizer timing are outside the
  slope; the `io-ref-set` N=0 stored MT is 1 under the marked shell (observed),
  so its runtime check always requires stored MT 1.

### P292.6 Common limits

- **Shared host and load:** all measurements ran on a shared host with other
  jobs active and no CPU pinning; load-average ranges were S1 1.63–2.06, S2
  1.52–2.02, S3 2.02–7.39 and S4 1.97–2.93. Exact per-chunk start/end and load
  values stayed in external scratch logs, not committed.
- **Instrument:** callgrind serializes execution and models no cache hierarchy;
  whole-process Ir includes runtime startup, executor/loop scaffolding and the
  measurement harness on both sides; instruction counts are not wall time. S1
  wall samples are paired in one host chunk only. No threshold, ratio or
  cross-invocation guarantee is asserted; the numbers are observed paired
  samples for the named commits and workloads.
- **Pinned send and receive limits:** no general weak-memory proof is taken; no
  lossless-cancelable receive or write promise is made because a native request
  already accepted by libuv cannot be recalled; the native shim owns a copy of
  submitted bytes so there is no zero-copy promise, and a peer may still receive
  bytes submitted before close or cancellation.
- **Owner-lane cell limits:** `OwnerLaneCell` is owner-thread-only with no
  runtime foreign-thread guard; an unpublished cell must be dropped or destroyed
  on its owner thread, and cross-thread release of an unpublished value is
  outside its contract.

## L293: chosen-worker placement and rehome measurements (measured on `b8d9251`)

### L293.1 Provenance and method

These rows were measured on commit `b8d925133c146e99dcd3a75805480034a4422155` (`b8d9251`), on shared host `guanyin`, kernel `6.18.68`, AMD Ryzen 9 7950X3D 16-Core Processor, 32 online logical CPUs, pinning `0-31`. The raw records are `bench/results/placement-b8d9251.txt` (40 validated `placement|protocol=1` records at commit `b8d9251`; measured-commit timestamp 2026-12-21T00:48:28Z, raw file birth metadata 2026-12-21T00:48:37.851271620Z and modification metadata 2026-12-21T00:48:49.946654429Z) and the metadata sidecar is `bench/results/campaign-placement-b8d9251.md`. Every record in that file carried `commit=b8d9251`, `dirty=0`, `workers=3`, `targets=2`, `requests=1000`, `connections=8`, and one of 5 paired rounds. The per-record `loadBefore`/`loadAfter` 1/5/15-minute load averages on `b8d9251` ranged from `1.87/3.22/3.30` to `2.20/3.33/3.33`.

The command was run once on the committed tree `b8d9251` under the single machine-wide host lock (the driver takes no lock of its own and runs its build, compile and client work serially under the held lock):

    flock -x /tmp/maren-heavy-build.lock -c 'nix develop -c bash bench/placement.sh --build --workload all --rounds 5 --workers 3 --targets 2 --connections 8 --requests 1000 --out bench/results/placement-b8d9251.txt'

`--build` runs `nix develop -c lake build controls` under the same lock and compiles the committed `bench/placement.lean` caller into temporary scratch. Levels and load shapes on `b8d9251`: `--workers 3 --targets 2 --connections 8 --requests 1000 --rounds 5`, workloads `queued-placement` and `rehomed-serve`. The paired arms on `b8d9251` are: `queued-placement` pairs `queued-spawn-shared` (baseline `Runtime.Spawn.spawn`) against `queued-spawn-home-single` (`Runtime.Spawn.spawnOn e 1`, pair `queued-single`) and `queued-spawn-home-multi` (`Runtime.Spawn.spawnOn e (targetFor j)`, pair `queued-multi`); `rehomed-serve` pairs `serve-general` (baseline `Runtime.serveSingleOwner`) against `serve-rehomed-single` (`Runtime.serveRehomed` with target worker `1`, pair `serve-single`) and `serve-rehomed-multi` (targets `1` and `2`, pair `serve-multi`). Each pair runs 5 rounds in the one invocation, interleaving arm order AB on odd rounds and BA on even rounds with a fresh process per arm and round. Records are printed, never asserted for timing; no timing threshold or ratio is compared anywhere.

### L293.2 Placement correctness on `b8d9251`

All rows below are from commit `b8d9251` and held in every one of the 5 rounds; `bodyTargetTidMatch=1` in every record on `b8d9251`, with `bodyTargetTids` naming the started target owner TID or TID pair in each record. For queued arms `directHits`, `fallbacks`, `bytesIn` and `bytesOut` are recorded as `0` and are not applicable to that workload.

| Workload / pair | Arm | `placedByWorker` | `bodyTargetWorkerMatches` | `accepted`/`settled` | `directHits`/`fallbacks` | `bytesIn`/`bytesOut` | Commit |
| --- | --- | --- | --- | --- | --- | --- | --- |
| `queued-placement` / `queued-single` | `queued-spawn-shared` | `w0:1000` | `1000/1000` | `1000`/`1000` | `0`/`0` | `0`/`0` | `b8d9251` |
| `queued-placement` / `queued-single` | `queued-spawn-home-single` | `w1:1000` | `1000/1000` | `1000`/`1000` | `0`/`0` | `0`/`0` | `b8d9251` |
| `queued-placement` / `queued-multi` | `queued-spawn-shared` | `w0:1000` | `1000/1000` | `1000`/`1000` | `0`/`0` | `0`/`0` | `b8d9251` |
| `queued-placement` / `queued-multi` | `queued-spawn-home-multi` | `w1:500,w2:500` | `1000/1000` | `1000`/`1000` | `0`/`0` | `0`/`0` | `b8d9251` |
| `rehomed-serve` / `serve-single` | `serve-general` | `w0:8` | `8/8` | `8`/`8` | `16000`/`0` | `144000`/`128000` | `b8d9251` |
| `rehomed-serve` / `serve-single` | `serve-rehomed-single` | `w1:8` | `8/8` | `8`/`8` | `16000`/`0` | `144000`/`128000` | `b8d9251` |
| `rehomed-serve` / `serve-multi` | `serve-general` | `w0:8` | `8/8` | `8`/`8` | `16000`/`0` | `144000`/`128000` | `b8d9251` |
| `rehomed-serve` / `serve-multi` | `serve-rehomed-multi` | `w1:4,w2:4` | `8/8` | `8`/`8` | `16000`/`0` | `144000`/`128000` | `b8d9251` |

### L293.3 Printed timing ranges on `b8d9251`

Ranges are minimum to maximum over the listed records on `b8d9251`; `nsPerOp` is printed as `floor(elapsedNs / requests)` for queued arms and `floor(elapsedNs / (requests * connections))` for serve arms (serve arm total exchanges = `requests * connections = 8000` per record on `b8d9251`). These rows are printed records, not asserted values, and no cross-arm ratio is computed from them.

| Arm | Workload / pair | Records on `b8d9251` | `elapsedNs` range | `nsPerOp` range | Commit |
| --- | --- | --- | --- | --- | --- |
| `queued-spawn-shared` | `queued-placement` / `queued-single` | `5` | `5739554`–`6927527` | `5739`–`6927` | `b8d9251` |
| `queued-spawn-home-single` | `queued-placement` / `queued-single` | `5` | `5363026`–`8553323` | `5363`–`8553` | `b8d9251` |
| `queued-spawn-shared` | `queued-placement` / `queued-multi` | `5` | `4708670`–`7584408` | `4708`–`7584` | `b8d9251` |
| `queued-spawn-home-multi` | `queued-placement` / `queued-multi` | `5` | `3252235`–`5993487` | `3252`–`5993` | `b8d9251` |
| `serve-general` | `rehomed-serve` / `serve-single` | `5` | `161926077`–`166895222` | `20240`–`20861` | `b8d9251` |
| `serve-rehomed-single` | `rehomed-serve` / `serve-single` | `5` | `771145713`–`1053360320` | `96393`–`131670` | `b8d9251` |
| `serve-general` | `rehomed-serve` / `serve-multi` | `5` | `155497652`–`168744045` | `19437`–`21093` | `b8d9251` |
| `serve-rehomed-multi` | `rehomed-serve` / `serve-multi` | `5` | `568943744`–`576914467` | `71117`–`72114` | `b8d9251` |

### L293.4 Decision and limits

**Decision on `b8d9251`:** keep the chosen-worker placement and rehomed serve routes. Placement correctness held in every recorded arm on `b8d9251` (`queued-spawn-shared` on `w0:1000`, `queued-spawn-home-single` on `w1:1000`, `queued-spawn-home-multi` on `w1:500,w2:500`, `serve-general` on `w0:8`, `serve-rehomed-single` on `w1:8`, `serve-rehomed-multi` on `w1:4,w2:4`, each with `bodyTargetWorkerMatches` equal to its total and `bodyTargetTidMatch=1`), and every serve raw exchange on `b8d9251` was recorded as a direct hit (`directHits=16000`, `fallbacks=0` per record, `bytesIn=144000`, `bytesOut=128000`). The printed timing ranges on `b8d9251` are not used to accept or reject the change: no throughput ratio, speedup or threshold claim is made from them, and placement correctness does not imply throughput.

**Limits on `b8d9251`:** local loopback (`127.0.0.1`) same-host traffic only; no cloud worker, no second host, no HTTP codec and no `sc-http-lean` ceiling claim. The timing spans are the driver's declared spans on `b8d9251` (gate release through root settlement for queued arms; `announce` through serving return after draining all bodies for serve arms) and are printed, never asserted; no timing magnitude, cross-arm ratio or threshold is claimed. The documented drift guidance (about ±30%) applies to any comparison, so only paired interleaved arms within one invocation are comparable; records from a different commit are never substituted. `directHits`/`fallbacks` describe this suite's fixed framed request/reply shapes, not universal direct-view qualification. Multi-target counts `w1:500,w2:500` and `w1:4,w2:4` are round-robin accepted-ordinal placement counts, not a fairness claim beyond that rule. The `Carriers.homeWakeCounts` wake observation on the routing surface is a per-worker callback/dispatch count, not a scheduler fairness proof. Re-measurement trigger: if `LeanIn/Runtime/Basic.lean`, `LeanIn/Runtime/Net.lean`, `LeanIn/Runtime/Io.lean`, `LeanIn/Sched/Executor.lean`, the home-lane or owner-poll paths, or `bench/placement.sh`/`bench/placement.lean` change, measure a fresh clean commit and write new `bench/results/placement-<sha>.txt` and `bench/results/campaign-placement-<sha>.md` files; the `b8d9251` files remain as historical records.

## O290: owner-origin settlement, owner-lane fast paths, targeted wake and TLS lane provenance (paired base `260dfda`, head `d86e73c`)

These paired measurements were taken on 2026-12-21 UTC (window
00:04:10Z–00:04:19Z) on shared host `guanyin` (NixOS 27.05 Axolotl, kernel
`6.18.68`, AMD Ryzen 9 7950X3D 16-Core Processor, 32 online logical CPUs,
124.9 GiB RAM, loopback connections, no CPU pinning: `pinning=0-31` in every
record). The measured base is commit
`260dfda1988fcfa342b0ff178bab494389675663` (`260dfda`); the measured head is
commit `d86e73c83fd9153522dad633547e1491fe1edb1c` (`d86e73c`). Both trees were
built fresh with `nix develop -c lake build perfBench perfWorkloads` (Lean
4.35.0; 132 jobs each) under `flock /tmp/maren-heavy-build.lock`: the base from
a clean `git archive 260dfda1988fcfa342b0ff178bab494389675663` tree with no
`.git` or `.lake`, the head from the worktree. The base extraction was removed
after capture. Observed 1/5/15-minute load averages were
`3.49–3.53 / 4.52–4.55 / 4.96–4.97`.

**Method and exact commands.** The parameterized harness is
`bench/results/owner-origin-paired-harness.sh`; it writes no repository files
and prints each exact driver command, arm binary, commit, host load before/after,
the raw `bench|...` line, and derived `paircycle` `nsPerOp` lines. For each
`(scenario, n)` it runs 4 alternating cycles (cycles 1/3 `base-head`, cycles 2/4
`head-base`), one invocation per arm per cycle, a 120-second watchdog and a
recorded retry budget of 1 (none used): 32 bounded invocations total. The driver
arguments were `perfBench --scenario wake-owner-lane --mode cps --carriers
<1|8> --waiters 1 --stage full --iterations 1000 --repeat 1 --commit <arm sha>`
and `perfWorkloads --scenario pinned-serve --mode cps --serve-workers <1|8>
--serve-connections 2 --serve-refused 1 --iterations 1000 --repeat 1 --commit
<arm sha>`, invoked directly with the arm tree's `.lake/build/lib` prepended to
`LD_LIBRARY_PATH`. With `base` a fresh temporary directory outside the
repository, the build and harness invocations were:

```bash
base=$(mktemp -d "${TMPDIR:-/tmp}/o290-base-XXXXXX")
git archive 260dfda1988fcfa342b0ff178bab494389675663 | tar -x -C "$base"
(cd "$base" && nix develop -c lake build perfBench perfWorkloads)
(cd "$PWD" && nix develop -c lake build perfBench perfWorkloads)
bash bench/results/owner-origin-paired-harness.sh perfbench wake-owner-lane cps 1 1000 1 4 \
  "$base/.lake/build/bin/perfBench" 260dfda1988fcfa342b0ff178bab494389675663 \
  "$PWD/.lake/build/bin/perfBench" d86e73c83fd9153522dad633547e1491fe1edb1c 120 1
bash bench/results/owner-origin-paired-harness.sh perfbench wake-owner-lane cps 8 1000 1 4 \
  "$base/.lake/build/bin/perfBench" 260dfda1988fcfa342b0ff178bab494389675663 \
  "$PWD/.lake/build/bin/perfBench" d86e73c83fd9153522dad633547e1491fe1edb1c 120 1
bash bench/results/owner-origin-paired-harness.sh workload pinned-serve cps 1 1000 1 4 \
  "$base/.lake/build/bin/perfWorkloads" 260dfda1988fcfa342b0ff178bab494389675663 \
  "$PWD/.lake/build/bin/perfWorkloads" d86e73c83fd9153522dad633547e1491fe1edb1c 120 1
bash bench/results/owner-origin-paired-harness.sh workload pinned-serve cps 8 1000 1 4 \
  "$base/.lake/build/bin/perfWorkloads" 260dfda1988fcfa342b0ff178bab494389675663 \
  "$PWD/.lake/build/bin/perfWorkloads" d86e73c83fd9153522dad633547e1491fe1edb1c 120 1
```

The build lines and the four harness invocations ran each inside
`flock /tmp/maren-heavy-build.lock` (one lock shell for the build series, one
for the measurement series). The exact per-invocation driver command lines with
absolute paths and the raw records are in
`bench/results/owner-origin-paired-d86e73c.txt`; provenance, binary hashes and
the full command record are in
`bench/results/campaign-owner-origin-d86e73c.md`.

**Observed paired results (ns/op, measured on head
`d86e73c83fd9153522dad633547e1491fe1edb1c` against base
`260dfda1988fcfa342b0ff178bab494389675663`, 2026-12-21 UTC):**

| scenario | n | arm | cycle 1 | cycle 2 | cycle 3 | cycle 4 | range (ns/op) |
| --- | ---: | --- | ---: | ---: | ---: | ---: | --- |
| `wake-owner-lane` | 1 | base `260dfda` | 21,064 | 39,980 | 40,597 | 26,941 | 21,064–40,597 |
| `wake-owner-lane` | 1 | head `d86e73c` | 29,873 | 36,483 | 22,015 | 22,502 | 22,015–36,483 |
| `wake-owner-lane` | 8 | base `260dfda` | 46,942 | 56,833 | 37,706 | 64,071 | 37,706–64,071 |
| `wake-owner-lane` | 8 | head `d86e73c` | 42,698 | 44,503 | 43,217 | 57,166 | 42,698–57,166 |
| `pinned-serve` | 1 | base `260dfda` | 47,205 | 45,215 | 48,219 | 45,143 | 45,143–48,219 |
| `pinned-serve` | 1 | head `d86e73c` | 39,813 | 39,784 | 43,017 | 45,014 | 39,784–45,014 |
| `pinned-serve` | 8 | base `260dfda` | 86,090 | 86,909 | 91,631 | 105,463 | 86,090–105,463 |
| `pinned-serve` | 8 | head `d86e73c` | 42,218 | 42,434 | 42,128 | 44,833 | 42,128–44,833 |

**Decision.** Keep the owner-origin settlement, owner-lane fast-path,
targeted-wake and TLS provenance change for the `pinned-serve` rows: head
`nsPerOp` (measured on `d86e73c83fd9153522dad633547e1491fe1edb1c`) was lower
than base `260dfda1988fcfa342b0ff178bab494389675663` in all four paired cycles
at n=1 (`39,784–45,014` vs `45,143–48,219` ns/op) and n=8 (`42,128–44,833` vs
`86,090–105,463` ns/op). The `wake-owner-lane` rows are **inconclusive**: at n=1
head was lower in cycles 2–4 and higher in cycle 1; at n=8 head was lower in
cycles 1, 2 and 4 and higher in cycle 3, and the ranges overlap at both levels.
No timing threshold, throughput ratio or cross-run comparison is asserted.

**Limits.** These are paired same-session observations only (32 invocations in
one 00:04:10Z–00:04:19Z window under one host lock); no cross-run ratio is
computed and no throughput or speedup claim is made. Host `guanyin` was shared
with other jobs active, no CPU pinning was applied, and the pre-existing
intermittent ~100 ms poll-timeout outliers can occur in paired scenarios on this
host (see §19.5). `pinned-serve` has a known intermittent setup failure
(`Io.Listener.abortAccept: the listener's accept side was not stopped (native
status 0)`, exit 2) recorded in `bench/results/campaign-88d4b13.md`; it did not
occur here, no retry was used, and a bounded retry budget of 1 is recorded in
the raw file headers. Both scenarios are end-to-end (`wake-owner-lane` is a
Channel owner-lane wake path; `pinned-serve` is loopback serving with two
connections and one refused probe) and do not isolate per-instruction
attribution of TLS lane provenance versus owner settlement commits versus
targeted lane wakes. Four cycles per pair are a short sample.

Exact raw record names: `bench/results/owner-origin-paired-d86e73c.txt`,
`bench/results/campaign-owner-origin-d86e73c.md`,
`bench/results/owner-origin-paired-harness.sh`.

## P295: owner-lane eager pinned send fast path (measured on 02a6d90 against 494592a)

### P295.1 Provenance, sources, instruments and build shape

The measured runtime code commit is `02a6d90b0e4389238d728316c33d6890be3d507b` (`02a6d90`), with base
`494592a7937e45527a676d200f78b5e298e671c5` (`494592a`, v0.29.0). Measurements were taken on 2026-12-21 UTC
in the window 15:07:00Z–15:18:36Z (clean builds 15:07:00Z–15:10:31Z, smoke 15:10:36Z–15:12:37Z, cgtest
15:12:44Z–15:13:37Z, callgrind chunks 15:14:08Z–15:18:10Z, wall chunk 15:18:12Z–15:18:36Z) on shared host
`guanyin`, Linux `6.18.68` x86_64, 32 CPUs, valgrind 3.27.1 and Lean 4.35.0.

Clean base and head archives were extracted with `git archive` under external scratch
`/tmp/p295-measure-20261221T150700Z` with no warm `.lake`; the same `tests/pinned-owner-lane/OWN9-measure.lean`
(SHA-256 `ab5af03797c278e3aee8b429a844836961290233354a6dc1d1fc991b8086f5ea`) and
`tests/pinned-owner-lane/OWN1-peer.c` (SHA-256 `c05b60b1b95084c449450599d8f5d5d6dba98696d76a16facddd630a85621aa5`)
were copied into both archives. Both clean `nix develop -c lake build controls` builds exited 0 with 163 jobs
(`Build completed successfully (163 jobs).`). The scratch build script built each side's `OWN9-measure` against
`controls.rsp` (excluding the controls export and adding the standard runtime/sched exported objects),
`libnetuv.a`, `-luv`, the `AtomicUInt64` loader shared object and `OWN1-peer.o`; all 52 `.cg` runs, the 80 wall
samples and the 4 fallback-control wall samples exited 0 with empty stderr and the expected single record line
(`pinnedSendMeasure|n=<N>|mode=<mode>|sent=<N>|done=1` for fast modes; `sent=0|done=1` for `fallback-control`).

Host load averages recorded in the scratch logs (1/5/15-minute) were: build 0.86/1.25/1.51 → 1.95/1.75/1.66;
smoke 1.72/1.71/1.65 → 1.42/1.50/1.58; cgtest 1.39/1.50/1.57 → 1.15/1.42/1.54; `logs/chunk-env.log` callgrind
direct-byte 0.99/1.36/1.52 → 1.50/1.41/1.52, direct-vector 1.50/1.41/1.52 → 1.26/1.36/1.50, pinned-byte
1.26/1.36/1.50 → 1.57/1.47/1.53, pinned-vector 1.57/1.47/1.53 → 1.73/1.53/1.55, fallback-control
1.73/1.53/1.55 → 1.57/1.50/1.54, and wall chunk 1.52/1.49/1.54 → 1.68/1.53/1.55. The recorded load values span
0.86–1.95; all measurement chunks ran under `flock -x /tmp/maren-heavy-build.lock` with the lock released
between chunks.

Measurement sources are committed at `tests/pinned-owner-lane/OWN9-measure.lean` and the existing peer fixture
`tests/pinned-owner-lane/OWN1-peer.c`; the public-API-only `OWN9` and `OWN10` selectors in
`tests/pinned-owner-lane-contract.sh` carry the deterministic callgrind/lock/allocation assertions and the
same-run eager probe. Raw `.cg`, parsed TSVs, wall samples and logs are external scratch only and are not
committed.

### P295.2 Callgrind campaign — command shape, raw Ir and slopes

Callgrind ran 3 alternating pairs per mode at N=0 and N=1000 (pair 1 base→head, pair 2 head→base, pair 3
base→head; per pair N=0 then N=1000, each side in that order), in mode order `direct-byte`, `direct-vector`,
`pinned-byte`, `pinned-vector`, followed by one base/head pair of `fallback-control` at N=0 and N=1. Each
process used:

```bash
timeout 900 valgrind --tool=callgrind --quiet \
  --callgrind-out-file=/tmp/p295-measure-20261221T150700Z/<side>-<mode>-<n>-<pair>.cg \
  /tmp/p295-measure-20261221T150700Z/<side>-OWN9-measure measure <n> <mode>
```

Modes: `direct-byte` (`N` × `sendOnDeliverRoute` 64-byte payload), `direct-vector` (`N` ×
`sendAllOnDeliverRoute` chunks `[32 bytes 0x61, ByteArray.empty, 32 bytes 0x61]`), `pinned-byte` (`N` ×
`PinnedConn.send` 64-byte payload), `pinned-vector` (`N` × `PinnedConn.sendAll` same chunks);
`fallback-control` closes the connection and sends a payload on the closed connection, expecting `sent=0` and
0 peer bytes. Raw callgrind totals and slopes (Ir/send = `(Ir(1000) − Ir(0)) / 1000`):

| pair | mode | side | Ir(0) | Ir(1000) | slope Ir/send |
|---|---|---:|---:|---:|---:|
| 1 | direct-byte | base | 169,734,920 | 229,408,506 | 59,673.586 |
| 1 | direct-byte | head | 169,670,592 | 180,892,323 | 11,221.731 |
| 2 | direct-byte | base | 169,669,363 | 229,405,392 | 59,736.029 |
| 2 | direct-byte | head | 169,670,590 | 180,889,601 | 11,219.011 |
| 3 | direct-byte | base | 169,672,475 | 229,408,506 | 59,736.031 |
| 3 | direct-byte | head | 169,670,590 | 180,889,741 | 11,219.151 |
| 1 | direct-vector | base | 169,669,686 | 228,759,410 | 59,089.724 |
| 1 | direct-vector | head | 169,674,025 | 181,040,289 | 11,366.264 |
| 2 | direct-vector | base | 169,669,686 | 228,762,520 | 59,092.834 |
| 2 | direct-vector | head | 169,671,270 | 181,103,262 | 11,431.992 |
| 3 | direct-vector | base | 169,672,798 | 228,762,520 | 59,089.722 |
| 3 | direct-vector | head | 169,670,913 | 181,043,401 | 11,372.488 |
| 1 | pinned-byte | base | 169,670,008 | 217,961,966 | 48,291.958 |
| 1 | pinned-byte | head | 169,674,349 | 180,025,215 | 10,350.866 |
| 2 | pinned-byte | base | 169,735,565 | 217,961,966 | 48,226.401 |
| 2 | pinned-byte | head | 169,671,237 | 180,019,463 | 10,348.226 |
| 3 | pinned-byte | base | 169,670,010 | 217,965,076 | 48,295.066 |
| 3 | pinned-byte | head | 169,671,237 | 180,022,575 | 10,351.338 |
| 1 | pinned-vector | base | 169,672,250 | 217,855,082 | 48,182.832 |
| 1 | pinned-vector | head | 169,671,557 | 180,170,540 | 10,498.983 |
| 2 | pinned-vector | base | 169,738,997 | 217,858,194 | 48,119.197 |
| 2 | pinned-vector | head | 169,674,667 | 180,173,512 | 10,498.845 |
| 3 | pinned-vector | base | 169,670,330 | 217,858,192 | 48,187.862 |
| 3 | pinned-vector | head | 169,671,555 | 180,173,652 | 10,502.097 |

### P295.3 Symbol increments, fast-export arcs and deterministic assertions

Symbol increments are `count(N=1000) − count(N=0)` per pair from the 52 parsed `.cg` files; symbols absent
from a `.cg` are parsed as `0`. Fast modes head increments are identical across all three pairs:
`np_ctx_owner_try_write` (byte modes) or `np_ctx_owner_try_writev` (vector modes) is `+1000`, `uv_try_write`
is `+1000` and `uv_try_write2` is `+1000`. The forbidden incremental symbols are
`l_Std_Mutex_new___redArg`, `lean_io_basemutex_new`, `lean_io_basemutex_lock`, `lean_io_basemutex_unlock`,
`lean_io_condvar_new`, `pthread_mutex_lock@@GLIBC_2.2.5`, `pthread_mutex_unlock@@GLIBC_2.2.5`, `np_ctx_raw_register_t`, `np_ctx_raw_register`,
`np_raw_take_t`, `np_uv_ctx_write_t`, `np_uv_ctx_writev_t`, `np_ctx_direct_take_all`, `np_ctx_direct_write`,
`np_ctx_direct_writev`, `np_ctx_direct_register`, `OwnerStop` register/commit (`___redArg` and `___boxed`),
and `Task_Join_new`/`Task_Join_resolveFirst_x3f` (`___redArg` and `___boxed`).
In the 52-file measurement campaign every forbidden incremental symbol is 0 in all fast-mode pairs except the paired raw pthread setup-floor variance for `pthread_mutex_lock@@GLIBC_2.2.5` and `pthread_mutex_unlock@@GLIBC_2.2.5` (`N=0` 222, `N=1000` 221, raw increment -1, versus 221 at `N=0` in every other sample; repeated vector-mode OWN9 reruns observed the same single-count `-1` setup-floor fluctuation on either paired symbol); the deterministic `OWN9` assertion on its fresh controlled `N=0`/`N=1000` probes observes the exact zero increment for every pinned forbidden symbol except the paired raw pthread setup-floor symbols `pthread_mutex_lock@@GLIBC_2.2.5` and `pthread_mutex_unlock@@GLIBC_2.2.5`, each asserted within the bounded setup-floor band `-1 <= increment <= 1` (no per-send lock growth; a per-send regression is rejected).

Base non-eager increments (all three pairs) are:

| mode | `Std_Mutex_new` | `basemutex_new` | `condvar_new` | `pthread_mutex_lock` | raw/direct/write registration | `OwnerStop` register/commit | `Join_new`/`resolveFirst` |
|---|---:|---:|---:|---:|---|---|---|
| direct-byte | +1000 | +1000 | +1000 | +33000 | `np_ctx_raw_register_t` +1000; `np_uv_ctx_write_t` +1000 | boxed +1000/+1000 | 0/0 (constant 2) |
| direct-vector | +1000 | +1000 | +1000 | +31000 | `np_ctx_raw_register_t` +1000; `np_uv_ctx_writev_t` +1000 | boxed +1000/+1000 | 0/0 (constant 2) |
| pinned-byte | +1000 | +1000 | 0 | +22000 | `np_uv_ctx_write_t` +1000 | redArg +1000/+1000 | redArg +1000/+1000 |
| pinned-vector | +1000 | +1000 | 0 | +21000 | `np_uv_ctx_writev_t` +1000 | redArg +1000/+1000 | redArg +1000/+1000 |

Call-arc counts from `np_ctx_owner_try_write` and `np_ctx_owner_try_writev` to each of `malloc`, `calloc`,
`realloc`, `memcpy`, `__memcpy_chk`, `uv_mutex_lock` and `uv_async_send` are `0` in all 52 `.cg` files (all
discovered arc rows zero). The discovered-symbol map is recorded in external `logs/symbol-discovery.txt`;
`OWN9` asserts these relations in a fresh process and `OWN10` uses the same public probe
`OWN9-measure measure 1 direct-byte`.

### P295.4 Fallback-control affirmative control

`fallback-control` (closed connection, one base/head pair at N=0 and N=1; no fast export called) has Ir
N=0→N=1: base `169,680,566`→`169,746,757`, head `169,683,786`→`169,751,643`. Symbol increments N=1−N=0 on
both sides: `Std_Mutex_new` +1 (`55`→`56`), `lean_io_basemutex_new` +1 (`57`→`58`), `lean_io_condvar_new` +1
(`7`→`8`), `pthread_mutex_lock` +35 (`225`→`260`), `np_ctx_raw_register_t` +1 (`0`→`1`), `np_uv_ctx_write_t`
+1 (`0`→`1`), `OwnerStop_register___boxed` +1 (`0`→`1`), `OwnerStop_commitOwner___boxed` +1 (`0`→`1`);
`np_ctx_owner_try_write`, `np_ctx_owner_try_writev`, `uv_try_write` and `Task_Join_new___redArg` are `0` before
and after (increment 0). This affirmative control shows the detector symbols are observable on the non-fast
path in the same executable.

### P295.5 Wall-time campaign (inconclusive)

Wall samples used 5 alternating base/head pairs per mode at N=0 and N=1000 (pairs 1/3/5 base→head, pairs 2/4
head→base) around `timeout 120 /tmp/p295-measure-20261221T150700Z/<side>-OWN9-measure measure <n> <mode>` with
`date +%s%N` before/after the native binary; all exited 0 with expected records. Exact raw nanosecond samples
(min/max/mean):

| mode | n | side | raw samples ns | min | max | mean |
|---|---:|---|---|---:|---:|---:|
| direct-byte | 0 | base | 153547878,157499500,167611589,169186588,171136299 | 153547878 | 171136299 | 163796370.8 |
| direct-byte | 0 | head | 153791502,155199772,158621205,163632485,163641532 | 153791502 | 163641532 | 158977299.2 |
| direct-byte | 1000 | base | 161222638,170572947,171743927,172704245,183759640 | 161222638 | 183759640 | 172000679.4 |
| direct-byte | 1000 | head | 150502211,159140535,160978594,161966674,171171176 | 150502211 | 171171176 | 160751838.0 |
| direct-vector | 0 | base | 157357721,162591684,172189465,173837292,176051848 | 157357721 | 176051848 | 168405602.0 |
| direct-vector | 0 | head | 155094613,155750081,156091370,163593442,167233281 | 155094613 | 167233281 | 159552557.4 |
| direct-vector | 1000 | base | 154982761,163358195,164264139,169030622,184522754 | 154982761 | 184522754 | 167231694.2 |
| direct-vector | 1000 | head | 153441897,155238387,156425597,163282560,173554184 | 153441897 | 173554184 | 160388525.0 |
| pinned-byte | 0 | base | 151288398,159122642,160198060,168221152,172178566 | 151288398 | 172178566 | 162201763.6 |
| pinned-byte | 0 | head | 157679445,164533984,164894099,167969193,169879980 | 157679445 | 169879980 | 164991340.2 |
| pinned-byte | 1000 | base | 162656880,165828919,179688553,179692361,181257139 | 162656880 | 181257139 | 173824770.4 |
| pinned-byte | 1000 | head | 154070355,155777405,167326109,167402795,174330753 | 154070355 | 174330753 | 163781483.4 |
| pinned-vector | 0 | base | 160626476,160750963,161167947,161223312,173954478 | 160626476 | 173954478 | 163544635.2 |
| pinned-vector | 0 | head | 154732337,154864788,159549987,162253734,169249441 | 154732337 | 169249441 | 160130057.4 |
| pinned-vector | 1000 | base | 145325179,164490413,170874836,183775374,188456697 | 145325179 | 188456697 | 170584499.8 |
| pinned-vector | 1000 | head | 161903438,162242123,167324036,169583388,170824621 | 161903438 | 170824621 | 166375521.2 |

Derived same-side `mean(N=1000) − mean(N=0)` differences (per-send = difference / 1000):

| mode | side | mean(N=0) ns | mean(N=1000) ns | difference ns | per-send ns |
|---|---|---:|---:|---:|---:|
| direct-byte | base | 163,796,370.8 | 172,000,679.4 | +8,204,309 | +8,204.3 |
| direct-byte | head | 158,977,299.2 | 160,751,838.0 | +1,774,539 | +1,774.5 |
| direct-vector | base | 168,405,602.0 | 167,231,694.2 | −1,173,908 | −1,173.9 |
| direct-vector | head | 159,552,557.4 | 160,388,525.0 | +835,968 | +836.0 |
| pinned-byte | base | 162,201,763.6 | 173,824,770.4 | +11,623,007 | +11,623.0 |
| pinned-byte | head | 164,991,340.2 | 163,781,483.4 | −1,209,857 | −1,209.9 |
| pinned-vector | base | 163,544,635.2 | 170,584,499.8 | +7,039,865 | +7,039.9 |
| pinned-vector | head | 160,130,057.4 | 166,375,521.2 | +6,245,464 | +6,245.5 |

The `fallback-control` wall samples (one per side/N) were base N=0 `161,302,424`, head N=0 `153,250,697`, base
N=1 `172,879,443`, head N=1 `171,638,110` ns.

Wall time is dominated by process startup and loopback setup (about 150–180 ms; spreads across the five
samples are about 9–43 ms, and pair differences cross zero), so the wall differences are noisy and
inconclusive; no threshold, ratio or cross-invocation speedup claim is made.

### P295.6 Decision, limits, P292 supersession and comment-only provenance

**Decision:** keep the owner-lane eager send fast path on the deterministic callgrind/lock/allocation evidence
and the `OWN9`/`OWN10` contracts; wall time is inconclusive and no throughput ratio or threshold is asserted.

**P292 supersession (historical record retained):** P292 remains historical and its tables and decisions are
not rewritten. For the owner-lane eager path measured here, this P295 record supersedes P292.4's `2119db6`
direct-send Ir/symbol baseline for the `02a6d90` eager path, and narrows P292.6's pinned-send copy statement
for the eager full-success path: on an admitted full eager success the payload is borrowed for one synchronous
owner-thread `uv_try_write`/`uv_try_writev` and copied by the kernel, with no shim-owned payload copy; a decline
or partial-prefix remainder still falls back to the existing shim-owned copy path, and the WH7 queued-copy
decision is unchanged for asynchronous queued writes. No general zero-copy promise is made.

**Comment-only doc correction and measured commit:** the measured runtime commit remains
`02a6d90b0e4389238d728316c33d6890be3d507b`. The final docs commit adds only documentation and two doc-comment
`**Limit:**` blocks in `LeanIn/Runtime/Net.lean` (lines 3099–3103 and 3160–3164; line count 8510 on both
revisions); `git diff 02a6d90 -- LeanIn/Runtime/Net.lean` changes only those two 5-line doc-comment hunks,
stripping `/- ... -/` and `--` comments yields byte-identical files, and no code token, signature, type,
identifier or control flow changes. No re-measure of changed runtime code was taken and the final docs commit
is not claimed as a new measured runtime commit.

**Limits:** shared host `guanyin` with no CPU pinning and load values recorded above; callgrind serializes
execution and models no cache hierarchy; whole-process Ir includes about 169.7M fixed
startup/executor/loopback scaffolding; workload is loopback `127.0.0.1` with a fixed 64-byte payload or chunks
`[32, 0, 32]` and one synchronized peer; the eager result covers only the eager-owner-lane success path and
the fallback residual is sampled only at N=0/N=1 in `fallback-control` (no Join positive rows there); wall
startup dominates (about 150–180 ms) with 9–43 ms spreads; one raw `-1` variance in head direct-vector pair 2
`pthread_mutex_lock` is recorded; no threshold, ratio or cross-invocation guarantee is asserted; no general
weak-memory proof is taken; accepted native bytes or an eager prefix cannot be recalled, there is no
lossless-cancelable write promise and no general zero-copy/async-borrow promise. Raw scratch path
`/tmp/p295-measure-20261221T150700Z` and its files (`results-cg.tsv`, `results-wall.tsv`, `parsed-cg.tsv`,
`logs/ir-slopes.tsv`, `logs/symbol-increment-summary.tsv`, `logs/symbol-increments.txt`,
`logs/symbol-discovery.txt`, `logs/wall-samples.tsv`, `logs/wall-derived.txt`, `logs/chunk-env.log`,
`logs/build-env.txt`, `logs/smoke-env.txt`, `logs/cgtest-env.txt`) are external and not committed.

## P297: owner-lane eager pinned receive fast path (measured on 2ecbab4 against 1141cf43)

### P297.1 Provenance, sources, commands, build and scratch

The measured runtime/test commit is `2ecbab4af5491b26519e597522b139350da65455` (`2ecbab4`), branch `wi/p297`, with base `1141cf43eb44188f6f35176e4cd71dced090b129` (`1141cf43`, v0.29.1). Measurements were taken on 2026-12-21 UTC on shared host `guanyin`, Linux `6.18.68` x86_64, 32 CPUs, valgrind 3.27.1 and Lean 4.35.0. Recorded host load averages (1/5/15-minute) were head run start `2.13/2.83/2.64` and end `1.61/2.57/2.56`; base run start `1.56/2.55/2.55` and end `1.49/2.31/2.47`.

Head ran from the clean worktree at `2ecbab4` with `.lake` built; base ran from the isolated archive `/tmp/p297-base-KY0nAF` extracted with `git archive 1141cf43eb44188f6f35176e4cd71dced090b129 | tar -x -C /tmp/p297-base-KY0nAF`, with the four final test paths (`tests/pinned-owner-lane-contract.{md,sh}`, `tests/pinned-owner-lane/OWN9-measure.lean`, `tests/pinned-owner-lane/OWN12-caller.lean`) copied byte-identically from head and base controls built with `nix develop -c lake build controls`. Runner scratch was `/tmp/p297-measure-head` and `/tmp/p297-measure-base`; raw `.cg`, parsed outputs and logs are external and not committed.

Commands, with `OWN12` as the selector:

```bash
rm -rf /tmp/p297-measure-head && mkdir -p /tmp/p297-measure-head
flock -x /tmp/maren-heavy-build.lock env \
  LEANIN_PINNED_OWNER_LANE_SCRATCH=/tmp/p297-measure-head \
  LEANIN_PINNED_OWNER_LANE_WATCHDOG=600 \
  nix develop -c bash tests/pinned-owner-lane-contract.sh OWN12
rm -rf /tmp/p297-measure-base && mkdir -p /tmp/p297-measure-base
flock -x /tmp/maren-heavy-build.lock env \
  LEANIN_PINNED_OWNER_LANE_SCRATCH=/tmp/p297-measure-base \
  LEANIN_PINNED_OWNER_LANE_WATCHDOG=600 \
  bash -c "cd /tmp/p297-base-KY0nAF && nix develop -c bash tests/pinned-owner-lane-contract.sh OWN12"
```

Head exited 0 with a single validated OWN12 record, 2026-12-21T23:25:50Z–23:26:45Z.

### P297.2 Callgrind campaign — raw Ir and slopes

Callgrind ran one head/base run per side and mode; raw whole-process Ir and slopes `(Ir(max) - Ir(0)) / N` are:

| mode | N range | side | Ir(N=0) | Ir(max) | slope Ir/op |
| --- | --- | --- | ---: | ---: | ---: |
| recv-fast | 0/1000 | base `1141cf43` | 171,271,283 | 200,001,157 | 28,729.874 |
| recv-fast | 0/1000 | head `2ecbab4` | 171,331,824 | 195,707,581 | 24,375.757 |
| recv-with-fast | 0/200 | base `1141cf43` | 171,341,558 | 181,031,843 | 48,451.425 |
| recv-with-fast | 0/200 | head `2ecbab4` | 171,269,774 | 180,309,925 | 45,200.755 |
| recv-fallback | 0/1 | base `1141cf43` | 169,769,220 | 169,800,594 | 31,374.0 |
| recv-fallback | 0/1 | head `2ecbab4` | 170,042,946 | 170,010,074 | -32,872.0 |

Whole-process Ir includes about 169.7–171.3M fixed startup/executor/loopback scaffolding and constant peer loopback setup/write; the single head/base callgrind run per side is deterministic symbol evidence, not a timing threshold or ratio claim.

### P297.3 Symbol increments, probe records and base red observation

Symbol increments are `count(N=max) - count(N=0)` per side. On `recv-fast` (`recvOnDeliverRoute`, N=0→1000):

| symbol | base delta | head delta |
| --- | ---: | ---: |
| `np_ctx_owner_read` | 0 | 1000 |
| `np_ctx_owner_read_take` | 0 | 1000 |
| `np_uv_ctx_take_t` | 1000 | 1000 |
| `np_uv_ctx_read_t` | 1000 | 0 |
| `np_ctx_raw_register_t` | 1000 | 0 |
| `np_ctx_raw_take_t` | 1000 | 0 |
| `lean_io_basemutex_lock` / `unlock` | 4000 / 4000 | 0 / 0 |
| `pthread_mutex_lock@@GLIBC_2.2.5` / `unlock` | 10000 / 10000 | 2000 / 2000 |
| `uv_mutex_lock` | 6000 | 2000 |
| direct/stop/join/fast-write families | 0 | 0 |

The remaining head `pthread_mutex_lock`/`unlock` +2000 and `uv_mutex_lock` +2000 per 1000 reads are the native loop `sub_lock` park/wake handshake (`np_uv_ctx_run_once_timeout`); base also paid raw-registry, Lean `carrierLoops`/readGate/poll locks. `np_ticket_next` is atomic (not a mutex in the shell map).

`lean_io_condvar_new` is 0 in both runs; `lean_io_condvar_wait` and `lean_io_condvar_notify_all` are startup-floor symbols asserted within the bounded setup-floor band `-1 <= increment <= 1` (observed `lean_io_condvar_wait` N=0=4, N=1000=3, delta=-1 on the committed-bytes rerun; a per-read regression +1000 fails).

On `recv-with-fast` (`PinnedConn.recvWithPinned`, N=0→200; H1P path):

| symbol | base delta | head delta |
| --- | ---: | ---: |
| `np_ctx_owner_read` / `_take` | 0 / 0 | 200 / 200 |
| `np_uv_ctx_take_t` | 200 | 200 |
| `np_uv_ctx_read_t` | 200 | 0 |
| `np_ctx_raw_register_t` / `np_ctx_raw_take_t` | 200 / 200 | 0 / 0 |
| `OwnerStop.register` / `commitOwner` / `identifies` | 200 / 200 / 200 | 200 / 200 / 200 |
| `lean_io_basemutex_lock` / `unlock` | 1800 / 1800 | 1000 / 1000 |
| `pthread_mutex_lock` / `unlock` | 3000 / 3000 | 1400 / 1400 |
| `uv_mutex_lock` | 1200 | 400 |
| `np_ctx_direct_*`/raw/direct reads, condvar | 0 | 0 (condvar wait -1 both) |

Head retains 5 Lean basemutex locks/request on this path (stop registration, `Leaf.watchCancel`/context-cancel, Task cancel observer etc.); raw-registry register/take and `carrierLoops`/readGate/notePoll locks are gone; native loop `sub_lock` contributes 2 `uv_mutex_lock`/request and pthread total includes it plus retained Lean locks.

On `recv-fallback` (`recvOnDeliverRoute` closed-connection fallback, N=0→1):

| symbol | base delta | head delta |
| --- | ---: | ---: |
| `np_ctx_owner_read` | 0 | 1 (declined admission) |
| `np_ctx_owner_read_take` | 0 | 0 |
| `np_uv_ctx_take_t` | 0 | 0 |
| `np_uv_ctx_read_t` | 1 | 1 |
| `np_ctx_raw_register_t` / `np_ctx_raw_take_t` | 1 / 1 | 1 / 1 |
| `pthread_mutex_lock` / `unlock` | 16 / 16 | 15 / 15 |
| `uv_mutex_lock` | 8 | 8 |

Positive general raw-registry/read-submission increments show the fallback detector responds on both sides.

Probe records on head are:
- `pinnedSendMeasure|n=1|mode=recv-fast|sent=1|done=1`
- `pinnedSendMeasure|n=1|mode=recv-with-fast|sent=1|done=1`
- `pinnedSendMeasure|n=1|mode=recv-with-query-fast|sent=1|done=1`

Head probes record `np_ctx_owner_read=1`, `np_ctx_owner_read_take=1`, `np_uv_ctx_take_t=1` each; stop-registration is positive on recv-with-fast (1) and recv-with-query-fast (2). Base probes record owner read/take `0`, `np_uv_ctx_take_t=1`, and recv-with-fast/query stop registration 1/2.

Base red observation: base exited 1 after its behavior record completed and parsed; the first failing assertion was `pinned-owner-lane-contract: OWN12 assertion failed: OWN12 eager probe recv-fast ownerReadCalls (value 0, want 1)` (2026-12-21T23:26:47Z–23:28:00Z). Head exited 0 with one validated OWN12 record.

### P297.4 Remaining locks, registry, H1P residuals, metered executor and limits

What remains on the eager submit/complete path and why: owner-thread TLS context admission (`np_ctx_owner_read` via `direct_admit_ctx`/`direct_gate` atomics), the tiny per-entry atomic spin bit for exact-ticket cross-thread withdrawal versus owner completion in the lazy owner-read slot array (no pthread/Lean mutex), the global atomic ticket mint (`np_ticket_next`, lock-free), and the native loop `ctx->sub_lock` park/wake/application handshake in `np_uv_ctx_run_once_timeout`/`apply_submits` (+2 `uv_mutex_lock`/read; raw pthread setup floor plus that). Foreign withdrawal (`np_ctx_owner_read_take` from a cancel observer off the owner thread) uses `ctx_acquire`'s existing context-registry lock (owner thread uses the TLS fast path); foreign delivery wake uses the existing route; direct gate/drain and fallback paths remain: timed/stalled controlled receives (`recvTimeoutWithdrawable`/`recvStallWithdrawable`), awaited Join receives (`Conn.recv`/`PinnedConn.recv`), and direct-view connections keep the existing ticketed/general paths. Default no-controls `recvWithPinned`/`recvWith?` use `fastControlledRecv -> Io.recvWithdrawable`; `recvAsync` calls `Io.recvWithdrawable` directly with its own mutex/condvar arbiter and its underlying read can take the owner-read fast path (the `recv-with-fast` callgrind claim covers `recvWithPinned`, not `recvAsync`'s arbiter). A stop-only no-deadline controlled receive uses `generalControlledRecv`, whose `deadline = none` arm calls `Io.recvWithdrawable` and may still take the fast path. All fallback uses the same ticket and error voices.

H1P path accounting: `PinnedConn.recvWithPinned -> fastControlledRecv -> Io.recvWithdrawable` gets the owner-read fast path; retained first-wins residuals are stop registration (`onStopItem`/`commitStopItemCore`, H1P 3.0/request), `Leaf.watchCancel`/context-cancel observer (H1P 8.0/request), and `Task.Cancel.new` (inline 1/request, mailbox 2/request). Pinned scheduling (`pinnedTaken` steady 2/request group, inline 6.1/request mailbox), `ProcessWaits.register` (4.07/request), mailbox basemutex 41.07/request and pthread 60.18/request, broadcasts 0 and `gettid` 1.19 are out of scope for this raw read/ticket fast path and routed to #298. H1P v0.29.1 counted `carrierLoopForCtx?` 1.0/request and `tryRegisterRawCtx` 2.0/request; both are removed on the admitted owner-read path in this change.

Metered executor limit: `Sched.Executor.newMetered` adds its own per-fired-item `Executor.fireMetered` Lean basemutex counter lock; the receive callgrind fixture uses unmetered `Sched.Executor.new` to isolate the runtime receive path, so that metering lock is not attributed to the receive fast path. `recv-fallback` retains the metered `connectPinned` harness and its positive general-path raw registry increments.

No lossless-cancelable receive promise: withdrawing the Lean registration clears the exact owner-read callback, and bytes from a delivery with no consumer remain in the shim buffer for the next read; an accepted native read cannot be recalled, and the original data-loss rules are preserved. There is no public API, signature or semantic change. Callgrind serializes execution and models no cache hierarchy; no threshold, ratio, wall-time speedup or cross-invocation guarantee is claimed. The single bounded exception is the `recv-fast` condvar setup-floor band `-1 <= increment <= 1` for `lean_io_condvar_wait`/`lean_io_condvar_notify_all` (observed `lean_io_condvar_wait` N=0=4, N=1000=3, delta=-1 on the committed-bytes rerun); `lean_io_condvar_new`, the Lean mutex family and every other forbidden symbol remain deterministic per-read zero.

### P297.5 Decision

**Decision:** keep the owner-lane eager pinned receive fast path on the deterministic callgrind/lock/registry evidence and OWN12 contracts; no public API/signature/semantic change is made, no wall time was measured, and no throughput claim is made.

## P300: owner-lane no-controls eager receive/settlement fast path (measured on df0a20b against f9f2456)

### P300.1 Provenance, sources, commands and record

The measured runtime commit is `df0a20b826bbed3242a86c0f5bbd783fe651447f` (`df0a20b`), on the measured head tree; the measured base commit is `f9f2456d9c563628c08cf2b2bd275c703e232d55` (`f9f2456`), on an isolated base tree. Measurements were taken on 2026-12-22 UTC on shared host `guanyin`, Linux `6.18.68` x86_64, AMD Ryzen 9 7950X3D 16-Core Processor, 32 online logical CPUs, Lean 4.35.0 and valgrind 3.27.1 (`--tool=callgrind`, summary `events: Ir`). Recorded 1/5/15-minute load averages were base before `3.24/3.48/3.34` and after `3.45/3.31/3.29`; head before `3.45/3.31/3.29` and after `3.15/3.19/3.24`.

The committed raw paired record is [`bench/results/callgrind-p300-df0a20b.txt`](../bench/results/callgrind-p300-df0a20b.txt); the sidecar campaign record with the complete staging, compile command and limits is [`bench/results/campaign-p300-df0a20b.md`](../bench/results/campaign-p300-df0a20b.md). Both sides compiled the same byte-identical `tests/pinned-owner-lane/OWN9-measure.lean` (`sha256 1b5b386b64e7829defb5b4d182c384bfb30f47c8697003ed7f4b86d48be4b72b58`); `LeanIn/Runtime/Net.lean` has `8681` lines at the runtime commit. Source-hash provenance is `baseAsyncSha256=83940ece261ab8e2f7ccd0d01479be69112d91cd6ff8ae6d371d9ee03de95660` and `runtimeAsyncSha256=ed0fe693e3b969e3f90ac4c9e5ba332d7d04a6adf431810de41504518167637b`.

The two sides were built and measured serially, one build or measurement process at a time, with external scratch under `<scratch>` outside the repository (`<repo>` stands for the checkout under measurement). Build and compile command shape, using the runtime tree (the isolated base tree substitutes its own relative sources and `.lake` directory):

```text
cd <repo>
nix develop -c lake build controls
nix develop -c bash -euo pipefail -c '
  repo="<repo>"; tmp="<scratch>"; measure="$repo/tests/pinned-owner-lane/OWN9-measure.lean"
  rsp="$repo/.lake/build/bin/controls.rsp"
  link="$tmp/link.rsp"
  grep -v "LeanIn/Exe/Controls\.c\.o\.export" "$rsp" > "$link"
  for name in Runtime/Basic Runtime/Io Runtime/Multi Runtime/VM Runtime/Leaf Runtime/Clock \
      Runtime/Time Runtime/Net Task/Basic Task/Send Task/Error Sched/Basic Sched/Executor; do
    if ! grep -q "LeanIn/$name\.c\.o\.export" "$link"; then
      printf "\"%s\"\n" "$repo/.lake/build/ir/LeanIn/$name.c.o.export" >> "$link"
    fi
  done
  cc -shared -fPIC -o "$tmp/lp-atomic.so" \
    "$repo/.lake/build/ir/LeanIn/Runtime/AtomicUInt64.c.o.export" \
    "$repo/.lake/build/lib/libnetuv.a" -luv
  cc -c -O2 -I"$(lean --print-prefix)/include" -o "$tmp/peer.o" \
    "$repo/tests/pinned-owner-lane/OWN1-peer.c"
  lake env lean --load-dynlib="$tmp/lp-atomic.so" --stdin -c "$tmp/OWN9-measure.c" < "$measure"
  lake env leanc -o "$tmp/OWN9-measure" "$tmp/OWN9-measure.c" "$tmp/peer.o" "@$link"
'
```

Each of the 46 measurements ran in a fresh process:

```text
timeout 600 valgrind --tool=callgrind --quiet \
  --callgrind-out-file="<scratch>/<side>/cg/<mode>-<n>.cg" \
  <scratch>/<side>/OWN9-measure measure <n> <mode> \
  >"<scratch>/<side>/log/<mode>-<n>.out" 2>"<scratch>/<side>/log/<mode>-<n>.err"
```

Seven eager modes (`recv-fast`, `recv-q-fast`, `recv-with-fast`, `recv-with-query-fast`, `recv-async-fast`, `recv-compiled-with-fast`, `recv-compiled-async-fast`) ran at `N=0`, `N=1` and `N=1000`; the closed-connection `recv-fallback` control ran at `N=0` and `N=1`, on both sides. In each receive mode the loopback peer writes a constant 8192-byte payload and shuts down before a gate releases the pinned body. Each mode performs one unmeasured size-1 warm-up read that arms read-ahead and leaves the remainder buffered, then `N` measured size-8 reads. The query and async wrapper modes run warm-up plus `N` reads in one wrapper body, so their wrapper entry floor is constant in `N`. Every run exited `0` and wrote one exact `pinnedSendMeasure|n=<n>|mode=<mode>|sent=<sent>|done=1` line; the head `N=1` probe records are `pinnedSendMeasure|n=1|mode=recv-fast|sent=1|done=1`, `pinnedSendMeasure|n=1|mode=recv-q-fast|sent=1|done=1`, `pinnedSendMeasure|n=1|mode=recv-with-fast|sent=1|done=1`, `pinnedSendMeasure|n=1|mode=recv-with-query-fast|sent=1|done=1`, `pinnedSendMeasure|n=1|mode=recv-async-fast|sent=1|done=1`, `pinnedSendMeasure|n=1|mode=recv-compiled-with-fast|sent=1|done=1`, `pinnedSendMeasure|n=1|mode=recv-compiled-async-fast|sent=1|done=1`, and `pinnedSendMeasure|n=1|mode=recv-fallback|sent=0|done=1` (all 46 exact records are carried inside the raw record's `P300-RUN` rows).

### P300.2 Paired callgrind Ir, symbol slopes, probe increments and wrapper floors

Paired total `Ir` from the committed record:

| Mode | base N=0 | base N=1 | base N=1000 | head N=0 | head N=1 | head N=1000 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| `recv-fast` | 171198474 | 171220169 | 196326803 | 171265508 | 171282351 | 186285177 |
| `recv-q-fast` | 171220976 | 171265655 | 218662606 | 171225777 | 171241808 | 187129923 |
| `recv-with-fast` | 171280304 | 171328921 | 217066171 | 171224815 | 171237322 | 187081822 |
| `recv-with-query-fast` | 171241682 | 171279955 | 209945569 | 171247539 | 171262379 | 185744249 |
| `recv-async-fast` | 171258394 | 171319533 | 228378770 | 171263493 | 171282466 | 184844849 |
| `recv-compiled-with-fast` | 171271705 | 171325654 | 224494337 | 171343335 | 171361127 | 185484913 |
| `recv-compiled-async-fast` | 171284979 | 171426546 | 243060886 | 171299784 | 171310624 | 183994882 |
| `recv-fallback` | 169999806 | 169968869 | — | 169935971 | 169969204 | — |

All symbol relations below are call-count deltas (`calls`) from the raw `P300-DELTA` rows over `N=0→N=1` and `N=0→N=1000` (the `N=0` floor absorbs the warm-up):

| Symbol family | Base `N=0→N=1` / `N=0→N=1000` | Head `N=0→N=1` / `N=0→N=1000` |
| --- | --- | --- |
| `np_ctx_owner_read_buffered` | `0/0` on every eager mode | `1/1000` on every eager mode |
| `np_ctx_owner_read` and `np_ctx_owner_read_take` | `1/1000` on every eager mode | `0/0` on every eager mode |
| `np_uv_ctx_take_t` | `1/1000` on every eager mode | `0/0` on every eager mode |
| `OwnerStop.register` boxed | `0/0` on `recv-fast`; `1/1000` on `recv-q-fast`/`recv-with-fast`/`recv-with-query-fast`/`recv-async-fast`; `2/2000` on compiled modes | `0/0` on every eager mode |
| `Leaf.watchCancel` | `0/0` on base `recv-fast`, `recv-q-fast`, `recv-with-query-fast` and `recv-compiled-with-fast`; `1/1000` on base `recv-with-fast`, `recv-async-fast` and `recv-compiled-async-fast` | `0/0` on every eager mode |
| `Leaf.unwatchCancel` | `1/1000` on base `recv-with-fast` only; `0/0` on every other base eager mode | `0/0` on every eager mode |
| `Task.Cancel.new` | `0/0` on direct/query/async modes; `1/1000` on base compiled modes | `0/0` on every eager mode |
| `pinnedTaken` family (`np_pinned_cell_take`, push/pop/attempt) | positive per-read slopes on base eager modes (for example `np_pinned_cell_take` `2/2000` on `recv-fast`, `4/4000` on compiled modes) | `0/0` on every eager mode |
| `PinnedConn.route` accessor | `0/0` on direct/query/async modes; `1/1000` on base compiled modes | `0/0` on every eager mode |
| folded ICF generic `ProcessWaits.register` `Std_Mutex.atomically` family | constant positive startup/fallback floor, no per-read slope asserted | `0/0` on every eager mode |

Head absolute `np_ctx_owner_read_buffered` calls are `1→2→1001` for the direct eager modes and `2→3→1002` for the compiled eager modes (the extra compiled floor call is the second warm-up entry); the slope from `N=0` is exactly `N` on every eager mode. Base has zero `np_ctx_owner_read_buffered` calls in every run. The target families mapped to measured slopes are `OwnerStop.register`/`OwnerStop.commitOwner`/private `commitStopItemCore`/`onStopItem`, `Leaf.watchCancel`/`unwatchCancel`, `Task.Cancel.new`/`Task.Cancel.mint`, `Task.Join.new`/join completion, `pinnedTaken`/`PinnedCell` take/push (`np_pinned_cell_take`, `np_pinned_cell_push_owner`, `pushPinnedOwnerRaw`, `popPinnedRaw`, `attemptPinned`), and the folded ICF generic `ProcessWaits.register` mutex symbols: all have zero per-read slope on direct and compiled eager modes, with positive `N`-independent wrapper floors at `N=0` only.

Constant head wrapper floors at `N=0` (zero `N` slope; routed to #298 option 2+1 as outer-wrapper costs, not per-eager-read costs):

| Head mode | `PinnedConn.route` | `Pinned.placeOn` lam | `OwnerStop.register` boxed | `Task.Join.new` | `np_pinned_cell_take` |
| --- | ---: | ---: | ---: | ---: | ---: |
| `recv-with-query-fast` | 1 | 1 | 2 | 2 | 7 |
| `recv-async-fast` | 1 | 1 | 2 | 2 | 7 |
| `recv-compiled-with-fast` | 2 | 1 | 3 | 2 | 8 |
| `recv-compiled-async-fast` | 2 | 1 | 3 | 2 | 8 |

For `recv-q-fast` and `recv-with-fast`, the `OwnerStop.register` boxed floor is `1` at `N=0`, constant in `N`; `recv-fast` has none. Compiled eager modes carry constant positive `OwnerStop`/`Task.Cancel.new`/`Task.Join.new`/pinned-cell take floors at `N=0` with zero per-read slope; `recv-compiled-async-fast` additionally records one constant `Leaf.watchCancel` call at `N=0` (zero per-read slope), while `recv-compiled-with-fast` records no `Leaf.watchCancel`/`Leaf.unwatchCancel` calls at `N=0` (`Leaf.unwatchCancel` is `0` at `N=0` for both compiled modes).

Fallback control `recv-fallback` (closed connection, `N=0→N=1`): both sides record positive general declined-read increments — `np_ctx_owner_read` delta `1`, `np_uv_ctx_read_t` delta `1`, raw registry (`np_ctx_raw_register_t`/`np_ctx_raw_take_t`) delta `1`/`1`, `np_pinned_cell_take` delta `2`, `lean_io_basemutex_lock` delta `7`, and positive `OwnerStop.register`/`Leaf.watchCancel`/`Task.Cancel.new` counts at `N=0` and `N=1` — while `np_ctx_owner_read_buffered`, `np_ctx_owner_read_take` and `np_uv_ctx_take_t` have delta `0`. This is an affirmative same-detector control on the general path, not a performance threshold.

Base observation: at `f9f2456` the public receive APIs existed and the same 46 runs completed with exact `pinnedSendMeasure` lines; the fast export was absent (`np_ctx_owner_read_buffered` calls `0` everywhere), owner-read/take/ctx-take slopes were `N`, stop/leaf/cancel/pinned-take/route families sloped with `N` on the modes that used them, and compiled modes showed positive route/stop/cancel/token slopes. No reconstructed cut was staged.

### P300.3 Per-request mapping, limits, supersession and decision

Per-request mapping: on the no-controls owner-lane eager buffered path of the existing pinned receive/await APIs (`PinnedConn.recvOnDeliverRoute`, `recv?`, `recvWithPinned` default controls, `recvWith?` default controls, `recvAsync`) and the compiled pinned-body awaited `recvWith?`/`recvAsync` shape on the carried connection, already-buffered bytes or observed EOF settle inline on the owner lane through the internal `np_ctx_owner_read_buffered` export (`OwnerBufferedRead`/pure-headed `OwnerBufferedReadPlan`/`ownerBufferedRead` bridge) with no per-request `OwnerStop` registration/commit, `Leaf.watchCancel`, `Task.Cancel.new`, `Task.Join`/pinned-lane item, or native read registration. A decline, controls-present (deadline or stop), parked/empty buffer, closed/cancelled/error state, first EOF before the native EOF flag is observed, direct-view connection, or aliased/stored/ascribed/different-`PinnedConn` awaited operand keeps the existing typed controlled fallback and generic `PinnedConnRoute.awaitOp` lowering. Eager inline continuation is bounded by buffered volume and `MAX_BUF`; no fairness or stack-depth guarantee is claimed. No existing public API/signature/awaitability row/typed-outcome/field or consumer semantic change is made; the additive internal non-consumer plumbing (`OwnerBufferedRead`, `OwnerBufferedReadPlan`, `ownerBufferedRead`, `PinnedConnEagerAwaitPlan`, `PinnedConn.awaitEagerRecvWith?`, `PinnedConn.awaitEagerRecvAsync`) carries no awaitability row or effect verb and is excluded by EN1, with classifier groups and awaitability rows unchanged; `sendAsync` and the awaited/parked/fallback send paths retain their per-await stop registration.

Limits: no wall-time, throughput, ratio, threshold or direct downstream H1P measurement was run or claimed; callgrind serializes execution and models no cache hierarchy on a shared host with the loads recorded above; the raw record carries `noWallTimeClaim=1` and `noThresholdRatio=1`. There is no lossless-cancelable receive promise; stop/deadline/cancel/close/first-wins and no-loss behavior remain owned by the existing fallback and behavior contracts, and an accepted native read cannot be recalled. Mailbox handoff/locks, `Task.Join`/`Drain`, and native owner-read `sub_lock`/TLS/direct-gate costs are untouched and routed to #298 option 2+1. Constant `route.run`/`Pinned.placeOn`/compiled-entry wrapper floors at `N=0` are recorded separately and routed to #298 option 2+1.

Provenance and supersession: `baseAsyncSha256=83940ece261ab8e2f7ccd0d01479be69112d91cd6ff8ae6d371d9ee03de95660` and `runtimeAsyncSha256=ed0fe693e3b969e3f90ac4c9e5ba332d7d04a6adf431810de41504518167637b`. The P297 current-tree `recv-fast`/`recv-with-fast`/`recv-with-query-fast` readings and the §18.5 statement that `LeanIn/Async.lean` is unchanged are retained as historical measured records only; P300 supersedes the current-tree receive readings and changes `LeanIn/Async.lean` through the authorized internal lowering exception while A255 metadata `asyncSha256` remains the historical base hash `83940...`. The EL8 baseline check reports the same pre-existing changed-path list on the isolated base tree and the head tree (no P300, `bench/results/`, or `tests/` path appears in that list); it is a pre-existing base failure recorded for handoff, neither green nor waived.

**Decision:** keep the owner-lane no-controls eager receive/settlement fast path on the deterministic callgrind and OWN13/OWN14 contract evidence; no existing public API/signature/semantic change is made, no wall time was measured, and no throughput, ratio or threshold claim is made.

## P302: bounded client-Pinned internal fast paths (measured on 04014d2 against 13f76e66)

### P302.1 Provenance, sources, commands and host snapshots

The measured implementation head is `04014d249e25f75430a60b20ac71ec0012ad2f0a` (`04014d2`), on branch `wi/p302`, with base `13f76e660bbb507f457554f43a2f143ff64610a5` (`13f76e66`). The runtime changes are commit `0f488c7b0a60e21387763d487b08c8798a38cc11` (single-step `Pinned.liftIO`/`PinnedConn.liftIO`, connectionless `closedFlag`, private `Pinned.ofRun`/`run` and `OwnerToken.ofImpl`/`toImpl` identity lowering, inline owner predicates) and commit `04014d249e25f75430a60b20ac71ec0012ad2f0a` (`PinnedClient` eager send/sendAll, no-controls recv on the private `PinnedSlot`, folded owner/direction/session gates, owner-lane session/stream `OwnerLaneCell` state and the PFP1/PFP2/PFP4 contract additions). The PFP3 contract was added in `0f488c7`.

Host snapshot collected on 2026-12-23T00:15:34Z UTC during the documentation/pin verification pass on shared host `guanyin`: `uname -a` `Linux guanyin 6.18.68 #1-NixOS SMP PREEMPT_DYNAMIC Mon Dec 14 10:16:32 UTC 2026 x86_64 GNU/Linux`, `nproc` `32`, `/proc/loadavg` `2.14 1.85 1.76`, Lean `4.35.0` and valgrind `3.27.1`. The symbol slopes below are the recorded contract runs on the implementation head `04014d2` and isolated base `13f76e66`; the snapshot records the host state at this verification time rather than a fresh callgrind campaign, and the final contract bytes re-run the same selectors.

The exact focused commands are:

```bash
nix develop -c bash tests/pinned-client-fastpath-contract.sh PFP1
nix develop -c bash tests/pinned-client-fastpath-contract.sh PFP2
nix develop -c bash tests/pinned-client-fastpath-contract.sh PFP3
nix develop -c bash tests/pinned-client-fastpath-contract.sh PFP4
```

The base red runs use the same contract bytes copied into an isolated `git archive 13f76e660bbb507f457554f43a2f143ff64610a5 | tar -x -C <scratch>` tree built serially away from the head tree; no cut is staged. Each measurement mode runs fresh `valgrind --tool=callgrind --quiet` processes at fixed `N` (`0/100` for the loop modes, `0/1` for `recv-wait`) and normalizes symbol clones by stripping trailing `'<digits>` suffixes. Raw `.cg` files, parsed TSVs and logs stay external under `<scratch>` and are not committed; the exact rows and parser/positive/absent controls live in [`tests/pinned-client-fastpath-contract.md`](../tests/pinned-client-fastpath-contract.md).

### P302.2 Callgrind symbol slopes and counts

`PFP1` (`PinnedClient.send`/`sendAll` owner-lane eager write, `N=0→100`) head `send-full` slopes are `np_ctx_owner_try_write` `0 -> 100` (slope `100`) and `np_ctx_owner_try_writev` `0`; `sendall-full` slopes are `np_ctx_owner_try_writev` `100` and `np_ctx_owner_try_write` `0`. Every queried queued/registration helper (`Task_Join_new___redArg`, `Task_Join_new___boxed`, `np_uv_ctx_write_t`, `np_uv_ctx_writev_t`, `Io_send`, `Io_sendAll`, `Io_sendAllWithRefusal`, their `__lam__0`/`__lam__1` helpers, `Io_freshTicket`/boxed, `withdrawRawTicket`, `tryRegisterRawCtx`, `register`) reads slope `0` at head (with `Io_freshTicket`/`Io_register` constant at `1 -> 1` in the loop), while at base `send-full` records `np_uv_ctx_write_t`, `Io_send`, `Io_send___lam__0`, `Io_send___lam__1`, `Io_register` and `Task_Join_new___redArg` slope `100` and `sendall-full` records `np_uv_ctx_writev_t`, `Io_sendAll`, `Io_sendAllWithRefusal___lam__0`/`___lam__1` and `Task_Join_new___redArg` slope `100`. Head observations `Task_Cancel_new` slope `100` and `l_Std_Mutex_new___redArg`/`lean_io_basemutex_new` slope `400` (base `500`) are driver-side observations only; the same-run `Pinned_bind___redArg___lam__0___boxed` positive symbol control is `100` on both sides. The head behavior record is the 25-byte `pfp1-alphapfp1-betapfp1-x` (hex `706670312d616c706861706670312d62657461706670312d78`), covering `send("pfp1-alpha")`, `sendAll(["pfp1-","beta"])`, empty calls and `sendAll([empty; "pfp1-"; empty; "x"])`; the reset arm observes both sends as typed `.io` errors with details `a socket write failed: ECONNRESET (-104)` and `Io: the connection is closed`.

`PFP2` (no-controls `PinnedClient.recv`) normalized slopes, base | head:

| mode | `np_ctx_owner_read_buffered` | `Join_new` family | `Cancel_new` | invoked `Async_spawn` constructor (`lam__2` / boxed) | `Io_recv` | `Leaf_race` boxed constructor | other queried Join/Cancel/spawn/Leaf rows |
| --- | --- | --- | --- | --- | --- | --- | --- |
| `recv-eof` (`N=0→100`) | `0 / 100` | redArg `600 / 0`, boxed `0 / 0` | `200 / 0` | `200 / 0` / `200 / 0` | `100 / 0` | `100 / 0` | `0 / 0` |
| `recv-suffix` (`N=0→100`) | `0 / 0` | redArg `100 / 0`, boxed `0 / 0` | `100 / 0` | `0 / 0` / `0 / 0` | `0 / 0` | `0 / 0` | `0 / 0` |
| `recv-wait` (`N=0→1`) | `0 / 1` | redArg `6 / 3`, boxed `0 / 0` | `2 / 0` | `2 / 1` / `2 / 0` | `1 / 1` | `1 / 0` (`Leaf_race` top/redArg/`lam__3` `0 / 0`) | `Io_recvCore` `0 / 0` |

In `recv-wait` the head Join count `3` is the slot readiness Join plus `Io_recv`'s completion Join and the spawned read's Join; base `6` adds the fresh `neverStop`/`ReadSlot` readiness joins/tokens and the stop watcher. The same-invocation `control-retbind` positive symbol slope is `100` in every PFP2 mode; the per-mode `Pinned_bind...boxed` rows are `0` observations and are not asserted `== N`.

`PFP3` (single-step `liftIO` and private identity lowering) normalized wrapper-symbol slope sums are `0` at head for every mode and `2400` (`lift-connless-generic`, 11 symbols), `2500` (`lift-connless-conn`, 12 symbols), `2600` (`lift-conn-generic`, 13 symbols) and `2700` (`lift-conn-conn`, 14 symbols) at base. The common per-symbol base slopes (all `0` at head) are `Pinned_specImpl___redArg___lam__0___boxed` `400`, `OwnerToken_specImpl___lam__0___boxed` `400`, `laneOwns` `100`, `OwnerToken_same` `200`, `EAsync_ofAsync___redArg___lam__0___boxed` `300`, `EAsync_ofAsync___redArg___lam__1` `300`, `Async_ofIO___redArg___lam__0` `200`, `Async_ofIO___redArg___lam__0___boxed` `200`, `stepOwnerLane?___lam__0___boxed` `100` and `Pinned_liftIOError___redArg___lam__0` `100`; The connectionless-environment modes add `noConnectionClosed___boxed` `100`; the `PinnedConn.liftIO` modes add `PinnedConn_liftIO___redArg___lam__7___boxed` `100`; and the connection-backed-environment modes add `PinnedConn_isClosed` and `PinnedConn_isClosed___boxed` `100` each and `PinnedConn_specImpl___lam__0___boxed` `100`. The same-run `Pinned_bind___redArg___lam__0___boxed` positive symbol control is `100` on both sides. `lean_alloc_closure` totals are detector sanity only: `control-retbind` is `5 -> 105` (slope `100`) at base and `5 -> 305` (slope `300`) at head, and the four lift modes are `5 -> 105` or `3 -> 103` (slope `100`) at base and `5 -> 205` or `3 -> 203` (slope `200`) at head; `lean_alloc_closure` is `static inline` in `lean.h`, so these callgrind calls are inlining artifacts and carry no allocation or regression claim.

`PFP4` (folded owner/direction/session gates and owner-only `OwnerLaneCell` state, `N=0→100`) base | head slopes are: `Pinned.awaitTask` top `0 | 0`, `Pinned.awaitTask___redArg` `800 | 100` (the head `100` is one `Pinned.awaitTask` per `responseBody` construction of `next := responseNext impl`, while the returned source's `next` is not run in `pure-gates`); `l_Std_Mutex_new___redArg` `2600 | 0` and `lean_io_basemutex_new` `2600 | 0`; `np_owner_lane_cell_new` `0 | 200`, `np_owner_lane_cell_mark_on_publish` `0 | 200`, `np_owner_lane_cell_get` `0 | 900`, `np_owner_lane_cell_set` `0 | 200`, `np_owner_lane_cell_swap` `0 | 0`, `np_owner_lane_cell_destroy` `0 | 0`; `OwnerStop.firesOnRegisteredLane?` top `0 | 0`, `___redArg` `600 | 600`, `___boxed` `0 | 0` (family sum `600` both sides as the positive execution control), `LaneProvenance.classify` `1200 | 600` (observation); every queried wrapper symbol reads `0` at head, with base positives `withCtx___redArg___lam__0`/`___boxed` `600`, `PinnedClient.requireOwner___lam__0___boxed` `600`, `PinnedClient.requireOwner___lam__1`/`___boxed` `600`, `PinnedClient.requireOwner___lam__2___boxed` `600` and `PinnedClient.ownerHere?` `600` (while `withCtx`, `withCtx___redArg`, `requireOwner`, `requireOwner___lam__0`, `requireOwner___lam__2`, `requireOwnerP` and `ownerHere?___boxed` read `0` on both sides); `Pinned_bind...boxed` in `pure-gates` is `2500 | 900` as an observation. The same-run `control-retbind` positive symbol control is `100` on both sides.

### P302.3 Behavior controls, base red, decision and deferred limits

All behavior controls print their `ok` lines on both head and isolated base: PFP1 `send-eager`, `send-partial` and `send-controls`; PFP2 `recv-suffix-eof`, `recv-busy-release`, `recv-close`, `recv-error` and `recv-controlled`; PFP3 lift, close, stop-closed, stop-open, foreign and connless arms plus all 11 public-surface negative probes; PFP4 `exchange`, `teardown` and `owner-refusal`. Base exits `1` on its own `Then` in every scenario: PFP1 on the eager-export/queued-symbol slopes, PFP2 on the eager-buffer/Join/Cancel/spawn/Leaf slopes, PFP3 on nonzero wrapper-sum slopes `2400/2500/2600/2700`, and PFP4 on `awaitTask`/Mutex/wrapper/owner-cell rows. Head exits `0` with the exact measured rows above.

**Decision:** keep the bounded internal fast paths on the deterministic callgrind symbol-count evidence and public behavior controls; no public API/signature/typed-outcome/awaitability-row/opacity/refusal-text change is made, no wall time was measured, and no throughput, ratio or threshold claim is made. The contract's exact slope assertions and positive/absent symbol controls are re-run on the final contract bytes.

**Limits (deferred).** No zero-allocation arbitrary `Pinned` do-sequence or representation/compiler lowering is implemented or claimed; no public `Pinned` eliminator or representation change is added; `PinnedCell`/`mark_mt` is not removed; no `Join`/`Cancel`/native/`c/netuv.c` change is made; no fully ticket/route/stop/`Join`/`Cancel`-free pinned client read/write is implemented (it requires a new direct API or a native ticketless path); `recv?`'s arbitrary stop/deadline arbitration is retained; `Pinned.awaitTask`'s contract is unchanged for arbitrary awaited tasks; `IO.getTID` arming-path work is deferred; downstream C3 adoption and remeasurement is deferred; and no throughput or wall-time claim is made. Callgrind serializes execution and models no cache hierarchy; workload shapes are loopback only with fixed `N`; a fresh wait that starts a read still allocates one `Task.Join` and one spawned read plus the native read completion Join; `PinnedClient` lifecycle `State`, `suffix` and private `PinnedSlot` remain `Std.Mutex`-guarded; session/stream `OwnerLaneCell` cells have no runtime foreign guard and rely on the owner gate before every cell access, are published at creation with `markOnPublish` and are never destroyed; the private `PinnedSlot` copy of `Transport.ReadSlot` has an internal invariant-violation prefix outside the public contract; raw callgrind files stay external under `<scratch>` and no new `bench/results` record is committed.

## P319: cross-thread FastRecvState fallback allocation trim (measured on ad4c04d against ef137cc)

### P319.1 Provenance, commands and host snapshot

The measured runtime commit is `ad4c04d8271134bdcabc3f32b2615ce19dba41ce` (`ad4c04d`); the measured base commit is `ef137ccf2d1094b676d24a6b7203f97bfd24a287` (`ef137cc`). Host snapshot collected on 2026-12-23 UTC on shared host `guanyin`, Linux `6.18.68` x86_64, AMD Ryzen 9 7950X3D 16-Core Processor, 32 online logical CPUs, Lean 4.35.0 and valgrind 3.27.1; recorded 1/5/15-minute load averages `1.39/1.49/1.63`.

Exact commands; each closed-connection callgrind arm runs fresh processes and the behavior caller runs its public-API episodes:

```bash
nix develop -c bash tests/pinned-recv-fastpath-contract.sh FP1
nix develop -c bash tests/pinned-recv-fastpath-contract.sh FP2
nix develop -c bash tests/pinned-recv-fastpath-contract.sh FP3
```

Base-red and head observations: on isolated base `ef137cc`, FP1 exits 1 at its own assertion `headAtomicNewDelta=3` (want 2); FP2 and FP3 each exit 1 at own assertion `allocCellDelta=5` (want 3) after affirmative behavior and control fields pass; on head `ad4c04d` the same contract bytes exit 0 with one validated record line per scenario.

### P319.2 Cell allocation and closed-connection callgrind slopes

The cross-thread (`watchContextCancel = true`) `FastRecvState` in `fastControlledRecv` allocated four cells at base (`laneClaim IO.Ref`, separate `action AtomicUInt64` and `doneCell AtomicUInt64` atomics, `cleanup IO.Ref`) and allocates two cells at head: one packed `doneBit`-tagged `AtomicUInt64` claim/done word (`FastRecvClaim.shared`) plus `cleanup IO.Ref`. The owner-lane `watchContextCancel = false` branch keeps its two `IO.Ref` cells (`laneClaim`+`cleanup`) and is unchanged.

On the closed-connection no-controls fallback arm, callgrind slopes per fallback receive are:

- `np_atomic_u64_new`: `3 -> 2` (base -> head);
- `lean_st_mk_ref`: `2 -> 1`;
- combined cell delta (`np_atomic_u64_new + lean_st_mk_ref`): `5 -> 3`;
- `lean_io_basemutex_lock`: `12` on both sides, with observed breakdown `Leaf.watchCancel` table `3`, `publishSubmitted` `3`, `ProcessWaits.register` `4`, `tryPushPinnedRaw` `2` (the closed socket still takes `Io.recvWithdrawable -> recvRawTicket`, adding submission locks);
- the live open-route fast path retains `5` locks (`2` executor inject + `3` Leaf table), stated separately from the closed-connection arm;
- `Leaf.watchCancel` / `Leaf.unwatchCancel`: `1` / `1` on both sides (context-cancellation observer retained);
- `Task.Cancel.watch`: `0` on both sides;
- `Std.Mutex.new` / `lean_io_basemutex_new`: `0` on both sides.

### P319.3 Rejection record and limits

**Rejected alternative:** replacing `Leaf.watchCancel` with `Task.Cancel.watch` is not made: bare `Task.Cancel.cancel` would wake a parked receive, and `preSettlement` ordering and failure precedence would change. The `Leaf.watchCancel`/`Leaf.unwatchCancel` observer therefore remains.

**Limits.** There is no strict lock-free sequential receive claim; the cross-thread fast path retains its `Leaf.watchCancel` observer and the basemutex locks that observer takes. There is no lossless-cancelable receive promise: withdrawing the Lean registration cannot recall a native read already accepted by a loop. Callgrind serializes execution and models no cache hierarchy. No wall-time, throughput, ratio or threshold claim is made. Downstream inline `Task.Cancel.new` and its two `Std.Mutex` allocations remain outside this path and deferred. No public API, signature, awaitability, typed-outcome or consumer semantic change is made. The owner-lane `watchContextCancel = false` path is unchanged.

## P319 continuation: native owner-close wait slots and stop-registration partial (measured on 9e7146f against e9e06d3)

### P319 continuation.1 Provenance, commands and host snapshot

The measured runtime commit is `9e7146f7218e4ba3fc99ec173ceb377660642fee` (`9e7146f`); the measured base commit is `e9e06d327d5d6075f378596bf64b87c8796d4ae2` (`e9e06d3`). Host snapshot collected on 2026-12-27 UTC on shared host `guanyin`, Linux `6.18.71` x86_64, AMD Ryzen 9 7950X3D 16-Core Processor, 32 online logical CPUs, Lean 4.35.0 and valgrind 3.27.1; recorded 1/5/15-minute load averages `8.53/8.33/8.32`.

Exact commands; each callgrind arm runs fresh processes and the behavior caller runs its public-API episodes:

```bash
nix develop -c bash tests/pinned-recv-fastpath-contract.sh FP1
nix develop -c bash tests/pinned-recv-fastpath-contract.sh FP3
nix develop -c bash tests/pinned-recv-fastpath-contract.sh FP6
```

Base-red and head observations: on isolated base `e9e06d3`, FP6 exits 1 at its own live measurement assertion `headLiveLockDelta=8` (want 6) after all behavior and affirmative control fields pass; on head `9e7146f` the same contract bytes exit 0 with one validated record line. FP1 and FP3 pin the closed-connection arm at `lean_io_basemutex_lock` `12` on base and `10` on head.

### P319 continuation.2 Staged scope, measured slopes and residuals

The implemented slice is Stage 0 (native owner-close wait-slot state machine in `c/pinned_cell.c` and `LeanIn/Runtime/PinnedCell.lean`: a bounded `16`-slot generation/phase table with register/cancel/commit/seal and sequentially consistent arbitration) plus the stop-registration-only partial in `LeanIn/Sched/Executor.lean` and `LeanIn/Runtime/Net.lean`: `fastControlledRecv` registers its close settlement on the owner lane's native wait slot and commits its single settlement through the owner FIFO append, with the inject `onStopItem`/`commitStopItemCore` path as fallback; `Executor.stop` seals every worker cell's wait slots before it publishes `stopping`. Eager and ready owner-lane receive and send paths are untouched.

On the live open-route no-controls fallback scaffold, callgrind slopes per receive are:

- `lean_io_basemutex_lock`: `8 -> 6` (base -> head); the scaffold carries `3` continuation-wrapper `Std.Mutex.atomically` locks from `runDriving lam2` on both sides, so the fallback-only derivation is `(8 - 3) -> (6 - 3) = 5 -> 3`, removing the `2` Executor inject-cell locks (`onStopItem` registration and `commitStopItemCore` commit) and leaving the `3` `Leaf` observer-table locks;
- `np_owner_wait_register`: `0 -> 1` and `np_owner_wait_commit`: `0 -> 1` per receive;
- `np_owner_wait_seal`: total `0 -> 1` per process from `Executor.stop`;
- `Leaf.watchCancel` / `Leaf.unwatchCancel`: `1` / `1` on both sides (context-cancellation observer retained);
- `Task.Cancel.watch`: `0` on both sides;
- `Std.Mutex.new` / `lean_io_basemutex_new`: `0` on both sides.

On the closed-connection no-controls fallback arm, `lean_io_basemutex_lock` is `12 -> 10` (base -> head), removing the same two Executor inject-cell locks and retaining the closed-socket `Io.recvWithdrawable -> recvRawTicket` submission locks and the `Leaf` observer locks.

Explicit residuals:

- the `3` `Leaf.watchCancel`/`Leaf.unwatchCancel` observer-table locks remain on the live fallback (the Stage 2 native cancel-observer table is not implemented);
- the closed-connection arm retains its submission/registry locks: `Leaf.watchCancel` table `3`, `publishSubmitted` `3`, and `ProcessWaits.register` folded mutex family `4`; the base `12` also included `tryPushPinnedRaw` `2`, the two Executor inject-cell locks (`onStopItem` registration and `commitStopItemCore` commit) removed on head, so head is `10`;
- a foreign-origin close-slot commit wakes through the existing inject cell (`pinnedBroadcasts` and `cv.notifyAll`) plus `runWorkerWake`, so the cross-thread/foreign commit wake path keeps that inject-cell residual;
- the native table-full fallback path is covered by the native probe but is not staged as a public-boundary scenario (the serialized single-connection public receive cannot deterministically fill 16 slots);
- downstream inline `Task.Cancel.new` and its two `Std.Mutex` allocations remain deferred.

There is no strict lock-free sequential receive claim; the native owner-close wait-slot partial removes the two Executor inject-cell locks on the normal owner-lane path only. There is no lossless-cancelable receive promise: withdrawing the Lean registration cannot recall a native read already accepted by a loop. Callgrind serializes execution and models no cache hierarchy. No wall-time, throughput, ratio or threshold claim is made. No public API, signature, awaitability, typed-outcome or consumer semantic change is made.

## A255: compiled async echo allocation, refcount and GC reductions (measured against `c4373a6`)

### A255.1 Provenance and method

These rows were measured on 2026-12-18 in the UTC window 22:30:58Z–22:38:07Z (main
records 22:30:58–22:37:05Z; repeat records 22:37:19–22:38:07Z) on shared host `guanyin`,
kernel `6.18.68`, AMD Ryzen 9 7950X3D 16-Core Processor, 32 online logical CPUs. The base
tree was a freshly extracted isolated archive of base commit `c4373a601aeeeda8db413209c01520cfdc202e79`
(`c4373a6`) at `/tmp/a255-base` with no `.lake` directory before its clean build; the
measured head was the `wi/a255` worktree after removing `.lake` (dirty worktree based on
`c4373a6`; no future commit hash is invented). Both trees were built clean, not warmed:
the base archive ran `nix develop -c lake build defuncEcho controls` (149 jobs, exit 0),
and the head tree ran a build-directory-free `nix develop -c lake build` (70 jobs,
exit 0). All measurements and gate re-checks in this record were retaken on those
clean-built trees; earlier warm scratch outputs were not used (they were moved aside to
`/tmp/a255-measure-warm` and `/tmp/a255-measure-rep-warm`). The implementation changes
are confined to `LeanIn/Async.lean` (Slices 1 and 2:
state-specialized raw-effect helpers and the lock-free guarded await). The Task.Basic and
DefuncEcho audit disposition is no change: `LeanIn/Task/Basic.lean`,
`LeanIn/Exe/DefuncEcho.lean` and `LeanIn/Async/Machine.lean` are byte-identical to
`c4373a6`. `DefuncEcho`'s measured workload and native writev path are unchanged: `amEcho`
still awaits `recvRaw c 65536`, `sendAllRaw c #[req]` and `recurse`
(`LeanIn/Exe/DefuncEcho.lean:23-26`), with mode dispatch `:176-197` and CLI/main `:288-327`
untouched, and `sendAllRaw` still takes the native writev path
(`LeanIn/Runtime/Io.lean:9162-9187`, `c/netuv.c:2407`, `c/netuv.c:6189`).

Shared-host load averages (1/5/15-minute) across the async, awaitOp and paired records
ranged from `11.23,15.69,18.38` to `37.63,29.95,24.43`; per-arm load snapshots before and
after each run are carried in the tables below. Host load was very high and shared, so the
deterministic callgrind counts are the primary evidence.

Method: `defuncEcho async` under Valgrind callgrind with instrumentation enabled only for
the client phase (`valgrind --tool=callgrind --instr-atstart=no
--callgrind-out-file=<scratch>/<name>.cg <tree>/.lake/build/bin/defuncEcho <port> async
--workers <n>`, `callgrind_control -i on <pid>`, `python3 bench/echo-client.py 127.0.0.1
<port> <conns> <rounds> <payload>`, off and dump), annotated with `callgrind_annotate
--inclusive=yes --tree=both --threshold=100 --auto=no`. Shapes: 1 connection × 1,000
rounds × 1,024 bytes with `--workers 2` (primary); 8 connections × 125 rounds × 1,024 bytes
with `--workers 2` (1,000 rounds total); 1 connection × 1,000 rounds × 1,024 bytes with
`--workers 1` (control). Main and repeat runs wrote to separate external `--out` directories
(`/tmp/a255-measure` and `/tmp/a255-measure-rep`). The guarded `awaitOp` workload is the
in-process compiled driver with fixed N=1000 awaits (A255.3). Paired same-host throughput
is 8 connections × 5,000 rounds × 1,024 bytes with `--workers 2`, 6 alternating cycles
(A255.4). Row tables carry `side` and `commit` (`c4373a6` for base; `wi/a255 (c4373a6+dirty)`
for head). All raw callgrind and paired files were kept as external scratch evidence and
are not committed under `bench/results/`.

Post-measurement source-hash refresh (2026-12-20): W283 changed `LeanIn/Async.lean` only in compiler comments and an exhaustive `readySelectTerm` no-op branch for the new `SelectArm` constructors; the measured `amEcho` lowering and workload are unchanged and the A255 measurements were not rerun. The pre-W283 source hash was `8640699e954b510c76f81248d15c5b302cebb2a2da1cb5869d8f2f022f4293c7`.

Record metadata

```text
baseCommit=c4373a601aeeeda8db413209c01520cfdc202e79
baseShort=c4373a6
measuredHead=wi/a255 worktree
measuredDate=2026-12-18T22:38:07Z
host=guanyin
kernel=6.18.68
cpu=AMD Ryzen 9 7950X3D 16-Core Processor
cpus=32
asyncSha256=83940ece261ab8e2f7ccd0d01479be69112d91cd6ff8ae6d371d9ee03de95660
machineSha256=1abb4dc41046a1e96f3dbeb070ab0138b99dfed7880e92831312d606fa4aa5c7
taskBasicSha256=b1c0b9f6e9780bd0785539ad3eecdd0bec81c9b91873cb24e42e77fd049dc388
defuncEchoSha256=d4dc1d19cb2c2b0c5b35a5660bdfa32449f9e93dbac3fc129dcbf3eda831b1bc
```

### A255.2 Callgrind: compiled defuncEcho async allocation and callgraph

`memory/refcount/GC self Ir` and `memory/refcount/GC inclusive Ir` are the sums over the
eight symbols `lean_dec_ref_cold`, `lean_mark_mt`, `mi_free`,
`lean_alloc_small_object_core`, `lean_free_object`, `lean_dec_ref_known`, `mi_malloc` and
`lean_alloc_object` (self Ir and inclusive Ir respectively). `alloc_small selected` and
`alloc_object selected` count call arcs from the selected `amEcho` state/continuation
callers only. The row table covers all three shapes on both main and repeat runs
(primary, 8×125 and workers-1):

| run | shape | workers | side | commit | date (UTC) | load before (1/5/15) | load after (1/5/15) | total Ir | memory/refcount/GC self Ir | memory/refcount/GC inclusive Ir | alloc_small total | alloc_small selected | alloc_object total | alloc_object selected |
| --- | --- | ---: | --- | --- | --- | --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| main | 1x1000 | 2 | base | c4373a6 | 2026-12-18T22:30:58Z | 11.23,15.88,18.48 | 11.37,15.69,18.38 | 60324881 | 19558042 | 27304108 | 168139 | 2000 | 48022 | 3001 |
| main | 1x1000 | 2 | head | wi/a255 (c4373a6+dirty) | 2026-12-18T22:31:43Z | 19.51,17.33,18.84 | 24.50,18.54,19.21 | 60875657 | 19671074 | 27545375 | 168338 | 0 | 48850 | 3001 |
| main | 8x125 | 2 | base | c4373a6 | 2026-12-18T22:33:25Z | 37.63,25.16,21.54 | 35.26,24.87,21.46 | 31108540 | 10801871 | 14685832 | 83940 | 2000 | 24359 | 3008 |
| main | 8x125 | 2 | head | wi/a255 (c4373a6+dirty) | 2026-12-18T22:33:29Z | 35.26,24.87,21.46 | 33.39,24.66,21.41 | 30540074 | 10573537 | 14334320 | 80938 | 0 | 24147 | 3008 |
| main | 1x1000 | 1 | base | c4373a6 | 2026-12-18T22:33:34Z | 33.39,24.66,21.41 | 34.64,25.06,21.56 | 34406149 | 9513524 | 14115091 | 98340 | 2000 | 34108 | 3001 |
| main | 1x1000 | 1 | head | wi/a255 (c4373a6+dirty) | 2026-12-18T22:33:38Z | 34.64,25.06,21.56 | 35.31,25.36,21.68 | 34190286 | 9420970 | 13984118 | 96280 | 0 | 34087 | 3001 |
| repeat | 1x1000 | 2 | base | c4373a6 | 2026-12-18T22:37:19Z | 24.92,29.16,24.23 | 21.05,28.09,23.96 | 58818013 | 19018914 | 26724137 | 163766 | 2000 | 45875 | 3001 |
| repeat | 1x1000 | 2 | head | wi/a255 (c4373a6+dirty) | 2026-12-18T22:37:34Z | 21.05,28.09,23.96 | 17.91,27.05,23.69 | 60384039 | 19594752 | 27354814 | 167927 | 0 | 47133 | 3001 |
| repeat | 8x125 | 2 | base | c4373a6 | 2026-12-18T22:37:41Z | 17.91,27.05,23.69 | 17.68,26.85,23.64 | 30964605 | 10732749 | 14643302 | 83343 | 2000 | 24238 | 3008 |
| repeat | 8x125 | 2 | head | wi/a255 (c4373a6+dirty) | 2026-12-18T22:37:45Z | 17.68,26.85,23.64 | 17.30,26.62,23.59 | 30990239 | 10719520 | 14594037 | 82190 | 0 | 24387 | 3008 |
| repeat | 1x1000 | 1 | base | c4373a6 | 2026-12-18T22:37:51Z | 17.30,26.62,23.59 | 16.80,26.36,23.52 | 34627838 | 9583576 | 14215495 | 99023 | 2000 | 34308 | 3001 |
| repeat | 1x1000 | 1 | head | wi/a255 (c4373a6+dirty) | 2026-12-18T22:37:55Z | 16.80,26.36,23.52 | 15.93,26.03,23.42 | 34189811 | 9420472 | 13989845 | 96280 | 0 | 34087 | 3001 |

**Per-symbol instructions and calls, primary shape (1 connection × 1,000 rounds, workers 2).**

| symbol | base calls | base self Ir | base incl Ir | head calls | head self Ir | head incl Ir |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| `lean_dec_ref_cold` | 330576 | 5921855 | 8717234 | 327501 | 5937718 | 8773966 |
| `lean_mark_mt` | 22178 | 3593925 | 3594962 | 22570 | 3629725 | 3630762 |
| `mi_free` | 216169 | 4321266 | 4380083 | 217196 | 4342151 | 4415557 |
| `lean_alloc_small_object_core` | 168139 | 2869047 | 3101069 | 168338 | 2873934 | 3134354 |
| `lean_free_object` | 126533 | 977927 | 3547660 | 126552 | 983018 | 3554128 |
| `lean_dec_ref_known` | 37841 | 731680 | 1729154 | 38460 | 742464 | 1755944 |
| `mi_malloc` | 48030 | 710144 | 900934 | 48858 | 722414 | 920567 |
| `lean_alloc_object` | 48022 | 432198 | 1333012 | 48850 | 439650 | 1360097 |

**Per-symbol instructions and calls, repeat primary shape (1 connection × 1,000 rounds, workers 2).**

| symbol | base calls | base self Ir | base incl Ir | head calls | head self Ir | head incl Ir |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| `lean_dec_ref_cold` | 321219 | 5764879 | 8507954 | 331715 | 5968454 | 8795098 |
| `lean_mark_mt` | 21377 | 3519948 | 3520985 | 22517 | 3640376 | 3641413 |
| `mi_free` | 209649 | 4191339 | 4248991 | 215068 | 4299247 | 4361747 |
| `lean_alloc_small_object_core` | 163766 | 2802974 | 3193638 | 167927 | 2866523 | 3124398 |
| `lean_free_object` | 122038 | 937524 | 3414502 | 124565 | 958867 | 3487788 |
| `lean_dec_ref_known` | 36665 | 711634 | 1678820 | 38360 | 740215 | 1751311 |
| `mi_malloc` | 45883 | 677741 | 873246 | 47141 | 696873 | 884491 |
| `lean_alloc_object` | 45875 | 412875 | 1286001 | 47133 | 424197 | 1308568 |

**Per-symbol call counts on the other shapes (main and repeat 8×125 workers 2, and workers-1 control on both runs).**

| symbol | main 8x125 w2 base | main 8x125 w2 head | repeat 8x125 w2 base | repeat 8x125 w2 head | main 1x1000 w1 base | main 1x1000 w1 head | repeat 1x1000 w1 base | repeat 1x1000 w1 head |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `lean_dec_ref_cold` | 150331 | 145059 | 148953 | 147488 | 115553 | 115473 | 116535 | 115473 |
| `lean_mark_mt` | 9545 | 9345 | 9423 | 9587 | 18076 | 18062 | 18242 | 18062 |
| `mi_free` | 108363 | 105149 | 107645 | 106641 | 132451 | 130373 | 133335 | 130373 |
| `lean_alloc_small_object_core` | 83940 | 80938 | 83343 | 82190 | 98340 | 96280 | 99023 | 96280 |
| `lean_free_object` | 53291 | 50555 | 52853 | 51434 | 90279 | 88226 | 90868 | 88226 |
| `lean_dec_ref_known` | 5096 | 4821 | 4932 | 5156 | 19066 | 19049 | 19232 | 19049 |
| `mi_malloc` | 24423 | 24211 | 24302 | 24451 | 34111 | 34090 | 34311 | 34090 |
| `lean_alloc_object` | 24359 | 24147 | 24238 | 24387 | 34108 | 34087 | 34308 | 34087 |

**Inclusive callgraph and allocation-site evidence.** The selected `amEcho` state and
continuation callers are the `amEcho_step` public step family and the generated private
state-helper family `__stateStep_s{i}` (for example `__stateStep_s1`, whose generated
symbol is `...amEcho_____stateStep__s1___...`). On all three shapes the selected `amEcho`
state/continuation caller arcs into `lean_alloc_small_object_core` fall from 2000 to 0:
primary base 2000 (callers `amEcho_step...lam__0___boxed` 1000 plus
`amEcho_step...lam__1` 1000), head 0 (none selected); 8×125 base 2000, head 0; workers-1
base 2000, head 0. The connection-entry wrapper arcs
(`amEcho...serveConnection...lam__2`, 2 for 1 connection and 16 for 8 connections) are
excluded from the selected subset and remain as setup controls. Selected `amEcho` arcs into
`lean_alloc_object` remain nonzero and unchanged: 3001 base / 3001 head on primary and
workers-1 and 3008 both on 8×125. On primary and workers-1 the base caller is
`amEcho_step...` 3001 and the head callers are
`lp_leanin___private_LeanIn_Exe_DefuncEcho_0__amEcho_____stateStep__s1___at___00amEcho_step___at___00amEcho_run___at___00acceptLoop_spec__7_spec__14_spec__34`
2000 plus its `...___lam__0___boxed` 1000 plus `amEcho_step...` 1; on 8×125 the base caller is
`amEcho_step...` 3008 and the head callers are the helper 2000 plus its
`...___lam__0___boxed` 1000 plus `amEcho_step...` 8. These remaining objects are
continuation closures and the `#[req]` array, not state constructors. The eliminated arcs
are the transient `St` state constructors avoided by the private state-specialized helpers;
the public `St`/`step`/`run`/spawn shapes remain unchanged.

**Object-count reduction versus allocator effects.** The deterministic object-count
reduction is the 2,000 selected state-constructor arcs removed per 1,000 rounds (2000 → 0),
while continuation closures and the `#[req]` array objects remain (3001 / 3008 selected
`lean_alloc_object` arcs). No allocator tuning was made: `mi_malloc`, `mi_free`,
`lean_dec_ref_cold`, `lean_dec_ref_known`, `lean_mark_mt`, `lean_free_object`,
`lean_alloc_small_object_core` and `lean_alloc_object` totals include event-loop and carrier
work, so their instruction and count deltas follow the fewer objects and changed
event-loop work rather than an allocator change. On the noisy primary 2-worker shape total
Ir and memory/refcount/GC counts rose in both main and repeat runs because of
nondeterministic carrier/event-loop work, so no total-Ir reduction claim is made for that
shape: main total Ir 60324881 → 60875657 (+0.91%), repeat 58818013 → 60384039 (+2.66%);
main memory/refcount/GC self Ir 19558042 → 19671074 (+0.58%), repeat 19018914 → 19594752
(+3.03%); main alloc_small total 168139 → 168338 (+199, +0.12%), repeat 163766 → 167927
(+4161, +2.54%), while alloc_small selected falls 2000 → 0 on every shape and run and
alloc_object selected stays 3001 on primary/workers-1 and 3008 on 8×125. On the controls
total Ir and alloc_small fell on 8×125 main and both workers-1 runs: 8×125 main 31108540 →
30540074 (-1.83%), alloc_small 83940 → 80938 (-3002, -3.58%); 8×125 repeat 30964605 →
30990239 (+0.08%), alloc_small 83343 → 82190 (-1153, -1.38%); workers-1 main 34406149 →
34190286 (-0.63%), alloc_small 98340 → 96280 (-2060, -2.09%); workers-1 repeat 34627838 →
34189811 (-1.26%), alloc_small 99023 → 96280 (-2743, -2.77%).

**Residual unowned refcount and marking cost (all shapes and runs).**

| workload | side | `lean_st_ref_swap` calls / self / incl | `lean_st_ref_get` calls / self / incl | `lean_mark_mt` calls / self / incl |
| --- | --- | --- | --- | --- |
| main 1x1000 w2 | base | 20474 / 427274 / 3980946 | 42985 / 696245 / 696245 | 22178 / 3593925 / 3594962 |
| main 1x1000 w2 | head | 20878 / 435598 / 4024594 | 43630 / 706743 / 706743 | 22570 / 3629725 / 3630762 |
| main 8x125 w2 | base | 9307 / 195159 / 3030091 | 17337 / 283077 / 283077 | 9545 / 2840447 / 2847658 |
| main 8x125 w2 | head | 9057 / 190109 / 3001588 | 17014 / 277875 / 277875 | 9345 / 2816919 / 2824205 |
| main 1x1000 w1 | base | 14059 / 295239 / 1304953 | 38144 / 570166 / 570166 | 18076 / 1078043 / 1078405 |
| main 1x1000 w1 | head | 14048 / 295008 / 1304046 | 38112 / 569692 / 569692 | 18062 / 1077316 / 1077678 |
| repeat 1x1000 w2 | base | 19640 / 410096 / 3890658 | 41718 / 675547 / 675547 | 21377 / 3519948 / 3520985 |
| repeat 1x1000 w2 | head | 20918 / 436190 / 4036364 | 43603 / 705944 / 705944 | 22517 / 3640376 / 3641413 |
| repeat 8x125 w2 | base | 9152 / 192032 / 3013722 | 17140 / 279918 / 279918 | 9423 / 2826747 / 2834437 |
| repeat 8x125 w2 | head | 9359 / 196211 / 3039155 | 17410 / 284256 / 284256 | 9587 / 2847984 / 2855674 |
| repeat 1x1000 w1 | base | 14188 / 297948 / 1317006 | 38472 / 575052 / 575052 | 18242 / 1088016 / 1088378 |
| repeat 1x1000 w1 | head | 14048 / 295008 / 1304046 | 38112 / 569692 / 569692 | 18062 / 1077316 / 1077678 |

In the repeat primary 2-worker run these residuals likewise rose (`lean_st_ref_swap` calls
19640 → 20918, `lean_mark_mt` 21377 → 22517, `lean_st_ref_get` 41718 → 43603), tracking the
extra carrier/event-loop work of that noisy shape; in the workers-1 control they stayed flat
(main ref_swap 14059 → 14048, mark_mt 18076 → 18062, ref_get 38144 → 38112; repeat
14188 → 14048, 18242 → 18062, 38472 → 38112). The 8×125 controls moved modestly
(main ref_swap 9307 → 9057, mark_mt 9545 → 9345, ref_get 17337 → 17014; repeat 9152 → 9359,
9423 → 9587, 17140 → 17410). These costs live in Executor/OwnerCell/Runtime paths outside
A255 ownership and are recorded as residual, not changed here.

### A255.3 Callgrind: guarded awaitOp driver

The driver is a scratch compiled Lean program built from the public LeanIn API: `async def
waitLoop (u : Unit) (push : Item → BaseIO Unit) (n : Nat) (acc : Nat) : Nat` with `if n ==
0 then return acc`, `let x : Nat := await (LeanIn.Async.Machine.awaitOp push
(LeanIn.Task.Async.ofIO (pure 1)))`, `let n := n - 1`, `let acc := acc + x`, `recurse`;
`main` invokes `waitLoop.run () (fun _ => pure ()) 1000 0` and prints `awaitop|value=<v>`.
The driver prints `awaitop|ready` and blocks on one byte from stdin; the fixture toggles
callgrind on, writes the release byte, runs the fixed N=1000 awaits and observes the exit
status and `awaitop|value=1000`. The driver source lives only in external scratch. The two
invocation lines are in A255.6 and repeated here:

```text
nix develop -c bash tests/echo-allocation-contract.sh MEASURE --workload awaitOp --side base --tree /tmp/a255-base --out /tmp/a255-measure --commit c4373a601aeeeda8db413209c01520cfdc202e79 --iterations 1000
nix develop -c bash tests/echo-allocation-contract.sh MEASURE --workload awaitOp --side head --tree . --out /tmp/a255-measure --iterations 1000
```

Base and head provenance and load snapshots (main and repeat):

| run | side | date (UTC) | load before (1/5/15) | load after (1/5/15) |
| --- | --- | --- | --- | --- |
| main | base | 2026-12-18T22:33:44Z | 35.31,25.36,21.68 | 35.93,25.65,21.79 |
| main | head | 2026-12-18T22:36:55Z | 28.37,29.95,24.43 | 28.37,29.95,24.43 |
| repeat | base | 2026-12-18T22:38:01Z | 15.22,25.71,23.33 | 15.22,25.71,23.33 |
| repeat | head | 2026-12-18T22:38:07Z | 14.48,25.38,23.24 | 13.64,25.03,23.14 |

Base → head for the main run; the repeat run produced the same call counts, per-await
fields and head values, with base total Ir 20413583 (vs 20415528 main) and base
`lean_alloc_small_object_core` inclusive Ir 529664 (vs 531609 main):

| metric | base | head |
| --- | ---: | ---: |
| total Ir | 20415528 | 17419715 |
| `Std_Mutex_atomically` total calls | 1000 | 0 |
| `Std_Mutex_atomically` selected calls | 1000 | 0 |
| `Std_Mutex_atomically` self Ir | 74000 | 0 |
| `Std_Mutex_atomically` inclusive Ir | 2073611 | 0 |
| `Std_Mutex_atomically` matching blocks | 1 | 0 |

Total Ir fell from 20415528 to 17419715 (-14.67%) in the main run and from 20413583 to
17419715 (-14.67%) in the repeat run.

| symbol | base calls | head calls | base self Ir | head self Ir | base incl Ir | head incl Ir |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| `np_atomic_u64_fetch_add_relaxed` | 0 | 1000 | 0 | 15000 | 0 | 15000 |
| `np_atomic_u64_new` | 1000 | 2000 | 42000 | 84000 | 461394 | 909981 |
| `lean_alloc_closure` | 8001 | 6001 | 416052 | 312052 | 1211616 | 928328 |
| `lean_alloc_object` | 9001 | 6001 | 81009 | 54009 | 273709 | 196206 |
| `lean_alloc_small_object_core` | 21009 | 18009 | 358837 | 307573 | 531609 | 438833 |
| `mi_malloc` | 10003 | 8003 | 149503 | 119599 | 218124 | 193240 |
| `mi_free` | 31012 | 26012 | 620289 | 520287 | 629966 | 529208 |
| `lean_dec_ref_cold` | 6005 | 8005 | 878190 | 796190 | 2761955 | 2511741 |
| `pthread_mutex_lock` | 1008 | 8 | 35286 | 286 | 35286 | 286 |
| `lean_io_basemutex_new` | 3000 | 2000 | 63000 | 42000 | 741428 | 488602 |

Selected guarded-await caller arcs: `Std_Mutex_atomically` selected calls base 1000 from
caller `...LeanIn_Async_Machine_awaitOp...spec__6___lam__1` → head 0.
`lean_alloc_closure` selected calls base 6000 (callers `...spec__6` 5, `...spec__6'2` 4995,
`...spec__6___lam__1` 1000) → head 4000 (callers `...spec__6` 4, `...spec__6'2` 3996;
`...___lam__1` 1000 → 0). `lean_alloc_object` selected 0 → 0;
`lean_alloc_small_object_core` selected 0 → 0.

Per-await fields (exact recorded values):

| per-await field | base | head |
| --- | ---: | ---: |
| `fetchAddRelaxedPerAwait` | 0.0000 | 1.0000 |
| `atomicNewPerAwait` | 1.0000 | 2.0000 |
| `mutexTotalPerAwait` | 1.0000 | 0.0000 |
| `mutexSelectedPerAwait` | 1.0000 | 0.0000 |
| `allocClosureCallsPerAwait` | 8.0010 | 6.0010 |
| `allocObjectCallsPerAwait` | 9.0010 | 6.0010 |
| `allocSmallCallsPerAwait` | 21.0090 | 18.0090 |
| `miMallocCallsPerAwait` | 10.0030 | 8.0030 |
| `miFreeCallsPerAwait` | 31.0120 | 26.0120 |
| `decRefColdCallsPerAwait` | 6.0050 | 8.0050 |
| `baseMutexNewPerAwait` | 3.0000 | 2.0000 |
| `pthreadMutexLockPerAwait` | 1.0080 | 0.0080 |

The raw `perAwait` summary field records `n/a` at base and `1` at head (the fetch-add count
per await); the individual per-await fields above are the recorded values.

### A255.4 Paired same-host throughput

Paired runs used 8 connections × 5,000 rounds × 1,024-byte payload with `--workers 2`,
fresh server per side per cycle, alternating cycle order starting `base head`; each ratio
is computed from that cycle's own base and head rps. Host load (1/5/15) was
`26.74,29.58,24.34` at the start and `24.92,29.16,24.23` at the end of the invocation; the
host was busy and shared. `head/base` is the dimensionless multiplier computed from the
same cycle's two recorded rps rows as `head rps / base rps` (1.0000 = equal throughput).
Raw cycles:

| cycle | order | base rps | head rps | head/base ratio (head rps / base rps, dimensionless) |
| ---: | --- | ---: | ---: | ---: |
| 1 | base head | 70183.9 | 64322.9 | 0.9165 |
| 2 | head base | 72715.6 | 70831.7 | 0.9741 |
| 3 | base head | 71956.2 | 79075.2 | 1.0989 |
| 4 | head base | 97014.4 | 83196.7 | 0.8576 |
| 5 | base head | 98226.7 | 73364.8 | 0.7469 |
| 6 | head base | 89622.4 | 89147.0 | 0.9947 |

Per-cycle load snapshots (1/5/15-minute):

| cycle | base load before | base load after | head load before | head load after |
| ---: | --- | --- | --- | --- |
| 1 | 26.74,29.58,24.34 | 26.74,29.58,24.34 | 26.74,29.58,24.34 | 26.74,29.58,24.34 |
| 2 | 26.74,29.58,24.34 | 26.74,29.58,24.34 | 26.74,29.58,24.34 | 26.74,29.58,24.34 |
| 3 | 26.74,29.58,24.34 | 26.74,29.58,24.34 | 26.74,29.58,24.34 | 26.74,29.58,24.34 |
| 4 | 24.92,29.16,24.23 | 24.92,29.16,24.23 | 26.74,29.58,24.34 | 24.92,29.16,24.23 |
| 5 | 24.92,29.16,24.23 | 24.92,29.16,24.23 | 24.92,29.16,24.23 | 24.92,29.16,24.23 |
| 6 | 24.92,29.16,24.23 | 24.92,29.16,24.23 | 24.92,29.16,24.23 | 24.92,29.16,24.23 |

Base rps median 81169.00 (range 70183.9–98226.7); head rps median 76220.00 (range
64322.9–89147.0); head/base ratio median 0.9453 (range 0.7469–1.0989). The paired reading
is noisy (ratios across 1 on both sides, host load high and shared); decision:
`inconclusive; no throughput claim`. Every `head/base` value is the same-cycle
`head rps / base rps` rounded to 4 decimals, and no timing threshold is asserted.

### A255.5 Decision, residual and limits

**Decision:** keep the state-specialized raw-effect helpers (Slice 1) and the lock-free
guarded await (Slice 2). The deterministic selected-arc guard shows the `amEcho`
state/continuation callers into `lean_alloc_small_object_core` reduced from 2000 to 0 on
all three shapes while continuation/request objects remain 3001/3008 selected
`lean_alloc_object` arcs; the guarded `awaitOp` driver removes the 1000
`Std_Mutex_atomically` calls, reduces total Ir by 14.67% and removes 2000
`lean_alloc_closure` calls, with per-await closure/object/small allocation calls reduced.
Paired throughput is `inconclusive; no throughput claim` on the loaded shared host, and no
total-Ir reduction is claimed for the noisy 2-worker primary async shape (total Ir rose in
both main and repeat runs due to carrier/event-loop work: main 60324881 → 60875657,
+0.91%; repeat 58818013 → 60384039, +2.66%). On the 8×125 and workers-1 controls total Ir
was lower on 8×125 main (-1.83%) and both workers-1 runs (-0.63% main; -1.26% repeat), while
8×125 repeat was +0.08% (within noise). The Task.Basic and DefuncEcho audit disposition is
no change; both files remain byte-identical to the base commit.

**Residual and unowned costs.** Unowned `lean_mark_mt`, `lean_st_ref_swap` and
`lean_st_ref_get` costs remain in Executor/OwnerCell/Runtime paths (main primary
`lean_st_ref_swap` calls 20474 → 20878, `lean_mark_mt` 22178 → 22570, `lean_st_ref_get`
42985 → 43630; workers-1 control essentially flat at 14059 → 14048, 18076 → 18062, 38144
→ 38112; repeat primary rose 19640 → 20918, 21377 → 22517, 41718 → 43603). The
`Item.ofAction` wrapper closure and `Item` record in unowned
`Conn.deliverOn` remain (2,001 `Item.ofAction` calls and 4,002 allocation arcs — 2,001
`lean_alloc_object` plus 2,001 `lean_alloc_small_object_core` — per 1,000-round primary
run on both sides), together with the `Join`/`Ctx.unbound` costs audited in Slice 3. These
are reported as residual, not changed locally.

**Limits.** Measurements ran on shared host `guanyin` under high, variable load (1-minute
load average about 11.23–37.63 across the records), using local loopback only (no external
network, live clock, or LLM). All measurements were taken on the clean-built trees described
in A255.1 (base fresh archive with no `.lake`; head after `.lake` removal), not warmed
builds. Callgrind instrumentation is client-phase only, not whole-process; the `async`
profile window includes nondeterministic carrier/event-loop work, and the 2-worker primary
shape's total-Ir and memory/refcount/GC counts are noisy (both main and repeat total Ir
higher). Raw callgrind and paired files are kept as external scratch and are not committed
under `bench/results/`. Throughput is noisy and no throughput claim is made. **No timing
threshold or guaranteed speedup ratio is asserted.**

### A255.6 Exact invocations and raw records

Commands ran from the worktree `/home/maren/.omp/wt/dag-0.26-5e824a3-run/worktrees/A255`
with the pinned dev shell. The base tree was created fresh from
`c4373a601aeeeda8db413209c01520cfdc202e79` and clean-built before any measurement
(`base_extract_rc=0`, `base_has_lake_before=no`):

```text
rm -rf /tmp/a255-base
mkdir -p /tmp/a255-base
git archive c4373a601aeeeda8db413209c01520cfdc202e79 | tar -x -C /tmp/a255-base
sha256sum /tmp/a255-base/LeanIn/Async.lean
```

The preflight hash output was
`b56ea2721ee7215dc75a3172b833f585b54b35708e068d6641c0cd62f70798ca  /tmp/a255-base/LeanIn/Async.lean`,
and no `.lake` directory existed before the clean build. The clean builds were:

```text
nix develop -c lake build defuncEcho controls
rm -rf .lake
nix develop -c lake build
```

The base clean build (`nix develop -c lake build defuncEcho controls` in `/tmp/a255-base`)
completed 149 jobs, exit 0 (`base_build_rc=0`); the head clean build (`rm -rf .lake` then
`nix develop -c lake build` in the worktree) completed 70 jobs, exit 0 (`head_build_rc=0`).
Earlier warm scratch outputs were moved aside to `/tmp/a255-measure-warm` and
`/tmp/a255-measure-rep-warm` and were not used. MEASURE builds `defuncEcho`/the awaitOp
driver in each tree and records its own `bash tests/echo-allocation-contract.sh MEASURE ...`
command line in `records.txt`. Main records (nine commands):

```text
nix develop -c bash tests/echo-allocation-contract.sh MEASURE --workload async --side base --tree /tmp/a255-base --out /tmp/a255-measure --commit c4373a601aeeeda8db413209c01520cfdc202e79 --conns 1 --rounds 1000 --payload 1024 --workers 2
nix develop -c bash tests/echo-allocation-contract.sh MEASURE --workload async --side head --tree . --out /tmp/a255-measure --conns 1 --rounds 1000 --payload 1024 --workers 2
nix develop -c bash tests/echo-allocation-contract.sh MEASURE --workload async --side base --tree /tmp/a255-base --out /tmp/a255-measure --commit c4373a601aeeeda8db413209c01520cfdc202e79 --conns 8 --rounds 125 --payload 1024 --workers 2
nix develop -c bash tests/echo-allocation-contract.sh MEASURE --workload async --side head --tree . --out /tmp/a255-measure --conns 8 --rounds 125 --payload 1024 --workers 2
nix develop -c bash tests/echo-allocation-contract.sh MEASURE --workload async --side base --tree /tmp/a255-base --out /tmp/a255-measure --commit c4373a601aeeeda8db413209c01520cfdc202e79 --conns 1 --rounds 1000 --payload 1024 --workers 1
nix develop -c bash tests/echo-allocation-contract.sh MEASURE --workload async --side head --tree . --out /tmp/a255-measure --conns 1 --rounds 1000 --payload 1024 --workers 1
nix develop -c bash tests/echo-allocation-contract.sh MEASURE --workload awaitOp --side base --tree /tmp/a255-base --out /tmp/a255-measure --commit c4373a601aeeeda8db413209c01520cfdc202e79 --iterations 1000
nix develop -c bash tests/echo-allocation-contract.sh MEASURE --workload awaitOp --side head --tree . --out /tmp/a255-measure --iterations 1000
nix develop -c bash tests/echo-allocation-contract.sh MEASURE --workload paired --tree . --base-tree /tmp/a255-base --out /tmp/a255-measure --commit c4373a601aeeeda8db413209c01520cfdc202e79 --conns 8 --rounds 5000 --payload 1024 --cycles 6
```

Repeat records (eight commands to `/tmp/a255-measure-rep`):

```text
nix develop -c bash tests/echo-allocation-contract.sh MEASURE --workload async --side base --tree /tmp/a255-base --out /tmp/a255-measure-rep --commit c4373a601aeeeda8db413209c01520cfdc202e79 --conns 1 --rounds 1000 --payload 1024 --workers 2
nix develop -c bash tests/echo-allocation-contract.sh MEASURE --workload async --side head --tree . --out /tmp/a255-measure-rep --conns 1 --rounds 1000 --payload 1024 --workers 2
nix develop -c bash tests/echo-allocation-contract.sh MEASURE --workload async --side base --tree /tmp/a255-base --out /tmp/a255-measure-rep --commit c4373a601aeeeda8db413209c01520cfdc202e79 --conns 8 --rounds 125 --payload 1024 --workers 2
nix develop -c bash tests/echo-allocation-contract.sh MEASURE --workload async --side head --tree . --out /tmp/a255-measure-rep --conns 8 --rounds 125 --payload 1024 --workers 2
nix develop -c bash tests/echo-allocation-contract.sh MEASURE --workload async --side base --tree /tmp/a255-base --out /tmp/a255-measure-rep --commit c4373a601aeeeda8db413209c01520cfdc202e79 --conns 1 --rounds 1000 --payload 1024 --workers 1
nix develop -c bash tests/echo-allocation-contract.sh MEASURE --workload async --side head --tree . --out /tmp/a255-measure-rep --conns 1 --rounds 1000 --payload 1024 --workers 1
nix develop -c bash tests/echo-allocation-contract.sh MEASURE --workload awaitOp --side base --tree /tmp/a255-base --out /tmp/a255-measure-rep --commit c4373a601aeeeda8db413209c01520cfdc202e79 --iterations 1000
nix develop -c bash tests/echo-allocation-contract.sh MEASURE --workload awaitOp --side head --tree . --out /tmp/a255-measure-rep --iterations 1000
```

Raw records and profiles (external scratch, not committed under `bench/results/`):

```text
/tmp/a255-clean-build-record.log
/tmp/a255-base-clean-build.log
/tmp/a255-head-clean-build.log
/tmp/a255-measure-clean-run.log
/tmp/a255-measure/records.txt
/tmp/a255-measure/paired.records.txt
/tmp/a255-measure/async-base.cg
/tmp/a255-measure/async-base.annotate.txt
/tmp/a255-measure/async-base.self.annotate.txt
/tmp/a255-measure/async-head.cg
/tmp/a255-measure/async-head.annotate.txt
/tmp/a255-measure/async-head.self.annotate.txt
/tmp/a255-measure/awaitop-base.cg
/tmp/a255-measure/awaitop-base.annotate.txt
/tmp/a255-measure/awaitop-base.self.annotate.txt
/tmp/a255-measure/awaitop-head.cg
/tmp/a255-measure/awaitop-head.annotate.txt
/tmp/a255-measure/awaitop-head.self.annotate.txt
/tmp/a255-measure-rep/records.txt
/tmp/a255-measure-rep/async-base.cg
/tmp/a255-measure-rep/async-base.annotate.txt
/tmp/a255-measure-rep/async-base.self.annotate.txt
/tmp/a255-measure-rep/async-head.cg
/tmp/a255-measure-rep/async-head.annotate.txt
/tmp/a255-measure-rep/async-head.self.annotate.txt
/tmp/a255-measure-rep/awaitop-base.cg
/tmp/a255-measure-rep/awaitop-base.annotate.txt
/tmp/a255-measure-rep/awaitop-base.self.annotate.txt
/tmp/a255-measure-rep/awaitop-head.cg
/tmp/a255-measure-rep/awaitop-head.annotate.txt
/tmp/a255-measure-rep/awaitop-head.self.annotate.txt
```

The `async-<side>.cg` and annotation filenames hold the last async shape measured into
each output directory (the workers-1 control on both sides, since each async MEASURE
command overwrites `async-<side>.cg` in its `--out` directory); `records.txt` holds the
parsed records for every shape, including the 8×125 and primary shapes. All scratch files
remain outside the repository.

______________________________________________________________________

## 21. Async and executor primitives: paired measurements (measured on 0a295a9c66317cc1e21aa9dcf69091522dad7075)

Measured on 2026-12-21 on commit `0a295a9c66317cc1e21aa9dcf69091522dad7075` (`0a295a9`), on a shared
Linux host: kernel `6.18.68`, CPU platform `AMD Ryzen 9 7950X3D 16-Core Processor`, 32 online logical
CPUs, observed process CPU list `0-31` (no CPU pinning by the harness), load averages recorded in
the records spanning one-minute `5.04–5.05`, five-minute `3.60–3.62` and fifteen-minute `3.53–3.54`.
All 48 `BENCH-RECORD` lines validated, repeat count 3, every invocation exited 0 with empty stderr;
the observed series wall time was 36.30 s.

### 21.1 Exact command, raw records and sidecar

The single series ran under one global heavy-build lock; the harness itself does not acquire a lock:

```bash
flock /tmp/maren-heavy-build.lock bash -c 'cd <repo> && nix develop -c bash bench/async-primitives.sh --scenario all --repeat 3 --commit 0a295a9c66317cc1e21aa9dcf69091522dad7075 --out bench/results/async-primitives-0a295a9c66317cc1e21aa9dcf69091522dad7075.txt'
```

- Raw records: [`bench/results/async-primitives-0a295a9c66317cc1e21aa9dcf69091522dad7075.txt`](../bench/results/async-primitives-0a295a9c66317cc1e21aa9dcf69091522dad7075.txt) — 48 validated `bench|protocol=1|...` lines, `repeat=1..3`, `commit=0a295a9c66317cc1e21aa9dcf69091522dad7075`.
- Metadata sidecar: [`bench/results/campaign-0a295a9c66317cc1e21aa9dcf69091522dad7075.md`](../bench/results/campaign-0a295a9c66317cc1e21aa9dcf69091522dad7075.md).

The harness `bench/async-primitives.sh` compiles two standalone public-API drivers in a temporary
directory. `ExistingBench` (`bench/async-primitives/ExistingBench.lean`) is the same source compiled
against the base archive at `260dfda1988fcfa342b0ff178bab494389675663` and the candidate tree; within
each scenario, for repeat `r = 1..3`, the base and candidate drivers run in base-then-candidate order
on odd repeats and candidate-then-base order on even repeats. `NewPrimitivesBench`
(`bench/async-primitives/NewPrimitivesBench.lean`) is candidate-only; its arms run in listed order on
odd repeats and reversed order on even repeats, and each record carries the optional `arm=<token>`
field after `loadAfter`. Each raw line is one invocation sample, so no ratio is taken across different
repeats or invocations; the same-repeat cand/base (or arm/arm) ratios in the table pair only that
repeat's two records, and the decision reads medians and ranges across the three repeats.

### 21.2 Paired arms

All values are `nsPerOp`, in repeat order 1–3 (ranges are min–max, medians across the three repeats).

| Arm (N) | Base or arm A | Candidate or arm B | Same-repeat ratio | Decision |
| --- | --- | --- | --- | --- |
| `drain-settle` (N=4096) | base `19001 / 18817 / 18883` (range 18817–19001, median 18883) | candidate `6655 / 5670 / 5692` (range 5670–6655, median 5692) | cand/base `0.3502 / 0.3013 / 0.3014` | **Keep** `Std.HashMap` ticket storage: ~3.3× lower median (18883 → 5692 ns/op); expected O(1) settle against the base list scan. No timing assertion in contracts. |
| `blocking-submit` (N=4096) | base `31019 / 31192 / 31571` (range 31019–31571, median 31192) | candidate `339 / 301 / 271` (range 271–339, median 301) | cand/base `0.0109 / 0.0096 / 0.0086` | **Keep** `Deque` queue: ~100× lower submit span (31192 → 301 ns/op); amortised pop with write-side reversal remains the stated limit. |
| `wait-finished` / `run-carriers` (N=50, ns/run) | base `1451547 / 1441213 / 1474904` (range 1441213–1474904, median 1451547) | candidate `600277 / 639080 / 666681` (range 600277–666681, median 639080) | cand/base `0.4135 / 0.4434 / 0.4520` | **Keep** condition-variable waits (`waitFinished`, carrier wait and drain waits). Executor objects, gates and off-thread wakers are pre-created outside the timed span; the timed `runCarriers` calls still include per-run carrier startup/stop/join and the wait path, and the residual 1 ms native-drive cadence remains only in `Io.CarrierLoop.beginStopAndDrainRehomeDeliveries`. |
| `take-empty` (N=500000) | base `344 / 346 / 344` (range 344–346, median 344) | candidate `254 / 253 / 249` (range 249–254, median 253) | cand/base `0.7384 / 0.7312 / 0.7238` | **Keep** the allocation trim; `take-empty` is a noisy microbenchmark with a host-noise limit, and no separate claim is made from it. |
| `slot-lifecycle` (N=100000) | `slot` arm `387 / 389 / 392` (range 387–392, median 389) | `join` arm `414 / 418 / 411` (range 411–418, median 414) | slot/join median ≈ `0.94` (~6% lower `slot` arm) | **Keep** the reusable `Task.Slot` primitive; no claim beyond lower allocation than `Join`. |
| `inline-spawn` (N=10000) | `inline` arm `336 / 299 / 279` (range 279–336, median 299) | `spawn-await` arm `3472 / 3217 / 3176` (range 3176–3472, median 3217) | median ≈ `10.8×` lower for `inline` | **Keep** `startInline`/`startInlineWithCancel`; limits: the synchronous path allocates the internal state cell, `startInline` allocates a fresh token, the deferred path uses the standard `Join`/handle, and the custom-`Task.Async` callback contract applies. |
| `blocking-direct` (N=1000) | `direct` arm `10621 / 8141 / 10850` (range 8141–10850, median 10621) | `spawn` arm `12622 / 19846 / 11554` (range 11554–19846, median 12622) | median ≈ `1.19×`, noisy | **Keep** the direct API for its no-`Promise`/no-`Task`/no-`Join`/no-stop/no-`Hooks` path; no hard speed claim. |
| `stream-mailbox` (N=20000) | `mailbox` arm `1351 / 1263 / 1259` (range 1259–1351, median 1263) | `mpsc` arm `379 / 419 / 403` (range 379–419, median 403) | mailbox/mpsc median ≈ `3.1×` raw `Mpsc` lower-bound baseline | **Keep** the bounded primitive for avoiding a per-job `Channel`+`Task` with owner wake/batch/tickets; per-submit `Slot`+ticket allocation remains, and no throughput win over raw `Mpsc` is claimed. |

### 21.3 Decisions, omissions and limits

- This campaign and the new primitives make **no general scheduler/progress proof claim** and
  **no integrated serve-route claim**. The records are synthetic, use no live clock, and measure
  the bounded arms above; they do not prove fairness, progress, or a serving-route speedup.
- **AwaitSlot throughput is omitted**: AP2 and AP3 cover the await slot's lifecycle, owner-lane
  behavior and cancellation; there is no throughput claim for `AwaitSlot`.
- The base/candidate comparison is same-commit interleaved across repeats 1–3 (order alternated);
  the candidate-only arms alternate arm order across repeats 1–3. Each record is one invocation
  sample; no cross-invocation ratio is taken.
- **Limits of the campaign:** the harness does not pin CPUs (`pinning=0-31` is the process CPU list
  reported from `/proc/self/status`); the host was shared with load around 5; `take-empty` is a
  noisy allocation/poll microbenchmark carrying the host-noise limit; `blocking-direct` is noisy
  and carries no hard speed claim; `stream-mailbox`'s `mpsc` arm is the raw ring's honest
  lower-bound baseline; for `wait-finished`, executor objects, gates and off-thread wakers are
  pre-created outside the timed span, while the timed `runCarriers` calls still include per-run
  carrier startup/stop/join and the wait path; and the residual 1 ms native-drive cadence remains
  only in `Io.CarrierLoop.beginStopAndDrainRehomeDeliveries`.
- **Wait and concurrency limits:** stopping-drain driver waits in `blockOnWith`/`blockOnIo`/
  `blockOnCarrierLoop`/`blockOnPinnedCarrierLoop` use bounded native idle-wait polling via the
  existing `Io.driveOnce`/`CarrierLoop.driveOnce` optional `idleWaitMs := some 5` (a 5 ms cap);
  `Executor.drainAfterStop` remains the owner-poll condvar exception; the residual 1 ms native-drive
  cadence remains only in `Io.CarrierLoop.beginStopAndDrainRehomeDeliveries`. `AwaitSlot` cleanup is
  generation-scoped, and the StreamMailbox `accepted-vs-cancel` concurrent interleaving remains a
  public-API race not deterministically forced by AP8 (AP8 covers deterministic settlement only:
  queued/in-flight cancellation, parked pre-admission cancellation and completion/cancel orders).
- **Evaluated/rejected/deferred:** reusing `Task.Cancel` or mutating `Task.Ctx` across awaits is
  rejected as unsafe; `PinnedConn` integration of `AwaitSlot` is rejected/deferred (the `OwnerStop`
  stop-hook list append and fresh `Ctx`/`Cancel` semantics remain); owner-lane event batching is
  evaluated and deferred (existing event batching is unchanged); cross-call TLS `gettid` caching is
  deferred (TLS lane binding is not changed); existing `spawnShared`, `Async.spawn`,
  `spawnBlockingE`, `ParkedLane.Home` and `Task.Sync.Channel` are unchanged; the new primitives are
  not wired into routes. No new `docs/decisions.md` Dxx entry is added for this work (D42 later records the
  per-worker ownership binding and chosen-worker stream-job additions).
- **Re-measurement trigger:** re-run `bench/async-primitives.sh` under the global lock when any
  changed wait path, `Drain`/`BlockingPool` storage, `Task.Slot`/`AwaitSlot`/`InlineStart`/
  `StreamMailbox`, or the harness changes; corrections are recorded as withdrawn with the
  superseding commit and reason.

### M298 — Owner-wake Join removal and StreamMailbox map-bookkeeping residual (2026-12-22)

The delivered M298 StreamJob/Mpsc owner-wake Join removal was measured deterministically with
callgrind function-call counts in fresh processes for the same test bytes at base
`07efc11c34d0b58a8ae90d50e45141516629be51` against head
`46e7b2a2e1d5f287c4c1a3fad2c8eb98a054aaa5`, dated 2026-12-22. Host snapshot: `guanyin`, kernel
`6.18.68` x86_64, `AMD Ryzen 9 7950X3D 16-Core Processor`, 32 logical CPUs, no CPU pinning by the
fixture; record-time load averages 1.80–2.54 (1m), 2.32–2.42 (5m), 2.51–2.53 (15m). The
head run used a dirty worktree (the committed owner-wake Join removal plus uncommitted
contract/documentation edits; `dirty=yes`), while the base run used an isolated clean `07efc11`
archive with the same test bytes. Levels = callgrind exact symbol counts, validated by the same-run
`Task.Join`/`Task.Cancel` positive controls (`controlJoinNew>=1`,
`controlJoinOnReady>=1`, `controlJoinResolveFirst>=1`, `controlCancelWatch>=1`, positive control
`controlCancelWatch=2`).

- **SJ7** (`nix develop -c bash tests/stream-job-queue-contract.sh SJ7`): base
  `joinNew=1 / joinOnReady=1 / joinResolveFirst=1 / cancelWatch=2` -> head
  `0 / 0 / 0 / 1`, with `controlJoinNew>=1 / controlJoinOnReady>=1 / controlJoinResolveFirst>=1 /
  controlCancelWatch>=1` (`controlCancelWatch=2`), `ownerWakePushes=1`, `ownerWakeReady=work`,
  `ownerContinuationCount=1` and `fallbackCalls=0`.
- **MH8** (`nix develop -c bash tests/mpsc-handoff-contract.sh MH8`): base
  `joinNew=2 / joinOnReady=2 / joinResolveFirst=2 / cancelWatch=4` -> head
  `0 / 0 / 0 / 2`, with two owner continuations (`ownerContinuationCount=2`),
  `ownerWakePushes=1`, `fallbackCalls=0`; the refusal arm records `refusedCount=1`,
  `fallbackCalls=0` and `continuationCount=0`.
- **Decision:** **Keep** the delivered StreamJob/Mpsc owner-wake Join removal; the same-run
  positive controls show the exact symbol detector finds the removed Join/wake machinery when
  present and the head removes it from the no-stop owner-wake path.
- **Limits:** callgrind counts are process-wide function-call counts and include harness
  setup/teardown; the retained stop-cap `idCell : Task.Join Nat` handshake leaves `Join.new` at
  `1` for the stop-cap path and the two owner-lane items, outside the measured no-stop arm; MH8
  uses synthetic no-stop unbound contexts and therefore cannot observe owner-origin versus
  foreign `commitSettlement`; no threshold, ratio or timing claim is made from these
  deterministic call counts.

The StreamMailbox outstanding/pending list fast path is deferred: the base lists remain in
`LeanIn/Runtime/StreamMailbox.lean` with `O(n)` filtering and claiming. Deterministic callgrind
measurements at outstanding depth 1 vs 1024 against the same-run list-scan control (bound
122760 instructions) recorded candidate deltas of HashMap `removePending=2,652,388` /
`register=1,334,177`; TreeMap `removePending=605,495` / `register=223,635` (complete flat); and a
private persistent bitwise trie `removePending=200,844` / `register=65,294`
(complete `18,899`), against the base list-scan complete delta `12,400,965`. The root cause is
Lean 4.35 multi-threaded marking/COW: MT-ref swaps re-mark the new state and a multi-threaded
hash-map bucket `Array` is copied `O(capacity)` on each update; a true expected-`O(1)` mutable map
needs a native map/shared-cell primitive and is not provided by this change.

## 22. Wake handshake, event-ready loop iteration and write-request allocation (measured on 02b4c9c against 0ced2e6)

This section records the parked/pending wake handshake, event-ready loop iteration and
write-request allocation measurements on head
`02b4c9c008740127b728c2d9f0e96c7bd8543707` (`02b4c9c`) against base
`0ced2e6e601d4b009b0e5b911046fd41a4766158` (`0ced2e6`), taken on 2026-12-21 (UTC) on the
shared workstation `guanyin` (kernel `6.18.68`, AMD Ryzen 9 7950X3D 16-Core Processor, 32
online logical CPUs, `pinning=none`). The raw record is
`bench/results/wake-handshake-02b4c9c.txt` (45,497 bytes, 195 lines, SHA-256
`5c4a298187e45b866da1859cf1528ec594ba1fc37b87fbb383218b58aa9694c5`); the sidecar is
`bench/results/campaign-wake-handshake-02b4c9c.md`; the harness and C instrument are
`bench/wake-handshake.sh` and `bench/wake-handshake.c`. Sections §1–§17, §18, §19 (including
§19.5), §20, L293, O290, A255 and §21 are unchanged: no earlier number is withdrawn, each
remains the record of its own revisions, and §22 does not retroactively compare against them.

### 22.1 Provenance, commands and method

- **Commits:** base `0ced2e6e601d4b009b0e5b911046fd41a4766158`; measured head
  `02b4c9c008740127b728c2d9f0e96c7bd8543707`. The header is stamped
  `2026-12-21T02:03:31Z`, c-wake `2026-12-21T02:03:35Z`, and echo arms run from
  `2026-12-21T02:06:29Z` to `2026-12-21T02:10:27Z`.
- **Host:** `guanyin`, kernel `6.18.68`, `AMD Ryzen 9 7950X3D 16-Core Processor`, 32 online
  logical CPUs, `pinning=none` (shared host).
- **Toolchain:** Lean 4.35.0 (`x86_64-unknown-linux-gnu`, commit
  `eb6cafb7290e8bd5f2937522d8d804f58f02bafc`, Release); Lake 5.0.0-src+eb6cafb; gcc (GCC)
  16.2.0; rustc 1.103.0-nightly (`1e69bab43`, 2026-12-19); pkg-config `libuv=absent` (the
  driver links `-luv` through `leanc`).
- **Clean archive builds:** both trees came from `git archive` outside the repository with
  no `.lake` before building (`preBuildLakeAbsent=1`); `lake build netuv defuncEcho` exited
  `0` on both (`baseBuildRc=0`, `headBuildRc=0`); the client came from
  `rustc -O bench/echo-client.rs`; the C driver was compiled with
  `cc -O2 -pthread -I<lean-prefix>/include -c bench/wake-handshake.c` and linked per arm
  with `leanc -O2 -pthread <object> <arm>/.lake/build/lib/libnetuv.a -luv <wrap-flags>`.
  Link wrappers were pass-through for `uv_async_init`, `uv_async_send`, `uv_run`,
  `uv_loop_init`, `uv_timer_init`, `uv_timer_start`, `uv_timer_stop`, `uv_close`,
  `uv_listen`, `uv_accept`, `malloc`, `realloc`, `calloc`, `memcpy`, `__memcpy_chk`
  (recorded as `memcpy`), `uv_try_write` and `uv_write`.
- **Source hashes:** base `c/netuv.c`
  `c457092047a6d5ac32bae95dd876ba8651ea33056445c92d82ee8b4c3dc54a38`, head `c/netuv.c`
  `cfb8dc2b600eb9d251acde78723909c5b7a895cf00f53c27f5bdb2753fae2535`; base
  `LeanIn/Runtime/Io.lean`
  `96a62543dc96464425fe9dc607f6d249058e9fe34b268b33b026b988dc973515`, head
  `LeanIn/Runtime/Io.lean`
  `1926b84855ecf2e8743dad18222dc2abb1f48eb65ec9c9a91b32e7b486ffd807`; harness
  `8eecbc506e8fdfa8c3a9fdb87c6d8c8b8bf3e5e7e3a9025a2e30500a46fda0a9`; driver instrument
  `b4c4e92ac5cb7b7aad2dd95024f9a432b3c47b236b97e6e82b1d44045554b868`; echo client
  `35d2ccab3641976d118a780a939d8c93cc6ecf54a0da0321e235f1e957e2d118`.

One outer lock and one development shell ran the build and measurement series (all binaries,
logs and archives in external scratch; the only repository file the series wrote is
`bench/results/wake-handshake-02b4c9c.txt`, created by the outer stdout redirect in the command
block below). `header` takes its base and head commits as arguments; the harness reads
`WAKE_BASE_COMMIT` and `WAKE_HEAD_COMMIT` for the `c-wake` and `echo` commit fields when set
(otherwise falling back to `HEAD` and `HEAD~4`), and reads `WAKE_PREBUILD_NO_LAKE`, `WAKE_BASE_BUILD_RC` and
`WAKE_HEAD_BUILD_RC` for the `header|build|...` provenance fields (otherwise `unset`). The block
exports all five inputs: the measured full SHAs, and the recorded build provenance
(`preBuildLakeAbsent=1`, `baseBuildRc=0`, `headBuildRc=0`), whose values are established by the
separate `.lake` absence checks and the `set -e` clean builds that precede `header`. Run the block
from the repository root; replace `<lock>` with the shared build-lock path and `<scratch>` with an
empty external scratch directory:

```text
flock -x <lock> nix develop -c bash -c '
set -euo pipefail
scratch=<scratch>
repo_root="$(pwd)"
export WAKE_BASE_COMMIT=0ced2e6e601d4b009b0e5b911046fd41a4766158
export WAKE_HEAD_COMMIT=02b4c9c008740127b728c2d9f0e96c7bd8543707
mkdir -p "$scratch/base-src" "$scratch/head-src"
git -C "$repo_root" archive 0ced2e6e601d4b009b0e5b911046fd41a4766158 | tar -x -C "$scratch/base-src"
git -C "$repo_root" archive 02b4c9c008740127b728c2d9f0e96c7bd8543707 | tar -x -C "$scratch/head-src"
[ ! -d "$scratch/base-src/.lake" ]
[ ! -d "$scratch/head-src/.lake" ]
export WAKE_PREBUILD_NO_LAKE=1
(cd "$scratch/base-src" && lake build netuv defuncEcho) > "$scratch/base-build.log" 2>&1
export WAKE_BASE_BUILD_RC=0
(cd "$scratch/head-src" && lake build netuv defuncEcho) > "$scratch/head-build.log" 2>&1
export WAKE_HEAD_BUILD_RC=0
rustc -O "$repo_root/bench/echo-client.rs" -o "$scratch/echo-client"
lean_prefix="$(lean --print-prefix)"
cc -O2 -pthread -I"$lean_prefix/include" -c "$repo_root/bench/wake-handshake.c" -o "$scratch/wake-handshake.o"
wrap_flags="-Wl,--wrap=uv_async_init -Wl,--wrap=uv_async_send -Wl,--wrap=uv_run -Wl,--wrap=uv_loop_init -Wl,--wrap=uv_timer_init -Wl,--wrap=uv_timer_start -Wl,--wrap=uv_timer_stop -Wl,--wrap=uv_close -Wl,--wrap=uv_listen -Wl,--wrap=uv_accept -Wl,--wrap=malloc -Wl,--wrap=realloc -Wl,--wrap=calloc -Wl,--wrap=memcpy -Wl,--wrap=__memcpy_chk -Wl,--wrap=uv_try_write -Wl,--wrap=uv_write"
leanc -O2 -pthread -o "$scratch/base-wakebench" "$scratch/wake-handshake.o" "$scratch/base-src/.lake/build/lib/libnetuv.a" -luv $wrap_flags
leanc -O2 -pthread -o "$scratch/head-wakebench" "$scratch/wake-handshake.o" "$scratch/head-src/.lake/build/lib/libnetuv.a" -luv $wrap_flags
{
  bash "$repo_root/bench/wake-handshake.sh" header 0ced2e6e601d4b009b0e5b911046fd41a4766158 02b4c9c008740127b728c2d9f0e96c7bd8543707
  bash "$repo_root/bench/wake-handshake.sh" c-wake "$scratch/base-wakebench" "$scratch/head-wakebench" 100 6
  bash "$repo_root/bench/wake-handshake.sh" counts "$scratch/base-wakebench" "$scratch/head-wakebench"
  i=0
  for w in 1 2 4 8; do for c in 1 8; do
    bash "$repo_root/bench/wake-handshake.sh" echo "$w" "$c" 5000 6 "$((20100 + i * 20))" \
      "$scratch/base-src/.lake/build/bin/defuncEcho" "$scratch/head-src/.lake/build/bin/defuncEcho" "$scratch/echo-client"
    i=$((i + 1))
  done; done
} > "$repo_root/bench/results/wake-handshake-02b4c9c.txt" 2>"$scratch/measure.stderr"
bash "$repo_root/tests/wake-handshake-write-contract.sh" WH7 >>"$scratch/wh7.log" 2>&1
'
```

Shapes and limits:

- **`c-wake`:** 100 iterations × 6 paired cycles, fresh process per arm, alternating
  `base head` / `head base`; one owner and one accepted loopback connection on a bound
  nonzero context; a 16-byte one-chunk `np_uv_ctx_writev_t` write applied in a setup
  `np_uv_ctx_run_once_timeout(ctx, 0)` that consumes the base arm's async wake while
  leaving `ev_n > 0`; the measured call is
  `np_uv_ctx_run_once_timeout(ctx, 100)` with `CLOCK_MONOTONIC` sampling around that call
  only; peer and events are drained after the measured call. `p50`/`p99` are nearest-rank
  over 100 samples, `over50ms` counts samples strictly above 50 ms, and `headOverBaseMax`
  is the same-cycle head/base max ratio. **Limit:** the measured call's own queue is empty;
  the recorded event came from the setup `apply_submits`, so this shape isolates the
  event-ready return rather than general echo latency.
- **`counts`:** four deterministic scenarios, one fresh process per side, over the real
  `np_uv_ctx_*` ABI and a real loopback listener/connection; link-wrapped observer counts,
  no timing relation.
- **`echo`:** workers `{1, 2, 4, 8}` × connections `{1, 8}` (8 shapes), 5000 rounds per
  connection (client `rounds=40000` at `conns=8`, `5000` at `conns=1`), 1024-byte payload,
  `async` mode, 6 cycles, fresh `<defuncEcho> <port> async --bind-host 127.0.0.1
  --workers <W>` server per arm, alternating order, compiled client, readiness by TCP
  connect probe plus 0.1 s settle outside timing, `/proc/loadavg` before and after every
  arm, ports starting at `20100 + 20 * shape_index`.
- **WH7:** `nix develop -c bash tests/wake-handshake-write-contract.sh WH7` over the
  existing deterministic copy-cost fixture `tests/wake-handshake-write-contract.md`.

### 22.2 Deterministic observer counts

Both sides ran under load `2.43/2.98/3.03` before and after. These are deterministic
single-run observer counts and the primary evidence.

| observation | observed (base `0ced2e6`) | observed (head `02b4c9c`) | instrument |
| --- | --- | --- | --- |
| `owner-unparked-writev` targeted / other `uv_async_send` | 1 / 0 | 0 / 0 | link-wrapped `uv_async_send`; conn 8192, ticket 33025 |
| `owner-unparked-writev` next `uv_run` ONCE / NOWAIT | 1 / 0 | 0 / 1 | link-wrapped `uv_run`; wheel timer start/stop 1/1 on both sides |
| `owner-unparked-writev` delivery | 1 event kind 3, conn 8192, arg 0, ticket 33025; peer 16 B exact | same | event drain + raw peer fd |
| `parked-foreign-writev` parked entry, targeted / other sends | entered 1, 1 / 0 | entered 1, 1 / 0 | `uv_run` entry checkpoint + link-wrapped `uv_async_send`; same-run positive control |
| `parked-foreign-writev` delivery | 1 event kind 3, conn 12288, arg 0, ticket 33281; peer 16 B exact | same | event drain + raw peer fd |
| `owner-unparked-wheel-wake` targeted / other `uv_async_send` | 1 / 0 | 0 / 0 | link-wrapped `uv_async_send`; raw `BaseIO Unit` result 1 on both sides |
| `owner-unparked-wheel-wake` next `uv_run` ONCE / NOWAIT | 1 / 0 | 0 / 1 | link-wrapped `uv_run`; wheel timer start/stop 1/1 on both sides |
| `writev-full-trywrite-alloc` `pre_try_alloc_count` / size | 1 / 224 B | 0 / 0 B | link-wrapped `malloc`/`realloc`/`calloc` before first `uv_try_write`; block allocation 40 B and two submission `memcpy` calls totalling 40 B on both sides |
| `writev-full-trywrite-alloc` apply calls | `uv_try_write` 1 (len 40, ret 40), `uv_write` 0 | same | link-wrapped `uv_try_write`/`uv_write`; event kind 3, conn 20480, arg 0, ticket 33793 |
| `writev-full-trywrite-alloc` peer bytes | 40 B exact | 40 B exact | raw peer fd; peer exact on both sides |

Limits of these counts: each side runs once; only link-wrapped symbol calls are counted
(compiler-inlined copies and kernel/memory-bandwidth cost are outside the instrument); the
`__memcpy_chk` wrapper is recorded as `memcpy`; no timing relation or threshold is asserted.
**Decision:** keep; these deterministic counts are the primary evidence.

### 22.3 Paired queued-apply latency

Per-cycle values in nanoseconds (same-session pairs; cycles 1, 3, 5 order `base-head`,
cycles 2, 4, 6 order `head-base`). Host load across the 12 arms was
`1.33–2.47 / 2.67–3.13 / 2.92–3.08` (1/5/15-minute averages).

| cycle | base `0ced2e6` p50 / p99 / max / min / over50ms | head `02b4c9c` p50 / p99 / max / min / over50ms | `headOverBaseMax` |
| ---: | --- | --- | ---: |
| 1 | 100111598 / 100119883 / 100122208 / 100074998 / 100 | 421 / 711 / 772 / 400 / 0 | 0.0000 |
| 2 | 100114022 / 100118622 / 100119213 / 100033981 / 100 | 431 / 652 / 851 / 411 / 0 | 0.0000 |
| 3 | 100114393 / 100120305 / 100120916 / 100082693 / 100 | 441 / 602 / 821 / 411 / 0 | 0.0000 |
| 4 | 100114073 / 100121947 / 100122899 / 100019182 / 100 | 471 / 621 / 721 / 410 / 0 | 0.0000 |
| 5 | 100116047 / 100127308 / 100134451 / 100024552 / 100 | 440 / 511 / 641 / 420 / 0 | 0.0000 |
| 6 | 100114745 / 100119333 / 100124632 / 100023210 / 100 | 431 / 481 / 672 / 420 / 0 | 0.0000 |

Six-cycle observed ranges (base `0ced2e6` / head `02b4c9c`): p50
`100111598–100116047` / `421–471`; p99 `100118622–100127308` / `481–711`; max
`100119213–100134451` / `641–851`; min `100019182–100082693` / `400–420`; samples over
50 ms total `600` / `0`. These are paired observed readings, not a threshold or a general
latency guarantee; the shape isolates the event-ready return with the measured call's own
queue empty and the recorded event produced by the setup apply, as stated in 22.1.
**Decision:** keep the event-ready return, with the deterministic counts as primary evidence;
the paired readings claim no threshold and no guaranteed speedup.

### 22.4 Paired echo throughput

Six paired fresh-server cycles per shape; `headOverBase` is same-cycle head/base rps in
cycle order 1–6; median of six is the average of the third and fourth sorted values. Load
per shape is 1/5/15-minute averages; overall echo load across all 96 arms was
`2.15–3.88 / 2.89–3.19 / 2.99–3.09`.

| shape | `headOverBase` per cycle (base `0ced2e6` → head `02b4c9c`) | base `0ced2e6` rps median (range) | head `02b4c9c` rps median (range) | load 1/5/15m |
| --- | --- | --- | --- | --- |
| `w1-c1` | 1.1081, 1.0919, 1.1388, 1.0699, 1.2298, 1.1395 | 67937.2 (64346.3–69476.1) | 75959.8 (71947.5–79133.3) | 2.36–2.47 / 2.95–2.98 / 3.01–3.03 |
| `w1-c8` | 1.0178, 0.8834, 1.0598, 1.0583, 0.7642, 1.0601 | 158512.5 (156386.6–162527.4) | 163226.5 (121110.8–172005.7) | 2.25–2.36 / 2.92–2.95 / 3.00–3.01 |
| `w2-c1` | 1.0133, 1.1632, 0.9769, 2.6233, 0.9503, 2.5817 | 54400.7 (27280.4–70672.3) | 67653.6 (49660.2–74765.4) | 2.15 / 2.89 / 2.99 |
| `w2-c8` | 0.5118, 0.8738, 1.1063, 1.1224, 0.9502, 0.8031 | 113767.6 (83148.8–123367.6) | 95955.5 (59586.5–117218.2) | 2.26–2.46 / 2.89–2.94 / 2.99–3.01 |
| `w4-c1` | 1.2795, 1.0788, 0.7993, 2.7142, 1.0100, 1.1184 | 57582.4 (26220.9–64206.0) | 64584.9 (50545.0–71168.2) | 3.56 / 3.15 / 3.08 |
| `w4-c8` | 1.0081, 1.0085, 1.0178, 0.8698, 1.2447, 1.0391 | 93170.1 (75664.4–99507.6) | 96470.8 (78621.5–100357.1) | 2.67–2.97 / 3.01–3.08 / 3.04–3.06 |
| `w8-c1` | 1.1242, 1.4678, 1.1894, 1.0681, 1.0485, 2.5125 | 59399.2 (28060.4–64539.1) | 68853.6 (66094.2–70501.6) | 3.41–3.78 / 3.08–3.16 / 3.05–3.08 |
| `w8-c8` | 0.7003, 1.1068, 1.0547, 0.9774, 1.1601, 0.7586 | 72706.4 (64881.4–83456.6) | 72414.4 (50699.0–80809.5) | 3.57–3.88 / 3.14–3.19 / 3.07–3.09 |

**Decision:** ratios cross 1 for six of the eight shapes; `w1-c1` (`1.0699–1.2298`) and
`w8-c1` (`1.0485–2.5125`) stay above 1 in all six cycles, while the matrix contains low
outliers (`0.5118` `w2-c8` cycle 1, `0.7003` `w8-c8` cycle 1) and high outliers (`2.7142`
`w4-c1` cycle 4, `2.6233` `w2-c1` cycle 4, `2.5817` `w2-c1` cycle 6). On a shared, loaded
host the paired throughput is **inconclusive; no throughput claim** and no timing threshold
is asserted.

### 22.5 Why the parked/pending handshake and event-ready return avoid the §19.5 failure

§19.5 records an intermediate experiment that skipped owner-thread `uv_async_send` while
the loop still entered `UV_RUN_ONCE` with queued work: a recorded event had no wake and
the poll waited out the 100 ms wheel cap, producing an echo regression (~333 ms workers 1
/ ~132 ms workers 2), and that experiment was reverted completely. This design closes both
halves of that failure under one lock:

- The loop thread decides whether to park under `sub_lock`, rechecking stopping, pending
  submissions, recorded events (`events_ready`) and the pending-wake bit there
  (`c/netuv.c:1120-1126`, `c/netuv.c:6270-6348`). An unparked loop records `wake_pending`
  and sends no async wake; a parked loop receives `uv_async_send` from the submitter or
  waker under the same lock (`sub_wake_locked`, `c/netuv.c:1182-1186`). A queued
  submission or explicit wake can therefore never fall between "checked pending" and
  "entered the blocking poll".
- `np_uv_ctx_run_once_timeout` applies submissions and drains resolve cancels; a requested
  stop closes and drains with nonblocking `UV_RUN_NOWAIT` iterations, and queued submissions
  (`sub_pending`) run nonblocking `UV_RUN_NOWAIT` iterations until applied. After the
  `sub_lock` recheck, only `events_ready` or `wake_pending` take
  `poll_with_wheel(..., UV_RUN_NOWAIT)` with the wheel timer armed and stopped when
  `timeout_ms > 0`; it enters `UV_RUN_ONCE` only with nothing pending
  (`c/netuv.c:6270-6348`).
- Async-handle close and every send share `sub_lock`, with liveness checked under that
  lock, so no send targets a closed handle or a freed loop.
- Base `0ced2e6:c/netuv.c:6207-6244` had no `events_ready` check and entered `UV_RUN_ONCE`
  unconditionally; base `push_submit`
  (`0ced2e6:c/netuv.c:3942-3982`) and `np_uv_ctx_writev_t`
  (`0ced2e6:c/netuv.c:6443-6498`) always called `uv_async_send`. The paired wake/mode
  counts in 22.2 show the new parked-only send (owner unparked: 1 → 0) and the event-ready
  mode (ONCE/NOWAIT: 1/0 → 0/1), and the paired queued-apply readings in 22.3 show the
  observed consequence under the 100 ms cap.
- The Lean side keeps the owner-loop elision aligned with that handshake:
  `Conn.deliverOn` calls `ConnImpl.wakeForeignOwnerLoop`, which skips `npUvCtxWheelWake`
  when the current thread is the owning loop's own thread (`ci.acceptedLoop`) and still
  wakes on other threads for foreign/off-owner delivery
  (`LeanIn/Runtime/Io.lean:1651-1654`), and `wakeCarrierLoops` snapshots handles
  under the registry lock and releases it before per-loop native wakes
  (`LeanIn/Runtime/Io.lean:3163-3169`).

§19.5 stays historical as the record of its own revisions; no number there is withdrawn
and §22 does not retroactively compare against it.

### 22.6 Borrowed-write copy cost (WH7)

`tests/wake-handshake-write-contract.sh WH7` is the deterministic copy-cost instrument
(pass-through link-wrapped `malloc`, `realloc`, `calloc`, `memcpy`, `__memcpy_chk`
recorded as `memcpy`, `uv_try_write`, `uv_write`, `uv_run` over the real shim
`np_uv_ctx_writev_t` ABI and a real loopback connection). Command:
`nix develop -c bash tests/wake-handshake-write-contract.sh WH7`.

| shape | observed deterministic counts (measured on head `02b4c9c`; same shape assertions passed at base `0ced2e6`) |
| --- | --- |
| A: chunks `[17, 23, 0, 4000]` (3 non-empty, total 4040 B) | 1 copied-block allocation 4040 B; 3 submission `memcpy` calls totalling 4040 B at offsets `0:17`, `17:23`, `40:4000`; 0 apply-window block-overlapping `memcpy`; 1 `uv_try_write` with buffer base = block, length 4040, full return 4040; 0 `uv_write`; event kind 3 arg 0 ticket; exact 4040 peer bytes after caller mutation (`mutated=1`) |
| B: chunks `[0, 0]` (total 0 B) | no copied block, no `memcpy`, no `uv_try_write`/`uv_write`, 0 peer bytes |
| C: chunks `[524288, 524288]` (total 1048576 B, small accepted socket send buffer / peer receive buffer, no peer read during apply) | 1 copied-block allocation 1048576 B; 2 submission `memcpy` calls totalling 1048576 B at `0:524288`, `524288:524288`; 0 block-overlapping apply `memcpy`; 1 partial `uv_try_write` with `0 < try_ret < 1048576`; 1 `uv_write` from `block + try_ret` of length `1048576 - try_ret`; exact 1048576 peer bytes (`peer_exact=1`) |

The fixture records `decision=keep-copy-reject-borrow` and `no_timing_threshold=1`.
**Limits:** only wrapped symbol calls are counted (compiler-inlined copies and
kernel/memory-bandwidth cost are outside the instrument); `__memcpy_chk` is recorded as
`memcpy`; Shape C's partial return magnitude depends on kernel socket buffers, though its
counts and remainder offset/length relation are exact; no timing threshold and no
try-write allocation-count relation are asserted in WH7. **Decision:** keep the current
one-block copy per non-empty vectored write and reject borrowing, conditional on the
current absence of a GC-visible pinned/native buffer ownership facility with a
callback-time release path. `np_uv_ctx_writev_t` copies all chunks into one contiguous
block at submission so the caller's chunk array and payloads may go away or be overwritten
immediately; borrowing would hold Lean storage across an asynchronous libuv completion
against a shim whose callbacks never enter Lean, which needs a marking-root/pinning and
deferred-release protocol. Reopen the evaluation only if such a facility is introduced.
The raw record contains no WH7 lines (see 22.7); the committed WH7 record is
`tests/wake-handshake-write-contract.md`.

### 22.7 Decision, limits and raw-record index

**Decision:** keep the five changes measured here — the parked/pending wake handshake with
event-ready loop return; owner-thread/default-context `uv_async_send` elision; `Conn.deliverOn`
owner-loop wheel-wake elision; `wakeCarrierLoops` registry lock release; and
`uv_try_write`-before-malloc with borrowed writes kept as one-block copy — based on the
deterministic contracts and observer counts as primary evidence and the paired observations
with their stated noise limits. No timing threshold and no guaranteed speedup ratio is
asserted.

**Limits:** shared host `guanyin` with `pinning=none`, local loopback only, no external
network and no external LLM; deterministic counts are single-run and observe wrapped
symbols only; paired queued-apply latency isolates the event-ready return with an empty
measured-call queue and a setup-recorded event, not general echo latency; paired echo
ratios cross 1 and are inconclusive with no throughput claim and no cross-invocation ratio;
WH7 copy counts observe wrapped symbol calls only and its partial-return magnitude depends
on kernel socket buffers. The raw record `bench/results/wake-handshake-02b4c9c.txt` (195
lines) contains header, cheader, `crun`, `ccycle`, `countsrun`, `whbench|counts`, `erun`
and `ecycle` records and no WH7/borrowed-write summary lines; the WH7 re-verification
output went to external scratch, and the committed WH7 record remains
`tests/wake-handshake-write-contract.md`.

**Raw-record index:** `bench/results/wake-handshake-02b4c9c.txt` (raw; SHA-256
`5c4a298187e45b866da1859cf1528ec594ba1fc37b87fbb383218b58aa9694c5`),
`bench/results/campaign-wake-handshake-02b4c9c.md` (sidecar),
`bench/wake-handshake.sh` (harness), `bench/wake-handshake.c` (C instrument),
`bench/echo-client.rs` (compiled client), and §22 above. External scratch (not committed):
base/head archives, build logs, driver binaries, server logs, `measure.stderr` and
`wh7.log`.
