# Group-route drain contract

The pinned and shared group serve routes close through `LeanIn.Runtime.Drain` with `Policy.settle`: every
accepted connection's body is awaited to its actual terminal — including the connection close and counted
cleanup registered with `Pinned.finally` or `Async.finally` — and its drain ticket is settled once, before the
route returns; every later connection on a stopped or quota-exhausted group is explicitly refused with zero
bytes and no body. Finite `count?` reservation counting is atomic across the `p` carriers: at most `count?`
connections reach a body, and the refusal of later connections is visible at the client wire and counted by
the fixture. The route report returned by `Runtime.serveGroupCarriersWithReport` and
`Runtime.serveGroupCarriersSharedWithReport` carries `kind`, `accepted`, `settled`, `cancelRequested` and
`cancelFailures`; normal shutdown reports `kind=closed`, `settled=accepted`, `cancelRequested=0` and
`cancelFailures=0`. The group routes use only `Policy.settle`; they never request cancellation, and no
`cancelAfter` or `abort` group policy is offered by this contract.

This page pins four public-boundary scenarios over the `controls --drain-contract <scenario>` record mode:
DC1 — pinned finite group drains accepted items after cleanup and counts refusals; DC2 — shared finite group
drains accepted items after cleanup and counts refusals; DC3 — pinned unbounded handler failure drains the
accepted sibling, refuses the next connection and returns the typed error; and DC4 — shared unbounded handler
failure drains the accepted sibling, refuses the next connection and returns the typed error.

## Interface boundary

Every scenario drives only public operations through the public `controls` executable's
`--drain-contract <scenario>` mode: the report-returning group routes
`Runtime.serveGroupCarriersWithReport` (pinned body `PinnedConn → Pinned Unit`) and
`Runtime.serveGroupCarriersSharedWithReport` (shared body `Conn → Shared (Except IO.Error Unit)`), the public
`Runtime.loopback 0` ephemeral loopback address, `Runtime.PinnedConn.recv`/`send`,
`Runtime.Pinned.finally`, `Runtime.Conn.recv`/`send`, `Task.Async.finally`, the public `Runtime.Hooks`,
`Runtime.Leaf.awaitPromiseE`/`awaitPromise`, `Sched.Executor.newMetered`, and `LeanIn.Runtime.Drain.Report`.
The observable outcome is the client wire disposition and byte count, the handler body entry, terminal and
cleanup counts recorded by the handlers/finalizers, the route task cell's non-blocking pending/returned state,
the returned carrier count and inner error, and the report fields. No scenario reads a private field, lock,
listener or queue internally, and the control adds no test-only seam.

## Running

From the repository root, through the pinned dev shell, after building the `controls` executable once:

```bash
nix develop -c lake build controls
nix develop -c bash tests/drain-contract.sh DC1
nix develop -c bash tests/drain-contract.sh DC2
nix develop -c bash tests/drain-contract.sh DC3
nix develop -c bash tests/drain-contract.sh DC4
```

The selector names the scenario; a missing or unknown selector is a setup error. The fixture runs
`lake exe controls --drain-contract <scenario>` and reads its single
`record:draincontract|case=<scenario>|` record from stdout. The control reports observations: once it has
produced its scenario record it exits successfully, and every claim about those observations is asserted
here, at its own named assertion. An outcome that does not hold fails the selected scenario's `Then` (exit
`1`); only a missing or malformed record or field, a non-running executable, a failed build or run, a
`setupError` marker, or a watchdog expiry is a setup condition (exit `2`).

## Output grammar

Every invocation prints the baseline header `controls for the bridge axioms` before the mode runs; a run that
omits it did not reach the control mode and is a setup error.

- **Record.** Exactly `record:draincontract|case=<scenario>|<key>=<value>|...`: one line, fields joined by
  `|` with no trailing `|`, each value free of `|` and of a newline (the control replaces `|` and newline in
  diagnostic text), and each `<key>` present exactly once in the fixed order given below for that scenario.
  No stage markers are printed in this mode. Zero records, more than one record, or a missing, repeated,
  extra, reordered or malformed field is a setup condition (`2`), never a `Then` result.
- **Record fields (DC1 and DC2), fixed order.** `case`, `bodyEntries`, `bodyTerminals`, `cleanupEntries`,
  `cleanupCompletions`, `entriesAfterRefused`, `cleanupEntriesWhileBlocked`, `cleanupCompletionsWhileBlocked`,
  `routePendingBeforeCleanupRelease`, `routeReturned`, `servedClients`, `client1Outcome`, `client1Bytes`,
  `client1Reply`, `client2Outcome`, `client2Bytes`, `client2Reply`, `refusedClients`, `client3Outcome`,
  `client3Bytes`, `client4Outcome`, `client4Bytes`, `carriers`, `outer`, `outerText`, `inner`, `innerText`,
  `kind`, `accepted`, `settled`, `cancelRequested`, `cancelFailures`.
- **Record fields (DC3 and DC4), fixed order.** `case`, `aEntries`, `aTerminals`, `aCleanupEntries`,
  `aCleanupCompletions`, `bEntries`, `unexpectedEntries`, `routePendingWhileParked`, `routeReturned`,
  `bClosedBeforeC`, `clientAOutcome`, `clientABytes`, `clientAReply`, `clientBOutcome`, `clientBBytes`,
  `clientCOutcome`, `clientCBytes`, `refusedClients`, `carriers`, `outer`, `outerText`, `inner`, `innerText`,
  `kind`, `accepted`, `settled`, `cancelRequested`, `cancelFailures`.
- **Field value shapes.** Boolean observations are `yes` or `no`; counts are decimal `Nat`s; client outcomes
  are `reply` (nonzero reply bytes), `closedZero` (connection closed with zero bytes) or `connectRefused`
  (connect failed with zero bytes); `outer` is `returned` when the route task returned and `raised` when it
  raised; `inner` is `ok` or `error`; `innerText` carries the returned error text (`drain-fail` in
  DC3/DC4) and is `-` for `ok`; `outerText` is `-` on return; a served client's reply is
  `dc-reply:<request>` bound to the exact request the client sent; `kind` is the `Drain.CloseKind` text
  (`closed` here). The report tail fields `kind`, `accepted`, `settled`, `cancelRequested` and
  `cancelFailures` are the returned `Drain.Report` fields.
- **Setup failure marker.** Exactly `draincontract|case=<scenario>|setupError=<text>` when the control
  could not complete the scenario. It is not a record — no `Then` was observed — so the fixture reports setup
  (`2`) and prints the marker, never a red or a pass.

## Exit codes

| status | meaning |
| ------ | ------- |
| 0 | every assertion of the selected scenario's `Then` holds |
| 1 | the selected scenario's own `Then` failed from the record's named fields: a count, relation, outcome, reply, report field or order flag did not bind to its expected value |
| 2 | a setup condition before the assertion: the target did not build or run, the baseline header or record is missing, repeated or malformed, a field is absent, repeated, extra or malformed, a `setupError` marker appeared, the selector is unknown, or the external watchdog expired |

Exit `2` is never a check result: the run did not reach the assertion.

## Shared base observation (Reachability: new surface, DC1–DC4)

The base revision is `24d9501dbe3665a8013de676ebe4f7ac38006667`. The intended external boundary — the
report-returning public group routes `Runtime.serveGroupCarriersWithReport` and
`Runtime.serveGroupCarriersSharedWithReport` returning `LeanIn.Runtime.Drain.Report`, and the
`controls --drain-contract DC1|DC2|DC3|DC4` observation mode — is genuinely absent at that base under any
name. The base observation was taken from an isolated copy extracted with
`git archive 24d9501dbe3665a8013de676ebe4f7ac38006667 | tar -x -C <fresh temporary directory outside the repository>`
(exit `0`). Commands below ran in that isolated base copy, not in the working tree; the observation carries
two separately named roles on the same detectors.

In the isolated base copy, `nix develop -c lake build LeanIn.Runtime.Net LeanIn.Runtime.AtomicUInt64 netuv
'LeanIn.Runtime.AtomicUInt64:o.export'` exited `0` (`Build completed successfully (31 jobs)`), and a base
interpreter loader was linked with
`cc -shared -fPIC -o <base loader> .lake/build/ir/LeanIn/Runtime/AtomicUInt64.c.o.export .lake/build/lib/libnetuv.a -luv`
(exit `0`). The compile probes below load that base loader, as existing compile probes do. Building the base
`controls` executable with `nix develop -c lake build controls` also exited `0` (`Build completed successfully
(128 jobs)`), for the dispatch observation.

### Absence evidence (compile probe)

Probe file in the isolated base copy:

```lean
import LeanIn.Runtime.Net

#check LeanIn.Runtime.serveGroupCarriersWithReport
#check LeanIn.Runtime.serveGroupCarriersSharedWithReport
```

Command:

```bash
nix develop -c lake env lean --load-dynlib=<base loader> <absence probe.lean>
```

Exit status `1`; relevant output:

```text
<absence probe.lean>:3:7: error(lean.unknownIdentifier): Unknown identifier `LeanIn.Runtime.serveGroupCarriersWithReport`
<absence probe.lean>:4:7: error(lean.unknownIdentifier): Unknown identifier `LeanIn.Runtime.serveGroupCarriersSharedWithReport`
```

Neither report-returning route name resolves from the base `LeanIn.Runtime.Net` import. This is absence
evidence, not a detector-validity control.

### Absence evidence (declaration search)

Literal searches over the isolated base tree:

```bash
for pat in 'serveGroupCarriersWithReport' 'serveGroupCarriersSharedWithReport' '--drain-contract' 'draincontract'; do
  printf '%s %s\n' "$pat" "$(grep -rnF -- "$pat" LeanIn/ | wc -l)"
done
printf '%s %s\n' '--drain-contract' "$(grep -cF -- '--drain-contract' LeanIn/Test/Control.lean || true)"
printf '%s %s\n' 'draincontract' "$(grep -cF -- 'draincontract' LeanIn/Test/Control.lean || true)"
```

Output:

```text
serveGroupCarriersWithReport 0
serveGroupCarriersSharedWithReport 0
--drain-contract 0
draincontract 0
--drain-contract 0
draincontract 0
```

Over the whole base `LeanIn/` tree and over base `LeanIn/Test/Control.lean`, neither report-route name nor the
`--drain-contract` selector / `draincontract` record name occurs.

### Absence evidence (base dispatch observation)

The base control executable was invoked with the absent selector:

```bash
nix develop -c .lake/build/bin/controls --drain-contract DC1
```

Exit status `0`, and the output contained `0` lines matching `^record:draincontract`: the unrecognized
selector fell through to the default control mode (`A1` onward) and printed no drain-contract record. This is
the boundary's own dispatch observation for the absent mode, not a detector-validity control.

### Detector-validity control (same compile probe, separately named)

The same compile probe and import on the same isolated base run, checking existing public declarations, exits
`0`:

```lean
import LeanIn.Runtime.Net
import LeanIn.Runtime.Scope

#check LeanIn.Runtime.Drain
#check LeanIn.Runtime.Drain.Report
#check LeanIn.Runtime.serveGroupCarriers
#check LeanIn.Runtime.serveGroupCarriersShared
```

Command:

```bash
nix develop -c lake env lean --load-dynlib=<base loader> <control probe.lean>
```

Exit status `0`; relevant output:

```text
LeanIn.Runtime.Drain : Type
LeanIn.Runtime.Drain.Report : Type
LeanIn.Runtime.serveGroupCarriers {cap : Nat} (e : LeanIn.Runtime.Executor cap) (_hooks : LeanIn.Runtime.Hooks)
  (p : Nat) (addr : Std.Net.SocketAddress) (count? : Option Nat) (forceHandoff : Bool)
  (announce : Std.Net.SocketAddress → LeanIn.Runtime.ListenerRoute → IO Unit)
  (body : LeanIn.Runtime.PinnedConn → LeanIn.Runtime.Pinned Unit) :
  IO (LeanIn.Runtime.Carriers cap × Except IO.Error Unit)
LeanIn.Runtime.serveGroupCarriersShared {cap : Nat} (e : LeanIn.Runtime.Executor cap) (_hooks : LeanIn.Runtime.Hooks)
  (p : Nat) (addr : Std.Net.SocketAddress) (count? : Option Nat) (forceHandoff : Bool)
  (announce : Std.Net.SocketAddress → LeanIn.Runtime.ListenerRoute → IO Unit)
  (body : LeanIn.Runtime.Conn → LeanIn.Runtime.Shared (Except IO.Error Unit)) :
  IO (LeanIn.Runtime.Carriers cap × Except IO.Error Unit)
```

The detector reads present base declarations as present and the absent report-route names as unknown; the
base `serveGroupCarriers`/`serveGroupCarriersShared` types return only the pair, with no report. This control
is not evidence for the absence role.

### Detector-validity control (same declaration search, separately named)

The same literal search detector over the isolated base tree finds present declarations and mode names with
nonzero hits:

```text
grep -rnF -- 'namespace Drain' LeanIn/          -> 2 hits
grep -cF -- 'def serveGroupCarriers' LeanIn/Runtime/Net.lean        -> 2 hits
grep -cF -- 'def serveGroupCarriersShared' LeanIn/Runtime/Net.lean  -> 1 hit
grep -cF -- '--drain-combinator' LeanIn/Test/Control.lean           -> 3 hits
grep -cF -- 'draincombinator' LeanIn/Test/Control.lean              -> 19 hits
```

The base `LeanIn/Runtime/Net.lean` declares `serveGroupCarriers` at line 3360 and `serveGroupCarriersShared`
at line 3375; base `LeanIn/Runtime/Scope.lean` has the `namespace Drain`; base `LeanIn/Test/Control.lean` has
the `--drain-combinator` selector and `draincombinator` record name. This control is not evidence for the
absence role; it shows the same search detector reports present names as nonzero while the report routes and
`--drain-contract` selector remain `0`.

### Detector-validity control (same base dispatch, separately named)

On the same isolated base control executable:

```bash
nix develop -c .lake/build/bin/controls --drain-combinator DR1
```

Exit status `0`, with exactly `1` line matching `^record:draincombinator`, carrying
`case=DR1|stopped=yes|...|kind=closed|accepted=3|settled=3|...`. The dispatch path reads an existing mode as
present and produced its record while `--drain-contract DC1` produced none.

### Equivalent-exposure check

No base public route or mode returns a `Drain.Report`, accepted/settled counts, or group-route drain status:

- `Runtime.serveGroupCarriers` (`LeanIn/Runtime/Net.lean:3360`) and `Runtime.serveGroupCarriersShared`
  (`LeanIn/Runtime/Net.lean:3375`) return `IO (Carriers cap × Except IO.Error Unit)` only. The literal
  searches for `Runtime.Drain` and `Drain.Report` over base `LeanIn/Runtime/Net.lean` return `0` hits, and no
  `serveGroupCarriers*` line mentions `Drain`: the base group routes do not compose the Drain combinator.
- `LeanIn.Runtime.Drain` and `LeanIn.Runtime.Drain.Report` exist at the base in `LeanIn/Runtime/Scope.lean`
  as the standalone combinator (resolved by the compile control probe), but no group route uses or returns
  them.
- `LeanIn.Async.Service.drainWith` (`LeanIn/Async/Service.lean:1089`) and
  `LocalService.drainWith` (`LeanIn/Async/Service.lean:1167`) are service-level routes returning a service
  drain report; they operate on `Service` entries and accepted channels, not the group serve route, and
  expose none of the group's accepted connections or group report counts.
- Base `LeanIn/Test/Control.lean` has no `--drain-contract` selector and no `draincontract` record name; its
  existing drain observation mode is `--drain-combinator`, which drives `Drain`/`ParkedLane`/`Service`
  directly and not the group routes.

No reconstructed cut is used and no red assertion is fabricated for the absent boundary. The contract is
pinned green on the final bytes (`tests/drain-contract.sh`, DC1–DC4 exit `0`).

## Mock shape common to DC1–DC4

No network service outside the same-process loopback listener, language model, live clock or external
filesystem is reached. Each invocation uses fresh public objects only:

- A fresh metered two-worker executor `Sched.Executor.newMetered LeanIn.Task.Item 256 2` and fresh
  `Runtime.Hooks`.
- The public group report route bound to `Runtime.loopback 0` (an ephemeral `127.0.0.1` port announced
  through the public announce callback), with `p=2`, `forceHandoff=true` and `count?` equal to `some 2`
  (DC1/DC2) or `none` (DC3/DC4) against four same-process loopback clients (DC1/DC2) or three clients
  (DC3/DC4).
- `IO.Promise` gates for handler entry, handler release, cleanup entry and cleanup release, mutex counters
  behind a single `Std.Mutex` for the handler/finalizer observations, and a `Task.Join Unit` route cell read
  non-blockingly with `Task.Join.value?` to record whether the route is still pending before cleanup/A
  release.
- Determinism is by promise gates and the control's awaited order; no elapsed-time assertion is made. Each
  scenario prints one exact record; a setup failure prints a `setupError` marker and exits `2`.

## DC1 — pinned finite group drains accepted items after cleanup and counts refusals

**Actor.** Caller through public `Runtime.serveGroupCarriersWithReport` on a fresh two-worker metered
executor with four same-process loopback clients and pinned body `PinnedConn → Pinned Unit`.

**Boundary.** `nix develop -c bash tests/drain-contract.sh DC1` → `nix develop -c lake exe controls
--drain-contract DC1`; public report route, public handlers/`Pinned.finally`, client wire outcomes, route task
completion.

**Given.** A fresh executor and hooks; `p=2`, `count?=some 2`, `forceHandoff=true`, `Runtime.loopback 0`
announced by the route; handlers 1 and 2 receive their requests, record body entry, signal `entriesReady`
when both have entered, and park on `handlerGate`; after release they send `dc-reply:<request>` and run a
`Pinned.finally` cleanup that records cleanup entry, signals `cleanupEntriesReady` when both have entered and
parks on `cleanupGate` before recording cleanup completion; clients 1 and 2 send `dc1-request-one` and
`dc1-request-two`; after both handlers enter, clients 3 and 4 connect with `dc1-request-refused-three` and
`dc1-request-refused-four` while the quota is saturated; both refused clients are awaited; `afterRefused`
counts are read; `handlerGate` is released; `cleanupEntriesReady` is awaited; the route cell is read with
`Task.Join.value?`; `whileCleanup` counts are read; `cleanupGate` is released; the route returns and clients 1
and 2 are awaited.

**When.** One invocation of the mode reads the single exact record
`record:draincontract|case=DC1|` with the DC1/DC2 fields in the fixed order given above.

**Then.** `bodyEntries=2`, `bodyTerminals=2`, `cleanupEntries=2`, `cleanupCompletions=2`,
`entriesAfterRefused=2`, `cleanupEntriesWhileBlocked=2`, `cleanupCompletionsWhileBlocked=0`,
`routePendingBeforeCleanupRelease=yes`, `routeReturned=yes`, `servedClients=2`, `client1Outcome=reply`,
`client1Reply=dc-reply:dc1-request-one`, `client2Outcome=reply`, `client2Reply=dc-reply:dc1-request-two`,
`refusedClients=2`, each of `client3Outcome`/`client4Outcome` in `{connectRefused, closedZero}` with
`client3Bytes=0` and `client4Bytes=0`, `carriers=2`, `outer=returned`, `inner=ok`, `kind=closed`,
`accepted=2`, `settled=2`, `cancelRequested=0`, `cancelFailures=0`. The relational checks bind
`entriesAfterRefused` to `bodyEntries` (refused clients started no body), `bodyTerminals` to `bodyEntries`
(one terminal per accepted body), `cleanupEntries` to `cleanupEntriesWhileBlocked`, `cleanupCompletions` to
`cleanupEntries`, `accepted` to `bodyEntries`, `settled` to `accepted`, and `servedClients + refusedClients`
to the four-client partition `4`. The pending route cell while cleanup is blocked, with
`cleanupCompletionsWhileBlocked=0`, binds that the route returns only after cleanup completes and the report
settles the accepted count.

**Why.** The pinned finite group route must serve at most `count?` connections to their full body terminal,
refuse later connections explicitly with zero bytes and no handler body, await counted cleanup before route
release, settle every accepted item once, and report the counted close with no cancellation.

**Reachability / Base observation.** `new surface` at `24d9501d`; shared absence evidence,
detector-validity controls and equivalent-exposure check above. No red to reconstruct.

## DC2 — shared finite group drains accepted items after cleanup and counts refusals

**Actor.** Caller through public `Runtime.serveGroupCarriersSharedWithReport` on a fresh two-worker metered
executor with four same-process loopback clients and shared body `Conn → Shared (Except IO.Error Unit)`.

**Boundary.** `nix develop -c bash tests/drain-contract.sh DC2` → `nix develop -c lake exe controls
--drain-contract DC2`; public shared report route, public handlers/`Task.Async.finally`, client wire outcomes,
route task completion.

**Given.** The DC1 shape with the shared route and shared body: `p=2`, `count?=some 2`,
`forceHandoff=true`, `Runtime.loopback 0`; handlers 1 and 2 receive requests `dc2-request-one` and
`dc2-request-two`, record body entry, signal `entriesReady` when both entered, park on `handlerGate`, then
send `dc-reply:<request>`; `Task.Async.finally` cleanup records cleanup entry, signals
`cleanupEntriesReady` when both entered and parks on `cleanupGate` before recording cleanup completion and
the body terminal; clients 3 and 4 connect with `dc2-request-refused-three` and
`dc2-request-refused-four` while quota is saturated and are awaited before `handlerGate` is released; the
route cell is read while cleanup is blocked; `cleanupGate` is released; the route returns and clients 1 and 2
are awaited.

**When.** One invocation of the mode reads the single exact record
`record:draincontract|case=DC2|` with the DC1/DC2 fields in the fixed order given above.

**Then.** `bodyEntries=2`, `bodyTerminals=2`, `cleanupEntries=2`, `cleanupCompletions=2`,
`entriesAfterRefused=2`, `cleanupEntriesWhileBlocked=2`, `cleanupCompletionsWhileBlocked=0`,
`routePendingBeforeCleanupRelease=yes`, `routeReturned=yes`, `servedClients=2`, `client1Outcome=reply`,
`client1Reply=dc-reply:dc2-request-one`, `client2Outcome=reply`, `client2Reply=dc-reply:dc2-request-two`,
`refusedClients=2`, each of `client3Outcome`/`client4Outcome` in `{connectRefused, closedZero}` with
`client3Bytes=0` and `client4Bytes=0`, `carriers=2`, `outer=returned`, `inner=ok`, `kind=closed`,
`accepted=2`, `settled=2`, `cancelRequested=0`, `cancelFailures=0`, with the same relational bindings as
DC1. Each accepted shared body settles once with no duplicate completion; cleanup completes before route
return.

**Why.** The shared finite group route must carry the same lossless drain closure, cleanup-before-release and
counted refusal semantics as the pinned finite route while keeping shared body semantics.

**Reachability / Base observation.** `new surface` at `24d9501d`; shared base observation above. No red.

## DC3 — pinned unbounded handler failure drains the accepted sibling and refuses the next connection

**Actor.** Caller through public `Runtime.serveGroupCarriersWithReport` (`p=2`, `count?=none`,
`forceHandoff=true`) on a fresh two-worker metered executor with three loopback clients and gated pinned
handlers.

**Boundary.** `nix develop -c bash tests/drain-contract.sh DC3` → `nix develop -c lake exe controls
--drain-contract DC3`; public report route, public handlers/`Pinned.finally`, client wire outcomes, route task
completion.

**Given.** A fresh executor and hooks; `p=2`, `count?=none`, `forceHandoff=true`, `Runtime.loopback 0`;
handler role 0 (client A) records A entry, signals `aEntered`, receives `dc3-request-a`, parks on `aGate`,
then sends `dc-reply:dc3-request-a`; its `Pinned.finally` cleanup records cleanup entry and completion, and
the body records A terminal after cleanup. Handler role 1 (client B) records B entry, signals `bEntered` and
throws `IO.userError "drain-fail"` without a body reply. Handler role 2 or higher records an unexpected
entry. Client A connects and sends `dc3-request-a`; after `aEntered`, client B connects with
`dc3-request-b`, and is awaited until its connection closes with zero bytes; only then client C connects with
`dc3-request-c`; client C is awaited; the route cell is read non-blockingly while A is parked on `aGate`;
`aGate` is released; the route returns; client A and the handler counts are read.

**When.** One invocation of the mode reads the single exact record
`record:draincontract|case=DC3|` with the DC3/DC4 fields in the fixed order given above.

**Then.** `aEntries=1`, `aTerminals=1`, `aCleanupEntries=1`, `aCleanupCompletions=1`, `bEntries=1`,
`unexpectedEntries=0`, `routePendingWhileParked=yes`, `routeReturned=yes`, `bClosedBeforeC=yes`,
`clientAOutcome=reply`, `clientAReply=dc-reply:dc3-request-a`, `clientBOutcome=closedZero`,
`clientBBytes=0`, `clientCOutcome` in `{connectRefused, closedZero}`, `clientCBytes=0`, `refusedClients=1`,
`carriers=2`, `outer=returned`, `inner=error`, `innerText=drain-fail`, `kind=closed`, `accepted=2`,
`settled=2`, `cancelRequested=0`, `cancelFailures=0`. The relational checks bind `aTerminals` to `aEntries`,
`aCleanupEntries` to `aEntries`, `aCleanupCompletions` to `aCleanupEntries`, `accepted` to
`aEntries + bEntries` (`1 + 1 = 2`), `settled` to `accepted`, and the three-client partition
`aEntries + bEntries + unexpectedEntries + refusedClients = 3` with `unexpectedEntries=0` (A's body, B's
body and one explicitly refused connection with no body). The pending route cell while A is parked is the
affirmative control that the route waits for the accepted sibling; the route returns the typed error only
after A's reply and cleanup complete.

**Why.** When a handler fails in an unbounded group, the route must stop admission, refuse the next
connection with zero bytes and no body, continue to await the accepted sibling through its terminal and
cleanup, settle both accepted items once, and return the typed handler error with a clean closed report.

**Reachability / Base observation.** `new surface` at `24d9501d`; shared base observation above. No red.

## DC4 — shared unbounded handler failure drains the accepted sibling and refuses the next connection

**Actor.** Caller through public `Runtime.serveGroupCarriersSharedWithReport` (`p=2`, `count?=none`,
`forceHandoff=true`) on a fresh two-worker metered executor with three loopback clients and gated shared
bodies.

**Boundary.** `nix develop -c bash tests/drain-contract.sh DC4` → `nix develop -c lake exe controls
--drain-contract DC4`; public shared report route, public handlers/`Task.Async.finally`, client wire
outcomes, route task completion.

**Given.** The DC3 shape with the shared route and shared body: `p=2`, `count?=none`, `forceHandoff=true`,
`Runtime.loopback 0`; role 0 (client A) records A entry, signals `aEntered`, receives `dc4-request-a`, parks
on `aGate`, then sends `dc-reply:dc4-request-a`; `Task.Async.finally` cleanup records cleanup entry and
completion, and the body records A terminal after cleanup. Role 1 (client B) records B entry, signals
`bEntered` and throws `IO.userError "drain-fail"`; any later role records an unexpected entry. Client A
connects and sends `dc4-request-a`; after `aEntered`, client B connects with `dc4-request-b` and is awaited
to a closed zero-byte connection; client C then connects with `dc4-request-c` and is awaited; the route cell
is read while A is parked; `aGate` is released; the route returns and client A and counts are read.

**When.** One invocation of the mode reads the single exact record
`record:draincontract|case=DC4|` with the DC3/DC4 fields in the fixed order given above.

**Then.** `aEntries=1`, `aTerminals=1`, `aCleanupEntries=1`, `aCleanupCompletions=1`, `bEntries=1`,
`unexpectedEntries=0`, `routePendingWhileParked=yes`, `routeReturned=yes`, `bClosedBeforeC=yes`,
`clientAOutcome=reply`, `clientAReply=dc-reply:dc4-request-a`, `clientBOutcome=closedZero`,
`clientBBytes=0`, `clientCOutcome` in `{connectRefused, closedZero}`, `clientCBytes=0`, `refusedClients=1`,
`carriers=2`, `outer=returned`, `inner=error`, `innerText=drain-fail`, `kind=closed`, `accepted=2`,
`settled=2`, `cancelRequested=0`, `cancelFailures=0`, with the same relational bindings as DC3 (including
`accepted = aEntries + bEntries`, `settled = accepted`, cleanup and terminal counts one each, and the
three-client partition). No duplicate settlement occurs.

**Why.** The shared unbounded route must carry the same failure-time drain guarantee as the pinned unbounded
route: stop admission, refuse later connections explicitly, await the accepted sibling's terminal and
`Async.finally` cleanup, settle each accepted item once, and return the typed error with the closed report.

**Reachability / Base observation.** `new surface` at `24d9501d`; shared base observation above. No red.

## Limits

- No scenario uses a live clock, wall-clock assertion, external network, language model or external
  filesystem. The group routes listen on the same-process `Runtime.loopback 0` ephemeral `127.0.0.1` port and
  the gates are `IO.Promise` values and non-blocking `Task.Join.value?` reads; no latency is measured.
- The group routes close with `Policy.settle` only. No `cancelAfter`/`abort` group policy is added or
  asserted here; `cancelRequested=0` and `cancelFailures=0` record that the settle close requested no
  cancellation and had no cancel failures.
- A refused connection's timing-dependent disposition is either `connectRefused` (the accept/listener was
  already closed when the client connected) or `closedZero` (the listener accepted and closed the connection
  with zero bytes). Both are explicit zero-byte refusals with no body; the shell accepts that allowed set and
  separately requires zero bytes and no handler entry. Refusals are observed and counted at the public wire
  boundary; the route report deliberately carries no scheduler-dependent refusal count.
- The fixture runs under an external watchdog (`DRAIN_CONTRACT_WATCHDOG`, default 1800 s) that only bounds a
  hang and turns it into a setup failure; it is not a check result.
- The base observation was taken on the isolated archive extract of `24d9501d`; the contract is pinned green
  on the final worktree bytes. No reconstructed cut is used.
- The shell fixture `tests/drain-contract.sh` is pure bash with no Lean heredoc and carries none of the
  census marker patterns; its measured marker counts are `0/0/0/0`.
