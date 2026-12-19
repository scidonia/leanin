# The public pinned caller-owned serve entry contract

A downstream Lean server engine supplies a `PinnedConn → Pinned Unit` body and wants a caller-owned accept loop
on its own carrier loop, with per-connection bodies launched on the accepting worker's owner lane and returned in
a typed failure channel rather than as an `IO.Error` string. This page pins that entry at the public boundary:
`LeanIn.Runtime.servePinned` accepts on a caller-owned `Io.CarrierLoop` with the same `count?`, `announce`,
at-most-once listener close and post-bind rollback shape as `Runtime.serveShared`; each accepted connection's
`PinnedConn → Pinned Unit` body is installed with the accepting worker's pinned delivery route and launched on
that worker's owner lane without blocking the accept loop on the body handle; the typed pre-start refusals are
`PinnedServeRefusal.nonOwner`, `.unregisteredThread` and `.stoppedLane`; the serving failure channel is
`PinnedServeFailure.refused` and `.failed`; stop during serve drains every admitted body's actual terminal and
refuses later accepted connections with `.stoppedLane`; a post-bind executor stop that refuses the serving root
closes the already-bound listener once and returns `.error (.refused .stoppedLane)`; a failing body stops
accepting, drains and reports its first failure while closing the listener once; and a startup `announce` failure
propagates unchanged with the listener rolled back once.

The public entry is:

```lean
inductive Runtime.PinnedServeRefusal where
  | nonOwner
  | unregisteredThread
  | stoppedLane
deriving Inhabited, BEq, Repr

inductive Runtime.PinnedServeFailure where
  | refused (refusal : PinnedServeRefusal)
  | failed (cause : IO.Error)
deriving Inhabited

instance : Repr PinnedServeFailure where
  reprPrec value _ :=
    match value with
    | .refused refusal => Repr.reprPrec refusal 0
    | .failed cause => Repr.reprPrec (toString cause) 0

def Runtime.servePinned (lp : Io.CarrierLoop) (e : Executor cap) (hooks : Hooks)
    (addr : Std.Net.SocketAddress) (count? : Option Nat)
    (announce : Std.Net.SocketAddress → ListenerRoute → IO Unit)
    (body : PinnedConn → Pinned Unit) : IO (Except PinnedServeFailure Unit)
```

This is distinct from the existing fixed-`n` path-listener wrapper `LeanIn.Net.Unix.servePinned` (which hands
to `Runtime.servePinnedJoin`) and from `Runtime.Conn.servePinned` (the one-connection opt-in that awaits its body
handle). It changes no existing public entry: `serveShared`, `serveSingleOwner`, `servePinnedJoin`,
`Conn.servePinned`, `serveGroupCarriers*`, `Unix.servePinned`, `Spawn.spawnCallerLane*` and `PinnedConn`
operations retain their signatures, refusal voices and stop semantics.

The actor in PS1–PS5 is a compiled LeanIn application caller on a caller-owned carrier loop
(`Runtime.withCarrierLoop`) or a helper thread owning a loop, plus a deterministic same-host loopback client and,
where a stop is involved, a caller-owned steward thread; PS6 and PS7 use in-process scripted `announce`
callbacks with no client. The boundary is the public `Runtime.servePinned` call with its public
refusal/failure vocabularies, the public `Listener` operations used for the bind/close/rebind checks, public
executor/carrier operations (`Sched.Executor.newMetered`, `Sched.Executor.stop`,
`Sched.Executor.isStopping`, `Sched.Executor.pushPinnedOwnerRaw`, `Runtime.startCarriersFrom`, `Carriers.tids`,
`Carriers.anyFinished`, `Carriers.stop`/`join`, `Runtime.spawnShared`), public `PinnedConn` operations
(`recv`, `send`, `awaitLeaf`), public `Pinned.awaitShared` over `Runtime.Shared.ofEAsync` over
`LeanIn.Task.EAsync.ofAsync`, public `CarrierLoop.newUnbound`/`bindOwner`/`shutdownAndFree`, public
`Runtime.Io.driveOnce`, `Task.Item.ofAction`, and public `Runtime.Hooks.new`/`Runtime.pending`. No scenario reads a private
field, private queue, accept loop, registry or listener field, no scenario reads a live clock or asserts elapsed
time, and no scenario reaches an external network service or a language model.

## Reachability / Base observation — `new surface`

Every scenario PS1–PS7 is `new surface` at base `cd70e64cd1cefaa249db6057ad7c8ff6cedd6867`. The intended external
boundary — the public `LeanIn.Runtime.servePinned` route with `PinnedServeRefusal` and `PinnedServeFailure` — is
genuinely absent at that base under any name, so no pre-fix assertion red exists and no cut, reconstructed
baseline or waiver is staged. The contract is accepted only when pinned green on the final bytes. The base
observation carries two separately named roles on the same detector plus the equivalent-exposure check.

### Absence evidence (compile probe, role 1)

In a fresh isolated archive of the base revision:

```sh
base="$(mktemp -d /tmp/p259-base-XXXXXX)"
git archive cd70e64cd1cefaa249db6057ad7c8ff6cedd6867 | tar -x -C "$base"
cd "$base"
mkdir -p .lake/packages
nix develop -c lake build controls
```

Probe file `ProbeAbsent.lean` in the isolated base copy:

```lean
import LeanIn.Runtime.Net
import LeanIn.Runtime.Basic

#check LeanIn.Runtime.servePinned
#check LeanIn.Runtime.PinnedServeRefusal
#check LeanIn.Runtime.PinnedServeRefusal.nonOwner
#check LeanIn.Runtime.PinnedServeRefusal.unregisteredThread
#check LeanIn.Runtime.PinnedServeRefusal.stoppedLane
#check LeanIn.Runtime.PinnedServeFailure
#check LeanIn.Runtime.PinnedServeFailure.refused
#check LeanIn.Runtime.PinnedServeFailure.failed
```

The base interpreter loader was built as the fixture builds it:

```sh
cc -shared -fPIC -o "$base/loader.so" \
  .lake/build/ir/LeanIn/Runtime/AtomicUInt64.c.o.export .lake/build/lib/libnetuv.a -luv
nix develop -c lake env lean --load-dynlib="$base/loader.so" "$base/ProbeAbsent.lean"
```

The base archive extraction exited `0`; `nix develop -c lake build controls` in the isolated copy exited `0`
ending `Build completed successfully (146 jobs).`; the loader compile exited `0`.

The route probe exited `1` with these exact diagnostics:

```text
/tmp/p259-base-90JMnf/ProbeAbsent.lean:4:7: error(lean.unknownIdentifier): Unknown identifier `LeanIn.Runtime.servePinned`
/tmp/p259-base-90JMnf/ProbeAbsent.lean:5:7: error(lean.unknownIdentifier): Unknown identifier `LeanIn.Runtime.PinnedServeRefusal`
/tmp/p259-base-90JMnf/ProbeAbsent.lean:6:7: error(lean.unknownIdentifier): Unknown identifier `LeanIn.Runtime.PinnedServeRefusal.nonOwner`
/tmp/p259-base-90JMnf/ProbeAbsent.lean:7:7: error(lean.unknownIdentifier): Unknown identifier `LeanIn.Runtime.PinnedServeRefusal.unregisteredThread`
/tmp/p259-base-90JMnf/ProbeAbsent.lean:8:7: error(lean.unknownIdentifier): Unknown identifier `LeanIn.Runtime.PinnedServeRefusal.stoppedLane`
/tmp/p259-base-90JMnf/ProbeAbsent.lean:9:7: error(lean.unknownIdentifier): Unknown identifier `LeanIn.Runtime.PinnedServeFailure`
/tmp/p259-base-90JMnf/ProbeAbsent.lean:10:7: error(lean.unknownIdentifier): Unknown identifier `LeanIn.Runtime.PinnedServeFailure.refused`
/tmp/p259-base-90JMnf/ProbeAbsent.lean:11:7: error(lean.unknownIdentifier): Unknown identifier `LeanIn.Runtime.PinnedServeFailure.failed`
```

All eight identifiers — the route entry, both inductive types and every constructor — are unknown at base, and no
record is emitted by the probe. This is absence evidence, not a detector-validity control.

### Detector-validity control (same compile/link/run detector, separately named, role 2)

On the same isolated base archive and the same compile/link/run detector, the existing public `serveShared`
route compiles, links and runs green through the fixture's own `PROBE` selector:

```sh
# From the repository root, with $base set to the isolated archive path:
cp tests/pinned-caller-owned-serve-contract.sh "$base/tests/pinned-caller-owned-serve-contract.sh"
cd "$base"
nix develop -c bash tests/pinned-caller-owned-serve-contract.sh PROBE
```

The fixture exited `0` with these records (the two toolchain banner lines from `lake env lean` precede them):

```text
psprobe|role=absence-evidence|classification=new-surface|probeExit=1|names=LeanIn.Runtime.servePinned,LeanIn.Runtime.PinnedServeRefusal,LeanIn.Runtime.PinnedServeRefusal.nonOwner,LeanIn.Runtime.PinnedServeRefusal.unregisteredThread,LeanIn.Runtime.PinnedServeRefusal.stoppedLane,LeanIn.Runtime.PinnedServeFailure,LeanIn.Runtime.PinnedServeFailure.refused,LeanIn.Runtime.PinnedServeFailure.failed
psprobe|absence-diagnostic|/tmp/nix-shell.Xl8wLP/tmp.Fq7MBEo4Ac/ProbeAbsent.lean:4:7: error(lean.unknownIdentifier): Unknown identifier `LeanIn.Runtime.servePinned`
psprobe|absence-diagnostic|/tmp/nix-shell.Xl8wLP/tmp.Fq7MBEo4Ac/ProbeAbsent.lean:5:7: error(lean.unknownIdentifier): Unknown identifier `LeanIn.Runtime.PinnedServeRefusal`
psprobe|absence-diagnostic|/tmp/nix-shell.Xl8wLP/tmp.Fq7MBEo4Ac/ProbeAbsent.lean:6:7: error(lean.unknownIdentifier): Unknown identifier `LeanIn.Runtime.PinnedServeRefusal.nonOwner`
psprobe|absence-diagnostic|/tmp/nix-shell.Xl8wLP/tmp.Fq7MBEo4Ac/ProbeAbsent.lean:7:7: error(lean.unknownIdentifier): Unknown identifier `LeanIn.Runtime.PinnedServeRefusal.unregisteredThread`
psprobe|absence-diagnostic|/tmp/nix-shell.Xl8wLP/tmp.Fq7MBEo4Ac/ProbeAbsent.lean:8:7: error(lean.unknownIdentifier): Unknown identifier `LeanIn.Runtime.PinnedServeRefusal.stoppedLane`
psprobe|absence-diagnostic|/tmp/nix-shell.Xl8wLP/tmp.Fq7MBEo4Ac/ProbeAbsent.lean:9:7: error(lean.unknownIdentifier): Unknown identifier `LeanIn.Runtime.PinnedServeFailure`
psprobe|absence-diagnostic|/tmp/nix-shell.Xl8wLP/tmp.Fq7MBEo4Ac/ProbeAbsent.lean:10:7: error(lean.unknownIdentifier): Unknown identifier `LeanIn.Runtime.PinnedServeFailure.refused`
psprobe|absence-diagnostic|/tmp/nix-shell.Xl8wLP/tmp.Fq7MBEo4Ac/ProbeAbsent.lean:11:7: error(lean.unknownIdentifier): Unknown identifier `LeanIn.Runtime.PinnedServeFailure.failed`
psprobe|role=search-absence|PinnedServeRefusal=0|PinnedServeFailure=0|RuntimeServePinned=0
psprobe|role=search-control|serveShared=9|ConnServePinned=1|servePinnedJoin=4|serveSingleOwner=3|serveGroupCarriers=1|spawnCallerLane=1
psprobe|role=detector-validity-control|compile=ok|link=ok|run=ok|result=ok|announced=34485|done=1
```

The same compile/link/run detector accepts a valid existing public serving boundary and emits its own control
record; this control is not evidence for the absence role.

### Equivalent-exposure check (same source-search detector)

Over the same isolated base tree, the new public names and constructors have zero occurrences, and the base's
accepted-side serving entries are present with their distinct shapes. Literal searches over the isolated base
tree:

```sh
grep -rnE 'Runtime\.servePinned([^A-Za-z0-9_]|$)' LeanIn/   # count 0, no lines
grep -rnF 'PinnedServeRefusal' LeanIn/                     # count 0, no lines
grep -rnF 'PinnedServeFailure' LeanIn/                     # count 0, no lines
```

The same search detector over the same isolated base tree finds the existing entries and their distinct shapes
with nonzero hits (the detector-validity control for the search):

```text
LeanIn/Runtime/Net.lean:4442:def Conn.servePinned (e : Executor cap) (c : Conn) (body : PinnedConn → Pinned Unit) :
    Task.EAsync IO.Error Unit := do
  let handle ← servePinnedAccepted e c body
  let _ ← Task.Async.await handle
  pure ()

LeanIn/Runtime/Net.lean:4526:def servePinnedJoin (e : Executor cap) (hooks : Hooks) (l : Listener) (n : Nat)
    (body : PinnedConn → Pinned Unit) : Task.EAsync IO.Error Unit := do
  let handle ← monadLift (Spawn.spawnCallerLaneOn e none (servePinnedJoinProgram e hooks l n body))
  let _ ← Task.Async.await handle
  pure ()

LeanIn/Runtime/Net.lean:5535:def serveGroupCarriers (e : Executor cap) (_hooks : Hooks) (p : Nat) (addr : Std.Net.SocketAddress)
    (count? : Option Nat) (forceHandoff : Bool)
    (announce : Std.Net.SocketAddress → ListenerRoute → IO Unit)
    (body : PinnedConn → Pinned Unit) : IO (Carriers cap × Except IO.Error Unit) := do
  let (carriers, outcome, _) ←
    serveGroupWith e p addr count? forceHandoff announce (groupLaunchedPinned e body)
  return (carriers, outcome)

LeanIn/Runtime/Net.lean:6183:def serveShared (lp : Io.CarrierLoop) (e : Executor cap) (hooks : Hooks)
    (addr : Std.Net.SocketAddress) (count? : Option Nat)
    (announce : Std.Net.SocketAddress → ListenerRoute → IO Unit)
    (body : Conn → Shared (Except IO.Error Unit)) : IO (Except IO.Error Unit) := do

LeanIn/Runtime/Net.lean:6253:def serveSingleOwner (lp : Io.CarrierLoop) (e : Executor cap) (hooks : Hooks)
    (addr : Std.Net.SocketAddress) (count? : Option Nat)
    (announce : Std.Net.SocketAddress → ListenerRoute → IO Unit)
    (body : Conn → LeanIn.Async.CompletionOf IO.Error Unit → IO Unit) :
    IO (Except IO.Error Unit) := do

LeanIn/Runtime/Basic.lean:231:def spawnCallerLaneOn (e : Executor cap) (session : Option Nat) (a : Task.Async α) :
    IO (Task.Task α) := do
LeanIn/Runtime/Basic.lean:249:def spawnCallerLane (e : Executor cap) (a : Task.Async α) : IO (Task.Task α) :=
  spawnCallerLaneOn e none a
```

None of the existing entries has the new shape: `serveShared` takes `Conn → Shared (Except IO.Error Unit)`;
`Conn.servePinned` awaits its body handle and refuses an already-served connection; `servePinnedJoin` is a
fixed-`n` `Listener` batch with no `count?`/`announce`; `serveSingleOwner` yields non-pinned
`Conn` + `CompletionOf`; `Spawn.spawnCallerLane` launches shared bodies; `serveGroupCarriers` starts its own
carriers/loops; and `LeanIn.Net.Unix.servePinned` is the fixed-`n` path-listener wrapper over
`Runtime.servePinnedJoin`. No existing public composition exposes a caller-owned `count?`/`announce` accept loop
that launches per-accepted `PinnedConn → Pinned Unit` bodies non-blockingly with typed lane/loop refusals and a
typed failure channel.

### Fixture `PROBE` selector

`nix develop -c bash tests/pinned-caller-owned-serve-contract.sh PROBE` runs the absence probe with the same
compile detector, the same-run existing-`serveShared` compile/link/run detector-validity control, and the source
search counts. On a tree without the new entry it prints `psprobe|role=absence-evidence|classification=new-surface|...`
plus the exact `absence-diagnostic` lines and a green detector-validity control record, and exits `0` as a base
diagnostic (not a scenario pass and not a red). It exits `2` only when the probe failed for a reason other than
the unknown new names, the detector-validity control failed, or a setup step failed.

## The fixture

`tests/pinned-caller-owned-serve-contract.sh` takes the scenario selector `PS1`, `PS2`, `PS3`, `PS4`, `PS5`,
`PS6`, `PS7` or `PROBE`. For a PS scenario it builds the `controls` executable, copies its link response after removing
the executable's own root object, appends the runtime, task, executor and socket shim objects, compiles one
temporary public-API Lean caller against the tree under test with the interpreter loader (`lake env lean
--load-dynlib=<loader> --stdin -c`), and links it with `lake env leanc` and the response file. The temporary
caller prints one strict `ps<n>|...` record (or `ps1`–`ps7`), and `PROBE` prints `psprobe|...` records.

Synchronization is caller-owned one-shot `Std.Mutex`/`Std.Condvar` events, a `Task.Join`/`Pinned.awaitShared`
gate, and, for a stop or a body-failure handshake, caller-owned flag files written by the caller or its `announce`
callback and read by the deterministic loopback client. No scenario reads a live clock or measures elapsed time.
An external watchdog wraps each build and invocation; an expiry bounds the wait and is reported as a setup error,
never as a scenario outcome. Every scenario that waits on a loopback peer uses one deterministic same-host
loopback client script with fixed byte requests and strict printed records; no assertion involves a timeout as
an outcome.

Exit statuses: `0` when the selected scenario's record holds and its controls held (or `PROBE` reported a
consistent classification and its detector-validity control held); `1` when the scenario's own Then does not
hold; `2` on a setup error — build, compile, link, run, watchdog, connection, missing/repeated/malformed/reordered
record or field, a fixture control that could not be staged, or a client handshake that never arrived. A
malformed record or field is a setup error, never an assertion result.

## Records

Every scenario prints one strict `ps<n>|...` record with the fields named below in the listed order. Numeric
fields are decimal, hex fields are lower-case hexadecimal, and an unrun or unavailable observation is emitted as
a sentinel (`none`, `-`, `0`, `empty`) so a wrong arm fails at the scenario's own assertion rather than as a
setup error. The shell rejects any missing, repeated, empty, extra or reordered field, and binds both operands of
every relation across the caller and client records.

```
ps1|loopOwnerTid=<tid>|callerTid=<tid>|announceCalls=<n>|announceAddress=127.0.0.1:<port>|serveOutcome=<ok|refused|failed|io-error>|serveRefusal=<nonOwner|unregisteredThread|stoppedLane|->|serveFailureKind=<userError|other|->|serveFailureText=<text|->|body1Runs=<n>|body1EntryTid=<tid|none>|body1Parked=<0|1>|body1ParkResult=<value|error|abort|none>|body1AfterRecvTid=<tid|none>|body1AfterSendTid=<tid|none>|body1RequestHex=<hex|empty|none>|body1RequestLen=<n>|body1SentHex=<hex|empty|none>|body1SentLen=<n>|body2Runs=<n>|body2EntryTid=<tid|none>|body2Entered=<0|1>|body2AfterRecvTid=<tid|none>|body2AfterSendTid=<tid|none>|body2RequestHex=<hex|empty|none>|body2RequestLen=<n>|body2SentHex=<hex|empty|none>|body2SentLen=<n>|overlap=<0|1>|postReturn=<ok|error:text>|rebindOutcome=<ok|error:text>|rebindAddress=<127.0.0.1:port|none>|error=<none|text>

ps2|loopOwnerTid=<tid>|callerTid=<tid>|helperTid=<tid>|helperLpOwnerTid=<tid>|probeAddress=<127.0.0.1:port>|probeOccupied=<0|1>|nonOwnerOutcome=<...>|nonOwnerRefusal=<...>|nonOwnerAnnounceCalls=<n>|nonOwnerBodyRuns=<n>|unboundOwnerBefore=<none|tid>|unboundOutcome=<...>|unboundRefusal=<...>|unboundAnnounceCalls=<n>|unboundBodyRuns=<n>|unboundBind=<ok|error:text>|unboundOwnerAfterBind=<tid|none>|unboundShutdown=<ok|error:text>|rawOwnerTid=<tid>|rawOwnsCarrierLoop=<0|1>|rawShutdown=<ok|error:text>|unregisteredOutcome=<...>|unregisteredRefusal=<...>|unregisteredAnnounceCalls=<n>|unregisteredBodyRuns=<n>|stoppedFlag=<0|1>|stoppedOutcome=<...>|stoppedRefusal=<...>|stoppedAnnounceCalls=<n>|stoppedBodyRuns=<n>|controlOutcome=<...>|controlRefusal=<...>|controlAnnounceCalls=<n>|controlAnnounceAddress=<127.0.0.1:port>|controlBodyRuns=<n>|controlBodyTid=<tid|none>|controlRequestHex=<hex|none>|controlRequestLen=<n>|controlSentHex=<hex|none>|controlSentLen=<n>|error=<none|text>

ps3|loopOwnerTid=<tid>|callerTid=<tid>|carrier1Tid=<tid>|carrierControlTid=<tid>|carrierFinishedBefore=<0|1>|carrierFinishedAfter=<0|1>|carrierJoin=<ok|error:text>|announceCalls=<n>|announceAddress=<127.0.0.1:port>|serveOutcome=<...>|serveRefusal=<...>|serveFailureKind=<...>|serveFailureText=<...>|bodyRuns=<n>|bodyEntryTid=<tid|none>|bodyAfterRecvTid=<tid|none>|bodyAfterSendTid=<tid|none>|bodyRequestHex=<hex|none>|bodyRequestLen=<n>|bodySentHex=<hex|none>|bodySentLen=<n>|postReturn=<...>|rebindOutcome=<...>|rebindAddress=<...>|error=<none|text>

ps4|loopOwnerTid=<tid>|callerTid=<tid>|announceCalls=<n>|announceAddress=<127.0.0.1:port>|serveOutcome=<...>|serveRefusal=<...>|serveFailureKind=<...>|serveFailureText=<...>|bodyRuns=<n>|bodyEntryTid=<tid|none>|firstAwaitResult=<error|value|none>|stoppingAtBodyReturn=<0|1|none>|bodyPendingWhileStopped=<0|1>|serveReturnedBeforeBodyRelease=<0|1|none>|bodyDoneAtServeReturn=<0|1>|stoppingAfter=<0|1>|pendingAfter=<n>|error=<none|text>

ps5|loopOwnerTid=<tid>|callerTid=<tid>|announceCalls=<n>|announceAddress=<127.0.0.1:port>|serveOutcome=<...>|serveRefusal=<...>|serveFailureKind=<...>|serveFailureText=<...>|bodyRuns=<n>|bodyEntryTid=<tid|none>|bodyRequestHex=<hex|none>|bodyRequestLen=<n>|postReturn=<...>|rebindOutcome=<...>|rebindAddress=<...>|rawAnnounceCalls=<n>|rawAnnounceAddress=<127.0.0.1:port|none>|rawServeOutcome=<...>|rawServeRefusal=<...>|rawServeFailureKind=<...>|rawServeFailureText=<...>|rawBodyRuns=<n>|rawBodyEntryTid=<tid|none>|error=<none|text>

ps6|loopOwnerTid=<tid>|callerTid=<tid>|controlServeOutcome=<...>|controlServeRefusal=<...>|controlServeFailureKind=<...>|controlServeFailureText=<...>|controlAnnounceCalls=<n>|controlAnnounceAddress=<127.0.0.1:port|none>|controlBodyRuns=<n>|controlPostReturn=<...>|controlRebindOutcome=<...>|controlRebindAddress=<...>|announceErrorKind=<userError|other|none>|announceErrorText=<text|none>|refusalAnnounceAddress=<127.0.0.1:port|none>|refusalRebindOutcome=<...>|refusalRebindAddress=<...>|postReturn=<...>|error=<none|text>

ps7|loopOwnerTid=<tid>|callerTid=<tid>|announceCalls=<n>|announceAddress=<127.0.0.1:port>|announceReturned=<0|1|none>|serveOutcome=<...>|serveRefusal=<...>|serveFailureKind=<...>|serveFailureText=<...>|bodyRuns=<n>|rebindOutcome=<...>|rebindAddress=<...>|stoppingAfter=<0|1>|pendingAfter=<n>|error=<none|text>

psc|mode=ps1|c1State=<closed|timeout>|c1SentHex=<hex>|c1SentLen=<n>|c1ReplyHex=<hex>|c1ReplyLen=<n>|c2State=<closed|timeout>|c2SentHex=<hex>|c2SentLen=<n>|c2ReplyHex=<hex>|c2ReplyLen=<n>
psc|mode=ps2|state=<closed|timeout>|sentHex=<hex>|sentLen=<n>|replyHex=<hex>|replyLen=<n>
psc|mode=ps3|state=<closed|timeout>|sentHex=<hex>|sentLen=<n>|replyHex=<hex>|replyLen=<n>
psc|mode=ps4|first=<closed|timeout|skipped>|second=<closed|refused|timeout|error|skipped>|third=<refused|open|error|skipped>|stopSeen=<0|1>|secondDone=<0|1>|servedSeen=<0|1>
psc|mode=ps5a|first=<closed|timeout>|sentHex=<hex>|sentLen=<n>|marker=<0|1>|second=<closed|refused|timeout|error|skipped>
psc|mode=ps5raw|state=<closed|timeout>|replyLen=<n>|eof=<0|1>
```

`serveOutcome` is `ok` for `.ok ()`, `refused` for `.error (.refused r)`, `failed` for `.error (.failed cause)`,
and `io-error` for an outer `IO.Error` exception escaping the call. `serveRefusal` is the constructor name
`nonOwner`, `unregisteredThread` or `stoppedLane` on a refusal and `-` otherwise; `serveFailureKind` is
`userError` or `other` for the `IO.Error` constructor and `-` otherwise. The client records print the bytes the
peer itself sent and received, so byte relations are bound across the handler's and the peer's own records rather
than to a value either side retyped. `loopOwnerTid` is read from public `Io.CarrierLoop.ownerTid?`; a body's
thread ids are read with `IO.getTID` on the connection owner through public `PinnedConn.awaitLeaf`; a carrier's
thread id is read from public `Carriers.tids` after the carrier is joined.

`PROBE` prints:

```
psprobe|role=absence-evidence|classification=<new-surface|present>|probeExit=<0|1>|names=...
psprobe|absence-diagnostic|<exact lean error line>...
psprobe|role=search-absence|PinnedServeRefusal=<n>|PinnedServeFailure=<n>|RuntimeServePinned=<n>
psprobe|role=search-control|serveShared=<n>|ConnServePinned=<n>|servePinnedJoin=<n>|serveSingleOwner=<n>|serveGroupCarriers=<n>|spawnCallerLane=<n>
psprobe|role=detector-validity-control|compile=ok|link=ok|run=ok|result=ok|announced=<port>|done=1
```

## PS1 — bounded caller-owned accept, non-blocking pinned bodies and loop lifetime

**Actor.** A compiled LeanIn application caller inside `Runtime.withCarrierLoop` on a fresh single-worker
metered executor, a dedicated steward thread, and one deterministic same-host loopback client opening two
connections.

**Boundary.** Public `Runtime.servePinned` with `count? = some 2`, an `announce` callback, and a
`PinnedConn → Pinned Unit` body using public `PinnedConn.recv`/`send` and `PinnedConn.awaitLeaf`; a same-run
`Runtime.runOn` no-op and `Listener.bind`/`sockName`/`close` for the post-return listener lifetime.

**Given.** `loopOwnerTid` is read from `lp.ownerTid?` and `callerTid` from `IO.getTID`, and they must be the same
thread. The announce callback records the bound `127.0.0.1:<port>` and writes the `ps|ready=` line. The client
connects twice and sends two fixed requests, `ps1-one-request\n` and `ps1-two-request\n`.

**When.** The route accepts both connections. The first body records its entry thread and body-run count, then
parks on a public `PinnedConn.awaitLeaf` registration that stores the resume callback and signals the steward.
The second accepted connection launches its body while the first is still parked; that second body records its
entry, signals the steward, reads its request, sends it back and completes. The steward waits for both the first
body's parked signal and the second body's entered signal, records the overlap, and invokes the stored resume
callback from its own thread, releasing the first body to read and echo its request. The serving call drains
both bodies, returns, and the caller then issues one no-op `Runtime.runOn` and rebinds the announced address.

**Then.** The driver record carries `serveOutcome = ok`, `serveRefusal = -`, `serveFailureKind = -`,
`announceCalls = 1`, and both `body1Runs` and `body2Runs` equal to `1`. `body1Parked = 1`, `body1ParkResult =
value`, `body2Entered = 1`, and `overlap = 1` bind the non-blocking proof: the second body entered while the
first body was parked. For both bodies, `bodyEntryTid = bodyAfterRecvTid = bodyAfterSendTid = loopOwnerTid`, and
`loopOwnerTid = callerTid`. Each body's received length and hex bytes equal the corresponding client's sent
length and hex bytes, each body's sent length and hex bytes equal the peer's reply length and hex bytes, and each
body's sent bytes equal its own received bytes (exact echo); the two client connections end closed. The parsed
`announceAddress` equals the parsed `ps|ready=` address, `postReturn = ok`, `rebindOutcome = ok`, the parsed
`rebindAddress` equals the parsed `announceAddress`, and `error = none`.

**Why.** A caller-owned server must be able to accept a bounded number of connections on its own loop and hand
each accepted connection to a pinned owner-lane body without blocking acceptance on a still-parked body, while
keeping every body continuation on the loop owner and leaving the loop and listener address reusable after return.

## PS2 — typed lane/loop refusals with accepted controls

**Actor.** A compiled LeanIn caller with a dedicated helper thread that owns a carrier loop and holds an open
live probe listener on `Runtime.loopback 0`, the main thread creating an unregistered `Io.CarrierLoop.new` and a
`CarrierLoop.newUnbound` loop (`ownerTid? = none`), a fresh executor stopped on the same thread's registered loop
for the stopped-lane refusal, and a live executor with one loopback client for the accepted control.

**Boundary.** The public pre-start refusal channel `.error (.refused r)` of `Runtime.servePinned` for
`PinnedServeRefusal.nonOwner` (both another thread's loop and an unbound loop), `.unregisteredThread` and
`.stoppedLane`, each called with the probe listener's exact occupied address and with an `announce` callback that
counts calls and a body that counts runs; and the same public call on a live registered loop as the accepted
control.

**Given.** The helper thread enters `Runtime.withCarrierLoop`, binds a probe listener on `Runtime.loopback 0`,
publishes its loop, its own thread id and the probe listener's exact `Listener.sockName`, and waits for a done
gate while the listener stays open. The main thread reads its own `callerTid`, the helper thread id, the helper
loop's `ownerTid?`, and the occupied probe address. It creates a raw `Io.CarrierLoop.new` (owner = calling
thread, no registered carrier loop) and reads `Io.ownsCarrierLoop`, and it creates a `CarrierLoop.newUnbound`
loop and reads `ownerTid?` (`none`). Inside its own `Runtime.withCarrierLoop`, it attempts `Listener.bind` on the
probe address (a same-run control that the address is occupied), creates and stops a fresh one-worker executor,
and reads `isStopping`. The accepted control uses a fresh live one-worker executor and a live loop with the same
body/announce shape on ephemeral port `0` and one client request `ps2-control-request\n`.

**When.** The main thread calls `Runtime.servePinned` with the helper's loop (non-owner), then with the unbound
loop (non-owner, `ownerTid? = none`), then with the raw loop (owner but unregistered), then inside its own loop
with the stopped executor (stopped lane), each with `count? = some 0` and the occupied probe address so an
erroneous bind would throw address-in-use rather than return `.refused`. After the unbound-loop refusal the main
thread calls `bindOwner` and `shutdownAndFree`. Each refusal's announce callback counts calls and its body counts
runs. Then the same public call serves one connection on the live loop and live executor, where the body records
its entry thread and echoes the request through `PinnedConn.recv`/`send`.

**Then.** The probe address parses and `probeOccupied = 1` (the live control's direct `Listener.bind` on the same
loop refused the occupied address). The four refusal calls each return `Outcome = refused` with `Refusal` equal
to `nonOwner` (helper loop), `nonOwner` (unbound loop), `unregisteredThread` (raw loop) and `stoppedLane`
(stopped executor), with `AnnounceCalls = 0` and `BodyRuns = 0` for each; no listener is bound and no body
launched. The staged preconditions hold: `helperTid ≠ callerTid`, `helperLpOwnerTid = helperTid`,
`unboundOwnerBefore = none`, `unboundBind = ok`, `unboundOwnerAfterBind = callerTid`, `unboundShutdown = ok`,
`rawOwnerTid = callerTid`, `rawOwnsCarrierLoop = 0`, `rawShutdown = ok`, and `stoppedFlag = 1`. The accepted
control returns `controlOutcome = ok`, `controlRefusal = -`, `controlAnnounceCalls = 1`, `controlBodyRuns = 1`,
and `controlBodyTid = loopOwnerTid = callerTid`; the control's received bytes equal the client's sent bytes, its
sent bytes equal the client's received bytes and its own received bytes, the client connection ends closed, and
`error = none`.

**Why.** A caller passing a loop it does not own (owned by another thread or unbound), a raw loop its thread owns
without a registered carrier loop, or an executor whose lane stopped must receive a typed pre-start refusal with
no listener or body side effect; using the occupied probe address makes any erroneous bind visible as an
address-in-use failure rather than a typed refusal, and the same shape on a live registered loop and executor
succeeds and serves the peer — the control shares the detector with the refusals.

## PS3 — active carrier at worker 1 does not take the accept loop or the pinned body

**Actor.** A compiled LeanIn caller inside `Runtime.withCarrierLoop` on a fresh two-worker metered executor with
exactly one carrier started at worker index `1` through `Runtime.startCarriersFrom e 1 1`, a shared live control
task, and one deterministic loopback client.

**Boundary.** Public `Runtime.servePinned` with `count? = some 1`, public `Runtime.spawnShared` for the
worker-1 live control, public `Carriers.tids`/`anyFinished`/`stop`/`join`, public `Runtime.runOn` after return,
and the listener bind/rebind check.

**Given.** `loopOwnerTid` and `callerTid` are the calling thread (worker 0's owner); worker 1's carrier is
started at index `1`. A public `Runtime.spawnShared` task records its thread id and signals an event; the caller
waits for it. The client sends `ps3-request\n`.

**When.** The body records its entry thread, reads the request, records the thread after the read, sends the
request back, records the thread after the send, and returns. The serve call returns, the caller runs a post-return
no-op `Runtime.runOn`, checks `cars.anyFinished`, rebinds the announced address, and stops and joins the carrier.

**Then.** `carrierControlTid = carrier1Tid` (the live shared control ran on worker 1), `carrier1Tid ≠
loopOwnerTid`, `carrierFinishedBefore = 0`, `carrierFinishedAfter = 0`, and `carrierJoin = ok`.
`announceCalls = 1`, `serveOutcome = ok`, `bodyRuns = 1`, `bodyEntryTid = bodyAfterRecvTid = bodyAfterSendTid =
loopOwnerTid`, and `bodyEntryTid ≠ carrier1Tid`: the accept loop and every body continuation ran on the caller's
worker-0 owner thread, not on the active worker-1 carrier. The body's received bytes equal the client's sent bytes,
its sent bytes equal the client's received bytes and its own received bytes, the client connection ends closed,
`postReturn = ok`, `rebindOutcome = ok` with the parsed `rebindAddress` equal to the parsed `announceAddress`,
and `error = none`.

**Why.** An active carrier at another worker index must remain free for other work and must not take the
caller's accept loop or the accepted connection's pinned body; the worker-1 live control and clean stop/join
prove that carrier stayed live and joined cleanly.

## PS4 — stop-safe drain and closed-admission refusal of a later accepted connection

**Actor.** A compiled LeanIn caller inside `Runtime.withCarrierLoop` on a fresh single-worker executor, a
dedicated steward thread that stops the executor, and one deterministic loopback client with a fourth staged flag
(`secondDoneFlag`).

**Boundary.** Public `Runtime.servePinned` with `count? = some 2`, public `Sched.Executor.stop`/`isStopping`,
the public `PinnedConn.awaitLeaf` owner escape, the public owner-lane push
`Sched.Executor.pushPinnedOwnerRaw` over `Task.Item.ofAction`, the typed refusal `.stoppedLane`, and public
`Runtime.pending` after return (no `Runtime.runOn` after the stop).

**Given.** The client opens connection 1 and sends `ps4-request\n`. The body records its entry thread and body
run through owner IO, then parks on a first stop-aware public `PinnedConn.awaitLeaf` registration whose callback
signals `bodyEntered` and stores nothing. The steward waits for `bodyEntered`, calls `e.stop`, and writes the
stop flag. The client waits for the stop flag, opens connection 2 and sends `ps4-second\n`, reads it to close,
writes the `secondDoneFlag` file, and then waits for the served flag before reading connection 1 to close and
attempting a third connection.

**When.** The stop closes the first awaitLeaf registration and delivers the closed error on the owner lane; the
body catches it, records `firstAwaitResult = error`, reads `isStopping` (recording `stoppingAtBodyReturn`), and
calls a second public `PinnedConn.awaitLeaf`. On the stopped executor's admitted owner lane the second
`OwnerStop.register` is retained, so its register callback stores the resume callback, marks
`bodyPendingWhileStopped`, and returns without invoking it, leaving the body pending while the driver and lane
stay free. The accept loop accepts and closes connection 2 after admission closed with no second body launched.
The steward waits for `bodyPendingWhileStopped` and the client's `secondDoneFlag`, checks that the served flag is
absent (recording `serveReturnedBeforeBodyRelease`), and posts the stored resume callback onto worker `0`'s owner
lane through the public `Sched.Executor.pushPinnedOwnerRaw 0 (Task.Item.ofAction (resume (.value ())))` so its
owner-origin commit is accepted. The body then returns without any further owner-bound calls; its terminal is
refused by the stop-owned body-slot settlement and reaches the drain through the post-stop owner-poll path. The
call drains and returns `.error (.refused .stoppedLane)`, and the caller writes the served flag and records
`e.isStopping`, `Runtime.pending hooks`, and `bodyDoneAtServeReturn` (1 only when the refused stopped-lane result
returned after the drain with `bodyRuns = 1`).

**Then.** `serveOutcome = refused`, `serveRefusal = stoppedLane`, `serveFailureKind = -`, `announceCalls = 1`,
`bodyRuns = 1`, `firstAwaitResult = error`, `stoppingAtBodyReturn = 1`, `bodyPendingWhileStopped = 1`,
`serveReturnedBeforeBodyRelease = 0`, `bodyDoneAtServeReturn = 1`, `stoppingAfter = 1`, `pendingAfter = 0`,
`loopOwnerTid = callerTid`, and `error = none`. The client record has `stopSeen = 1`, `secondDone = 1`,
`servedSeen = 1`, `first = closed`, `second = closed` exactly (accepted and closed with no body), and
`third = refused` (the listener was closed after the drain).

**Why.** Stop-safe drain must wait for every admitted body's actual terminal through the stop and owner-poll
path rather than releasing on the stop mark; a genuinely suspending two-stage public park keeps the driver and
lane free while the body is pending, lets the closed-admission connection be accepted and closed with no body,
and proves the serve has not returned before the body is released.

## PS5 — failing pinned body stops accepting, drains and reports first failure; raw throw arm

**Actor.** A compiled LeanIn caller using two sequential `Runtime.withCarrierLoop` invocations — one fresh
caller-owned loop for the returned body failure and a second fresh loop for the raw body throw arm — with two
fresh one-worker executors, deterministic loopback clients, and a caller-owned failure marker file.

**Boundary.** Public `Runtime.servePinned` with `count? = none`, the `.error (.failed cause)` channel for a
returned body failure and a raw body throw via public `Runtime.Pinned.awaitShared` over a raw-throwing public
`Task.Async` step, the listener rebind check, and the second client connection attempt after body failure.

**Given.** The main arm's client sends `ps5-request\n`; the body reads it, records the received bytes and its
entry thread, writes the failure marker file, and returns `IO.userError "ps5-body-failure"`. The client reads
connection 1 to close, waits for the marker, then attempts connection 2. After the main arm's loop completes, the
raw-throw arm binds on a fresh caller-owned loop, announces a second address, and its client sends
`ps5-raw-request\n`, then reads to close.

**When.** The main arm's serve call returns the body failure, stops accepting, drains and closes the listener;
the caller runs a post-return no-op and rebinds the announced address. On the fresh second loop, the raw arm's
body records its entry thread through the owner escape and then runs the raw-throwing step through
`Pinned.awaitShared`; the serve call returns the failure on the typed channel.

**Then.** Main arm: `serveOutcome = failed`, `serveFailureKind = userError`, `serveFailureText =
ps5-body-failure`, `bodyRuns = 1`, `bodyEntryTid = loopOwnerTid = callerTid`, the announced address parses and
matches the `ps|ready=` line, `postReturn = ok`, `rebindOutcome = ok` with the parsed `rebindAddress` equal to
the parsed `announceAddress`, and the body's received bytes equal the client's sent bytes. Client arm:
`marker = 1`, `first = closed`, `second` in `{closed, refused}` (no second body was launched; `bodyRuns = 1`),
and the connection did not remain open. Raw arm: `rawAnnounceCalls = 1`, `rawServeOutcome = failed`,
`rawServeFailureKind = userError`, `rawServeFailureText = ps5-raw-throw`, `rawBodyRuns = 1`,
`rawBodyEntryTid = loopOwnerTid`, and the raw client reads to `closed` with `replyLen = 0` and `eof = 1`.
`error = none` on the caller record.

**Why.** A failing pinned body must stop accepting before closing its connection, drain every admitted body,
report the first failure typed without replacing or duplicating the slot terminal (including a raw body step
throw), close the listener once and allow the announced address to be rebound after the call.

## PS6 — startup `announce` failure propagates unchanged and rolls the listener back once

**Actor.** A compiled LeanIn caller inside `Runtime.withCarrierLoop` on a fresh single-worker executor, with
scripted in-process `announce` callbacks and no client.

**Boundary.** Public `Runtime.servePinned` startup exception path (`announce`), public `Listener.bind`/`sockName`/
`close`, and public `Runtime.runOn`.

**Given.** First, an accepted control call uses `count? = some 0` and an `announce` callback that records the
bound address; the body increments its run counter if it were launched. After return, the caller runs one no-op
`Runtime.runOn` and rebinds the control's announced address. Second, a call uses an `announce` callback that
records the announced address and raises `IO.userError "ps6-announce-refused"`.

**When.** The second call throws during announce; the caller catches the raised `IO.Error`, records its kind and
text, runs one no-op `Runtime.runOn`, attempts `Listener.bind` on the exact announced address, compares
`Listener.sockName` with the parsed announced address, closes the rebound listener, applies the queued close work
with one no-op, and finally runs one more operation on `lp`.

**Then.** The control call has `controlServeOutcome = ok`, `controlAnnounceCalls = 1`, `controlBodyRuns = 0`,
`controlPostReturn = ok`, `controlRebindOutcome = ok`, and the parsed `controlRebindAddress` equals the parsed
`controlAnnounceAddress`. The refusing call raises the original error unchanged: `announceErrorKind = userError`
and `announceErrorText = ps6-announce-refused` (no cleanup error replacing or appending to it). Its
`refusalAnnounceAddress` parses, `refusalRebindOutcome = ok`, the parsed `refusalRebindAddress` equals the
parsed `refusalAnnounceAddress` (single close rollback), `postReturn = ok`, `loopOwnerTid = callerTid`, and
`error = none`.

**Why.** A startup announce failure must propagate the original exception and retire the bound listener at most
once so the exact announced address is immediately rebindable on the same loop after one no-op operation.

## PS7 — post-bind root-admission refusal after `announce` stops the executor

**Actor.** A compiled LeanIn caller inside `Runtime.withCarrierLoop` on a fresh single-worker executor/loop, with
an in-process `announce` callback that stops the executor; no client is needed.

**Boundary.** Public `Runtime.servePinned` with `count? = some 0`, the startup `announce` callback, public
`Sched.Executor.stop`/`isStopping`, the public `Listener.bind`/`sockName`/`close` rebind check, public
`Runtime.Io.driveOnce` on the stopped loop, and public `Runtime.pending`.

**Given.** The caller owns a fresh registered carrier loop and a fresh live one-worker executor. Its `announce`
callback records the bound `127.0.0.1:<port>` address, calls `e.stop`, and records that it returned.

**When.** `Runtime.servePinned` binds the listener, computes its address and route, and calls `announce`; the
callback stops the executor and returns normally. Worker 0's root admission then refuses the serving program
root. The call closes the already-bound listener once with the queued close work applied and returns
`.error (.refused .stoppedLane)`. The caller then drives the public loop pump (`Runtime.Io.driveOnce true`) and
rebinds the exact announced address without calling `Runtime.runOn` on the stopped executor.

**Then.** `announceCalls = 1`, `announceReturned = 1`, and the parsed `announceAddress` is a loopback address
with a numeric port. `serveOutcome = refused`, `serveRefusal = stoppedLane`, `serveFailureKind = -`,
`serveFailureText = -` (no outer `IO.Error`), and `bodyRuns = 0`. `rebindOutcome = ok` with the parsed
`rebindAddress` equal to the parsed `announceAddress` (the bound listener was closed once), `stoppingAfter = 1`,
`pendingAfter = 0`, `loopOwnerTid = callerTid`, and `error = none`.

**Why.** An executor stopped after bind/announce but before the serving root is admitted must close the
already-bound listener once, launch no body, and return the typed post-bind refusal rather than leaking a
listener or throwing an outer IO error; the occupied address must be immediately rebindable through the public
loop pump.

## Commands

```sh
# Build once in a clean checkout (also performed by the fixture).
nix develop -c lake build controls

# Focused scenarios.
nix develop -c bash tests/pinned-caller-owned-serve-contract.sh PS1
nix develop -c bash tests/pinned-caller-owned-serve-contract.sh PS2
nix develop -c bash tests/pinned-caller-owned-serve-contract.sh PS3
nix develop -c bash tests/pinned-caller-owned-serve-contract.sh PS4
nix develop -c bash tests/pinned-caller-owned-serve-contract.sh PS5
nix develop -c bash tests/pinned-caller-owned-serve-contract.sh PS6
nix develop -c bash tests/pinned-caller-owned-serve-contract.sh PS7

# Base absence probe / detector-validity control.
nix develop -c bash tests/pinned-caller-owned-serve-contract.sh PROBE
```

## Limits

- PS1, PS2, PS3 and PS5 use real local loopback TCP peers on `127.0.0.1`; PS4 uses a loopback peer plus
  caller-owned flag files for the two-stage stop/serve/second-connection handshake; PS2 also holds a live probe
  listener on `127.0.0.1`; PS6 and PS7 use no socket. No scenario reaches a remote host, TLS, HTTP, another
  protocol layer, a language model or a live clock.
- The fixture compiles one temporary public-API Lean caller per invocation and links it against the tree's built
  objects and socket shim; it reads no private field, queue, registry, accept loop or listener field, and it
  changes no production behavior to make a record appear.
- A watchdog bounds each build and invocation, and each client wait is bounded; an expiry is reported as a setup
  error, never as a scenario pass or assertion red.
- PS4's body parks through two public `PinnedConn.awaitLeaf` calls: the first stop-aware registration is settled
  closed by `e.stop`, and the second post-close registration is retained on the admitted owner lane, stores a
  resume callback, and leaves the body pending while the driver/lane stay free. The steward releases it only
  after the second client connection has closed and the `secondDoneFlag` file exists, by posting the stored
  resume onto worker `0`'s owner lane through public `Sched.Executor.pushPinnedOwnerRaw`; the body performs no
  further owner-bound calls and its terminal exercises the post-stop owner-poll settlement.
  `bodyDoneAtServeReturn` is recorded from the refused stopped-lane result returned after the drain with
  `bodyRuns = 1`; it is not a separate completion callback. The scenario asserts the observable
  stop/drain/refusal outcome and does not claim which private wake delivered the completion or count private
  settlements. After a stop the executor's shared inject refuses new work, so PS4's post-return checks are the
  public `e.isStopping` state, `Runtime.pending hooks`, and the client's refused third connection rather than a
  `Runtime.runOn` operation.
- PS7 binds and announces before `announce` stops the executor; the caller drives the public loop pump
  (`Runtime.Io.driveOnce`) rather than `Runtime.runOn` for the post-return rebind check because the executor is
  stopped.
- PS5's raw-throw arm uses a public `Task.Async` step that throws through `Pinned.awaitShared` on its own fresh
  caller-owned loop, after the main arm's listener has stopped accepting; the contract asserts the observed
  `.failed` channel result and does not claim the private throw classification beyond that outcome.
- The scenarios make no promise about throughput, timing, carrier placement beyond the recorded thread ids, or
  accept order beyond the one client connection order each scenario stages.
