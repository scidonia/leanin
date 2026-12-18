# Awaitable channel receives, sends, spawn-and-join, mixed racing and `select!` in compiled machines

A compiled `async def` machine awaits `LeanIn.Task.Sync.Channel.recv` and `Channel.send` through
`LeanIn.Async.awaitOp` and binds the result without an ascription: the compiler learns the receive's
`RecvResult α` from the channel operand's threaded-parameter type and the send's `SendResult` from the closed
send result, so the binding stays live across a second suspension without a type annotation. A compiled
machine also nests a spawned `async def`: the source writes an adjacent spawn then `RawCell.await`
without an ascription. The compiler learns the joined result's `Except IO.Error R` from the spawn
declaration and keeps it live across a second suspension; an immediate single-use pair lowers to the
generated `spawnAwaitWithAbort` direct continuation with no completion cell while preserving the value and
checking any cell ascription at elaboration, and an escaping, multi-use or non-adjacent pair keeps the cell
and `RawCell.await`. A mixed channel-or-timer race is
composed from those classified operations: two wrapper machines funnel their result into one shared
first-wins `RawCell` and the racing body joins the winner and both wrappers. These checks pin that surface at
the public `awaitcontrols` executable, whose probe modes run the machines as the root computation of
`Runtime.runVirtual` against a fresh single-carrier executor and a fresh `HarnessClock`, and read the
`awaitable|scenario=...` record the executable prints. The `select!` scenarios drive the macro's expansion
in plain compiler-free `EAsync` bodies over a channel receive and a timer (SE1, SE2), consume a three-branch
`select!` helper from a compiled machine body through the ascribed `awaitOp` route (SE3), and cancel a
selecting task parked inside a two-branch `select!`, observing its handle cell and both still-live losers
(SE4).

Command: `nix develop -c bash tests/awaitable-contract.sh AC1` (likewise `AC2`, `AJ1`, `AR1`, `AR2`, `AA1`,
`AA2`, `AA3`, `SE1`, `SE2`, `SE3`, `SE4`), from the repository root.

## The fixture

The script builds `awaitcontrols` and runs one mode of `lake exe awaitcontrols`: `--chan-recv-typed` for AC1,
`--chan-send-typed` for AC2, `--spawn-join-typed` for AJ1, `--race-timer-first` for AR1,
`--race-loser-consumes` for AR2, `--affinity-serve` for AA1, `--affinity-close` for AA2,
`--cancel-not-withdrawn` for AA3, `--select-timer-first` for SE1, `--select-channel-first` for SE2,
`--select-three-branch` for SE3, and `--select-cancel-losers` for SE4. For AC1, AC2
and AJ1 each mode runs three machines in the same
invocation: the un-ascribed machine under test, the ascribed control with the result type written outside
the awaited operation or join, and a third machine on the same spelling — for AC1 and AC2 the other channel
direction through the namespace-open spelling, for AJ1 the failing callee through the same un-ascribed
spawn-and-join path. Each machine exercises the channel or spawned computation once and then suspends once
more on `sleepRaw` against the fresh harness clock, so the bound result is live across a second suspension and
is returned to the driver, which renders the delivered outcome into the record. The race modes run one racing
body that spawns both wrapper machines against one fresh capacity-one empty channel and one fresh harness
clock, awaits the shared first-wins cell, and then closes the channel (AR1) or sends one message (AR2)
before joining both wrappers' completion cells. The affinity modes run one machine parked on an awaited typed
receive against a metered single-carrier executor: its first step parks the receive, a FIFO sentinel spawned
after it opens the parked gate, and a foreign stock-task thread then wakes it — `trySend` for AA1, `close` for
AA2 — while the probe records the carrier's, the sender's and the continuation's thread ids. The cancellation
mode runs one machine parked on an awaited typed receive against a metered single-carrier executor: its first
step parks the receive, a FIFO sentinel spawned after it opens the parked gate, the probe cancels the handle
with its own cancellation value, and a foreign stock-task thread then `trySend`s the payload to the still-parked
receive; the probe records the delivered receive, the body's completion flag, the handle cell and `tryRecv`
after the serve. The select modes run `select!` bodies whose branches carry distinct value types: SE1 and
SE2 run plain compiler-free `EAsync IO.Error` root bodies over one fresh capacity-one channel and harness
clock, with one branch recording a `RecvResult Nat` receive and one branch a `Unit` timer; SE1 leaves the
channel empty and sends the payload only after the timer wins, while SE2 preloads the channel and advances
the harness clock after the channel wins. SE3 runs a compiled `async def` machine that awaits a
three-branch `select!` helper through the ascribed `awaitOp` route, keeps the report live across a second
`sleepRaw` suspension, and renders a channel receive, a timer and a nested `async def` machine application
by their own value types. SE4 spawns a plain `EAsync` selecting body as the root of one `Handle.spawn`
computation on a metered single-carrier executor, parks it inside a two-branch `select!` behind a FIFO
sentinel, cancels the handle with its own cancellation value, then serves the channel loser from a foreign
stock-task thread and advances the harness clock for the timer loser.

The script addresses record fields by name, never by position, and derives the received or consumed value
from the record's own `payload` field rather than retyping it. Each scenario also runs a same-run checker
control: the record's field order is reversed and must still be accepted, and a near-miss record is then
rejected — for AC1, AC2, AJ1, AR2 and AA1 a result field's trailing payload is changed to a value other than
the payload while every expected prefix and the payload token remain present elsewhere in the record; for AR1
the `winner` field is replaced with the loser's `msg:value:<payload>` shape while the payload token remains
present elsewhere; for AA1 and AA2 the record's `continuationTid` and `senderTid` values are swapped so both
values stay plausible thread ids while the continuation-on-carrier relation breaks; for AA2 `recv=closed` is
replaced with `recv=value:<payload>`, the wrong outcome shape with every token still present; for AA3 the
record's `handleCell` is replaced with the body's completion shape `ok:value:<payload>`, and separately its
`channelAfter` is replaced with `value:<payload>` (the waiter-skipped shape), each near-miss keeping the
payload and value tokens present elsewhere; for SE1 a `loserRecv` value is changed to a value other than
the payload while `value:` and the payload token remain present elsewhere; for SE2 the `winner` field is
replaced with the losing timer's `timed` rendering; for SE3 the `machineLoser` field is replaced with the
channel branch's `value:<payload>` rendering, a shape an `Except IO.Error Nat` branch cannot produce; for
SE4 the `handleCell` field is replaced with the body's completion shape `ok:value:<payload>`, and
separately its `loserRecv` is replaced with the `error` reading of a losing receive that never recorded a
delivered result (the waiter-skipped reading), with the payload token still present elsewhere. Those
controls validate the checker, not the library.

No scenario reaches a network service, a model, or a live clock: the channel and machines are in-process,
the harness clock is in-memory and stepped by the probe, and the record is the probe's own annotation of the
delivered outcomes.

## AC1 — an un-ascribed qualified receive binds `RecvResult Nat` and survives a second suspension

**Actor.** The compiled machines `ac1RecvUnasc`, `ac1RecvAscribed` and `ac1SendTyped`, driven by the
`awaitcontrols` executable's `--chan-recv-typed` mode.

**Boundary.** One invocation of `nix develop -c bash tests/awaitable-contract.sh AC1`, which builds and runs
`lake exe awaitcontrols --chan-recv-typed` and reads the single record
`awaitable|scenario=AC1|payload=...|unascRecv=...|ascribedRecv=...|typedSend=...`.

**Given.** One fresh single-carrier executor and fresh harness clock. For the receive probes, one capacity-one
open `Channel Nat` preloaded through `trySend` with the value `41`; `ac1RecvUnasc` binds
`let r := await (awaitOp push (LeanIn.Task.Sync.Channel.recv ch))` with `r` un-ascribed and `(ch : Channel Nat)`
a threaded parameter, then suspends on `sleepRaw` and returns `r`; `ac1RecvAscribed` runs the same body with
`r : RecvResult Nat` written on the binder. In the same invocation, on a fresh empty channel,
`ac1SendTyped` binds `let s := await (awaitOp push (Channel.send ch 41))` un-ascribed through the
namespace-open spelling, suspends on `sleepRaw` and returns `s`.

**When.** The executable runs the three machines as root computations of `Runtime.runVirtual`, one after the
other, and prints the scenario's single record.

**Then.** Exactly one `awaitable|scenario=AC1|` record exists with the fields `scenario`, `payload`,
`unascRecv`, `ascribedRecv` and `typedSend`:

| field | requirement |
| --- | --- |
| `payload` | `41` |
| `unascRecv` | `value:` followed by the record's own `payload` field |
| `ascribedRecv` | `value:` followed by the record's own `payload` field |
| `typedSend` | `sent` |

`unascRecv` is the un-ascribed receive's delivered result: the awaited operation was bound as `RecvResult Nat`
from the threaded channel parameter and the received value matched the payload the probe sent. `ascribedRecv`
is the same-run affirmative control: the ascribed escape passes the same detector and delivers the same value.
`typedSend` is the un-ascribed namespace-open send's result, live across the second suspension and reported
`sent`. A field-order permutation must be accepted, and a record whose `unascRecv` names a value other than
its own `payload` while `value:` and the payload token remain present elsewhere must be rejected.

**Why.** A compiled machine that awaits a receive should carry the channel's result type itself instead of
forcing an ascription or silently losing the value across a suspension; a receiver that returns a different
value from the one the probe sent, or that returns without a bound `RecvResult`, breaks that promise.

## AC2 — an un-ascribed qualified send binds `SendResult` and the typed receive spelling delivers the value

**Actor.** The compiled machines `ac2SendUnasc`, `ac2SendAscribed` and `ac2RecvTyped`, driven by the
`awaitcontrols` executable's `--chan-send-typed` mode.

**Boundary.** One invocation of `nix develop -c bash tests/awaitable-contract.sh AC2`, which builds and runs
`lake exe awaitcontrols --chan-send-typed` and reads the single record
`awaitable|scenario=AC2|payload=...|unascSend=...|ascribedSend=...|typedRecv=...`.

**Given.** One fresh single-carrier executor and fresh harness clock. For the send probes, one capacity-one
open empty `Channel Nat`; `ac2SendUnasc` binds
`let s := await (awaitOp push (LeanIn.Task.Sync.Channel.send ch 41))` with `s` un-ascribed and `(ch : Channel Nat)`
a threaded parameter, then suspends on `sleepRaw` and returns `s`; `ac2SendAscribed` runs the same body with
`s : SendResult` written on the binder. In the same invocation, on a fresh channel preloaded with `41`,
`ac2RecvTyped` binds `let r := await (awaitOp push (Channel.recv ch))` un-ascribed through the namespace-open
spelling, suspends on `sleepRaw` and returns `r`.

**When.** The executable runs the three machines as root computations of `Runtime.runVirtual`, one after the
other, and prints the scenario's single record.

**Then.** Exactly one `awaitable|scenario=AC2|` record exists with the fields `scenario`, `payload`,
`unascSend`, `ascribedSend` and `typedRecv`:

| field | requirement |
| --- | --- |
| `payload` | `41` |
| `unascSend` | `sent` |
| `ascribedSend` | `sent` |
| `typedRecv` | `value:` followed by the record's own `payload` field |

`unascSend` is the un-ascribed send's result, live across the second suspension: the awaited operation was
bound as `SendResult` and the commit completed. `ascribedSend` is the same-run affirmative control: the
ascribed escape passes the same detector. `typedRecv` is the namespace-open un-ascribed receive's delivered
result, which also shows the value the send spelling commits is the value the receive spelling delivers. A
field-order permutation must be accepted, and a record whose `typedRecv` names a value other than its own
`payload` while `value:` and the payload token remain present elsewhere must be rejected.

**Why.** A compiled machine that awaits a send should carry the send result without an ascription and observe
whether the offer was committed; the receive spelling must bind the channel's element type and deliver that
committed value rather than a placeholder.

## AJ1 — an un-ascribed spawn-and-join keeps the joined result typed and delivers it across a second suspension

**Actor.** The compiled machines `ajJoinUnasc`, `ajJoinError` and `ajJoinAscribed`, driven by the
`awaitcontrols` executable's `--spawn-join-typed` mode.

**Boundary.** One invocation of `nix develop -c bash tests/awaitable-contract.sh AJ1`, which builds and runs
`lake exe awaitcontrols --spawn-join-typed` and reads the single record
`awaitable|scenario=AJ1|payload=...|unascJoin=...|errorJoin=...|ascribedJoin=...`.

**Given.** A fresh single-carrier executor and a fresh harness clock for each machine. `ajJoinUnasc` binds
`let cell := await (ajChild.spawn push () 41)` and then `let r := await (RawCell.await cell)` with neither
`cell` nor `r` ascribed, suspends on `sleepRaw`, and returns `r`; `ajChild` returns its threaded payload `41`.
`ajJoinError` spawns `ajChildFail`, which throws `IO.userError "aj1-callee-failed-41"`, and joins it through
the same un-ascribed spelling before the tick. `ajJoinAscribed` runs the successful join with
`cell : RawCell (Except IO.Error Nat)` and `r : Except IO.Error Nat` written on the binders.

**When.** The executable runs the three machines as root computations of `Runtime.runVirtual`, one after the
other, and prints the scenario's single record.

**Then.** Exactly one `awaitable|scenario=AJ1|` record exists with the fields `scenario`, `payload`,
`unascJoin`, `errorJoin` and `ascribedJoin`:

| field | requirement |
| --- | --- |
| `payload` | `41` |
| `unascJoin` | `ok:` followed by the record's own `payload` field |
| `errorJoin` | `error:aj1-callee-failed-` followed by the record's own `payload` field |
| `ascribedJoin` | `ok:` followed by the record's own `payload` field |

`unascJoin` is the successful un-ascribed join's delivered result: the compiler learned the spawned result's
`Except IO.Error Nat` from the spawn declaration and typed the joined result so `r` stayed live across the
second suspension; the immediate single-use pair lowered to the generated `spawnAwaitWithAbort` direct
continuation with no completion cell. `errorJoin` is the same un-ascribed path with a throwing callee,
delivering the callee's `.error` payload. `ascribedJoin` is the same-run affirmative control: the
pre-existing explicit cell and result ascriptions compile (the cell ascription is still checked at
elaboration) and deliver the same value through the same detector. A field-order
permutation must be accepted, and a record whose `unascJoin` or `errorJoin` names a value other than its own
`payload` while the expected prefix and payload token remain present elsewhere must be rejected.

**Why.** A compiled machine that awaits a spawned `async def` should carry the spawned computation's result
type through the join instead of requiring an explicit cell and result ascription, and should deliver both
the success value and the callee's error; a join that loses either, or delivers a different payload, breaks
that promise.

## AR1 — the timer wins the mixed race and closing the channel settles the loser wrapper

**Actor.** The compiled machines `raceChannelWrapper`, `raceTimerWrapper` and `raceTimerFirstBody`, driven by
`awaitcontrols --race-timer-first`.

**Boundary.** One invocation of `nix develop -c bash tests/awaitable-contract.sh AR1`, which builds and runs
`lake exe awaitcontrols --race-timer-first` and reads the single record
`awaitable|scenario=AR1|payload=...|winner=...|timerWrapper=...|channelWrapper=...`.

**Given.** One fresh single-carrier executor, fresh harness clock and capacity-one open empty
`Channel Nat`. The racing body creates one shared first-wins `RawCell Race`, spawns
`raceChannelWrapper` and `raceTimerWrapper` through the typed spawn-and-join spelling, and awaits the
shared cell. `raceChannelWrapper` awaits `awaitOp push (Channel.recv ch)` through the un-ascribed
namespace-open typed spelling and resolves the shared cell with `.msg r`; `raceTimerWrapper` sleeps one tick
on the supplied harness clock and resolves the cell with `.timed`. No message is sent, the timer is the only
resolvable side, and the racing body then closes the channel and joins both wrappers' completion cells.

**When.** The executable runs `raceTimerFirstBody` as the root computation of `Runtime.runVirtual` and prints
the scenario's single record.

**Then.** Exactly one `awaitable|scenario=AR1|` record exists with the fields `scenario`, `payload`,
`winner`, `timerWrapper` and `channelWrapper`:

| field | requirement |
| --- | --- |
| `payload` | `41` |
| `winner` | `timed` |
| `timerWrapper` | `ok:unit` |
| `channelWrapper` | `ok:closed` |

`winner` is the shared cell's resolution: the timer side won, deterministically, because the channel is
empty and no message is sent. `timerWrapper` is the winning wrapper's joined result. `channelWrapper` is the
losing wrapper's joined result: its still-parked receive was settled `.closed` by the body's
`Channel.close`, which also shows it consumed nothing before the close. An `error` in any outcome field fails
the assertion — the error path prints the full record shape with `error` values and exits 0, so the shell
Then detects it. A field-order permutation must be accepted, and a record whose `winner` is the loser's
shape `msg:value:` followed by the record's own `payload` — with `value:` and the payload token still present
elsewhere — must be rejected.

**Why.** Racing a channel receive against a timer through one shared first-wins cell should deterministically
report the timer when the channel is empty, and closing the channel should settle the still-parked losing
receive `.closed` instead of leaving its wrapper hanging; a racing body that reported the channel as winner,
or a loser that never saw the close, breaks that promise.

## AR2 — the raced-losing channel waiter consumes a later message

**Actor.** The compiled machines `raceChannelWrapper`, `raceTimerWrapper` and `raceLoserConsumesBody`, driven
by `awaitcontrols --race-loser-consumes`.

**Boundary.** One invocation of `nix develop -c bash tests/awaitable-contract.sh AR2`, which builds and runs
`lake exe awaitcontrols --race-loser-consumes` and reads the single record
`awaitable|scenario=AR2|payload=...|winner=...|send=...|timerWrapper=...|channelWrapper=...`.

**Given.** One fresh single-carrier executor, fresh harness clock and capacity-one open empty
`Channel Nat`. The racing body creates one shared first-wins `RawCell Race`, spawns the same
`raceChannelWrapper` and `raceTimerWrapper` through the typed spawn-and-join spelling, awaits the shared
cell, and after the winner is resolved sends `probePayload` through the un-ascribed typed
`Channel.send` spelling before joining both wrappers' completion cells. No message is sent before the shared
cell resolves, so the timer wins deterministically and the message is delivered only to the still-parked
losing receive.

**When.** The executable runs `raceLoserConsumesBody` as the root computation of `Runtime.runVirtual` and
prints the scenario's single record.

**Then.** Exactly one `awaitable|scenario=AR2|` record exists with the fields `scenario`, `payload`,
`winner`, `send`, `timerWrapper` and `channelWrapper`:

| field | requirement |
| --- | --- |
| `payload` | `41` |
| `winner` | `timed` |
| `send` | `sent` |
| `timerWrapper` | `ok:unit` |
| `channelWrapper` | `ok:value:` followed by the record's own `payload` field |

`winner` is unchanged by the later send. `send` is the post-race typed send's committed result.
`timerWrapper` is the winning wrapper's joined result. `channelWrapper` is the losing wrapper's joined
result and carries the message the racing body sent after the winner was resolved: the consumption happens
in the loser wrapper's own outcome, not in the racing body's result. An `error` in any outcome field fails
the assertion — the error path prints the full record shape with `error` values and exits 0, so the shell
Then detects it. A field-order permutation must be accepted, and a record whose `channelWrapper` ends in a
value other than the record's own `payload` — for example `ok:value:` followed by payload plus one, with the
prefix and the payload token still present elsewhere — must be rejected.

**Why.** An awaited channel wait is not withdrawn when its wrapper loses a race, so a message sent after the
race is consumed by the still-parked loser and appears in its own joined outcome; a contract that hid that
consumption, or bound the loser's value to something other than the message actually sent, would misstate
the consequence.

## AA1 — a foreign thread's serve completes a parked awaited receive on the carrier thread

**Actor.** The compiled machine `aaParkedRecv` parked on an awaited typed receive, woken by a foreign stock
task's `trySend`, driven by `awaitcontrols --affinity-serve`.

**Boundary.** One invocation of `nix develop -c bash tests/awaitable-contract.sh AA1`, which builds and runs
`lake exe awaitcontrols --affinity-serve` and reads the single record
`awaitable|scenario=AA1|payload=...|carrierTid=...|senderTid=...|continuationTid=...|recv=...`.

**Given.** One fresh metered single-carrier executor and one capacity-one open empty `Channel Nat`.
`aaParkedRecv` opens the start gate, binds
`let r := await (awaitOp push (Channel.recv ch))` un-ascribed with `(ch : Channel Nat)` a threaded parameter,
records the calling thread's id after the receive returns, and returns `r`. The machine is spawned on the
carrier and a FIFO sentinel is spawned after it on the same single carrier, so the sentinel runs only after
the machine's first step has parked the receive and opens the parked gate. The carrier's thread id is read
from the runtime's own carrier metrics, guarded against a zero id. The foreign thread is a stock `IO.asTask`
dedicated worker, never a LeanIn carrier: it waits on the send gate, records its own `IO.getTID`, and
performs `Channel.trySend ch 41`, waking the parked receive. Every ordering is gate-controlled; no sleep or
live clock decides it.

**When.** The executable runs the machine as a root computation of `Handle.spawn`, releases the foreign
thread after the receive parks, and prints the scenario's single record.

**Then.** Exactly one `awaitable|scenario=AA1|` record exists with the fields `scenario`, `payload`,
`carrierTid`, `senderTid`, `continuationTid` and `recv`:

| field | requirement |
| --- | --- |
| `payload` | `41` |
| `carrierTid` | a nonzero decimal thread id, distinct from `senderTid` |
| `senderTid` | a nonzero decimal thread id |
| `continuationTid` | nonzero decimal, equal to the record's own `carrierTid` |
| `recv` | `value:` followed by the record's own `payload` field |

`continuationTid = carrierTid` is the affinity relation: the awaited receive's continuation ran on the
serving carrier thread, never inline on the completing foreign thread, and `carrierTid != senderTid` binds
the completing thread's identity apart from the carrier's. Thread ids vary per run, so every assertion is a
relation between the record's own fields and never a literal. An `error` in any field fails the assertion —
the error path emits the full record shape with `error` values and exits 0, so the shell Then detects it. A
field-order permutation must be accepted; swapping the record's `continuationTid` and `senderTid` values (both
plausible, both present) must be rejected because the continuation-on-carrier relation breaks; and a record
whose `recv` names a value other than its own `payload` must be rejected.

**Why.** An awaited channel operation's continuation must run on the runtime's carrier thread rather than
inline on whichever foreign thread completed it; a completion that ran the continuation on the sender's
thread, or reported a receive result that is not the sent payload, breaks that affinity promise.

## AA2 — a foreign thread's close settles a parked awaited receive on the carrier thread

**Actor.** `aaParkedRecv` parked as in AA1, woken by the foreign thread's `Channel.close`, driven by
`awaitcontrols --affinity-close`.

**Boundary.** One invocation of `nix develop -c bash tests/awaitable-contract.sh AA2`, which builds and runs
`lake exe awaitcontrols --affinity-close` and reads the single record
`awaitable|scenario=AA2|payload=...|carrierTid=...|senderTid=...|continuationTid=...|recv=...`.

**Given.** As AA1, with one fresh metered single-carrier executor and one capacity-one open empty
`Channel Nat`; the foreign stock-task thread waits on the send gate, records its own `IO.getTID`, and calls
`Channel.close ch` instead of `trySend`. Every ordering is gate-controlled; no sleep or live clock decides
it.

**When.** The executable runs `aaParkedRecv` as a root computation of `Handle.spawn`, releases the foreign
thread after the receive parks, and prints the scenario's single record.

**Then.** Exactly one `awaitable|scenario=AA2|` record exists with the same fields and the same thread-id
relations as AA1, and:

| field | requirement |
| --- | --- |
| `payload` | `41` |
| `carrierTid` | a nonzero decimal thread id, distinct from `senderTid` |
| `senderTid` | a nonzero decimal thread id |
| `continuationTid` | nonzero decimal, equal to the record's own `carrierTid` |
| `recv` | `closed` |

`recv=closed` is the plain-`IO` close settling the parked awaited receive `.closed` through the waiter's
captured shared route — the inject — and `continuationTid = carrierTid` shows the continuation still ran on
the carrier thread, never on the closing foreign thread. An `error` in any field fails the assertion through
the same full-shape error path. A field-order permutation must be accepted; the same `continuationTid`/
`senderTid` swap must be rejected; and replacing `recv=closed` with `recv=value:` followed by the record's
own `payload` — the wrong outcome shape with every token present — must be rejected.

**Why.** Closing a channel from outside the runtime must settle a parked awaited receive with `.closed` on
the receiving carrier rather than leaving it hanging or closing it inline on the closing thread; a record
that reported a value or a completion on the closer's thread breaks that promise.

## AA3 — a cancelled awaiting body's parked recv is still served; nothing was withdrawn

**Actor.** The compiled machine `aaCancelledRecv`, run as the root of one `Runtime.Handle.spawn` with the FIFO
sentinel parking pattern and cancelled with the probe's own cancellation value, driven by
`awaitcontrols --cancel-not-withdrawn`.

**Boundary.** One invocation of `nix develop -c bash tests/awaitable-contract.sh AA3`, which builds and runs
`lake exe awaitcontrols --cancel-not-withdrawn` and reads the single record
`awaitable|scenario=AA3|payload=...|recvServed=...|bodyCompleted=...|handleCell=...|channelAfter=...`.

**Given.** One fresh metered single-carrier executor and one capacity-one open empty `Channel Nat`.
`aaCancelledRecv` opens the start gate, binds `let r := await (awaitOp push (Channel.recv ch))` un-ascribed
with `(ch : Channel Nat)` a threaded parameter, records the delivered `RecvResult` into a probe ref and sets a
completion flag in another, opens the completion gate and returns `r`. The machine is spawned as the root of
one `Handle.spawn` computation and a FIFO sentinel is spawned after it on the same single carrier, so the
sentinel runs only after the machine's first step has parked the receive and opens the parked gate. The probe
waits on the start and parked gates, cancels the handle with
`LeanIn.Task.Task.cancel handle (Runtime.sharedPush e) (.error (IO.userError "aa3-cancelled"))`, and then
releases a foreign stock `IO.asTask` dedicated worker through the send gate to call
`Channel.trySend ch 41 push`. The body opens the completion gate on its own completion path, and the probe
waits on it before reading the refs, `Join.value? handle.cell` and `Channel.tryRecv ch push`. Every ordering
is gate-controlled; cancellation follows the parked gate; no sleep, live clock or network decides it.

**When.** The executable runs the machine as a root computation of `Handle.spawn`, cancels the handle after the
receive parks, releases the foreign thread to serve the payload, and prints the scenario's single record.

**Then.** Exactly one `awaitable|scenario=AA3|` record exists with the fields `scenario`, `payload`,
`recvServed`, `bodyCompleted`, `handleCell` and `channelAfter`:

| field | requirement |
| --- | --- |
| `payload` | `41` |
| `recvServed` | `value:` followed by the record's own `payload` field |
| `bodyCompleted` | `yes` |
| `handleCell` | `error:aa3-cancelled` |
| `channelAfter` | `empty` |

`recvServed` is the result the parked receive delivered to the cancelled body: the message was still served
to it even though its handle had been cancelled. `bodyCompleted=yes` is the body's own completion path running
after the serve. `handleCell=error:aa3-cancelled` is the handle cell's first-wins settlement: cancellation won
with the cancellation value the probe passed, and the body's completion lost — the completion-won shape would
be `ok:value:` followed by the record's own `payload`. `channelAfter=empty` is `tryRecv` after the serve: the
still-parked waiter consumed the message, whereas a skipped waiter would leave `value:` followed by the
record's own `payload`. Every assertion is a relation between the record's own fields. An `error` in any field
fails the assertion — the error path emits the full record shape with `error` values and exits 0, so the shell
Then detects it. A field-order permutation must be accepted; replacing `handleCell=error:aa3-cancelled` with
`handleCell=ok:value:` followed by the record's own `payload` — the body's completion shape, with the payload
and value tokens still present elsewhere — must be rejected; and replacing `channelAfter=empty` with
`channelAfter=value:` followed by the record's own `payload` — the waiter-skipped shape, with the tokens still
present elsewhere — must be rejected.

**Why.** Cancellation does not withdraw a parked awaited channel wait: the body still runs to completion and
is served the message, its completion loses first-wins to the cancellation value on the handle cell, and the
message is consumed by the still-parked waiter rather than left for a later receiver; a record whose handle
showed completion winning, whose channel still held the message, or whose body never received it breaks that
promise.

## SE1 — a two-branch `select!` over an empty channel and a timer selects the timer and leaves the losing receive live

**Actor.** The `select!` macro's expansion, exercised by the `awaitcontrols` executable's
`--select-timer-first` mode: the plain compiler-free `EAsync IO.Error` root body `se1Body`, whose two
branches are a recording channel receive and a one-tick harness-clock timer.

**Boundary.** One invocation of `nix develop -c bash tests/awaitable-contract.sh SE1`, which builds and runs
`lake exe awaitcontrols --select-timer-first` and reads the single record
`awaitable|scenario=SE1|payload=...|winner=...|send=...|loserRecv=...`.

**Given.** One fresh single-carrier executor, one fresh harness clock and one capacity-one open empty
`Channel Nat`, plus a `Join Unit` loser completion cell and an empty `Option (RecvResult Nat)` ref.
`se1Body` runs `select!` with two branches: `r ← recordingRecv ch loserRef (Join.resolve loserDone push ())`
whose handler receives the channel branch's own `RecvResult Nat` value and returns `SelectWinner.recv r`,
and `_ ← clock.sleep 1` whose handler receives the timer branch's own `Unit` value and returns
`SelectWinner.timed`; `recordingRecv` awaits `Channel.recv ch`, records the delivered `RecvResult Nat` in
`loserRef` after it returns and resolves `loserDone`. The channel is empty, so the timer is the first-ready
branch and wins, while the losing receive stays parked. After the winner the body sends the probe payload
`41` through the typed `Channel.send` spelling (`Channel.send ch probePayload`), awaits `loserDone`, and
reads `loserRef`.

**When.** The executable runs `se1Body` as the root computation of `Runtime.runVirtual` and prints the
scenario's single record.

**Then.** Exactly one `awaitable|scenario=SE1|` record exists with the fields `scenario`, `payload`,
`winner`, `send` and `loserRecv`:

| field | requirement |
| --- | --- |
| `payload` | `41` |
| `winner` | `timed` |
| `send` | `sent` |
| `loserRecv` | `value:` followed by the record's own `payload` field |

`winner=timed` is the timer branch's rendering: the channel was empty and the timer became ready first, and
the handler received the timer branch's `Unit` type rather than the channel's. `send=sent` is the typed
send's committed result after the winner. `loserRecv` is the losing channel branch's recorded delivered
result: the still-parked receive consumed the message sent after the winner and delivered it as
`value:` followed by the payload, the channel branch's own `RecvResult Nat` rendering. A wrong branch shape
cannot produce a passing record because the two handlers render their own value types (`Unit` as `timed`,
`RecvResult Nat` as `value:<n>`). A field-order permutation must be accepted, and a record whose `loserRecv`
names a value other than its own `payload` while `value:` and the payload token remain present elsewhere
must be rejected.

**Why.** A two-branch `select!` over an empty channel and a timer should select the timer and leave the
losing receive alive to consume a later message, with each handler bound at its branch's own value type; a
record that selected the channel, delivered a different value to the loser, or failed to record the loser's
consumption breaks that promise.

## SE2 — a two-branch `select!` over a preloaded channel and a timer selects the channel and leaves the losing timer live

**Actor.** The `select!` macro's expansion, exercised by the `awaitcontrols` executable's
`--select-channel-first` mode: the plain compiler-free `EAsync IO.Error` root body `se2Body`, whose two
branches are a preloaded channel receive and a recording one-tick harness-clock timer.

**Boundary.** One invocation of `nix develop -c bash tests/awaitable-contract.sh SE2`, which builds and runs
`lake exe awaitcontrols --select-channel-first` and reads the single record
`awaitable|scenario=SE2|payload=...|winner=...|timerLoser=...`.

**Given.** One fresh single-carrier executor, one fresh harness clock and one capacity-one open `Channel Nat`
preloaded through `trySend` with the probe payload `41` before the select, plus a `Join Unit` timer
completion cell and a Boolean ref initially `false`. `se2Body` runs `select!` with two branches:
`r ← LeanIn.Task.Sync.Channel.recv ch` whose handler receives the channel branch's own `RecvResult Nat`
value and returns `SelectWinner.recv r`, and `_ ← recordingTimer clock 1 timerDoneRef (Join.resolve
timerDone push ())` whose handler receives the timer branch's own `Unit` value and returns
`SelectWinner.timed`; `recordingTimer` awaits `clock.sleep 1`, sets the completion ref `true` after it
returns and resolves `timerDone`. The channel already holds the payload, so the receive is first-ready and
wins, while the losing timer stays live. After the winner the body explicitly advances the fresh harness
clock through `HarnessClock.advance`, awaits `timerDone` when the advance reports a fired timer, and reads
the completion ref.

**When.** The executable runs `se2Body` as the root computation of `Runtime.runVirtual` and prints the
scenario's single record.

**Then.** Exactly one `awaitable|scenario=SE2|` record exists with the fields `scenario`, `payload`,
`winner` and `timerLoser`:

| field | requirement |
| --- | --- |
| `payload` | `41` |
| `winner` | `value:` followed by the record's own `payload` field |
| `timerLoser` | `done` |

`winner` is the channel branch's rendering: the preloaded receive completed first and its handler received
the branch's own `RecvResult Nat` value, delivering `value:` followed by the payload the probe placed in
the channel. `timerLoser=done` is the losing timer branch's completion after the harness clock advance, so
the non-selected branch stayed live and fired when its deadline passed. The branch handlers render their
own value types (`RecvResult Nat` as `value:<n>`, `Unit` as `timed`), so swapped branch shapes cannot
produce a passing record. A field-order permutation must be accepted, and a record whose `winner` is
replaced with the losing timer's `timed` rendering must be rejected.

**Why.** A two-branch `select!` over an already-ready channel receive and a timer should select the channel
and deliver the received payload at the channel branch's own type while leaving the losing timer alive to
fire on advance; a record that preferred the timer, delivered a different value, or reported the losing
timer pending breaks that promise.

## SE3 — a three-branch `select!` over channel, timer and machine preserves each branch's value type through the machine-body route

**Actor.** The compiled `async def` machine `se3Machine`, exercised by the `awaitcontrols` executable's
`--select-three-branch` mode: it consumes the `select!`-using helper `sel3Helper` through
`let out : Sel3Report := await (LeanIn.Async.awaitOp push (sel3Helper ...))` with the result ascribed, then
suspends once more on `sleepRaw` and returns the report.

**Boundary.** One invocation of `nix develop -c bash tests/awaitable-contract.sh SE3`, which builds and runs
`lake exe awaitcontrols --select-three-branch` and reads the single record
`awaitable|scenario=SE3|payload=...|winner=...|send=...|channelLoser=...|machineLoser=...`.

**Given.** One fresh single-carrier executor, one fresh harness clock and one capacity-one open empty
`Channel Nat`, plus completion cells and refs for the channel and machine losers. The plain compiler-free
helper `sel3Helper` runs `select!` with three branches: `r ← recordingRecv ch channelLoserRef
(Join.resolve channelLoserDone push ())` whose handler receives the channel branch's own `RecvResult Nat`
value and returns `SelectWinner.recv r`; `_ ← clock.sleep 1` whose handler receives the timer branch's own
`Unit` value and returns `SelectWinner.timed`; and `r ← se3MachineBranch () push clock machineRef
machineDone` whose handler receives the machine branch's own `Except IO.Error Nat` value and returns
`SelectWinner.machine r`. `se3MachineBranch` is a nested `async def` machine that sleeps two ticks on the
harness clock, records `.ok probePayload` and resolves `machineDone` after the sleep, and returns the
payload. The channel is empty and the machine sleeps past the one-tick timer, so the timer wins. After the
winner the helper sends the probe payload `41` through the typed `Channel.send` spelling, awaits
`channelLoserDone`, advances the harness clock, awaits `machineDone`, and reads both loser refs. The
compiled machine `se3Machine` consumes the helper through the ascribed `awaitOp` binding, keeps the report
live across a second `sleepRaw` suspension of one tick, and returns it.

**When.** The executable runs `se3Machine` as the root computation of `Runtime.runVirtual` and prints the
scenario's single record.

**Then.** Exactly one `awaitable|scenario=SE3|` record exists with the fields `scenario`, `payload`,
`winner`, `send`, `channelLoser` and `machineLoser`:

| field | requirement |
| --- | --- |
| `payload` | `41` |
| `winner` | `timed` |
| `send` | `sent` |
| `channelLoser` | `value:` followed by the record's own `payload` field |
| `machineLoser` | `ok:` followed by the record's own `payload` field |

`winner=timed` is the one-tick timer branch's rendering. `send=sent` is the helper's typed send after the
winner. `channelLoser` is the losing channel branch's delivered result: its still-parked receive consumed
the post-winner message and delivered `value:` followed by the payload at its own `RecvResult Nat` type.
`machineLoser=ok:` followed by the payload is the losing nested-machine branch's completed result at its
own `Except IO.Error Nat` type after the clock advance, recorded by `se3MachineBranch` itself. Each field
is rendered by its branch's own value type (`Unit` as `timed`, `RecvResult Nat` as `value:<n>`, `Except
IO.Error Nat` as `ok:<n>` or `error:<message>`), so the record shows all three branch types preserved. A
field-order permutation must be accepted, and a record whose `machineLoser` is replaced with the channel
branch's `value:<payload>` rendering — a shape an `Except IO.Error Nat` branch cannot produce, with the
payload token still present elsewhere — must be rejected.

**Why.** A three-branch `select!` over channel, timer and machine should expand to the homogeneous select
with the right-associated `Sum` wrapping, deliver each branch's own value type to its handler, and remain
consumable from a compiled machine body through the ascribed `awaitOp` route with the report live across
another suspension; a record that lost a branch's type, delivered a different payload, or showed a loser
stalled breaks that promise.

## SE4 — cancelling a selecting task settles its handle cell and leaves every loser live

**Actor.** The selecting task `se4SelectBody` (a plain `EAsync IO.Error Unit` body spawned as the root of
one `Runtime.Handle.spawn` computation and parked inside a two-branch `select!`), cancelled by the probe
with its own cancellation value, exercised by the `awaitcontrols` executable's `--select-cancel-losers`
mode.

**Boundary.** One invocation of `nix develop -c bash tests/awaitable-contract.sh SE4`, which builds and runs
`lake exe awaitcontrols --select-cancel-losers` and reads the single record
`awaitable|scenario=SE4|payload=...|handleCell=...|loserRecv=...|timerLoser=...`.

**Given.** One fresh metered single-carrier executor with one carrier, one fresh harness clock and one
capacity-one open empty `Channel Nat`, plus gates for start, parked, send, served and timer, and refs for
the channel loser's receive and the timer loser's completion. `se4SelectBody` opens the start gate and then
parks inside `select!` with two branches: `r ← recordingRecv ch loserRef servedGate.open` whose handler
receives the channel branch's own `RecvResult Nat` value and returns `SelectWinner.recv r`, and
`_ ← recordingTimer clock 1 timerDoneRef timerGate.open` whose handler receives the timer branch's own
`Unit` value and returns `SelectWinner.timed`; `recordingRecv` records the delivered result in `loserRef`
and opens `servedGate` after it returns, and `recordingTimer` sets the completion ref `true` and opens
`timerGate` after its sleep returns. The body is the root of one `Handle.spawn` computation and a FIFO
sentinel is spawned after it on the same single carrier, so the sentinel runs only after the body's first
step has parked the select and opens the parked gate. The probe waits on the start and parked gates,
cancels the handle with
`LeanIn.Task.Task.cancel handle push (.error (IO.userError "se4-cancelled"))`, releases a foreign stock
`IO.asTask` dedicated worker through the send gate to `Channel.trySend ch probePayload push`, waits on
`servedGate`, advances the harness clock and waits on `timerGate` when the advance reports a fired timer,
and waits for the foreign task; it then reads `Join.value? handle.cell`, the channel loser's ref and the
timer loser's ref. The foreign thread's outcome guards all three readings, and the carrier is stopped and
joined on the probe's exit path. Every ordering is gate-controlled; no sleep, live clock or network decides
it.

**When.** The executable runs `se4SelectBody` as a root computation of `Handle.spawn`, cancels the handle
after the select parks, releases the foreign thread to serve the payload, advances the harness clock, and
prints the scenario's single record.

**Then.** Exactly one `awaitable|scenario=SE4|` record exists with the fields `scenario`, `payload`,
`handleCell`, `loserRecv` and `timerLoser`:

| field | requirement |
| --- | --- |
| `payload` | `41` |
| `handleCell` | `error:se4-cancelled` |
| `loserRecv` | `value:` followed by the record's own `payload` field |
| `timerLoser` | `done` |

`handleCell=error:se4-cancelled` is the handle cell's first-wins settlement: cancellation won with the
cancellation value the probe passed, while the select's own completion never settled the cell — the
completion-won shape would be `ok:unit` or `ok:value:` followed by the record's own `payload`.
`loserRecv` is the losing channel branch's recorded delivered result: the still-parked receive was served
the message the foreign thread sent after the cancel and delivered `value:` followed by the payload, so the
channel loser stayed live. `timerLoser=done` is the losing timer branch's completion after the harness
clock advance, so the timer loser also stayed live. An `error` in any field fails the assertion — the
probe's failure path emits the full record shape with `error` values and exits 0, so the shell Then detects
it. A field-order permutation must be accepted; replacing `handleCell=error:se4-cancelled` with
`handleCell=ok:value:` followed by the record's own `payload` — the body's completion shape, with the
payload and value tokens still present elsewhere — must be rejected; and replacing `loserRecv=value:`
followed by the record's own `payload` with `loserRecv=error` — the waiter-skipped reading in which the
losing receive never recorded a delivered result, with the payload token still present elsewhere — must be
rejected.

**Why.** Cancelling the task that is parked inside a `select!` should settle its handle cell with the
caller's cancellation value first-wins over the select while every loser stays live: the channel loser still
consumes a later message and the timer loser still fires when the harness clock advances; a record whose
handle showed completion winning, whose channel loser did not record the later message, or whose timer loser
never fired breaks that promise.

## Exit codes

| status | meaning |
| --- | --- |
| 0 | every assertion of the selected scenario holds |
| 1 | the selected scenario's own Then failed: `payload` is not `41`, a delivered receive result is not `value:` followed by the record's own `payload`, a send result is not `sent`, a joined result is not `ok:` or `error:aj1-callee-failed-` followed by the record's own `payload`, a race winner is not `timed`, a race timer wrapper is not `ok:unit`, a race channel wrapper is not `ok:closed` (AR1) or `ok:value:` followed by the record's own `payload` (AR2), a race record carries an `error` outcome field, an affinity thread id is not a nonzero decimal or `continuationTid` does not equal `carrierTid` or `senderTid` equals `carrierTid`, an affinity receive result is not `value:` followed by the record's own `payload` (AA1) or `closed` (AA2), an affinity record carries an `error` outcome field, a cancelled body's receive result is not `value:` followed by the record's own `payload`, its completion flag is not `yes`, its handle cell is not `error:aa3-cancelled`, or its channel-after probe is not `empty`, a select! winner is not `timed` (SE1, SE3) or `value:` followed by the record's own `payload` (SE2), a select! send result is not `sent` (SE1, SE3), a select! losing channel receive is not `value:` followed by the record's own `payload` (SE1, SE3, SE4), a select! losing timer is not `done` (SE2, SE4), a nested machine branch is not `ok:` followed by the record's own `payload` (SE3), or a cancelled selecting task's handle cell is not `error:se4-cancelled` (SE4) |
| 2 | setup failure: the target did not build, the executable did not run or exited nonzero, the record is absent, repeated or malformed, a field order permutation was rejected, a mutated result was accepted, or the watchdog expired |

## Limits

- No timing or ordering claim. Every mode runs fresh single-carrier executors against fresh in-memory harness
  clocks, and no assertion reads elapsed time or a clock instant; the watchdogs bound a build or an
  invocation that never returns and their expiry is exit 2.
- Only the qualified `LeanIn.Task.Sync.Channel.recv`/`Channel.send` spelling in AC1 and the namespace-open
  `Channel.recv`/`Channel.send` spelling in AC1's send and AC2 are exercised. Bare projection spelling
  (`ch.recv`) and any other operand shape are not asserted here.
- The channel operand is a threaded channel parameter in these machines. A channel operand whose element type
  cannot be learned from a threaded parameter is covered by the focused compile-time rejection in
  `tests/async-diagnostics/chan-recv-unlearnable.lean`, not by a runtime scenario here.
- The scenarios assert only the delivered result of a single receive or send per machine, the value the probe
  sent, the same-run ascribed controls, and, in AJ1, the joined success value and thrown callee error across a
  second suspension. Continuation affinity and the close and cancellation arms of an awaited typed receive are
  asserted by AA1-AA3 (AA3 pinning the no-withdrawal clause: a cancelled body's parked recv is still served,
  its body still completes, and the later message is consumed), and AR1/AR2 cover the race loser arms
  (close-settled and post-race-send consumed). What remains unasserted is capacity-full refusal, tie-breaking
  between race sides that are both already resolved, wrapper-level continuation affinity or cancellation, the
  cancel-before-root-fires ordering, multi-carrier placement, and the further limits each scenario's own
  section names.
- AA1 and AA2 assert continuation affinity only for one awaited typed receive against one single-carrier
  metered executor, woken from one foreign stock-task thread by `trySend` (AA1) or `close` (AA2), with the
  ordering fixed by gates rather than timing. They assert the record's own `continuationTid = carrierTid`
  and `carrierTid != senderTid` relations and the receive outcome; they do not assert a literal thread id, a
  multi-carrier executor, a carrier stop or shutdown while a receive is parked, a second simultaneous
  waiter, whether a message is consumed after the await, or the cancellation statement's no-withdrawal
  clause beyond what the close-settled arm pins.
- AR1 and AR2 assert the mixed channel-or-timer race only with the channel empty and no message sent before
  the shared first-wins cell resolves, so the timer wins deterministically and no delivery-order or
  thread-scheduling race is observed; they cover the timer-wins arm, one close settling the losing wrapper
  `.closed`, and one post-race send consumed by the losing wrapper. They do not assert a channel-won race, a
  post-race message with several senders or receivers, capacity-full refusal, the error path's stderr text, or
  continuation affinity or cancellation of the wrapper machines.
- Spawn-and-join is exercised only for a result-bearing `async def` spawned through its generated `.spawn`
  and joined through `RawCell.await`, with both the cell handle and the joined result un-ascribed in the
  machines under test and covering the `.ok` path and a throwing callee's `.error` path. Awaiting the public
  `Foo` name, joining a cell not produced by the spawn term in scope, and cancellation or affinity of a
  parked join are not asserted here.
- The race wrapper idiom's own ascriptions (the shared `RawCell Race` binding and the shared-cell
  `RawCell.await` binding) are outside these checks' assertions; AR1 and AR2 pin only the typed un-ascribed
  receive and spawn-and-join spellings the wrappers and racing bodies drive and the delivered race outcomes.
- AA3 asserts the no-withdrawal consequence only for one single-await machine parked on an awaited typed
  receive against one metered single-carrier executor, cancelled after the parked gate and then served by one
  foreign stock-task thread's `trySend`, with every ordering gate-controlled. It does not assert a multi-carrier
  executor, a second simultaneous waiter, cancellation of a computation that has no parked receive, a carrier
  stop or shutdown while the wait is parked, or the handle awaited through `Async.await` beyond `Join.value?
  handle.cell`. The cancel-before-root-fires ordering is out of scope: cancelling before the machine's root item
  fires skips the body — a different outcome the gates exclude by cancelling only after the parked gate — so
  this scenario does not assert what a receiver observes when the body never runs.
- SE1-SE4 exercise `select!` only at the arities and operand mix each scenario names: two-branch channel-or-
  timer selects in plain compiler-free `EAsync` bodies (SE1, SE2), one three-branch channel/timer/nested-
  machine select consumed from a compiled machine body through the ascribed `awaitOp` route (SE3), and one
  cancelled two-branch selecting task on a metered single-carrier executor (SE4). They do not assert
  single-branch rejection or its diagnostic, malformed branch patterns, hygiene of repeated binder names,
  four or more branches, an all-`EAsync` branch set in an `EAsync`-resolved do-block, tie-breaking between
  branches already ready together, a channel-won timer-loser race beyond SE2's explicit advance, or
  loser cancellation (the losers stay live).
- The record is the probe executable's own annotation. These outcomes can falsify the behavior they pin and
  cannot establish that the surface is adequate.
