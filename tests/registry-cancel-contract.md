# Registry membership cancellation contract

`Registry.cancelAll (r : Registry α) (push : Item → BaseIO Unit) (v : α) : IO Registry.CancelReport` is the
registry's membership cancellation arm. It snapshots the membership under the registry's lock, releases the
lock, probes each member's cell, requests cancellation through the existing per-member `Task.cancel` path for
every member that is unsettled at its probe, and counts members that already had a value as completed without
requesting their cancellation. It is a request, not a drain: no member is removed, nothing is awaited, the
registry stays open and reusable, and a later `drain` still awaits the membership. The caller supplies the
delivery route and the settlement value, because the registry holds bare handles and captures no route; the
documented calling convention reads the route at the delivering step (`Async.push` in a step, or the shared
variants off a queue). A throwing cancellation is caught, the loop continues to the remaining members, and the
first failure is returned as the report's `failure?` value. The report carries only the counts and that first
failure; it names no member.

The cancellation set is the snapshot membership at the arm's linearization point: a child a member registered
into the registry before that point is a member and is cancelled like any other, while a child spawned after
the snapshot, or into another registry, is not cancelled by this arm. Additional registration after the snapshot
does not extend the set; the arm adds no parent–child edge.

## Interface boundary

`Registry α` is an opaque handle over a `Std.Mutex`-held membership list. Every scenario interacts with it only
through its public operations (`new`, `add`, `spawn`, `size`, `joinAll`, `joinAllFirstError`, `drain`,
`cancelAll`), observes members through the public `Task` handles those operations return, and reads each
member's token, awaited outcome and cleanup counter from that member's own saved handle and own counter. No
scenario inspects the lock, the membership list, scheduler state, or a test-only hook.

## Running

From the repository root, through the pinned dev shell:

```bash
nix develop -c bash tests/registry-cancel-contract.sh RC1
nix develop -c bash tests/registry-cancel-contract.sh RC2
nix develop -c bash tests/registry-cancel-contract.sh RC3
nix develop -c bash tests/registry-cancel-contract.sh RC4
nix develop -c bash tests/registry-cancel-contract.sh RC5
nix develop -c bash tests/registry-cancel-contract.sh RC6
```

`PARSER` is a self-test of the cleanup-count reader alone: it runs no control, and requires
`cleanups=1,1,` for two members to be a setup condition — the trailing comma names a third, empty entry —
while `1,1` passes as one reading per member.

The selector names the scenario; no argument selects `RC1`. The driver runs the public `controls` executable
in its `--registry-cancel <scenario>` record mode and reads its single `record:registrycancel|case=<scenario>|`
record from stdout, binding each assertion to the record's own named field. It adds no test-only seam. The
control reports observations: once it has produced its scenario record it exits successfully, and every claim
about those observations is asserted here, at its own named assertion. An outcome that does not hold therefore
fails the selected scenario's `Then` (exit `1`); only a missing or malformed record, a non-running executable,
or a watchdog expiry is a setup condition (exit `2`). No scenario reaches a network service, a language model or
a live clock: every gate is a local promise, a member that must stay pending is held by an unresolved one, and
RC4's only endpoint is a same-process loopback client admitted by the public group route.

Exit status: `0` the selected scenario's `Then` holds; `1` the selected scenario's own `Then` does not hold;
`2` a setup condition before the assertion — the executable did not run or did not print its baseline header, a
required scenario record or named field is absent, an invocation exceeded its watchdog, or the selector is
unknown.

Every invocation runs under an external `timeout`. The bound exists to turn a hang into a report, not to assert
anything about a clock. If it expires, the driver exits `2` and prints `setup timeout, last stage: <name>`,
using the `<name>` of the last stage marker the control flushed before it was stopped. A process killed
mid-await cannot emit a partial final record, so only its last flushed stage is available; a bounded wait is
never counted as a `Then` that failed or a `Then` that held.

## Output grammar

The control writes three kinds of line, and only the first is a record:

- **Record.** Exactly `record:registrycancel|case=<scenario>|<key>=<value>|...`: one line, fields joined by `|`
  with no trailing `|`, each value free of `|` and of a newline, and each `<key>` present exactly once. It is
  printed last, after every observation it names has been taken, and it is the only line the driver selects:
  `grep "^record:registrycancel|case=<scenario>|"`, then the defensive `|stage=`, `|failed=` and `|setupError=`
  filters. Zero records, or more than one, is a setup condition (`2`), never a `Then` that failed or held.
- **Stage marker.** Exactly `registrycancel|case=<scenario>|stage=<name>`, with `<name>` matching
  `[A-Za-z][A-Za-z0-9]*`, flushed when the control reaches the named stage. It is progress, not an assertion,
  and it is never selected as a record. RC1 flushes `gated`, `cancelled`, `read` and `drained`; RC2 flushes
  `gated`, `completedSettled`, `cancelled` and `read`; RC3 flushes `gated`, `released`, `cancelled` and `read`;
  RC4 flushes `gated` and `cancelled` inside the pinned handler; RC5 flushes `gated`, `emptyDone`, `cancelled`
  and `read`; RC6 flushes `gated`, `cancelled`, `tokensRead` and `read`.
- **Failure marker.** Exactly `registrycancel|case=<scenario>|failed=<text>` when the control could not complete
  the scenario, or `registrycancel|case=<scenario>|setupError=<text>` when a prerequisite of the control was
  missing. Neither is a record — no `Then` was observed — so the driver reports setup (`2`) and prints the
  marker, never a red or a pass.

A marker line that ever carried the record prefix is still rejected: the marker fields are filtered from the
selected lines as defence in depth, so a `stage=`, `failed=` or `setupError=` field can never be bound as the
scenario's record.

## Shared base observation (Reachability: new surface, RC1–RC6)

The nominated base is `078051bc4cda3594236bf7b0e29242fbfdd78431`. The intended boundary — a caller cancels a
whole registry membership through the registry in one operation — is genuinely absent at that base under any
name. Base observation: the complete public surface of `LeanIn/Task/Registry.lean` at base is `new`, `add`,
`spawn`, `size`, `joinAll`, `joinAllFirstError` and `drain`; none cancels. `drain` takes and awaits its
membership and does not cancel; the module docstring states that cancelling what the registry holds is the
caller's per-item `Task.cancel`/`Runtime.Leaf.cancel`; and `docs/interface.md:242` records the absence as deliberate
("No `shutdown` and no abort-all on the registry … this is D18's open item"). The equivalent-exposure check
carries an affirmative control with the same instrument: the `controls` executable driven through a
record-reading shell fixture detects membership cancellation where it exists — `JoinSet.abortAll`
(`LeanIn/Task/Set.lean:262`) is the same-shaped operation on the sibling structure and the existing
`tests/join-set-contract.sh JS2` scenario exercises it through exactly this instrument at base. No
`--registry-cancel` mode exists at base, so every RC invocation at base is a setup condition (unknown selector,
no `record:registrycancel` line), which is neither a red nor a pass. The six contracts are therefore accepted
only when pinned and green on the final bytes; no reconstructed cut and no waiver is used.

## Shared mock shape

No external system is reached. RC1, RC2, RC5 and RC6 use `Runtime.Hooks.new`, one-carrier
`Sched.Executor.new LeanIn.Task.Item 256 1`, `Runtime.run e program`, `IO.Promise` gates holding members that
must stay pending, and per-member `IO.mkRef (0 : Nat)` cleanup counters read per member and never totaled. RC3
uses the same `Runtime.Hooks.new`, gates and counters on a two-carrier executor driven through the P-carrier
entry `Runtime.runCarriers e 2 program` (the `runtimeCarriers` mode's idiom), so member completion steps can run
on the second carrier while the arm's cancel loop runs on the first. RC4 uses a two-worker metered executor
(`Sched.Executor.newMetered LeanIn.Task.Item 256 2`) with the public `Runtime.serveGroupCarriers` route and one
plain loopback client connected from the same process. Every
outcome assertion binds a member identity to its cause: a member is identified by the gate the driver releases
or by the registry/child role the scenario assigns it, and its recorded outcome is read from that member's own
saved handle and own counter field, never from an aggregate.

## RC1 — the arm cancels every live member

**Actor.** A driver of a `Registry Nat` through the public arm.

**Boundary.** `nix develop -c bash tests/registry-cancel-contract.sh RC1`, invoking
`lake exe controls --registry-cancel RC1`.

**Given.** Three members spawned into a fresh registry with `Registry.spawn`, each parked behind its own
unresolved gate, each wrapped in an `Async.finally` incrementing its own cleanup counter. The members' own
would-be success values are distinct and nonzero (`10`, `20`, `30`). The arm is called with the route read at
the calling step (`EAsync.ofAsync Async.push`) and cancellation value `v = 0`.

**When.** All three members signal startup; the driver calls `Registry.cancelAll r push 0` once, reads the
report, reads each member's token flag, awaits each saved handle, and reads each cleanup counter; it then reads
`Registry.size` and calls `Registry.drain`.

**Then.** Exactly one record with
`record:registrycancel|case=RC1|cancelled=3|completed=0|failure=none|tokens=true,true,true|outcomes=v,v,v|cleanups=1,1,1|sizeAfter=3|drained=yes`.
The `cancelled` count is bound to the three members each of whose saved handle settled with `v` (`0`, not its
own value), each of whose token reads `true`, and each of whose own counted cleanup ran exactly once; the
`completed` count and `failure` field report none. `sizeAfter=3` and `drained=yes` show the arm removed no
member and the later drain still awaits and returns.

**Why.** The membership arm must reach every live member through the same per-member path an individual cancel
uses, report the request's outcome as a value, and leave the registry's membership and drain semantics intact.

**Base observation.** New surface at base `078051bc`; see the shared base observation.

## RC2 — already-completed members are reported not cancelled

**Actor.** A driver whose registry holds one completed and two pending members.

**Boundary.** `nix develop -c bash tests/registry-cancel-contract.sh RC2`, same invocation shape.

**Given.** Three members with own cleanup counters: two parked behind gates; the third is released (its gate
resolved) and its saved handle publicly awaited, so it is fully settled with its own value `30` before the arm
runs.

**When.** The driver calls `Registry.cancelAll r push 0` once, reads the report, and reads all three tokens and
handles.

**Then.** Exactly one record with
`record:registrycancel|case=RC2|cancelled=2|completed=1|failure=none|completedToken=false|completedValue=30|tokens=true,true|outcomes=v,v|cleanups=1,1,1`.
The `completed` count is bound to the specific member whose gate was released before the arm, whose token
reads `false` (`completedToken=false`) and whose awaited handle carries its own value `30`
(`completedValue=30`). The two parked members' tokens read `true` (`tokens=true,true`) and their handles settle
with `v` (`outcomes=v,v`). The same token-and-value detector in the same run reports the completed member as
not cancelled and the two parked members as cancelled, so a detector that always reported "not cancelled" could
not pass. `cleanups` is recorded as a diagnostic per-member cleanup reading.

**Why.** Classification is decided at the probe: a settled member receives no request, keeps its value, and is
counted where the report says it is.

**Base observation.** New surface at base `078051bc`; see the shared base observation.

## RC3 — a member's cancellation path runs exactly once under concurrent completion

**Actor.** A driver racing one `cancelAll` against many members completing concurrently.

**Boundary.** `nix develop -c bash tests/registry-cancel-contract.sh RC3`, same invocation shape.

**Given.** Twenty members, each parked behind its own gate with its own cleanup counter and a body that would
return a distinct value, on a two-carrier executor driven through the P-carrier entry the `runtimeCarriers` mode
uses (`Runtime.runCarriers e 2 program`), so member completion steps can run on a second carrier while the arm's
cancel loop runs on the first.

**When.** The driver waits for all twenty started signals; in one window it resolves all twenty gates and then
calls `Registry.cancelAll r push 0` without awaiting in between. With two carriers, a member's completion step
can interleave with the arm's probe-to-request window on the other carrier — the concurrent completion the plan
criterion names. Which members race, and which side wins each window, is scheduling-dependent. The driver then
awaits every saved handle and reads all twenty counters. Twenty independent member windows stand in for
cross-run repetition; no window's outcome is asserted against a winner.

**Then.** Exactly one record with
`record:registrycancel|case=RC3|bodySettled=20|cleanups=<twenty entries, each 1>|failure=none|cancelled=<n>|completed=<n>`,
and every assertion is race-invariant: `bodySettled=20` (each handle resolved exactly once, no hang, no second
settlement), every entry of `cleanups` exactly `1` (read per member, in spawn order, never totaled),
`failure=none`, and `cancelled + completed = 20` — the shell computes the sum from the two recorded report
fields and asserts it equals the snapshot membership, because each member is counted exactly once (probe
unsettled ⇒ `cancelled`, probe settled ⇒ `completed`), whichever side wins its window. The individual
classification fields are recorded and never asserted.

**Why.** The claim protocol gives exactly-once settlement and exactly-once cleanup regardless of which writer
wins, and the probe-vs-completion window is now actually exercised; the contract pins exactly the race-invariant
claims and refuses to promise what scheduling decides.

**Base observation.** New surface at base `078051bc`; see the shared base observation.

## RC4 — the arm composes inside a pinned body

**Actor.** A served pinned handler whose pinned body is the arm's caller.

**Boundary.** `nix develop -c bash tests/registry-cancel-contract.sh RC4`, invoking
`lake exe controls --registry-cancel RC4`.

**Given.** A two-worker metered executor serving the public group route (`Runtime.serveGroupCarriers`) on an
ephemeral loopback address; one plain client connected from the same process admits the handler. The handler's
pinned body (`PinnedConn → Pinned Unit`) spawns two gated members into a fresh `Registry Nat` through
`Registry.spawn` (lifted through the `EAsync` layer), then calls `Registry.cancelAll` with the route read at
that step (`Async.push`) and `v = 0`, recording the report and each member's outcome into an `IO.Ref` through
the owner-only IO helper. Handler-side observations follow the placement-verb fixture's owner-only discipline,
wrapped in `Pinned.handle`, so a wrong-carrier step yields the sentinel record and a `Then` failure rather than
aborting the route.

**When.** The mode waits for the route's join and the client's close, then reads the pinned body's recorded
report and prints the record.

**Then.** Exactly one record with
`record:registrycancel|case=RC4|pinnedBodyCaller=yes|cancelled=2|completed=0|failure=none|outcomes=v,v|routeJoined=ok`:
the report the pinned body observed and the report the caller-side reader observes after the join agree, both
bound to the two members whose saved handles settled with `v`. No thread-id or lane claim is asserted: RC4 pins
that the arm composes and delivers inside a pinned body, not where its steps ran.

**Why.** The docstring's first route case — "pass `Async.push` when the call runs as a step of a computation" —
is exercised at the one public place a pinned body exists, so the arm's documented calling convention is shown
working where a real caller would use it.

**Base observation.** New surface at base `078051bc`; see the shared base observation.

## RC5 — the empty-registry case returns cleanly

**Actor.** A driver of a fresh empty registry, with a non-empty control registry in the same run.

**Boundary.** `nix develop -c bash tests/registry-cancel-contract.sh RC5`, same invocation shape.

**Given.** One fresh empty `Registry Nat`; a control registry holding one gated member, in the same program.

**When.** The driver calls `Registry.cancelAll empty push 0`, reads the report, reads `Registry.size`, calls
`Registry.drain`, and then calls the arm on the control registry.

**Then.** Exactly one record with
`record:registrycancel|case=RC5|cancelled=0|completed=0|failure=none|sizeAfter=0|drained=yes|controlCancelled=1`.
For the empty registry no throw reaches the record, the counts and size are zero, and the drain returns. The
affirmative control in the same run: the control registry's arm reports `controlCancelled=1` through the same
record path, so a zero that meant "the detector reports zero" is excluded.

**Why.** The empty case must be a clean value, not an error and not a special case — and a zero count must be
shown to be the empty registry's answer, not the reader's.

**Base observation.** New surface at base `078051bc`; see the shared base observation.

## RC6 — nested registration: the snapshot decides, no recursion

**Actor.** A driver whose members register children before and after the arm's linearization point.

**Boundary.** `nix develop -c bash tests/registry-cancel-contract.sh RC6`, same invocation shape.

**Given.** Registry `r1` holds M1 and M3; registry `r2` holds M2, all parked. M1's body spawns child C1 into
`r1` at body start, so C1 is registered before the arm runs. M2's body spawns child C2 into `r2` at body
start. M3 is wrapped in an `Async.finally` whose counted cleanup spawns child C3 into `r1` — C3 can only come
into existence because of the cancellation, so it is registered strictly after the arm's snapshot,
deterministically.

**When.** The driver calls `Registry.cancelAll r1 push 0` once, reads the report, and reads the tokens, handles
and counters of M1, M2, M3, C1, C2, C3 (releasing `r2`'s gates after their token flags are read so those
members can be awaited).

**Then.** Exactly one record with
`record:registrycancel|case=RC6|cancelled=3|completed=0|failure=none|nestedBeforeToken=true|nestedBeforeValue=v|nestedAfterToken=false|nestedAfterValue=own|otherRegistryToken=false|otherRegistryOwnToken=false|m3Cleanup=1`.
`nestedBeforeToken=true|nestedBeforeValue=v`: C1 is a member of `r1` at the linearization point and is
cancelled like any member, its token set and its saved handle settling with the cancellation value.
`nestedAfterToken=false|nestedAfterValue=own`: C3, spawned by M3's cleanup after the snapshot, is not cancelled
by the arm — its token is unset and it runs to its own value. `otherRegistryToken=false` for C2 and
`otherRegistryOwnToken=false` for M2: the arm on `r1` reaches nothing in `r2`. The report counts only `r1`'s
snapshot membership (`cancelled=3` for M1, M3 and C1; `completed=0`; `failure=none`). `m3Cleanup=1` records
the counted cleanup's once-only reading as a diagnostic.

**Why.** The boring option is pinned both ways: membership at the locked linearization point decides the
cancellation set — including members' children registered before it — and the arm follows no nested
registration after it, because the fresh-token spawn rule gives children their own tokens and the arm adds no
parent–child edge.

**Base observation.** New surface at base `078051bc`; see the shared base observation.
