# Multi-carrier park contract

`Multi.park` is one carrier's park transition in `LeanIn/Model/Multi.lean`. Its condition requires the
carrier's own queue to be empty, its pinned lane to be empty, the shared inject to be empty, the composition
to be not stopping, and the carrier to be not already parked; when the condition holds it returns the state
with that carrier's flag set, and otherwise `none`. This page records the behavior check for the stopping
conjunct and what that check does and does not observe.

The check is a pure-model probe. It builds `LeanIn.Model.Multi`, writes a Lean probe per scenario that calls
the model's own transitions, runs the probe with `lake env lean --run`, and asserts on the records it printed.
It does not read a build log as evidence, call a private function, reach the network, or observe a live clock.

## The boundary

The boundary is one invocation of the fixture command. Nothing inside a probe is the subject of an assertion
by name: a scenario's `When` is the maintainer running the fixture for that scenario — `MM1`, `MM2`, or the
aggregate `MM1-MM2` — and its `Then` is a relation over the records that invocation printed.

## MM1 — a stopped composition refuses a carrier's park

The probe builds two independent one-carrier `Multi.initial` states and prints one record per transition:

```
<name>|stopping=<bool>|result=<none|some>|parked0_before=<bool>|parked0_after=<bool>
```

`parked0_before` is carrier `0`'s `Multi.parkedAt` on the source state. `parked0_after` is the same field on
the successor when the transition produced one, and on the still-unchanged source when it did not, so a
refused park is never reported as a flag move. `result` records only whether a successor exists.

1. **`control`** — a fresh `Multi.initial Nat 256 1`, parked at carrier `0`. The record must read
   `stopping=false`, `result=some`, `parked0_before=false`, `parked0_after=true`.
2. **`stopped`** — a second fresh `Multi.initial Nat 256 1` taken through `Multi.stop`, parked at carrier `0`.
   The record must read `stopping=true`, `result=none`, `parked0_before=false`, `parked0_after=false`.

The stopped source is the reachable state `Multi.Reachable.stop` follows from `Multi.Reachable.init`, so the
absence assertion is about a state the model reaches rather than one filled in by hand.

## MM2 — a stopped composition refuses the second carrier's park

The probe builds one fresh two-carrier `Multi.initial Nat 256 2` and prints one record per transition. Each
record names the target index that supplied both the park and the flag reads:

```
<name>|target=<n>|stopping=<bool>|result=<none|some>|parked_before=<bool>|parked_after=<bool>
```

`target` is the single index behind a record: one probe variable is passed to `Multi.park` and to both
`Multi.parkedAt` reads, so a record cannot bind one carrier's transition to another carrier's flag.
`parked_before` is that carrier's flag on the source state, and `parked_after` is the same field on the
successor when the transition produced one and on the still-unchanged source when it did not.

1. **`control`** — the fresh state's park at carrier `0`. The record must read `target=0`, `stopping=false`,
   `result=some`, `parked_before=false`, `parked_after=true`.
2. **`stopped`** — the control's successor, stopped by `Multi.stop` with carrier `1` still unparked, parked at
   carrier `1`. The record must read `target=1`, `stopping=true`, `result=none`, `parked_before=false`,
   `parked_after=false`.

The stopped source is reachable by the model's own transitions: `Multi.Reachable.init` gives the two-carrier
fresh state, its successful park at carrier `0` is the control record, and `Multi.Reachable.stop` reaches the
composition the second record attempts. Carrier `0` stays parked for the whole trace, so carrier `1` is the
only carrier the second record's attempt could still move.

The `target` field is compared first, before the stopping flag and the false-before/false-after pair, so the
record's transition result, its source flag and its own carrier's flag are asserted as one record at index
`1`. A target other than `1` therefore fails the assertion rather than silently checking a different carrier.

The `stopping` conjunct is load-bearing here too. A stopped source that still returns a successor for carrier
`1` sets that carrier's flag, so the stopped record reads `result=some` and `parked_after=true`; the check
reports both fields together.

## Detector and control

Each scenario's records go through one binder for that scenario. MM1's binder takes exactly four fields,
MM2's exactly five with the target index first, in order, each nonempty and appearing once, and each value
taken from its own named field. Nothing is asserted by token presence in concatenated output, so a
neighbouring field's value cannot stand in for another.

The control runs first and on a non-stopping state. It exists so the detector is shown to recognize a real
successful park — `result=some` with the flag moving to `true` — before the stopped state's absence is
asserted. A control that does not hold means the detector cannot see the marker it is asked to find, and the
absence assertion would then be uninformative; that is reported as a setup error, not as the scenario's
result.

The `stopping` conjunct is load-bearing. If the stopped source still returns a successor, the record reads
`result=some`, and the selected carrier's post-transition parked flag is `true`. Both the result and that flag
disagree with the assertion, and the check reports them together.

## Exit codes

- **0** — every selected scenario's control and assertion hold.
- **1** — a selected scenario's own assertion does not hold; the failing fields, their expected values and
  their observed values are printed.
- **2** — a failure before the assertion: the module did not build, a probe did not run, the records are
  absent, repeated or malformed, an affirmative control did not hold, or the watchdog bounded an invocation.
  These never occur as an assertion result, and an assertion failure never exits 2.

## Running

From the repository root, inside the dev shell:

```
nix develop -c bash tests/model-multi-contract.sh MM1
nix develop -c bash tests/model-multi-contract.sh MM2
nix develop -c bash tests/model-multi-contract.sh MM1-MM2
```

Each scenario sets up its own state and prints its own records; the aggregate runs the named scenarios in
order and is not a second contract with different assertions.

`LEANIN_MODEL_WATCHDOG` bounds the probe invocation (default 300 s) and `LEANIN_MODEL_BUILD_WATCHDOG` bounds
the build (default 900 s). Each bound is a defect of the invocation when it expires, not a scenario result.

A selection naming a scenario this fixture does not define exits 2 and names it, so an aggregate command never
reports a scenario it did not run.

## Limits

This check observes the park transition of the pure model on two reachable traces: MM1 a park granted from a
fresh one-carrier state and a park refused from its stopped successor, MM2 a park granted at carrier `0` of a
fresh two-carrier state followed by a park refused at carrier `1` of its stopped successor. It does not prove
the universal statement that no stopped state admits a park — `park_none_of_stopping` carries that — and it
says nothing about the runtime, the Scheduler projection, or any concrete schedule. A green run means these
records had these values at this revision; the theorem is what generalizes it.

The probe reads `Multi.park` and `Multi.parkedAt` as production defines them; it does not restate the park
condition, so a change to the condition changes what the probe observes.
