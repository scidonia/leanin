# Awaitable channel receives, sends, spawn-and-join and mixed racing in compiled machines

A compiled `async def` machine awaits `LeanIn.Task.Sync.Channel.recv` and `Channel.send` through
`LeanIn.Async.awaitOp` and binds the result without an ascription: the compiler learns the receive's
`RecvResult α` from the channel operand's threaded-parameter type and the send's `SendResult` from the closed
send result, so the binding stays live across a second suspension without a type annotation. A compiled
machine also nests a spawned `async def`: it binds the spawned cell and joins it through
`RawCell.await` without an ascription, the compiler learning the cell's `Except IO.Error R` from the spawn
declaration, and the joined result stays live across a second suspension. A mixed channel-or-timer race is
composed from those classified operations: two wrapper machines funnel their result into one shared
first-wins `RawCell` and the racing body joins the winner and both wrappers. These checks pin that surface at
the public `awaitcontrols` executable, whose probe modes run the machines as the root computation of
`Runtime.runVirtual` against a fresh single-carrier executor and a fresh `HarnessClock`, and read the
`awaitable|scenario=...` record the executable prints.

Command: `nix develop -c bash tests/awaitable-contract.sh AC1` (likewise `AC2`, `AJ1`, `AR1`, `AR2`), from the
repository root.

## The fixture

The script builds `awaitcontrols` and runs one mode of `lake exe awaitcontrols`: `--chan-recv-typed` for AC1,
`--chan-send-typed` for AC2, `--spawn-join-typed` for AJ1, `--race-timer-first` for AR1, and
`--race-loser-consumes` for AR2. For AC1, AC2 and AJ1 each mode runs three machines in the same
invocation: the un-ascribed machine under test, the ascribed control with the result type written outside
the awaited operation or join, and a third machine on the same spelling — for AC1 and AC2 the other channel
direction through the namespace-open spelling, for AJ1 the failing callee through the same un-ascribed
spawn-and-join path. Each machine exercises the channel or spawned computation once and then suspends once
more on `sleepRaw` against the fresh harness clock, so the bound result is live across a second suspension and
is returned to the driver, which renders the delivered outcome into the record. The race modes run one racing
body that spawns both wrapper machines against one fresh capacity-one empty channel and one fresh harness
clock, awaits the shared first-wins cell, and then closes the channel (AR1) or sends one message (AR2)
before joining both wrappers' completion cells.

The script addresses record fields by name, never by position, and derives the received or consumed value
from the record's own `payload` field rather than retyping it. Each scenario also runs a same-run checker
control: the record's field order is reversed and must still be accepted, and a near-miss record is then
rejected — for AC1, AC2, AJ1 and AR2 a result field's trailing payload is changed to a value other than the
payload while every expected prefix and the payload token remain present elsewhere in the record; for AR1
the `winner` field is replaced with the loser's `msg:value:<payload>` shape while the payload token remains
present elsewhere. Those controls validate the checker, not the library.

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

## AJ1 — an un-ascribed spawn-and-join binds the spawned cell typed and delivers the joined result across a second suspension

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

`unascJoin` is the successful un-ascribed join's delivered result: the compiler learned the spawned cell's
`Except IO.Error Nat` from the spawn declaration, bound the joined result typed, and `r` stayed live across
the second suspension. `errorJoin` is the same un-ascribed path with a throwing callee, delivering the
callee's `.error` payload. `ascribedJoin` is the same-run affirmative control: the pre-existing explicit
cell and result ascriptions compile and deliver the same value through the same detector. A field-order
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

## Exit codes

| status | meaning |
| --- | --- |
| 0 | every assertion of the selected scenario holds |
| 1 | the selected scenario's own Then failed: `payload` is not `41`, a delivered receive result is not `value:` followed by the record's own `payload`, a send result is not `sent`, a joined result is not `ok:` or `error:aj1-callee-failed-` followed by the record's own `payload`, a race winner is not `timed`, a race timer wrapper is not `ok:unit`, a race channel wrapper is not `ok:closed` (AR1) or `ok:value:` followed by the record's own `payload` (AR2), or a race record carries an `error` outcome field |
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
  second suspension. They do not assert capacity-full refusal, close semantics, cancellation, continuation
  affinity, or raced channel-or-timer waiting outside AR1/AR2.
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
- The record is the probe executable's own annotation. These outcomes can falsify the behavior they pin and
  cannot establish that the surface is adequate.
