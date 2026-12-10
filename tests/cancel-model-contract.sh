#!/usr/bin/env bash
#
# Cancellation-model differential contract: one deterministic public-runtime script per case is recorded by
# `lake exe controls --cancel-model CMn`, and a pure Lean oracle (`LeanIn/Test/CancelModel.lean`, fed those
# rows on stdin) independently projects the same steps. Runtime rows are event-scoped: each carries the
# trace metadata and only the measured values its event produces. The shell pairs rows by case and step,
# validates every row against its event's exact schema, and compares only the case's differential keys.
# Model-only state stays on the model rows, a carried control value is never model agreement, and each
# behavior-bearing runtime observation has its own direct Then or affirmative control.
#
# Select one case, from the repository root:
#   nix develop -c bash tests/cancel-model-contract.sh CM1
#   nix develop -c bash tests/cancel-model-contract.sh CM2
#   nix develop -c bash tests/cancel-model-contract.sh CM3
#   nix develop -c bash tests/cancel-model-contract.sh CM4
#
# No argument selects CM1.
#
# Exit status:
#   0  every differential key agrees on every step whose event carries it, every runtime field is a
#      measured observation, and the case's affirmative and direct runtime controls hold;
#   1  the case's own behavioral Then: a differential key disagrees, a CM1 `cancel-await`/`observe` or CM3
#      `observe` awaitResult is not `userError`, an `awaitError` is not the exact supplied
#      `userError:<message>`, a CM2 re-read does not preserve the first result kind, a CM2 direct-root
#      observation's early or late settlement/value pair is not the completion-before-cell-write relation,
#      a CM4 no-claim return is not `.ok ()` or its row counts a waiter delivery, a CM4 target delivery count
#      is nonzero before the take or not exactly one after the sentinel drain, the delivery does not carry
#      the token the caller claimed under or the context it parked under, the measured cleanup result is
#      not `ok`, or a CM4 model claim/park/publish binding is wrong;
#   2  setup or infrastructure: the record mode or oracle could not run, a row is malformed, missing,
#      duplicated or not its event's exact schema, the case's event script did not hold, a runtime row
#      reporting `unavailable`, a differential-key mutation control or the CM4 model-only `cleanupPoll`
#      control failed, a CM2 direct-root registration did not return a root observer id, a CM4 measured
#      route counter or ordinary-step/cancelled-step control failed, or the CM4 barrier did not hold.
#
# `unavailable` is not a case observation: CM4 records every field on its one record path, so a runtime
# row reporting it is setup (exit 2), never a comparison, a red or a prerequisite. `-` means the field
# does not apply to that step. No scenario reaches a network service, a language model or a live clock.

set -uo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root" || {
  printf 'setup error: cannot enter %s\n' "$repo_root" >&2
  exit 2
}

setup_error() {
  printf 'setup error: %s\n' "$1" >&2
  shift
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 2
}

field() {
  printf '%s\n' "$1" | tr '|' '\n' | sed -n "s~^$2=~~p" | head -n 1
}

# `case` is selector metadata, not one of the row's fields; it is checked against the selector.
keys_of() {
  printf '%s' "${1#cm|case=$2|}" | awk -F'|' '{
    for (i = 1; i <= NF; i++) { split($i, a, "="); printf "%s%s", (i > 1 ? " " : ""), a[1] }
    printf "\n"
  }'
}

# The trace metadata every row carries, in order. `token` is a carried trace identity for CM1-CM3; on CM4
# the `claim` row carries the observed cancellation-token identity and the other rows carry `-`.
trace_keys="token step event finalizer"

# The case's script: its events, in step order, once each. An event outside its case's script is setup.
case_script() {
  case "$1" in
    CM1) printf '%s' "ordinary-spawn ordinary-await cancel-spawn start cancel cancel-await observe" ;;
    CM2) printf '%s' "spawn await-error late-cancel sentinel-spawn sentinel-await re-read" ;;
    CM3) printf '%s' "spawn start cancel observe" ;;
    CM4) printf '%s' "no-claim-return claim waiter-park take/publish" ;;
    *) return 1 ;;
  esac
}

# The measured runtime keys an event carries, after the trace metadata. The runtime schema is event-scoped:
# a key an event does not measure is absent from its row, not `-`.
event_keys() {
  local scenario="$1" event="$2" keys
  case "$scenario" in
    CM1)
      case "$event" in
        ordinary-spawn | ordinary-await | cancel-spawn | start | cancel)
          keys="settlements normalSettlements" ;;
        cancel-await)
          keys="settlements normalSettlements awaitResult awaitError" ;;
        observe)
          keys="settlements normalSettlements awaitResult" ;;
        *) return 1 ;;
      esac
      ;;
    CM2)
      case "$event" in
        spawn)
          keys="failedFinalizerCount" ;;
        await-error)
          keys="failedFinalizerCount cleanup cause awaitError ordinaryCell" ;;
        late-cancel)
          keys="failedFinalizerCount cleanup" ;;
        sentinel-spawn | sentinel-await)
          keys="failedFinalizerCount cleanup sentinelProgress" ;;
        re-read)
          keys="failedFinalizerCount cleanup cause awaitError ordinaryCell lateCancelNoOp sentinelProgress" ;;
        *) return 1 ;;
      esac
      ;;
    CM3)
      case "$event" in
        spawn | start | cancel)
          keys="cleanupCount" ;;
        observe)
          keys="cleanupCount awaitResult awaitError" ;;
        *) return 1 ;;
      esac
      ;;
    CM4)
      case "$event" in
        no-claim-return)
          keys="noCancelAwaitCleanup waiterDeliveries" ;;
        claim)
          keys="waiterDeliveries" ;;
        waiter-park)
          keys="routeTableContext waiterDeliveries" ;;
        take/publish)
          keys="waiterDeliveries waiterToken routeTableContext cleanup" ;;
        *) return 1 ;;
      esac
      ;;
    *) return 1 ;;
  esac
  printf '%s' "$keys"
}

# The state the oracle projects on top of the event's runtime keys. Model-only: no runtime row carries it,
# and the comparator neither compares nor mutates it.
model_only_keys() {
  case "$1" in
    CM1) printf '%s' "dispatch cleanup cause pending milestone cell startCount accountCount" ;;
    CM2) printf '%s' "dispatch pending milestone cell ownership accessor" ;;
    CM3) printf '%s' "dispatch cleanup cause pending milestone cell preSettlement observerMilestone" ;;
    CM4) printf '%s' "dispatch cause pending milestone cell cleanupPoll" ;;
    *) return 1 ;;
  esac
}

runtime_keys() {
  local scenario="$1" event="$2" extras
  extras="$(event_keys "$scenario" "$event")" || return 1
  printf '%s %s' "$trace_keys" "$extras"
}

expected_keys() {
  local schema="$1" scenario="$2" event="$3" keys model_only
  keys="$(runtime_keys "$scenario" "$event")" || return 1
  case "$schema" in
    runtime) printf '%s' "$keys" ;;
    model)
      model_only="$(model_only_keys "$scenario")" || return 1
      printf '%s %s' "$keys" "$model_only"
      ;;
    *) return 1 ;;
  esac
}

# The differential set: only fields the runtime measures and the model computes independently. Nine keys
# total: CM1 one, CM2 five, CM3 one, CM4 two. Every other runtime field is carried trace metadata, a
# runtime-only control the oracle echoes, or model-only state.
diff_keys() {
  case "$1" in
    CM1) printf '%s' "settlements" ;;
    CM2) printf '%s' "failedFinalizerCount cleanup cause ordinaryCell lateCancelNoOp" ;;
    CM3) printf '%s' "cleanupCount" ;;
    CM4) printf '%s' "waiterDeliveries cleanup" ;;
    *) return 1 ;;
  esac
}

diff_key_size() {
  case "$1" in
    CM1) printf '%s' 1 ;;
    CM2) printf '%s' 5 ;;
    CM3) printf '%s' 1 ;;
    CM4) printf '%s' 2 ;;
    *) return 1 ;;
  esac
}

count_keys() {
  local key n=0
  for key in $1; do n=$((n + 1)); done
  printf '%s' "$n"
}

# The differential keys that this event's runtime schema actually carries.
event_diff_keys() {
  local scenario="$1" event="$2" key schema out=""
  schema=" $(runtime_keys "$scenario" "$event") " || return 1
  for key in $(diff_keys "$scenario"); do
    case "$schema" in
      *" $key "*) out="$out $key" ;;
    esac
  done
  printf '%s' "${out# }"
}

# Replace one field's value in a record. Used only by the projection and model-only controls, on a model row.
mutate_field() {
  printf '%s\n' "$1" | awk -v k="$2" -v n="$3" 'BEGIN { FS = OFS = "|" } {
    for (i = 1; i <= NF; i++) { split($i, a, "="); if (a[1] == k) { $i = k "=" n } }
    print
  }'
}

last_row() {
  printf '%s\n' "$1" | while IFS= read -r rec; do
    [ -n "$rec" ] || continue
    printf '%s\t%s\n' "$(field "$rec" step)" "$rec"
  done | sort -n -k1,1 | tail -n 1 | cut -f2-
}

# The same rows in step order, for callers that must observe a transition across steps.
rows_by_step() {
  printf '%s\n' "$1" | while IFS= read -r rec; do
    [ -n "$rec" ] || continue
    printf '%s\t%s\n' "$(field "$rec" step)" "$rec"
  done | sort -n -k1,1 | cut -f2-
}

row_at() {
  printf '%s\n' "$1" | grep "|step=${2}|" | head -n 1
}

# Compare two records on the given keys. Prints one `key<TAB>left<TAB>right` line per disagreement.
# Returns 1 when any measured field disagrees, 2 when either row reports `unavailable`, 0 otherwise.
disagreements() {
  local keys="$3" key left right n=0
  for key in $keys; do
    left="$(field "$1" "$key")"
    right="$(field "$2" "$key")"
    if [ "$left" = "unavailable" ]; then
      printf 'malformed\t%s\truntime reported unavailable\n' "$key"
      return 2
    fi
    if [ "$right" = "unavailable" ]; then
      printf 'malformed\t%s\tmodel reported unavailable\n' "$key"
      return 2
    fi
    if [ "$left" = "-" ] && [ "$right" = "-" ]; then continue; fi
    if [ "$left" != "$right" ]; then
      printf '%s\t%s\t%s\n' "$key" "$left" "$right"
      n=$((n + 1))
    fi
  done
  [ "$n" -eq 0 ]
}

runtime_rows=""
model_rows=""
runtime_output=""
runtime_steps=""

# The oracle imports the pure model, which the `controls` executable does not link, so the model module
# must exist as an olean before the oracle runs. A slow or failed build is infrastructure, never a case
# verdict.
build_model_dependency() {
  local status=0 combined
  combined="$(timeout "${CM_WATCHDOG:-1800}" lake build LeanIn.Model.Cancel 2>&1)" || status=$?
  if [ "$status" -eq 124 ]; then
    setup_error "the model dependency build did not finish within ${CM_WATCHDOG:-1800}s" "$combined"
  fi
  if [ "$status" -ne 0 ]; then
    setup_error "the model dependency build failed (exit ${status}) before any comparison" "$combined"
  fi
}

run_runtime() {
  local scenario="$1" status=0 combined
  combined="$(timeout "${CM_WATCHDOG:-1800}" lake exe controls --cancel-model "$scenario" 2>&1)" || status=$?
  if [ "$status" -eq 124 ]; then
    setup_error "$scenario: the runtime record mode did not finish within ${CM_WATCHDOG:-1800}s" "$combined"
  fi
  if [ "$status" -ne 0 ]; then
    setup_error "$scenario: the runtime record mode exited $status before any comparison" "$combined"
  fi
  if ! grep -qx 'controls for the bridge axioms' <<<"$combined"; then
    setup_error "$scenario: the runtime executable did not print its baseline header" "$combined"
  fi
  runtime_output="$combined"
  runtime_rows="$(grep "^cm|case=${scenario}|" <<<"$combined" || true)"
  if [ -z "$runtime_rows" ]; then
    setup_error "$scenario: the runtime record mode printed no cm| record" "$combined"
  fi
}

run_oracle() {
  local scenario="$1" status=0 combined
  combined="$(printf '%s\n' "$runtime_rows" |
    timeout "${CM_WATCHDOG:-1800}" lake env lean --run LeanIn/Test/CancelModel.lean -- "$scenario" 2>&1)" || status=$?
  if [ "$status" -eq 124 ]; then
    setup_error "$scenario: the model oracle did not finish within ${CM_WATCHDOG:-1800}s" "$combined"
  fi
  if [ "$status" -ne 0 ]; then
    setup_error "$scenario: the model oracle exited $status" "$combined"
  fi
  model_rows="$(grep "^cm|case=${scenario}|" <<<"$combined" || true)"
  if [ -z "$model_rows" ]; then
    setup_error "$scenario: the model oracle printed no cm| record" "$combined"
  fi
}

validate_row() {
  local scenario="$1" schema="$2" rec="$3" event expected actual field_text finalizer
  if [ "$(field "$rec" case)" != "$scenario" ]; then
    setup_error "$scenario: the record's case selector is [$(field "$rec" case)]" "record=[$rec]"
  fi
  event="$(field "$rec" event)"
  expected="$(expected_keys "$schema" "$scenario" "$event")" ||
    setup_error "$scenario: the record's event [${event}] is not the case's script" "record=[$rec]"
  actual="$(keys_of "$rec" "$scenario")"
  if [ "$actual" != "$expected" ]; then
    setup_error "$scenario: the record's fields are [${actual}], not its event's [${expected}]" \
      "record=[$rec]"
  fi
  finalizer="$(field "$rec" finalizer)"
  case "$finalizer" in
    '' | *[!0-9]*)
      setup_error "$scenario: the record's finalizer [${finalizer}] is not a number" "record=[$rec]" ;;
  esac
  # Fields are separated by `|` only; a value may contain spaces (CM4's `.ok ()` does).
  while IFS= read -r field_text; do
    case "$field_text" in
      *=?*) ;;
      *) setup_error "$scenario: the record has an empty field [${field_text}]" "record=[$rec]" ;;
    esac
  done < <(printf '%s' "${rec#cm|case=${scenario}|}" | tr '|' '\n')
}

# The side's events, in step order, must be exactly the case's script.
check_event_script() {
  local scenario="$1" side="$2" rows="$3" order actual
  order="$(case_script "$scenario")"
  actual="$(while IFS= read -r rec; do
    [ -n "$rec" ] || continue
    printf '%s\t%s\n' "$(field "$rec" step)" "$(field "$rec" event)"
  done <<<"$rows" | sort -n -k1,1 | cut -f2- | tr '\n' ' ' | sed 's/ $//')"
  if [ "$actual" != "$order" ]; then
    setup_error "$scenario: the ${side} events [${actual}] are not the case's script [${order}]"
  fi
}

# Runtime rows are validated before any model build: row syntax, each row's exact event key set, numeric
# and unique steps, and the full ordered event script. A malformed runtime side is setup.
validate_runtime_rows() {
  local scenario="$1" rec step rt_steps=""
  while IFS= read -r rec; do
    [ -n "$rec" ] || continue
    validate_row "$scenario" runtime "$rec"
    step="$(field "$rec" step)"
    case "$step" in
      '' | *[!0-9]*) setup_error "$scenario: the record's step [${step}] is not a number" "record=[$rec]" ;;
    esac
    rt_steps="$rt_steps $step"
  done <<<"$runtime_rows"
  if [ -n "$(printf '%s\n' $rt_steps | sort -n | uniq -d)" ]; then
    setup_error "$scenario: duplicate runtime step(s)"
  fi
  check_event_script "$scenario" runtime "$runtime_rows"
  runtime_steps="$rt_steps"
}

# Model rows are validated after the oracle runs: the exact model schema, numeric and unique steps that
# match the runtime side's, and the same ordered event script.
validate_model_rows() {
  local scenario="$1" rec step event key model_steps=""
  while IFS= read -r rec; do
    [ -n "$rec" ] || continue
    validate_row "$scenario" model "$rec"
    event="$(field "$rec" event)"
    for key in $(expected_keys model "$scenario" "$event"); do
      if [ "$(field "$rec" "$key")" = "unavailable" ]; then
        setup_error "$scenario: the model row reports unavailable for [${key}]" "record=[$rec]"
      fi
    done
    step="$(field "$rec" step)"
    case "$step" in
      '' | *[!0-9]*)
        setup_error "$scenario: the model row's step [${step}] is not a number" "record=[$rec]" ;;
    esac
    model_steps="$model_steps $step"
  done <<<"$model_rows"
  if [ -n "$(printf '%s\n' $model_steps | sort -n | uniq -d)" ]; then
    setup_error "$scenario: duplicate model step(s)"
  fi
  if [ "$(printf '%s\n' $runtime_steps | sort -n | tr '\n' ' ')" != \
       "$(printf '%s\n' $model_steps | sort -n | tr '\n' ' ')" ]; then
    setup_error "$scenario: runtime steps [$(printf '%s ' $runtime_steps)] do not match model steps [$(printf '%s ' $model_steps)]"
  fi
  check_event_script "$scenario" model "$model_rows"
}

# The value a differential key's same-run mutation control must start from, when the case fixes one. CM2's
# `cause` is the per-case ordinary terminal error kind, so its control must mutate a genuine model-projected
# `userError` rather than whatever the first genuine value happens to be.
projection_control_expected() {
  case "$1:$2" in
    CM2:cause) printf '%s' "userError" ;;
    *) printf '%s' "" ;;
  esac
}

# Exactly one same-run control per differential key (CM1 one, CM2 five, CM3 one, CM4 two): take the first
# model row whose event schema carries a genuine value for that key, change only that field, and require the
# comparator to report exactly that key. A key with a fixed expected value (CM2's `cause`) takes the first row
# carrying it even when the value is `-`, so the expected-value check classifies that row as setup instead of
# skipping it. Carried, model-only and absent keys are outside the set, so a copied value can never satisfy
# this check. A control that misses the mutation, reports another key or reports more is setup, not a case
# verdict.
projection_mutation_control() {
  local scenario="$1" keys key row value base expected mutated out rc detected
  keys="$(diff_keys "$scenario")"
  if [ "$(count_keys "$keys")" -ne "$(diff_key_size "$scenario")" ]; then
    setup_error "$scenario: the differential set has $(count_keys "$keys") key(s), not the case's $(diff_key_size "$scenario")"
  fi
  for key in $keys; do
    base=""
    value=""
    expected="$(projection_control_expected "$scenario" "$key")"
    while IFS= read -r row; do
      [ -n "$row" ] || continue
      value="$(field "$row" "$key")"
      case "$value" in
        '' | unavailable) continue ;;
      esac
      if [ "$value" = - ] && [ -z "$expected" ]; then
        continue
      fi
      base="$row"
      break
    done < <(printf '%s\n' "$model_rows")
    if [ -z "$base" ]; then
      setup_error "$scenario: no model row carries a genuine value for the projection [${key}]"
    fi
    if [ -n "$expected" ] && [ "$value" != "$expected" ]; then
      setup_error "$scenario: the projection control for [${key}] found [${value}], not the genuine model-projected [${expected}]" \
        "record=[$base]"
    fi
    mutated="$(mutate_field "$base" "$key" "${value}-mutated")"
    out="$(disagreements "$base" "$mutated" "$keys")"
    rc=$?
    if [ "$rc" -ne 1 ]; then
      setup_error "$scenario: the projection control for [${key}] did not report its one-field mutation (status ${rc})" \
        "base=[$base]" "mutated=[$mutated]"
    fi
    detected="$(printf '%s\n' "$out" | cut -f1 | tr '\n' ' ' | sed 's/ $//')"
    if [ "$detected" != "$key" ]; then
      setup_error "$scenario: the projection control for [${key}] detected [${detected}], not exactly [${key}]" \
        "base=[$base]" "mutated=[$mutated]"
    fi
  done
}

# CM4's model-only `cleanupPoll` is never a differential key. Its direct expected-value assertion is
# exercised on its own: an expected-`none` claim row is copied with `cleanupPoll` changed, the direct
# assertion must reject it, and the comparator must still report no disagreement for the same copy. A
# comparator reaction means the model-only field leaked into comparison and is setup, not a case verdict.
cleanup_poll_control() {
  local base="$1" mutated status out rc
  if [ "$(field "$base" cleanupPoll)" != none ]; then
    setup_error "CM4: the cleanupPoll control needs an expected-none claim row" "record=[$base]"
  fi
  mutated="$(mutate_field "$base" cleanupPoll running)"
  status=0
  out="$(require_value CM4 model "$mutated" cleanupPoll none 2>&1)" || status=$?
  if [ "$status" -eq 0 ]; then
    setup_error "CM4: the direct cleanupPoll assertion accepted [running] on an expected-none row" \
      "record=[$mutated]"
  fi
  if ! printf '%s' "$out" | grep -q 'cleanupPoll'; then
    setup_error "CM4: the direct cleanupPoll assertion rejected the mutated row without naming the field" \
      "output=[$out]"
  fi
  out="$(disagreements "$base" "$mutated" "$(diff_keys CM4)")"
  rc=$?
  if [ "$rc" -ne 0 ]; then
    setup_error "CM4: the comparator reacted to a model-only cleanupPoll mutation (status ${rc})" \
      "base=[$base]" "mutated=[$mutated]"
  fi
}

affirm_equals() {
  local scenario="$1" row="$2" key="$3" expected="$4" value
  value="$(field "$row" "$key")"
  if [ "$value" != "$expected" ]; then
    setup_error "$scenario: the affirmative control ${key} is ${value}, expected ${expected}; the case assertion was not reached" \
      "record=[$row]"
  fi
}

# The single row carrying an event, into EVENT_ROW. The caller assigns it in the main shell, so a missing or
# duplicated event is a setup error rather than a silently empty substitution.
event_row() {
  local scenario="$1" rows="$2" event="$3" count
  count="$(printf '%s\n' "$rows" | grep -cF -- "|event=${event}|" || true)"
  if [ "$count" -ne 1 ]; then
    setup_error "$scenario: expected exactly one row with event [${event}], found ${count}" \
      "the deterministic barrier did not produce the required observation"
  fi
  EVENT_ROW="$(printf '%s\n' "$rows" | grep -F -- "|event=${event}|" | head -n 1)"
}

# The side's control record: exactly one `cm-control|case=<case>|...` line carrying the case's separate
# measured controls. CM2 carries the direct-root completion observation's registration results and the
# settlement/value readings taken before and after the cell write; CM4 carries the measured route call counts
# and the ordinary-step/cancelled-step control. It is not a model row and not part of the differential schema;
# a missing, duplicated or malformed record is setup (exit 2), never the case's own red.
control_row() {
  local scenario="$1" count actual field_text expected
  count="$(printf '%s\n' "$runtime_output" | grep -cF -- "cm-control|case=${scenario}|" || true)"
  if [ "$count" -ne 1 ]; then
    setup_error "$scenario: expected exactly one cm-control record, found ${count}" \
      "the case's separate control did not run"
  fi
  CONTROL_ROW="$(printf '%s\n' "$runtime_output" | grep -F -- "cm-control|case=${scenario}|" | head -n 1)"
  actual="$(printf '%s' "${CONTROL_ROW#cm-control|case=${scenario}|}" | awk -F'|' '{
    for (i = 1; i <= NF; i++) { split($i, a, "="); printf "%s%s", (i > 1 ? " " : ""), a[1] }
    printf "\n"
  }')"
  case "$scenario" in
    CM2) expected="rootRegistered earlySettlement earlyValue lateRegistered lateSettlement lateValue" ;;
    CM4) expected="sharedResumeCalls ownerResumeCalls ownerBodyResumeCalls ordinaryStepControl cancelledStep" ;;
    *) setup_error "$scenario: no cm-control schema is defined" ;;
  esac
  if [ "$actual" != "$expected" ]; then
    setup_error "$scenario: the cm-control record's fields are [${actual}], not [${expected}]" \
      "record=[$CONTROL_ROW]"
  fi
  while IFS= read -r field_text; do
    case "$field_text" in
      *=?*) ;;
      *) setup_error "$scenario: the cm-control record has an empty field [${field_text}]" \
           "record=[$CONTROL_ROW]" ;;
    esac
  done < <(printf '%s' "${CONTROL_ROW#cm-control|case=${scenario}|}" | tr '|' '\n')
}

# One side's field must carry the expected value; a mismatch is the case's own Then failure (exit 1).
require_value() {
  local scenario="$1" side="$2" row="$3" key="$4" expected="$5" value
  value="$(field "$row" "$key")"
  if [ "$value" != "$expected" ]; then
    printf '%s Then: %s %s is %s at step %s, expected %s\n' \
      "$scenario" "$side" "$key" "$value" "$(field "$row" step)" "$expected" >&2
    printf '  record=[%s]\n' "$row" >&2
    return 1
  fi
}

# One control record's field must carry the expected value; a mismatch is the case's own Then failure
# (exit 1). The control record has no step, so this reports the field and the record instead.
require_control_value() {
  local scenario="$1" row="$2" key="$3" expected="$4" value
  value="$(field "$row" "$key")"
  if [ "$value" != "$expected" ]; then
    printf '%s Then: cm-control %s is %s, expected %s\n' \
      "$scenario" "$key" "$value" "$expected" >&2
    printf '  record=[%s]\n' "$row" >&2
    return 1
  fi
}

# CM4's no-claim return, claimed-route binding, sentinel drain, measured cleanup result and model state
# bindings. The no-claim return is the case's own Then; a missing, duplicated or out-of-order event is
# setup (exit 2), and a runtime field reporting `unavailable` is setup before this function runs. The
# measured route counters and the ordinary-step/cancelled-step control are separate preservation
# controls (exit 2); the delivery count is checked before the cleanup result so a skipped target reports its
# own count red.
cm4_controls() {
  local no_claim claim park publish model_claim model_park model_publish step_publish row
  event_row CM4 "$runtime_rows" no-claim-return; no_claim="$EVENT_ROW"
  event_row CM4 "$runtime_rows" claim;           claim="$EVENT_ROW"
  event_row CM4 "$runtime_rows" waiter-park;     park="$EVENT_ROW"
  event_row CM4 "$runtime_rows" take/publish;    publish="$EVENT_ROW"

  if ! { [ "$(field "$no_claim" step)" -lt "$(field "$claim" step)" ] &&
         [ "$(field "$claim" step)" -lt "$(field "$park" step)" ] &&
         [ "$(field "$park" step)" -lt "$(field "$publish" step)" ]; }; then
    setup_error "CM4: the parsed events no-claim-return, claim, waiter-park and take/publish are not in strictly increasing step order" \
      "no-claim-return=[$no_claim]" "claim=[$claim]" "waiter-park=[$park]" "take/publish=[$publish]"
  fi

  # The immediate no-claim return is the case's own Then: it is recorded on the pre-claim event row, before
  # the gate is released, and is never a waiter delivery. Only the event's absence, duplication or order
  # (above) is setup; a runtime field reporting `unavailable` was already rejected as setup.
  require_value CM4 runtime "$no_claim" noCancelAwaitCleanup '.ok ()' || return 1
  require_value CM4 runtime "$no_claim" waiterDeliveries 0 || return 1

  # The measured route counters and the ordinary-step/cancelled-step control are separate preservation
  # controls. sharedResumeCalls=1 with ownerResumeCalls=0 establishes the accessor waiter's route
  # selection: its publication push used the captured resumeShared, never the captured owner resume.
  # ownerBodyResumeCalls=1 counts a separate parked finalizer-body continuation resumed through its own
  # captured public resume; it is not the accessor waiter, and its resumption proves the owner-route
  # counter is live. The uncancelled same-kind control must have run against the same detector before the
  # cancelled child's skip is claimed. A failure is setup (exit 2), not the case's own red and never a
  # substitute for the target delivery count.
  control_row CM4
  affirm_equals CM4 "$CONTROL_ROW" sharedResumeCalls 1
  affirm_equals CM4 "$CONTROL_ROW" ownerResumeCalls 0
  affirm_equals CM4 "$CONTROL_ROW" ownerBodyResumeCalls 1
  affirm_equals CM4 "$CONTROL_ROW" ordinaryStepControl ran
  affirm_equals CM4 "$CONTROL_ROW" cancelledStep skipped

  # The target waiter's delivery is counted by the runtime, never by the model's register step, and the
  # sentinel's own delivery is not counted: zero before the take, exactly one on the take/publish row after
  # the sentinel has resumed. This count is checked first; it is the case's own delivery Then.
  step_publish="$(field "$publish" step)"
  while IFS= read -r row; do
    [ -n "$row" ] || continue
    if [ "$(field "$row" step)" -lt "$step_publish" ]; then
      require_value CM4 runtime "$row" waiterDeliveries 0 || return 1
    fi
  done < <(rows_by_step "$runtime_rows")
  require_value CM4 runtime "$publish" waiterDeliveries 1 || return 1

  # The delivery keeps the token the caller claimed under and the context it parked under. That context is
  # captured from the target context at park and re-read from the delivered continuation, the latter as the
  # `Ctx.rebind`-preserved `known/request/deadline` projection. The equality asserts preservation of that
  # context projection alone, not equality or identity of a route function, a route table or a route
  # selection; the accessor waiter's route selection is established by the measured sharedResumeCalls=1
  # and ownerResumeCalls=0. Both operands must be actual observations: a `unavailable` field was rejected
  # as setup (exit `2`) before this function ran, while `-` on either operand is the case's own Then
  # failure here.
  if [ "$(field "$claim" token)" = "-" ]; then
    printf 'CM4 Then: claim token is - at step %s, expected an observed caller token\n' \
      "$(field "$claim" step)" >&2
    printf '  record=[%s]\n' "$claim" >&2
    return 1
  fi
  if [ "$(field "$park" routeTableContext)" = "-" ]; then
    printf 'CM4 Then: waiter-park routeTableContext is - at step %s; expected the observed Ctx.rebind-preserved known/request/deadline projection\n' \
      "$(field "$park" step)" >&2
    printf '  record=[%s]\n' "$park" >&2
    return 1
  fi
  require_value CM4 runtime "$publish" waiterToken "$(field "$claim" token)" || return 1
  require_value CM4 runtime "$publish" routeTableContext "$(field "$park" routeTableContext)" || return 1

  # The measured cleanup result is the actual `PinnedTask.awaitCleanup` result the target step stored for
  # the sentinel, never a literal. It is required only after the delivery count above, so a skipped target
  # reports its own count red instead of a missing stored result.
  require_value CM4 runtime "$publish" cleanup ok || return 1

  # The model rows bind claim, phase and CleanupPoll to reached states, not to the event labels alone, in
  # the fixed order
  # .adoptAtClaim < .phaseDone < .takeCleanups < .accountOutcome (pending 0) < .releaseObservers < .publish,
  # where .phaseDone is pre-settlement withdrawal and not cleanup completion.
  event_row CM4 "$model_rows" claim;         model_claim="$EVENT_ROW"
  event_row CM4 "$model_rows" waiter-park;   model_park="$EVENT_ROW"
  event_row CM4 "$model_rows" take/publish;  model_publish="$EVENT_ROW"
  cleanup_poll_control "$model_claim"
  require_value CM4 model "$model_claim" cause userError || return 1
  require_value CM4 model "$model_claim" milestone claimed || return 1
  require_value CM4 model "$model_claim" cell none || return 1
  require_value CM4 model "$model_claim" waiterDeliveries 0 || return 1
  require_value CM4 model "$model_claim" cleanupPoll none || return 1
  require_value CM4 model "$model_park" milestone claimed || return 1
  require_value CM4 model "$model_park" cell none || return 1
  require_value CM4 model "$model_park" pending 0 || return 1
  require_value CM4 model "$model_park" waiterDeliveries 0 || return 1
  require_value CM4 model "$model_park" cleanupPoll none || return 1
  require_value CM4 model "$model_publish" milestone settled || return 1
  require_value CM4 model "$model_publish" cleanup ok || return 1
  require_value CM4 model "$model_publish" cell userError || return 1
  require_value CM4 model "$model_publish" pending 0 || return 1
  require_value CM4 model "$model_publish" waiterDeliveries 1 || return 1
}

# A CM2 re-read must preserve the first result kind: `ordinaryCell` is the original firstKind, while
# `lateCancelNoOp` carries the post-cancel secondKind, so the two must be equal and both observed.
require_re_read_preserved() {
  local reread="$1" first_kind second_kind step
  step="$(field "$reread" step)"
  first_kind="$(field "$reread" ordinaryCell)"
  second_kind="$(field "$reread" lateCancelNoOp)"
  if [ "$first_kind" = "-" ] || [ "$second_kind" = "-" ]; then
    printf 'CM2 Then: the re-read kinds are ordinaryCell=%s and lateCancelNoOp=%s at step %s; expected an observed firstKind and secondKind\n' \
      "$first_kind" "$second_kind" "$step" >&2
    printf '  record=[%s]\n' "$reread" >&2
    return 1
  fi
  if [ "$first_kind" != "$second_kind" ]; then
    printf 'CM2 Then: the re-read result is %s and the preserved first result is %s at step %s; the refused late cancellation must leave it unchanged\n' \
      "$second_kind" "$first_kind" "$step" >&2
    printf '  record=[%s]\n' "$reread" >&2
    return 1
  fi
}

# CM2's separate direct-root completion observation. The root registration is an affirmative control (exit 2):
# a non-root token registers no observer, so the observation would be vacuous. The settlement/value pairs are
# the case's own direct runtime Then (exit 1): the observer registered before the gated result is released sees
# the completion recorded and no cell value yet, and the observer registered after the settlement sees the
# same recorded outcome and the written value.
cm2_direct_root_observation() {
  control_row CM2
  affirm_equals CM2 "$CONTROL_ROW" rootRegistered some
  affirm_equals CM2 "$CONTROL_ROW" lateRegistered some
  require_control_value CM2 "$CONTROL_ROW" earlySettlement completed || return 1
  require_control_value CM2 "$CONTROL_ROW" earlyValue none || return 1
  require_control_value CM2 "$CONTROL_ROW" lateSettlement completed || return 1
  require_control_value CM2 "$CONTROL_ROW" lateValue some || return 1
}

# `unavailable` is not a case observation: CM4 records every field on its one record path, so a runtime row
# that reports it is setup (exit 2), never a comparison, a red or a prerequisite. This runs after the
# runtime rows validate, so a malformed row keeps its own setup message.
reject_unavailable_fields() {
  local scenario="$1" rec event key schema
  while IFS= read -r rec; do
    [ -n "$rec" ] || continue
    event="$(field "$rec" event)"
    schema="$(runtime_keys "$scenario" "$event")" ||
      setup_error "$scenario: the runtime row's event [${event}] has no schema" "record=[$rec]"
    for key in $schema; do
      if [ "$(field "$rec" "$key")" = "unavailable" ]; then
        setup_error "$scenario: the runtime row reports unavailable for [${key}]; every field is a measured observation" \
          "record=[$rec]"
      fi
    done
  done <<<"$runtime_rows"
}

check_case() {
  local scenario="$1" keys step rt model out rc key left right row
  projection_mutation_control "$scenario"

  case "$scenario" in
    CM1)
      affirm_equals CM1 "$(last_row "$runtime_rows")" normalSettlements 1
      event_row CM1 "$runtime_rows" cancel-await; row="$EVENT_ROW"
      require_value CM1 runtime "$row" awaitResult userError || return 1
      require_value CM1 runtime "$row" awaitError "userError:cm: CM1 child cancelled" || return 1
      event_row CM1 "$runtime_rows" observe; row="$EVENT_ROW"
      require_value CM1 runtime "$row" awaitResult userError || return 1
      ;;
    CM2)
      affirm_equals CM2 "$(last_row "$runtime_rows")" sentinelProgress after
      event_row CM2 "$runtime_rows" await-error; row="$EVENT_ROW"
      require_value CM2 runtime "$row" awaitError "userError:cm: CM2 finalizer failed" || return 1
      event_row CM2 "$runtime_rows" re-read; row="$EVENT_ROW"
      require_value CM2 runtime "$row" awaitError "userError:cm: CM2 finalizer failed" || return 1
      require_re_read_preserved "$row" || return 1
      cm2_direct_root_observation || return 1
      ;;
    CM3)
      event_row CM3 "$runtime_rows" observe; row="$EVENT_ROW"
      require_value CM3 runtime "$row" awaitResult userError || return 1
      require_value CM3 runtime "$row" awaitError "userError:cm: CM3 child cancelled" || return 1
      ;;
    CM4)
      cm4_controls || return 1
      ;;
  esac

  while IFS= read -r step; do
    [ -n "$step" ] || continue
    rt="$(row_at "$runtime_rows" "$step")"
    model="$(row_at "$model_rows" "$step")"
    keys="$(event_diff_keys "$scenario" "$(field "$rt" event)")" ||
      setup_error "$scenario: the runtime row at step ${step} has no event schema" "runtime=[$rt]"
    out="$(disagreements "$rt" "$model" "$keys")"
    rc=$?
    if [ "$rc" -eq 2 ]; then
      setup_error "$scenario: a row at step ${step} reports unavailable and is not a measured observation" \
        "runtime=[$rt]" "model=[$model]"
    fi
    if [ "$rc" -eq 1 ]; then
      IFS=$'\t' read -r key left right <<<"$(printf '%s\n' "$out" | head -n 1)"
      printf '%s Then: %s is %s in the runtime record and %s in the model projection\n' \
        "$scenario" "$key" "$left" "$right" >&2
      printf '  step=%s\n  runtime=[%s]\n  model=[%s]\n' "$step" "$rt" "$model" >&2
      return 1
    fi
  done < <(while IFS= read -r rec; do field "$rec" step; done <<<"$runtime_rows" | sort -n)

  printf '%s Then holds — every differential key agrees on every step that carries it\n' "$scenario"
}

scenario="${1:-CM1}"

case "$scenario" in
  CM1 | CM2 | CM3 | CM4)
    run_runtime "$scenario"
    validate_runtime_rows "$scenario"
    reject_unavailable_fields "$scenario"
    build_model_dependency
    run_oracle "$scenario"
    validate_model_rows "$scenario"
    check_case "$scenario" || exit 1
    ;;
  *)
    setup_error "unknown case '${scenario}'; select CM1, CM2, CM3 or CM4"
    ;;
esac

exit 0
