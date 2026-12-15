# Per-carrier CPU affinity — behaviour checks

Per-carrier CPU pinning has two public entry points over one `sched_setaffinity` shim: a current-thread verb
`LeanIn.Runtime.Io.setCarrierAffinity` with its read-back `LeanIn.Runtime.Io.getCarrierAffinity`, and a
spawn-time hook-body option `LeanIn.Runtime.Io.pinnedStartHook` composed with `Runtime.startCarriersWith`.
Read-back is the whole verification: each contract pins the applied CPU set through `sched_getaffinity` on the
same thread that set it, asserting equality, and no timing is observed.

```sh
nix develop -c bash tests/affinity-contract.sh AA1
nix develop -c bash tests/affinity-contract.sh AA2
nix develop -c bash tests/affinity-contract.sh AA3
```

The fixture is `tests/affinity-contract.sh`. Its `When` is one invocation of
`lake exe controls --carrier-affinity <scenario>`, a harness-only mode that prints one structured record per
observation and a `tids` record read from `Carriers.tids`. Each record is parsed field by field rather than
searched for tokens: the shell binds a thread id, a CPU-set field and the stated expectation to the record they
came from, and rejects a missing, repeated, reordered or malformed field. The mode uses the real in-process
executor, real carrier threads and the real shim; it reaches no socket, network service, model or live clock,
and its waits are on a mutex-protected event list's own condition variable.

The host must expose at least two CPUs in the process's allowed set; when it exposes fewer, the mode prints a
`skip` record naming the reason and the shell reports a setup error that names the scenario and the reason,
never a silent pass. A failure before the scenario's own assertion — the executable did not build or run, the
baseline header or a record is absent or malformed, a skip was printed, or the invocation was bounded — is
reported as a setup error with exit 2, separately from a scenario assertion, which exits 1. The watchdog only
bounds a hang; a bounded wait is never the scenario's result.

## AA1 — the verb pins the calling carrier, read-back equality

**Actor.** A LeanIn runtime client: the `controls` executable, on a carrier thread running a queued pinned
work item — the verb's caller, which owns a registered carrier loop.

**Boundary.** One invocation of `nix develop -c bash tests/affinity-contract.sh AA1`, which runs
`lake exe controls --carrier-affinity AA1` and reads its records. The public verb
`LeanIn.Runtime.Io.setCarrierAffinity` called from real carrier work, followed by
`LeanIn.Runtime.Io.getCarrierAffinity` read back on the same thread, is the production operation; the records
are the client's own annotations.

**Given.** A five-worker executor starts one carrier with the CSH1 staging idiom: one work item is queued on
worker lane 0 through `Executor.pushPinnedRaw` before the carrier starts, and the start hook is a no-op. The
pinned item calls `Io.setCarrierAffinity [0]`, then `Io.getCarrierAffinity`, and records
`carrierAffinity|scenario=AA1|pin|tid=<IO.getTID>|cpus=<read-back set>`. The mode also prints the `tids`
record from `Carriers.tids`.

**When.** The control thread waits for the `pin` record, stops the carrier, joins it, and the mode prints the
`tids` record.

**Then.** Exactly one `pin` record exists; its `tid` is a member of the `tids` record (binding the pin to a real
carrier thread), and its `cpus` field parses to exactly the list `0` — the applied set equals the requested set,
read back on the same thread that pinned. A wrong set, a wrong thread, or a repeated record fails the Then; a
malformed record or a printed skip is a setup error (exit 2), never a scenario result.

**Why.** The verb's contract is that the calling carrier thread's own applied CPU set equals the requested set;
only a same-thread read-back after the call establishes that.

## AA2 — the verb on a non-carrier thread refuses with the typed voice

**Actor.** The `controls` executable's main thread, which owns no carrier loop.

**Boundary.** One invocation of `nix develop -c bash tests/affinity-contract.sh AA2`, which runs
`lake exe controls --carrier-affinity AA2` and reads its record. The public verb
`LeanIn.Runtime.Io.setCarrierAffinity` called off-carrier is the production operation.

**Given.** No executor and no carriers exist.

**When.** The mode calls `Io.setCarrierAffinity [0]` on the main thread inside a `try`, catches the error, and
records
`carrierAffinity|scenario=AA2|refuse|matched=<isAffinityNoCarrier err>|message=<err render>|expected=<affinityNoCarrierMessage>`.

**Then.** Exactly one `refuse` record exists with `matched=true` and `message` equal to the `expected` field,
which the shell independently compares against the fixture's copy of the stable message constant — the refusal
binds to the typed no-carrier voice (stable message and predicate), not to any error at all. `matched=false` or
a message mismatch is the Then failing.

**Why.** The refusal is the verb's loud off-carrier contract; asserting the predicate and the exact stable
message keeps a generic `userError` or a silently swallowed call from passing.

## AA3 — spawn-time pinning via the start hook option

**Actor.** Three carrier threads launched through `Runtime.startCarriersWith`; the hook-body option
`LeanIn.Runtime.Io.pinnedStartHook` is the spawn-time entry.

**Boundary.** One invocation of `nix develop -c bash tests/affinity-contract.sh AA3`, which runs
`lake exe controls --carrier-affinity AA3` and reads its records. The spawn-time hook body composed with
`Runtime.startCarriersWith` is the production operation.

**Given.** A five-worker executor; the client starts carriers on workers 0–2 with
`Io.pinnedStartHook [0] hookBody`, where `hookBody` records
`carrierAffinity|scenario=AA3|spawn|tid=<IO.getTID>|cpus=<Io.getCarrierAffinity read-back>`. The control thread
waits at the CSH1 event gate for all three `spawn` records before it stops and joins.

**When.** The client starts those three carriers through `Runtime.startCarriersWith`, the control thread waits
for all three `spawn` records, then stops the carriers and calls `Carriers.join`, and the mode prints the
`tids` record.

**Then.** Exactly one `spawn` record exists per started carrier: three records, three distinct `tid`s, each a
member of the `tids` record (each read-back came from its own spawned carrier thread, not the control thread),
and each `cpus` field parses to exactly `0`. A missing or repeated record, a shared thread id, a thread absent
from `tids`, or a wrong set fails the Then; a malformed record or a printed skip is a setup error (exit 2),
never a scenario result.

**Why.** The hook option must pin the carrier at spawn time — in the thread it describes, before its loop
registers — and the spawned thread's own read-back is the only witness that the pin landed on that thread rather
than the caller's.
