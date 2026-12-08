# Multi-carrier park contract

`Multi.park` is one carrier's park transition in `LeanIn/Model/Multi.lean`. Its condition requires the
carrier's own queue to be empty, its pinned lane to be empty, the shared inject to be empty, the composition
to be not stopping, and the carrier to be not already parked; when the condition holds it returns the state
with that carrier's flag set, and otherwise `none`. This page records the behavior check for the stopping
conjunct and what that check does and does not observe.

The check is a pure-model probe. It builds `LeanIn.Model.Multi`, writes a Lean probe that calls the model's
own transitions, runs the probe with `lake env lean --run`, and asserts on the records it printed. It does not
read a build log as evidence, call a private function, reach the network, or observe a live clock.

## The boundary

The boundary is one invocation of the fixture command. Nothing inside the probe is the subject of an
assertion by name: the scenario's `When` is the maintainer running

```
nix develop -c bash tests/model-multi-contract.sh MM1
```

and the `Then` is a relation over the records that invocation printed.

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

## Detector and control

Both records go through the same binder: exactly four fields, in order, each nonempty and appearing once, and
each value taken from its own named field. Nothing is asserted by token presence in concatenated output, so a
neighbouring field's value cannot stand in for another.

The control runs first and on a non-stopping state. It exists so the detector is shown to recognize a real
successful park — `result=some` with the flag moving to `true` — before the stopped state's absence is
asserted. A control that does not hold means the detector cannot see the marker it is asked to find, and the
absence assertion would then be uninformative; that is reported as a setup error, not as the scenario's
result.

The `stopping` conjunct is load-bearing. A stopped source that still returns a successor makes the stopped
record read `result=some`, and — because the successor has the carrier's flag set — `parked0_after=true`. Both
fields disagree with the assertion, and the check reports them together.

## Exit codes

- **0** — the control and MM1 both hold.
- **1** — MM1's own assertion does not hold; the failing field, its expected value and its observed value are
  printed.
- **2** — a failure before the assertion: the module did not build, the probe did not run, the records are
  absent, repeated or malformed, the affirmative control did not hold, or the watchdog bounded an invocation.
  These never occur as an assertion result, and an assertion failure never exits 2.

## Running

From the repository root, inside the dev shell:

```
nix develop -c bash tests/model-multi-contract.sh MM1
```

`LEANIN_MODEL_WATCHDOG` bounds the probe invocation (default 300 s) and `LEANIN_MODEL_BUILD_WATCHDOG` bounds
the build (default 900 s). Each bound is a defect of the invocation when it expires, not a scenario result.

A selection naming a scenario this fixture does not define exits 2 and names it, so an aggregate command never
reports a scenario it did not run.

## Limits

This check observes two transitions of the pure model at one carrier: a park granted from a fresh state and a
park refused from a reachable stopped state. It does not prove the universal statement that no stopped state
admits a park — `park_none_of_stopping` carries that — and it says nothing about the runtime, the Scheduler
projection, or any concrete schedule. A green run means these two records had these values at this revision;
the theorem is what generalizes it.

The probe reads `Multi.park` and `Multi.parkedAt` as production defines them; it does not restate the park
condition, so a change to the condition changes what the probe observes.
