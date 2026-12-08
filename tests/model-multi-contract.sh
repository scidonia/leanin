#!/usr/bin/env bash
#
# Behaviour check for the multi-carrier park transition: `Multi.park` is refused while the composition is
# stopping, so a stopped source returns no successor and the carrier's park flag does not move.
#
# The boundary is this invocation: it builds `LeanIn.Model.Multi`, writes a pure-model probe to a temporary
# local directory, runs that probe with `lake env lean --run`, and asserts on the records it printed. Nothing
# here calls a private function, reads a build log as evidence, or reaches the network.
#
# MM1 — one carrier. The probe parks carrier 0 of a fresh one-carrier `Multi.initial` state as its same-run
# affirmative control, then attempts the same park on a separate fresh state that went through the reachable
# `Multi.stop` transition. The control must be recognized through the same record shape and the same field
# detector as the stopped observation: `result=some` with `parked0_after=true` on the non-stopping state, and
# `result=none` with the flag false before and after on the stopped state. The control runs first, before the
# absence assertion, so a detector that cannot see a successful park reports itself rather than a refusal.
#
# MM2 — two carriers. The probe parks carrier 0 of a fresh two-carrier `Multi.initial` state as its same-run
# affirmative control, then stops that successor while carrier 1 is still unparked, and attempts carrier 1's
# park on the stopped composition. One probe variable supplies the target index for the park and for both
# `parkedAt` reads, and each record names that index, so the assertion binds `target=1`, the source's
# `stopping=true`, and carrier 1's flag false-before/false-after to one record. The control record goes
# through the same binder and the same field detector at `target=0`.
#
# A failure before the scenario's own assertion — the module did not build, the probe did not run, a record is
# absent, repeated or malformed, the affirmative control does not hold — is a setup error with exit 2. A
# scenario assertion that does not hold exits 1 with its own text, so the two are never confused. The watchdog
# only bounds an invocation so that a wait which never returns cannot hang the command forever; a bound expiry
# is reported as a defect of the invocation, never as a scenario result.
#
# Usage, from the repository root:
#   nix develop -c bash tests/model-multi-contract.sh MM1
#   nix develop -c bash tests/model-multi-contract.sh MM2
#   nix develop -c bash tests/model-multi-contract.sh MM1-MM2

set -uo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root" || {
  printf 'setup error: cannot enter %s\n' "$repo_root" >&2
  exit 2
}

# Seconds one invocation is allowed before it is bounded. Generous: they bound a hang, they do not budget a run.
watchdog_seconds="${LEANIN_MODEL_WATCHDOG:-300}"
build_watchdog_seconds="${LEANIN_MODEL_BUILD_WATCHDOG:-900}"

tmp="$(mktemp -d)" || {
  printf 'setup error: cannot create a temporary directory\n' >&2
  exit 2
}
cleanup() { rm -rf "$tmp"; }
trap cleanup EXIT

fail() {
  printf '%s\n' "$1" >&2
  shift
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 1
}

setup_error() {
  printf 'setup error: %s\n' "$1" >&2
  shift
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 2
}

# bounded <command...> — run the probe under the watchdog.
bounded() {
  timeout "$watchdog_seconds" "$@"
}

# bounded_build <command...> — run one build step under its own, longer bound.
bounded_build() {
  timeout "$build_watchdog_seconds" "$@"
}

# tokens <record> — the |-separated fields of a record, one per line, the final line newline terminated so a
# `read` loop delivers the last field instead of stopping at EOF without it.
tokens() {
  printf '%s\n' "$1" | tr '|' '\n'
}

# field <key> <record> — print the value of the record's single `key=` field. Exits nonzero when the key is
# absent, repeated or empty, so a value is never bound from a neighbouring field, from a repeat of the key, or
# from the tail of a longer one.
field() {
  local key="$1" rec="$2" tok n=0 val=""
  while IFS= read -r tok; do
    case "$tok" in
    "$key="*)
      n=$((n + 1))
      val="${tok#"$key="}"
      ;;
    esac
  done < <(tokens "$rec")
  [ "$n" -eq 1 ] && [ -n "$val" ] || return 1
  printf '%s' "$val"
}

# bound_field <variable> <key> <record> <what> — set <variable> to the record's single nonempty `key` value, or
# report a setup error naming <what>. It writes through `printf -v` rather than stdout so that a setup error
# here exits this shell instead of a command-substitution subshell.
bound_field() {
  local var="$1" key="$2" rec="$3" what="$4" val
  val="$(field "$key" "$rec")" ||
    setup_error "$what has no single nonempty $key field" "record: [$rec]"
  printf -v "$var" '%s' "$val"
}

# record_is <record> <field>... — true when <record> splits into exactly the named `key=value` fields, in that
# order, each nonempty and appearing once. An extra, missing, empty, reordered or duplicated field is rejected,
# so a near miss that keeps the expected tokens cannot pass.
record_is() {
  local rec="$1"
  shift
  local -a want=("$@")
  local tok n=0 k
  while IFS= read -r tok; do
    k="${want[$n]:-}"
    [ -n "$k" ] || return 1
    case "$tok" in
    "$k="?*) : ;;
    *) return 1 ;;
    esac
    n=$((n + 1))
  done < <(tokens "$rec")
  [ "$n" -eq "${#want[@]}" ]
}

# observation_body <check> <record> <name> — strip the record's own name and require exactly the four named
# fields in order, each nonempty and unique. A record that is absent, repeated or malformed never reached the
# detector, so it is a setup error, never an assertion result.
observation_body() {
  local check="$1" rec="$2" name="$3" body
  [ "${rec%%|*}" = "$name" ] ||
    setup_error "$check: expected the probe's [$name] record first, found [${rec%%|*}]" "record: [$rec]"
  body="${rec#*|}"
  record_is "$body" stopping result parked0_before parked0_after ||
    setup_error "$check: the probe's [$name] record is not the four named fields in order" "record: [$rec]"
  printf '%s' "$body"
}

# observe <check> <record> <name> — bind one observation's four fields to OBS_STOPPING, OBS_RESULT,
# OBS_BEFORE and OBS_AFTER. Both the affirmative control and the stopped observation go through this one
# binder, so neither can be recognized by a detector the other does not share.
observe() {
  local check="$1" rec="$2" name="$3" body
  body="$(observation_body "$check" "$rec" "$name")"
  bound_field OBS_STOPPING stopping "$body" "$check's [$name] record"
  bound_field OBS_RESULT result "$body" "$check's [$name] record"
  bound_field OBS_BEFORE parked0_before "$body" "$check's [$name] record"
  bound_field OBS_AFTER parked0_after "$body" "$check's [$name] record"
}

# MM1_DEFECTS — the fields of MM1's own assertion that did not hold, so the assertion reports all of them.
MM1_DEFECTS=()

# expect_field <check> <mode> <field> <expected> <actual> — the comparison every field of both observations
# goes through. In `control` mode a mismatch is a fixture defect: the detector cannot recognize a successful
# park, so the absence assertion that follows it would say nothing. In `assert` mode it is recorded against the
# check's own assertion.
expect_field() {
  local check="$1" mode="$2" key="$3" want="$4" got="$5"
  [ "$got" = "$want" ] && return 0
  if [ "$mode" = control ]; then
    setup_error "$check: the affirmative control is not recognized by this fixture's detector" \
      "$key: expected [$want], actual [$got]" \
      "the same detector must see a successful park and its flag before the stopped observation is asserted"
  fi
  MM1_DEFECTS+=("$key: expected [$want], actual [$got]")
}

# park_probe — the pure-model probe: one record for the fresh non-stopping control and one for the reachable
# stopped state, both computed by the model's own `Multi.park` and read back through `Multi.parkedAt`. The
# stopped source is a separate fresh state taken through `Multi.stop`, and `parked0_after` is read from the
# successor when one exists and from the still-unchanged source when there is none.
park_probe() {
  cat >"$tmp/park-probe.lean" <<'LEAN'
import LeanIn.Model.Multi

/-!
# Park probe: one carrier

Prints two records, each computed by the model's own `Multi.park` from a state built from `Multi.initial`:

```
<name>|stopping=<bool>|result=<none|some>|parked0_before=<bool>|parked0_after=<bool>
```

`parked0_before` is carrier `0`'s `Multi.parkedAt` on the source state. `parked0_after` is the same field on
the successor when the transition produced one, and on the still-unchanged source when it did not, so a
refused park can never be reported as a flag move.
-/

open LeanIn Model

abbrev State := Multi Nat 256

/-- The transition's outcome, without any payload: a successor exists or it does not. -/
def resultLabel : Option State → String
  | none => "none"
  | some _ => "some"

/-- Carrier `0`'s park flag on the state a transition left behind, or on the unchanged source when it left
none. -/
def parkedAfter (src : State) : Option State → Bool
  | none => src.parkedAt 0
  | some m' => m'.parkedAt 0

def observe (name : String) (src : State) (result : Option State) : String :=
  let head := s!"{name}|stopping={src.stopping}|result={resultLabel result}"
  let tail := s!"|parked0_before={src.parkedAt 0}|parked0_after={parkedAfter src result}"
  head ++ tail

def main : IO Unit := do
  let fresh : State := Multi.initial Nat 256 1
  IO.println (observe "control" fresh (fresh.park 0))
  let stopped : State := (Multi.initial Nat 256 1).stop
  IO.println (observe "stopped" stopped (stopped.park 0))
LEAN
}

# --- MM1 — a stopped composition refuses a carrier's park —————————————————————————————————————————————————————————
check_mm1() {
  local probe="$tmp/park-probe.lean" out="$tmp/park-probe.out" err="$tmp/park-probe.err"
  local status build_log="$tmp/park-build.log"
  local -a lines=()

  park_probe

  bounded_build lake build LeanIn.Model.Multi >"$build_log" 2>&1
  status=$?
  if [ "$status" -ne 0 ]; then
    if [ "$status" -eq 124 ]; then
      setup_error "MM1: the model module did not finish building within ${build_watchdog_seconds}s" \
        "invocation: timeout $build_watchdog_seconds lake build LeanIn.Model.Multi"
    fi
    setup_error "MM1: LeanIn.Model.Multi did not build" \
      "invocation: lake build LeanIn.Model.Multi (exit $status)" \
      "$(tail -n 20 "$build_log")"
  fi

  bounded lake env lean --run "$probe" >"$out" 2>"$err"
  status=$?
  if [ "$status" -ne 0 ]; then
    if [ "$status" -eq 124 ]; then
      setup_error "MM1: the park probe did not finish within ${watchdog_seconds}s" \
        "invocation: timeout $watchdog_seconds lake env lean --run $probe"
    fi
    setup_error "MM1: the park probe did not run" \
      "invocation: lake env lean --run $probe (exit $status)" \
      "$(tail -n 20 "$err")"
  fi

  mapfile -t lines <"$out"
  if [ "${#lines[@]}" -ne 2 ]; then
    setup_error "MM1: the park probe printed ${#lines[@]} records; exactly two are required, control then stopped" \
      "output: [$(printf '%s' "${lines[*]}")]"
  fi

  # The affirmative control first: the same observation shape and the same field detector must see a real park
  # on a non-stopping fresh state, so the absence assertion below is known to be able to recognize the marker.
  observe MM1-control "${lines[0]}" control
  expect_field MM1-control control stopping false "$OBS_STOPPING"
  expect_field MM1-control control result some "$OBS_RESULT"
  expect_field MM1-control control parked0_before false "$OBS_BEFORE"
  expect_field MM1-control control parked0_after true "$OBS_AFTER"

  # MM1's own Then: the reachable stopped state's park is refused and carrier 0's flag stays false.
  observe MM1 "${lines[1]}" stopped
  expect_field MM1 assert stopping true "$OBS_STOPPING"
  expect_field MM1 assert result none "$OBS_RESULT"
  expect_field MM1 assert parked0_before false "$OBS_BEFORE"
  expect_field MM1 assert parked0_after false "$OBS_AFTER"
  if [ "${#MM1_DEFECTS[@]}" -ne 0 ]; then
    fail "MM1: a park attempted from the reachable stopped state must be refused, and carrier 0 must stay unparked" \
      "${MM1_DEFECTS[@]}"
  fi

  printf 'MM1: fresh control result=some parked0_after=true; stopped state stopping=true result=none parked0_before=false parked0_after=false\n'
}

# --- MM2 — a stopped composition refuses the second carrier's park ———————————————————————————————————————————————————————

# observation_body_target <check> <record> <name> — strip the record's own name and require exactly the five
# named fields in order, each nonempty and unique. The target index is part of the record, so the park it
# describes and both flag reads cannot be bound to different carriers.
observation_body_target() {
  local check="$1" rec="$2" name="$3" body
  [ "${rec%%|*}" = "$name" ] ||
    setup_error "$check: expected the probe's [$name] record first, found [${rec%%|*}]" "record: [$rec]"
  body="${rec#*|}"
  record_is "$body" target stopping result parked_before parked_after ||
    setup_error "$check: the probe's [$name] record is not the five named fields in order" "record: [$rec]"
  printf '%s' "$body"
}

# observe_target <check> <record> <name> — bind one target observation's five fields to OBS_TARGET,
# OBS_STOPPING, OBS_RESULT, OBS_BEFORE and OBS_AFTER. Both MM2's affirmative control and its stopped
# observation go through this one binder, so neither can be recognized by a detector the other does not share.
observe_target() {
  local check="$1" rec="$2" name="$3" body
  body="$(observation_body_target "$check" "$rec" "$name")"
  bound_field OBS_TARGET target "$body" "$check's [$name] record"
  bound_field OBS_STOPPING stopping "$body" "$check's [$name] record"
  bound_field OBS_RESULT result "$body" "$check's [$name] record"
  bound_field OBS_BEFORE parked_before "$body" "$check's [$name] record"
  bound_field OBS_AFTER parked_after "$body" "$check's [$name] record"
}

# MM2_DEFECTS — the fields of MM2's own assertion that did not hold, so the assertion reports all of them.
MM2_DEFECTS=()

# expect_target_field <check> <mode> <field> <expected> <actual> — MM2's field comparison, holding MM1's
# contract: in `control` mode a mismatch is a fixture defect, so the absence assertion that follows it would
# say nothing; in `assert` mode it is recorded against MM2's own assertion.
expect_target_field() {
  local check="$1" mode="$2" key="$3" want="$4" got="$5"
  [ "$got" = "$want" ] && return 0
  if [ "$mode" = control ]; then
    setup_error "$check: the affirmative control is not recognized by this fixture's detector" \
      "$key: expected [$want], actual [$got]" \
      "the same detector must see a successful park and its flag before the stopped observation is asserted"
  fi
  MM2_DEFECTS+=("$key: expected [$want], actual [$got]")
}

# second_carrier_probe — the pure-model probe for MM2: one record for the fresh two-carrier control and one for
# the same trace after the reachable `Multi.stop`. The target index is one variable passed to `Multi.park` and
# to both `Multi.parkedAt` reads, and `parked_after` is read from the successor when one exists and from the
# still-unchanged source when there is none.
second_carrier_probe() {
  cat >"$tmp/second-carrier-probe.lean" <<'LEAN'
import LeanIn.Model.Multi

/-!
# Park probe: second carrier after stop

Prints two records, each computed by the model's own `Multi.park` on a two-carrier `Multi.initial` state:

```
<name>|target=<n>|stopping=<bool>|result=<none|some>|parked_before=<bool>|parked_after=<bool>
```

`target` is the one index passed to the park and to both `parkedAt` reads. `parked_before` is that carrier's
flag on the source state. `parked_after` is the same field on the successor when the transition produced one,
and on the still-unchanged source when it did not, so a refused park is never reported as a flag move.
-/

open LeanIn Model

abbrev State := Multi Nat 256

/-- The transition's outcome, without any payload: a successor exists or it does not. -/
def resultLabel : Option State → String
  | none => "none"
  | some _ => "some"

/-- `target`'s park flag on the state a transition left behind, or on the unchanged source when it left none.
-/
def parkedAfter (target : Nat) (src : State) : Option State → Bool
  | none => src.parkedAt target
  | some m' => m'.parkedAt target

/-- One record, with the same `target` supplying the park index and both `parkedAt` reads. -/
def observe (name : String) (target : Nat) (src : State) (result : Option State) : String :=
  let head := s!"{name}|target={target}|stopping={src.stopping}|result={resultLabel result}"
  let tail := s!"|parked_before={src.parkedAt target}|parked_after={parkedAfter target src result}"
  head ++ tail

def main : IO Unit := do
  let fresh : State := Multi.initial Nat 256 2
  match fresh.park 0 with
  | none => throw (IO.userError "MM2 setup: parking carrier 0 of the fresh two-carrier state returned none")
  | some parked =>
    IO.println (observe "control" 0 fresh (some parked))
    let stopped : State := parked.stop
    IO.println (observe "stopped" 1 stopped (stopped.park 1))
LEAN
}

# --- MM2 — a stopped composition refuses the second carrier's park ———————————————————————————————————————————————————————
check_mm2() {
  local probe="$tmp/second-carrier-probe.lean"
  local out="$tmp/second-carrier-probe.out" err="$tmp/second-carrier-probe.err"
  local status build_log="$tmp/second-carrier-build.log"
  local -a lines=()

  second_carrier_probe

  bounded_build lake build LeanIn.Model.Multi >"$build_log" 2>&1
  status=$?
  if [ "$status" -ne 0 ]; then
    if [ "$status" -eq 124 ]; then
      setup_error "MM2: the model module did not finish building within ${build_watchdog_seconds}s" \
        "invocation: timeout $build_watchdog_seconds lake build LeanIn.Model.Multi"
    fi
    setup_error "MM2: LeanIn.Model.Multi did not build" \
      "invocation: lake build LeanIn.Model.Multi (exit $status)" \
      "$(tail -n 20 "$build_log")"
  fi

  bounded lake env lean --run "$probe" >"$out" 2>"$err"
  status=$?
  if [ "$status" -ne 0 ]; then
    if [ "$status" -eq 124 ]; then
      setup_error "MM2: the park probe did not finish within ${watchdog_seconds}s" \
        "invocation: timeout $watchdog_seconds lake env lean --run $probe"
    fi
    setup_error "MM2: the park probe did not run" \
      "invocation: lake env lean --run $probe (exit $status)" \
      "$(tail -n 20 "$err")"
  fi

  mapfile -t lines <"$out"
  if [ "${#lines[@]}" -ne 2 ]; then
    setup_error "MM2: the park probe printed ${#lines[@]} records; exactly two are required, control then stopped" \
      "output: [$(printf '%s' "${lines[*]}")]"
  fi

  # The affirmative control first: the same record shape and the same target-parameterized detector must see
  # carrier 0's park on the fresh two-carrier state succeed and move carrier 0's flag, so the absence
  # assertion below is known to be able to recognize the marker at its own index.
  observe_target MM2-control "${lines[0]}" control
  expect_target_field MM2-control control target 0 "$OBS_TARGET"
  expect_target_field MM2-control control stopping false "$OBS_STOPPING"
  expect_target_field MM2-control control result some "$OBS_RESULT"
  expect_target_field MM2-control control parked_before false "$OBS_BEFORE"
  expect_target_field MM2-control control parked_after true "$OBS_AFTER"

  # MM2's own Then: after carrier 0's park and the composition's stop, carrier 1's park is refused and that
  # same carrier's flag is false before and after. The target comparison runs first, so every later field is
  # read as carrier 1's.
  observe_target MM2 "${lines[1]}" stopped
  expect_target_field MM2 assert target 1 "$OBS_TARGET"
  expect_target_field MM2 assert stopping true "$OBS_STOPPING"
  expect_target_field MM2 assert result none "$OBS_RESULT"
  expect_target_field MM2 assert parked_before false "$OBS_BEFORE"
  expect_target_field MM2 assert parked_after false "$OBS_AFTER"
  if [ "${#MM2_DEFECTS[@]}" -ne 0 ]; then
    fail "MM2: a park attempted at the unparked second carrier of the reachable stopped composition must be refused, and that carrier must stay unparked" \
      "${MM2_DEFECTS[@]}"
  fi

  printf 'MM2: fresh control target=0 result=some parked_after=true; stopped state target=1 stopping=true result=none parked_before=false parked_after=false\n'
}

# run_selection <selection> — every scenario named in the dash-separated selection, in order. A selection that
# names a scenario this fixture does not define is a setup error naming it, so an aggregate never reports a
# scenario it did not run.
run_selection() {
  local selection="$1" id
  local -a ids=()
  IFS='-' read -r -a ids <<<"$selection"
  for id in "${ids[@]}"; do
    case "$id" in
    MM1) check_mm1 ;;
    MM2) check_mm2 ;;
    *)
      setup_error "no scenario [$id] in this fixture" \
        "invocation: $(basename "$0") $selection" \
        "the defined scenarios are MM1, MM2"
      ;;
    esac
  done
}

if [ -z "${1:-}" ]; then
  printf 'usage: %s MM1|MM2|MM1-MM2\n' "${BASH_SOURCE[0]##*/}" >&2
  exit 2
fi

run_selection "$1"
