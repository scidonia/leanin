# Carrier start hook — behaviour checks

`Runtime.startCarriersWith` starts `p` carriers and runs a per-carrier callback on each carrier's own thread as
its first action. Two things follow from that ordering and are checked here: the callback runs inside the
thread it describes, before that thread's shift or any work, and a callback that throws fails only its own
carrier, with the error surfacing through `Carriers.join`. The runtime promises no placement: the hook can name
a thread or install a profiling hook, and nothing here claims a core, an affinity or a schedule.

```sh
nix develop -c bash tests/carrier-start-hook-contract.sh CSH1
nix develop -c bash tests/carrier-start-hook-contract.sh CSH2
```

The fixture is `tests/carrier-start-hook-contract.sh`. Its `When` is one invocation of
`lake exe controls --carrier-start-hook <scenario>`, a harness-only mode that prints one structured `event`
record per hook or work observation and one `tids` record read from `Carriers.tids`; CSH2 also prints one
`join` record. Each record is parsed field by field rather than searched for tokens: the shell binds a worker
index and a thread id to the record they came from, and compares only events that name the same worker. The
mode uses the real in-process executor and real pinned work items; it reaches no socket, network service, model
or live clock, and its waits are on a mutex-protected event list's own condition variable.

A failure before the scenario's own assertion — the executable did not build or run, the baseline header or a
record is absent or malformed, or the invocation was bounded — is reported as a setup error with exit 2,
separately from a scenario assertion, which exits 1. The watchdog only bounds a hang; a bounded wait is never
the scenario's result.

## CSH1 — every carrier runs its own start hook before its own queued work

**Actor.** A LeanIn runtime client: the `controls` executable, on a fresh five-worker executor whose carriers
are started for worker indices 2, 3 and 4.

**Boundary.** One invocation of `nix develop -c bash tests/carrier-start-hook-contract.sh CSH1`, which runs
`lake exe controls --carrier-start-hook CSH1` and reads its records. The carrier start is the production
operation; the records are the client's own annotations.

**Given.** The executor has five workers and no carriers yet. One work item is queued on each of worker lanes
2, 3 and 4 through `Executor.pushPinnedRaw`, so only the carrier owning that lane can take it. Each item
records `work` with the lane it was queued on and the thread that took it. The callback passed to
`Runtime.startCarriersWith e 2 3` records `hook` with its own worker index and its own thread, then waits at a
one-shot event gate. The control thread waits on the event list's predicate until all three `hook` records
exist and only then opens the gate, so the three callback threads are held simultaneously at it.

**When.** The client starts those three carriers; the control thread opens the gate after the third hook
arrival, waits for all three `work` records, stops the carriers and calls `Carriers.join`, then reads
`Carriers.tids`.

**Then.** There is exactly one `hook` record for each of the absolute worker indices 2, 3 and 4, and exactly one
`work` record for each of the same indices. The three hook thread ids are distinct, and each is a member of
`Carriers.tids`. For each worker separately, the `hook` record precedes the `work` record that names the same
worker, and the two records name the same thread: the worker field binds both records to one executor lane, and
the thread id binds both actions to one carrier thread. That is exactly what a hook running on its own carrier
before that carrier's shift, and the work running on the same thread afterwards, produces. No ordering between
different workers is asserted, and no placement or thread-name guarantee is claimed.

## CSH2 — one throwing start hook fails only its carrier and surfaces through join

**Actor.** A LeanIn runtime client: the `controls` executable, on a fresh three-worker executor whose carriers
are started for worker indices 0, 1 and 2.

**Boundary.** One invocation of `nix develop -c bash tests/carrier-start-hook-contract.sh CSH2`, which runs
`lake exe controls --carrier-start-hook CSH2` and reads its `event`, `tids` and `join` records.

**Given.** One work item is queued on each of worker lanes 0, 1 and 2 before startup, each recording `work`
with its lane and the thread that took it. The callback records `hook` with its own worker index and thread,
then throws `IO.userError "CSH2_HOOK_SENTINEL"` for worker 1 and waits at the same one-shot gate for workers 0
and 2. The control thread opens the gate only after all three `hook` records exist. A worker-1 `work` record
would mean the failed carrier had entered its shift and drained its lane.

**When.** The client invokes `Runtime.startCarriersWith e 0 3`, opens the gate after the third hook arrival,
waits for both sibling `work` records, stops the carriers, and calls `Carriers.join`, recording whether it
returned or which error it raised.

**Then.** There is exactly one `hook` record for each of workers 0, 1 and 2, and worker 1 has no `work` record:
its carrier failed before its shift began. Workers 0 and 2 each have one `work` record, and each names the same
thread id and worker index as its own hook record. `Carriers.join` raises exactly the render of the hook's own
`IO.userError "CSH2_HOOK_SENTINEL"` — the same error the fixture's hook threw, not a teardown or sibling
failure — and `Carriers.tids` contains all three hook thread ids, including worker 1's failure-path thread.
The sibling work is observed before the stop, so the join that raised was reached after the surviving carriers
had run; the invocation completes rather than hanging on the failed carrier.
