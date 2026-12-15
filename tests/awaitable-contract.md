# Awaitable channel receives, sends and spawn-and-join in compiled machines

A compiled `async def` machine awaits `LeanIn.Task.Sync.Channel.recv` and `Channel.send` through
`LeanIn.Async.awaitOp` and binds the result without an ascription: the compiler learns the receive's
`RecvResult α` from the channel operand's threaded-parameter type and the send's `SendResult` from the closed
send result, so the binding stays live across a second suspension without a type annotation. A compiled
machine also nests a spawned `async def`: it binds the spawned cell and joins it through
`RawCell.await` without an ascription, the compiler learning the cell's `Except IO.Error R` from the spawn
declaration, and the joined result stays live across a second suspension. These checks pin that surface at
the public `awaitcontrols` executable, whose probe modes run the machines as the root computation of
`Runtime.runVirtual` against a fresh single-carrier executor and a fresh `HarnessClock`, and read the
`awaitable|scenario=...` record the executable prints.

Command: `nix develop -c bash tests/awaitable-contract.sh AC1` (likewise `AC2`, `AJ1`), from the repository
root.

## The fixture

The script builds `awaitcontrols` and runs one mode of `lake exe awaitcontrols`: `--chan-recv-typed` for AC1,
`--chan-send-typed` for AC2, and `--spawn-join-typed` for AJ1. Every mode runs three machines in the same
invocation: the un-ascribed machine under test, the ascribed control with the result type written outside
the awaited operation or join, and a third machine on the same spelling — for AC1 and AC2 the other channel
direction through the namespace-open spelling, for AJ1 the failing callee through the same un-ascribed
spawn-and-join path. Each machine exercises the channel or spawned computation once and then suspends once
more on `sleepRaw` against the fresh harness clock, so the bound result is live across a second suspension and
is returned to the driver, which renders the delivered outcome into the record.

The script addresses record fields by name, never by position, and derives the received value from the
record's own `payload` field rather than retyping it. Each scenario also runs a same-run checker control: the
record's field order is reversed and must still be accepted, and the result field is then changed to a value
that is not the payload while every expected token remains present elsewhere in the record and the scenario
must reject the result. Those controls validate the checker, not the library.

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

## Exit codes

| status | meaning |
| --- | --- |
| 0 | every assertion of the selected scenario holds |
| 1 | the selected scenario's own Then failed: `payload` is not `41`, a delivered receive result is not `value:` followed by the record's own `payload`, a send result is not `sent`, or a joined result is not `ok:` or `error:aj1-callee-failed-` followed by the record's own `payload` |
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
  affinity, or raced channel-or-timer waiting.
- Spawn-and-join is exercised only for a result-bearing `async def` spawned through its generated `.spawn`
  and joined through `RawCell.await`, with both the cell handle and the joined result un-ascribed in the
  machines under test and covering the `.ok` path and a throwing callee's `.error` path. Awaiting the public
  `Foo` name, joining a cell not produced by the spawn term in scope, and cancellation or affinity of a
  parked join are not asserted here.
- The record is the probe executable's own annotation. These outcomes can falsify the behavior they pin and
  cannot establish that the surface is adequate.
