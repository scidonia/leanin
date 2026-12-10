# Live clock cancellation — behaviour check

`Clock.live.sleep` arms its fire on the loop's own timing wheel. A cancelled sleep's fire is inert, so the wheel
entry can only be cleared by the retirement the arm returned: a cancelled sleep that drops it leaves a live timer
on the loop that can never do anything. The cost is the next user of that loop's time base — a harness clock's
first arm is refused while a live deadline is still queued or wheeled there, with the loop unable to say the
deadline is dead.

The check here drives the public runtime and clock APIs from a standalone LeanIn application and reads the
events that application's own client recorded, so nothing below asserts an internal call, a pending timer or an
elapsed time.

```sh
nix develop -c bash tests/clock-live-cancel-contract.sh CL1
```

The fixture is `tests/clock-live-cancel-contract.sh`, and the caller it builds is
`tests/clock-live-cancel-contract.lean`. The fixture compiles and links the caller rather than interpreting it:
`lake env lean --run` cannot resolve the socket shim's native loop-context entry points, which a real
`withCarrierLoop` loop needs, so the library's static artifact is a build and link input beside the
`LeanIn.Runtime.Clock` target. Building is a setup step, not part of the observation.

A failure before the scenario's own assertion — the library, the caller or its link did not build, the record is
absent, repeated or malformed, or the detector's own controls do not hold — is reported as a setup error with
exit 2, separately from a scenario assertion, which exits 1. A bounded wait is never the scenario's result.

## CL1 — a cancelled live sleep retires its timer

**Actor.** A standalone LeanIn application caller using the public runtime and clock APIs: it enters through
`Runtime.withCarrierLoop`, runs its one step through `Runtime.runOn`, and spawns and cancels through the public
`Task.Async` handles.

**Boundary.** One invocation of `nix develop -c bash tests/clock-live-cancel-contract.sh CL1`, which builds the
`LeanIn.Runtime.Clock` target, builds and links the caller, runs it, and reads the single `CL1|` record it
printed. The caller enters through `Runtime.withCarrierLoop`/`Runtime.runOn`; it never inspects a timer queue and
never calls an `Io` timer operation.

**Given.** One fresh single-worker runtime executor, one `Runtime.Hooks.new` value for `Clock.live`, one fresh
`Runtime.HarnessClock`, and one `withCarrierLoop` loop that stays alive through both clock operations. The parent
keeps the spawned sleeper's handle and gives it to the single cancellation actor. A test-local mutex-guarded
recorder hands out sequence numbers at the sites that actually run: after the live sleep's step returns,
immediately before the cancellation, after the cancellation returns, and after the public harness arm returns or
throws. A one-shot `IO.Promise` pair is the only coordination: the armed promise is resolved after the sleep
step has returned, and the release promise is resolved by the cancellation actor once the cancellation is done,
so the loop's driver stays inside the caller's step while the cancellation runs.

**When.** Inside the caller's `Runtime.runOn` computation it spawns one child through public `Task.Async.spawn`
whose wrapper runs `Clock.live.sleep` for 60 seconds. The wrapper marks the arm only after the returned sleep
computation's public `Async.step` has returned — so the timer was armed — and then waits on the release promise
without returning control to the loop. A separate, single-purpose `IO.asTask` actor waits on the armed promise,
marks the cancellation start, calls the public `Task.cancel` on that sleeper with `Runtime.sharedPush e`, marks
the cancellation's completion, and only then resolves the release promise. The caller awaits the sleeper through
the same `Runtime.runOn`, and after the await returns it calls `scheduleCancel` on
`Runtime.HarnessClock.clock hc` — on the loop that is still the `withCarrierLoop` loop — retiring the returned
timer on success.

**Then.** The caller emits one structured `CL1` record whose fields are `armSeq`, `cancelStartSeq`,
`cancelDoneSeq`, `harnessAttemptSeq` and `harnessResult`, each taken from the recorder's own field. The fixture
rejects a missing, repeated, empty or extra field, requires `armSeq < cancelStartSeq < cancelDoneSeq <
harnessAttemptSeq`, and requires `harnessResult=ok`: the same loop carried a live deadline when the cancellation
ran, and its first public harness arm returned afterwards.

The detector is exercised inside the same invocation: it accepts a well-formed record and rejects nine near
misses — a cancellation ordered before the arm mark, a harness attempt between the cancellation and its
completion, equal sequence numbers, a refused arm, a missing field, a repeated field, a reordered field, an
empty sequence number, and a record with no result. Every near miss is built from the record syntax and the
expectation, never from the caller's output, and a control that does not hold is a fixture defect rather than
this `Then`.

**Why.** Marking the arm before the sleep step would not show that the timer exists when the cancellation runs,
and a cancellation that outpaced the arm would tell the same story as a retirement that never happened. Here the
mark follows the step's successful return, and the loop's driver stays inside the wrapper until the cancellation
has completed, so a refusal cannot disappear through a timer firing first. A cancelled sleep that retires its
timer leaves the loop's time base free, so the harness arm returns; one that drops the retirement leaves the
deadline queued or wheeled, and the arm is refused. The refusal the caller catches is recorded as `refused` and
the fixture's own `Then` fails with the arm's own text; any other failure of the caller is not caught, and its
nonzero status is a setup error rather than a result.

Nothing here asserts a fire, a timer count read from the loop, or an elapsed duration: the harness arm's return
is the observation, and the sequence numbers are the client's own annotations at its own event sites. The
watchdog only bounds the invocation; a bound expiry is a defect of the invocation, not a result.

## CL2 — a value-winning timeout retires its cancelled deadline

**Actor.** A standalone LeanIn application caller using the public runtime and clock APIs: it enters through
`Runtime.withCarrierLoop`, runs each step through `Runtime.runOn`, races a computation against a deadline
through `Runtime.withTimeout`, and arms through `Runtime.HarnessClock.clock`.

**Boundary.** One invocation of `nix develop -c bash tests/clock-live-cancel-contract.sh CL2`, which builds the
`LeanIn.Runtime.Clock` target, builds and links the same caller, runs it, and reads the single `CL2|` record it
printed. The selected case extends the CL1 caller pattern without changing CL1's outcome; it never inspects a
timer queue and never calls an `Io` timer operation.

**Given.** The primary operation has one fresh single-worker executor, one `Runtime.Hooks.new` value for
`Clock.live`, one fresh `Runtime.HarnessClock`, and one `withCarrierLoop` loop. On that loop,
`Runtime.withTimeout (Runtime.Clock.live hooks)` races an immediate value-producing computation against a
60,000 ms deadline, and the caller proceeds to the harness arm only after the public result is `some`, so the
timer was cancelled by the computation-wins path. The first `Runtime.HarnessClock.clock hc` arm on this loop is
`scheduleCancel` with a 10 ms offset, and the caller retires it on success. The control uses a separate fresh
executor, a fresh `withCarrierLoop` loop, fresh hooks and harness clock, and a fresh unset cancellation token.

**When.** Inside the primary `Runtime.runOn` computation the caller performs the computation-wins
`Runtime.withTimeout` and then makes the first public harness arm from that same computation on that same
loop. In the independent control loop it calls public `Clock.live.scheduleCancel` with a 60,000 ms offset, the
fresh unset token, and no-op fire and cancellation actions, leaves the returned retirement uncalled, attempts
the first public harness arm there with a 10 ms offset, and then retires the live deadline. A harness timer is
retired only if the unexpected success path armed one.

**Then.** The caller emits exactly one `CL2|` record with exactly the fields `cancelledWinnerArm` and
`liveTimerControl`, each bound to its named public harness arm. The fixture rejects a missing, repeated, empty
or extra field and requires `cancelledWinnerArm=ok` — the arm after the computation-winning `withTimeout` on
the primary loop returned — and `liveTimerControl=refused` — the arm while the separately scheduled timer's
fresh token remained unset on the control loop was refused. A refused primary arm is recorded as `refused` and
fails this `Then`; the control's refusal is required.

The detector is exercised inside the same invocation: it accepts a well-formed record and rejects seven near
misses — a refused primary arm, a live-timer control that succeeded, either field alone, a repeated field, a
reordered record, and an empty value. Every near miss is built from the record syntax and the expectation,
never from the caller's output, and a control that does not hold is a fixture defect rather than this `Then`.

**Why.** A deadline an early-returning `withTimeout` cancelled can only fire inert, so leaving it queued or
wheeled blocks every later user of that loop's time base for no behavior; a deadline whose token is still
unset is genuinely live, and installing a harness clock over it would order it against a reading it was never
measured on.

Nothing here asserts a timeout result beyond the setup precondition, a timer count, a fire, a cancellation
callback count, private state, a clock reading, a wall-clock duration, or error text. The two public arm
outcomes are the observation, and the watchdog only bounds the invocation.
