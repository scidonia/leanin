#!/usr/bin/env bash
#
# Paired pinned-lane measurements over already-built `controls` binaries.
#
# The benchmark is the `controls` executable's `--pinned-lane-bench` mode. This runner builds nothing and
# changes no binary: it runs the artifacts it is given and records the digest, commit and host load around
# every invocation. The modes are:
#
#   --component-entry  the single-thread p=1 component cost. One binary, one carrier: `owner-take` is
#                      `pushPinnedOwnerRaw` followed by the owner's `takePinned`; `foreign-take` is the
#                      same-thread `pushPinnedRaw` followed by `takePinned`. Each arm runs one invocation that
#                      warms up for 500 pairs and then times one fixed batch of 3,000 pairs with one monotonic
#                      start/end (no per-item clocks). Every returned ID is checked by the driver, which exits
#                      2 on a mismatch. The runner alternates the two arms' order over nine pairs (owner-take
#                      first on odd pairs, foreign-take first on even) and reports
#                      `delta = foreignNsPerDelivery - ownerNsPerDelivery`: the wall subgate holds when delta is
#                      positive in at least 8 of 9 pairs and median(delta) > IQR(delta). The overall entry
#                      decision also requires the separate Callgrind instruction floor and is computed
#                      outside this runner, never emitted here.
#
#   --pool-step        the pool-step attribution mode: one invocation of `--pinned-lane-bench --pool-step
#                      --iterations N` (default N = 10,000) that times one N-step spawn+await workload
#                      in-process and attributes its instructions from callgrind over the production
#                      path, printing one record with the wall figure and the attribution buckets plus total and
#                      steps. Optional `--workers N` (N >= 2) selects the multi-worker steal/flush
#                      workload, which reports its steal and flush counts and the victim-cell mutex
#                      bucket and exits as a setup defect if either count is zero. Optional
#                      `--warmup-items`, `--warmup-seconds` and `--sample-seconds` follow the driver's
#                      cap convention.
#
#   --pool-pair        the pool-pair ceiling mode: one invocation of `--pinned-lane-bench --pool-pair`
#                      that interleaves the production owner cell pair, a bare `Std.BaseMutex` lock/unlock
#                      calibration, a private `IO.Ref` calibration and a thief arm (one
#                      `Executor.stealInto` against a populated victim cell) in alternating order,
#                      printing per-arm minima and medians and same-run ratios, including ns/steal and
#                      ratios against the owner pair. `--iterations` (default 20,000), `--pairs`
#                      (default 9) and the warm-up/cap flags are passed through.
#
#   --owner-work 4096  the retention comparison. The same binary layout as above, but each invocation runs
#                      the synthetic W=4096 owner-work cycle: one off-owner producer with one delivery in
#                      flight, a one-operation prefix, the item's window opened and closed under the gate
#                      state mutex, the remaining 4,095 dependent integer operations inside that window, and
#                      one exact `takePinned`. The producer signals readiness under the gate mutex before
#                      the measured timer starts, then spins at the gate and pushes its exact ID while
#                      holding the same mutex; `openWindow` refuses an item the producer is not ready for
#                      (`producerNotReady`), and `closeWindow` waits for the accept or a staged/failed
#                      producer defect (`stagedProducerDrop` or `producerFailed`), so a healthy run cannot
#                      close an unaccepted window. The phase's one monotonic span is divided by exactly
#                      3,000 completed deliveries. Base (pre-change) and candidate (Stage 1) alternate order
#                      over nine pairs. Immediately after each side's phase the runner runs both 3,000-cycle
#                      calibrations on the same binary: `--work-only` (the identical W=4096 chunks with no
#                      gate) and `--gate-only` (the identical staged open/signal/entry/close window with no
#                      push or take). It
#                      reports `workOnlyNsPerCycle`, `gateOnlyNsPerCycle`, their difference as the estimated
#                      gate overhead, and `deliveryShareNsPerDelivery = phaseNsPerDelivery - gateOnlyNsPerCycle`
#                      as context, never as a second gate.
#
#                      When the base and candidate binaries have the same SHA-256 the run is a baseline-only
#                      self-pair: it records all nine paired rows, both calibrations and the self-pair
#                      delta median/IQR, emits `status=baseline-only`, and never prints a keep/revert
#                      verdict. A distinct-binary candidate run requires `--baseline-run <captured
#                      baseline-only log>`; the runner validates that log's status, equal binary SHA fields,
#                      harness digest, pair count and delta median/IQR, requires the current base binary and
#                      harness digests to match it and the candidate digest to differ, records the log's
#                      SHA-256 and all validated fields, and decides keep/revert only from the candidate
#                      run's own paired deltas and IQR.
#
# The protocol is frozen: nine pairs, 500 warm-up items, 3,000 measured items, a one-second warm-up cap and
# a three-second measured cap, alternating arm order. The caps bound a phase; they do not define one, and a
# phase that overruns its cap is a setup failure (exit 2) from the driver. A driver setup defect prints one
# `pinnedbenchpairingerror` record naming the load, the defect and the offending ID or count; the runner
# reports the same fields as a setup error and never as a measurement. The driver's staging detectors are
# exercised through its staged-break seam (`PINNED_LANE_BENCH_STAGE_BREAK=no-ready` refuses with
# `producerNotReady`; `drop-push-at=<k>` refuses with `stagedProducerDrop|itemId=k`), never as rows.
#
# Callgrind is not driven by this script. The instruction floor uses the same committed binary directly at
# two counts, with no caps and no warm-up:
#
#   valgrind --tool=callgrind --callgrind-out-file=cgf.<mode>.<n> --quiet \
#     ./.lake/build/bin/controls --pinned-lane-bench --component-take <mode> --iterations <n>
#
# for `<mode>` in `owner-take` and `foreign-take` and `<n>` in 10,000 and 100,000. Read `Ir` from
# `PROGRAM TOTALS` of `callgrind_annotate --auto=no --threshold=95`, take the slope
# `(I100000-I10000)/90000`, and require `foreignSlope-ownerSlope >= 0.10*foreignSlope`. The slope cancels the
# process-startup constant, so the same binary must serve all four runs.
#
# Provenance: every run prints `pinnedbenchprovenance` with the full Git HEAD, the ordered content digest over
# exactly `LeanIn/Exe/Controls.lean`, `LeanIn/Exe/PinnedLaneBench.lean` and `tests/pinned-lane-bench.sh`, the
# binary SHA-256 (both slots in the owner-work mode) and `/proc/loadavg`, and every invocation and pair is
# tagged with its own before/after load reading. The digest covers uncommitted harness edits, which a commit
# id cannot.
#
# Output records are pipe-delimited: `pinnedbenchprovenance` and `pinnedbenchthreshold` once, `pinnedbenchrun`
# and `pinnedbenchcoverage` per invocation, `pinnedbenchround` and `pinnedbenchpair` per pair,
# `pinnedbenchrate` per owner-work side (phase, both calibrations and the delivery share), and
# `pinnedbenchsummary` per side and for the gate. `pinnedbenchstart` names each driver batch as it begins,
# flushed before its warm-up, so a watchdog timeout is attributed to the arm that was running.
#
# Exit status: 0 is a completed comparison, whose `pinnedbenchsummary` carries `entryWallSubgate=pass|fail`,
# `status=baseline-only`, or `retention=keep|revert`; 1 is a failed measurement (a missing or malformed
# record after a successful exit); 2 is a setup error and never a measurement. Exit 1/2 output names the
# pair, the arm and the offending field.

set -u -o pipefail

setup_error() {
  printf 'pinned-lane-bench: SETUP ERROR: %s\n' "$1" >&2
  exit 2
}

usage() {
  cat >&2 <<'EOF'
usage:
  tests/pinned-lane-bench.sh --component-entry --bin ABS --commit SHA \
    --pairs 9 --warmup-items 500 --iterations 3000 --warmup-seconds 1 --sample-seconds 3

  tests/pinned-lane-bench.sh --owner-work 4096 \
    --base-bin ABS --base-commit SHA --candidate-bin ABS --candidate-commit SHA \
    [--baseline-run ABS] \
    --pairs 9 --warmup-items 500 --items 3000 --warmup-seconds 1 --sample-seconds 3

  tests/pinned-lane-bench.sh --pool-step --bin ABS --commit SHA \
    [--iterations N] [--workers N] [--warmup-items N] [--warmup-seconds N] [--sample-seconds N]

  tests/pinned-lane-bench.sh --pool-pair --bin ABS --commit SHA \
    [--iterations N] [--pairs P] [--warmup-items N] [--warmup-seconds N] [--sample-seconds N]

--component-entry pairs the owner-take and foreign-take routes of one binary and reports
entryWallSubgate=pass|fail: delta=foreign-owner positive in at least 8 of 9 pairs and median(delta)>IQR(delta).
This is the wall subgate only; the overall entry gate also requires the separate Callgrind instruction floor
and is decided outside this runner, which emits no overall entry verdict.

--owner-work 4096 runs the gated W=4096 cycle over nine pairs and, after each side's phase, the
identical work-only and gate-only calibrations. The owner-work producer signals readiness before the measured
timer and spins at the gate; the owner waits for that handshake before the timer and waits for the accept at
the close, and gate-only uses the identical staging. Equal base/candidate binary SHA-256 emits
status=baseline-only with the nine rows, both calibrations and the self-pair delta median/IQR, and never a
verdict. A distinct candidate binary requires --baseline-run naming a captured baseline-only log, and
reports retention=keep|revert from its own paired deltas: delta=base-candidate positive in at least 8 of 9
pairs and median(delta)>IQR(delta). The calibrations and the delivery share are context, not a gate.

--pool-step runs one attribution invocation and validates its one `pinnedbench|load=pool-step` record:
the wall figure over the fixed steps, the callgrind slope's total and every attribution bucket present and numeric.
With `--workers N` (N >= 2) it validates the multi-worker record's `workers`, nonzero `steals` and
`flushes`, and `victimCellMutexPerStep` bucket.
--pool-pair runs one interleaved invocation and validates its one `pinnedbench|load=pool-pair` record:
four arms (including the thief arm with ns/steal), per-arm minima and medians, and the same-run ratio fields.

Exit 0 is a completed comparison (read the summary verdict); exit 1 is a failed measurement; exit 2 is a
setup error (including a driver staging defect such as producerNotReady or stagedProducerDrop), never a
measurement.
EOF
}

expect_value() {
  [ "$#" -ge 2 ] || setup_error "$1 needs a value"
}

is_uint() {
  case "$1" in
    '' | *[!0-9]*) return 1 ;;
    *) return 0 ;;
  esac
}

# A whole signed integer, for a paired delta or its IQR, which may legitimately be negative.
is_int() {
  printf '%s' "$1" | grep -Eq '^-?[0-9]+$'
}

is_commit() {
  printf '%s' "$1" | grep -Eq '^[0-9a-f]{40}([0-9a-f]{24})?$'
}

is_sha256() {
  printf '%s' "$1" | grep -Eq '^[0-9a-fA-F]{64}$'
}

is_absolute() {
  case "$1" in
    /*) return 0 ;;
    *) return 1 ;;
  esac
}

# Parse the first three numeric fields of one loadavg line into `loadavg_value`; a line without them is a
# setup failure (exit 2) naming the field, the source and the arm. `$1` is the raw line, `$2` the source that
# produced it, `$3` the invocation being recorded.
loadavg_from_raw() {
  local raw=$1 source=$2 where=$3 value
  value=$(printf '%s\n' "$raw" | awk -v num='^[0-9]+([.][0-9]+)?$' \
    'NF >= 3 && $1 ~ num && $2 ~ num && $3 ~ num { printf "%s,%s,%s", $1, $2, $3; exit }')
  if [ -z "$value" ]; then
    setup_error "loadavg field is malformed for $where: expected three numeric fields at the start of $source, got '${raw}'"
  fi
  loadavg_value=$value
}

# Read one loadavg file and parse it. A missing or unreadable file, or one that cannot be read, is a setup
# failure (exit 2) naming the path and the arm, never a measurement. Ordinary runs always pass
# `/proc/loadavg`; the self-test is the only caller with another path, and it adds no override to a normal
# run.
loadavg_from_file() {
  local path=$1 where=$2 raw
  if [ ! -r "$path" ]; then
    setup_error "loadavg field is unreadable for $where: $path is missing or unreadable; host load is required around every measurement"
  fi
  if ! raw=$(cat -- "$path" 2>/dev/null); then
    setup_error "loadavg field is unreadable for $where: cannot read $path; host load is required around every measurement"
  fi
  loadavg_from_raw "$raw" "$path" "$where"
}

# The first three numeric fields of /proc/loadavg, left in `loadavg_value` for the caller's record. Host load
# is required provenance around every invocation: a missing or unreadable file, or a line without three
# numeric fields, is a setup failure (exit 2) naming the loadavg field and arm, never a measurement.
loadavg() {
  loadavg_from_file /proc/loadavg "$1"
}

# The SHA-256 of one file, checked at every step: an unavailable `sha256sum`, an unreadable file, a nonzero
# status, or any output that is not exactly 64 hex characters is a setup failure (exit 2), never a
# measurement. Callers use it for the binaries and for a supplied baseline-only log.
sha256_file() {
  local path=$1 out status
  if ! command -v sha256sum >/dev/null 2>&1; then
    printf 'pinned-lane-bench: SETUP ERROR: sha256sum is unavailable; cannot verify the required digests\n' >&2
    return 2
  fi
  if out=$(sha256sum -- "$path" 2>/dev/null); then
    :
  else
    status=$?
    printf 'pinned-lane-bench: SETUP ERROR: cannot compute the SHA-256 digest of %s (sha256sum exited %s; the file may be unreadable)\n' \
      "$path" "$status" >&2
    return 2
  fi
  out=${out%%[[:space:]]*}
  if ! is_sha256 "$out"; then
    printf 'pinned-lane-bench: SETUP ERROR: sha256sum produced an invalid digest for %s: %s (expected 64 hex characters)\n' \
      "$path" "$out" >&2
    return 2
  fi
  printf '%s' "$out"
}

# The repository root this runner belongs to, so the harness digest describes the tree that holds the driver
# and this script rather than whatever directory the caller happened to run from.
script_dir=$(dirname -- "${BASH_SOURCE[0]}")
script_root=$(cd -- "$script_dir/.." && pwd) ||
  setup_error "cannot resolve the repository root from ${BASH_SOURCE[0]}"

# The harness's own sources, in the fixed order the content digest consumes them: the mode's entry point, the
# driver that implements the measurements, then this runner.
harness_paths=(LeanIn/Exe/Controls.lean LeanIn/Exe/PinnedLaneBench.lean tests/pinned-lane-bench.sh)

# One SHA-256 over the harness's own sources, fed as `path NUL contents NUL` for each path in the fixed order
# above. The path and the NUL after each file keep the stream unambiguous, so no two harnesses concatenate to
# the same bytes. An unreadable path or an unusable `sha256sum` is a setup failure (exit 2).
harness_digest() {
  local root=$1 out status file
  if ! command -v sha256sum >/dev/null 2>&1; then
    printf 'pinned-lane-bench: SETUP ERROR: sha256sum is unavailable; the harnessSha256 content digest is required provenance\n' >&2
    return 2
  fi
  for file in "${harness_paths[@]}"; do
    if [ ! -r "$root/$file" ]; then
      printf 'pinned-lane-bench: SETUP ERROR: harness path %s is unreadable; the harnessSha256 content digest is required provenance\n' \
        "$root/$file" >&2
      return 2
    fi
  done
  if out=$(
    for file in "${harness_paths[@]}"; do
      printf '%s\0' "$file"
      cat -- "$root/$file"
      printf '\0'
    done | sha256sum
  ); then
    :
  else
    status=$?
    printf 'pinned-lane-bench: SETUP ERROR: cannot compute the harnessSha256 content digest over %s (sha256sum exited %s)\n' \
      "${harness_paths[*]}" "$status" >&2
    return 2
  fi
  out=${out%%[[:space:]]*}
  if ! is_sha256 "$out"; then
    printf 'pinned-lane-bench: SETUP ERROR: sha256sum produced an invalid harnessSha256 digest: %s (expected 64 hex characters)\n' \
      "$out" >&2
    return 2
  fi
  printf '%s' "$out"
}

# The repository's HEAD as this run saw it, recorded beside the digest for orientation.
git_head() {
  local root=$1 out
  if ! command -v git >/dev/null 2>&1; then
    printf 'pinned-lane-bench: SETUP ERROR: git is unavailable; the gitHead provenance field cannot be recorded\n' >&2
    return 2
  fi
  if ! out=$(git -C "$root" rev-parse HEAD 2>/dev/null); then
    printf 'pinned-lane-bench: SETUP ERROR: cannot read HEAD in %s for the gitHead provenance field\n' "$root" >&2
    return 2
  fi
  if ! is_commit "$out"; then
    printf 'pinned-lane-bench: SETUP ERROR: git rev-parse HEAD produced an invalid gitHead field: %s (expected a full 40- or 64-character hex id)\n' \
      "$out" >&2
    return 2
  fi
  printf '%s' "$out"
}

# The value of one pipe-delimited field of one record line, left in `field_value`. The first segment is the
# record name; every later segment must be exactly one `key=value`, no key may repeat, and no value may carry
# a second `=`. A malformed line is a setup failure (exit 2) naming `$3`, so a record is never read past a
# defect. A requested key that is absent leaves `field_value` empty for the caller's required-field check.
field() {
  local line=$1 key=$2 where=$3 rest name seg field_key value seen='|'
  case "$line" in
    *'|') setup_error "$where record ends with an empty segment: $line" ;;
    *'|'*) ;;
    *) setup_error "$where record is not pipe-delimited: $line" ;;
  esac
  name=${line%%|*}
  [ -n "$name" ] || setup_error "$where record has an empty record name: $line"
  case "$name" in
    *=*) setup_error "$where record name carries '=': $line" ;;
  esac
  rest=${line#*|}
  field_value=''
  while [ -n "$rest" ]; do
    case "$rest" in
      *'|'*) seg=${rest%%|*}; rest=${rest#*|} ;;
      *) seg=$rest; rest='' ;;
    esac
    case "$seg" in
      *=*) ;;
      *) setup_error "$where record has a malformed segment '$seg' (expected key=value): $line" ;;
    esac
    field_key=${seg%%=*}
    value=${seg#*=}
    [ -n "$field_key" ] || setup_error "$where record has an empty field name in segment '$seg': $line"
    case "$value" in
      *=*) setup_error "$where record has an extra '=' in the value of $field_key: $line" ;;
    esac
    case "$seen" in
      *"|$field_key|"*) setup_error "$where record repeats the field $field_key: $line" ;;
    esac
    seen="$seen$field_key|"
    if [ "$field_key" = "$key" ]; then
      field_value=$value
    fi
  done
}

# Validate that one field of a record equals the expected value; a missing or different value is a setup
# error naming the pair, the arm and the field. `field_value` holds the read value for callers.
require_field() {
  local pair=$1 label=$2 line=$3 key=$4 want=$5
  field "$line" "$key" "pair $pair ($label)"
  [ "$field_value" = "$want" ] ||
    setup_error "pair $pair ($label) record has $key='${field_value}' expected '$want' (record: $line)"
}

# Validate that one field of a record is a whole number; a missing or non-numeric value is a setup error.
# `field_value` holds the number for callers.
require_uint_field() {
  local pair=$1 label=$2 line=$3 key=$4
  field "$line" "$key" "pair $pair ($label)"
  case "$field_value" in
    '' | *[!0-9]*)
      setup_error "pair $pair ($label) record has a missing or non-numeric $key: '${field_value}' (record: $line)"
      ;;
  esac
}

# The load arm named by the last start banner in one captured run, or empty when the run printed none before
# the watchdog ended it.
last_started_arm() {
  printf '%s\n' "$1" | sed -n 's/^pinnedbenchstart|load=\([^|]*\).*/\1/p' | tail -n 1
}

# Report one watchdog timeout as a setup failure (exit 2), naming the arm whose start banner was last read, or
# the arm that was requested when the driver printed none. A banner naming a different arm than the one
# requested is itself a setup error: the invocation ran something other than what the runner asked for.
timeout_setup_error() {
  local pair=$1 label=$2 bin=$3 seconds=$4 captured=$5 args=$6 requested=$7 arm
  arm=$(last_started_arm "$captured")
  if [ -n "$arm" ] && [ "$arm" != "$requested" ]; then
    setup_error "pair $pair ($label) timed out after ${seconds}s: requested load=$requested but the last start banner named load=$arm: setup failure, not a measurement (binary=$bin args=$args)"
  fi
  [ -n "$arm" ] || arm=$requested
  setup_error "pair $pair ($label) timed out after ${seconds}s during load=$arm: setup failure, not a measurement (binary=$bin args=$args)"
}

# Report one driver setup defect as a setup failure (exit 2): the driver exits 2 and prints one
# `pinnedbenchpairingerror` or `pinnedbenchtraceerror` record naming the load, the defect and its fields. The
# runner names the same load, defect and fields, so a mismatched ID, an empty take or an incomplete count is
# never read as a measurement failure.
driver_setup_error() {
  local pair=$1 label=$2 bin=$3 status=$4 record=$5 load kind detail
  field "$record" load "pair $pair ($label)"
  load=$field_value
  field "$record" kind "pair $pair ($label)"
  kind=$field_value
  detail=${record#*|kind=*|}
  [ "$detail" != "$record" ] || detail=none
  [ -n "$detail" ] || detail=none
  setup_error "pair $pair ($label) exited $status at a driver setup check (load=${load:-unknown} kind=${kind:-unknown} $detail): setup failure, not a measurement (binary=$bin record=$record)"
}

# Classify one invocation's exit status. Zero returns; a watchdog timeout or a named driver defect is a setup
# error (exit 2); any other nonzero status is a failed measurement (exit 1).
report_driver_status() {
  local pair=$1 label=$2 bin=$3 status=$4 captured=$5 args=$6 requested=$7 defect
  [ "$status" -eq 0 ] && return 0
  if [ "$status" -eq 124 ]; then
    timeout_setup_error "$pair" "$label" "$bin" "$watchdog" "$captured" "$args" "$requested"
  fi
  defect=$(printf '%s\n' "$captured" | grep -m1 '^pinnedbenchpairingerror|' || true)
  if [ -n "$defect" ]; then
    driver_setup_error "$pair" "$label" "$bin" "$status" "$defect"
  fi
  defect=$(printf '%s\n' "$captured" | grep -m1 '^pinnedbenchtraceerror|' || true)
  if [ -n "$defect" ]; then
    driver_setup_error "$pair" "$label" "$bin" "$status" "$defect"
  fi
  if [ "$status" -eq 2 ]; then
    setup_error "pair $pair ($label) exited 2 without a named setup-error record: setup failure, not a measurement (binary=$bin args=$args)"
  fi
  printf 'pinned-lane-bench: MEASUREMENT FAILED: pair=%s %s status=%s binary=%s args=%s\n' \
    "$pair" "$label" "$status" "$bin" "$args" >&2
  exit 1
}

# Validate the one measured record a driver invocation prints for the expected arm, and leave its numbers in
# the `batch_*` globals. Each mode checks the fields that make the record a measurement of its fixed count:
# the load and (for owner-work) the work size, the fixed item count, the exact paired count, the zero
# unmatched count, the single elapsed span, and the per-delivery or per-cycle figure derived from it. A
# missing, duplicated, non-numeric or inconsistent field is a setup failure (exit 2), never a measurement.
validate_batch() {
  local pair=$1 label=$2 captured=$3 expected_items=$4 kind=$5 count line
  count=$(printf '%s\n' "$captured" | grep -c '^pinnedbench|load=' || true)
  [ "$count" -eq 1 ] ||
    setup_error "pair $pair ($label) printed $count measured load records, expected exactly 1"
  line=$(printf '%s\n' "$captured" | grep -m1 '^pinnedbench|load=' || true)
  case "$kind" in
    component)
      require_field "$pair" "$label" "$line" load "$label"
      require_uint_field "$pair" "$label" "$line" items
      [ "$field_value" -eq "$expected_items" ] ||
        setup_error "pair $pair ($label) measured $field_value items, expected the fixed batch of $expected_items"
      batch_items=$field_value
      require_uint_field "$pair" "$label" "$line" attempted
      [ "$field_value" -eq "$expected_items" ] ||
        setup_error "pair $pair ($label) attempted $field_value deliveries, expected $expected_items"
      batch_attempted=$field_value
      require_uint_field "$pair" "$label" "$line" matched
      [ "$field_value" -eq "$expected_items" ] ||
        setup_error "pair $pair ($label) matched $field_value deliveries, expected all $expected_items to pair; an incomplete sample is a setup failure, not a measurement"
      batch_matched=$field_value
      require_field "$pair" "$label" "$line" unmatched 0
      require_field "$pair" "$label" "$line" pairing exactId
      require_uint_field "$pair" "$label" "$line" elapsedNs
      batch_elapsed=$field_value
      require_uint_field "$pair" "$label" "$line" nsPerDelivery
      batch_ns=$field_value
      [ "$batch_items" -gt 0 ] ||
        setup_error "pair $pair ($label) reported items=0, so its per-delivery figure has no divisor"
      [ "$batch_ns" -eq $(( batch_elapsed / batch_items )) ] ||
        setup_error "pair $pair ($label) reports nsPerDelivery=$batch_ns, which is not elapsedNs=$batch_elapsed over items=$batch_items"
      ;;
    owner-work)
      require_field "$pair" "$label" "$line" load owner-work
      require_field "$pair" "$label" "$line" ownerWork "$owner_work"
      require_field "$pair" "$label" "$line" gate oneOpPrefixMutexWindow
      require_field "$pair" "$label" "$line" staging producerSpinReady
      require_field "$pair" "$label" "$line" prefix 1
      require_field "$pair" "$label" "$line" remaining "$(( owner_work - 1 ))"
      require_uint_field "$pair" "$label" "$line" items
      [ "$field_value" -eq "$expected_items" ] ||
        setup_error "pair $pair ($label) measured $field_value items, expected the fixed sample of $expected_items"
      batch_items=$field_value
      require_uint_field "$pair" "$label" "$line" attempted
      [ "$field_value" -eq "$expected_items" ] ||
        setup_error "pair $pair ($label) attempted $field_value deliveries, expected $expected_items"
      batch_attempted=$field_value
      require_uint_field "$pair" "$label" "$line" matched
      [ "$field_value" -eq "$expected_items" ] ||
        setup_error "pair $pair ($label) matched $field_value deliveries, expected all $expected_items to pair; an incomplete sample is a setup failure, not a measurement"
      batch_matched=$field_value
      require_field "$pair" "$label" "$line" unmatched 0
      require_field "$pair" "$label" "$line" pairing exactId
      require_uint_field "$pair" "$label" "$line" warmupWindows
      [ "$field_value" -eq "$warmup_items" ] ||
        setup_error "pair $pair ($label) recorded warmupWindows=$field_value, expected the fixed warm-up of $warmup_items; a phase-boundary mismatch is a setup failure, not a measurement"
      batch_warmup_windows=$field_value
      require_uint_field "$pair" "$label" "$line" warmupEntries
      [ "$field_value" -eq "$warmup_items" ] ||
        setup_error "pair $pair ($label) recorded warmupEntries=$field_value, expected the fixed warm-up of $warmup_items; a phase-boundary mismatch is a setup failure, not a measurement"
      batch_warmup_entries=$field_value
      require_uint_field "$pair" "$label" "$line" measuredWindows
      [ "$field_value" -eq "$expected_items" ] ||
        setup_error "pair $pair ($label) recorded measuredWindows=$field_value, expected $expected_items; a cycle without its window is a setup failure, not a measurement"
      batch_windows=$field_value
      require_uint_field "$pair" "$label" "$line" measuredEntries
      [ "$field_value" -eq "$expected_items" ] ||
        setup_error "pair $pair ($label) recorded measuredEntries=$field_value, expected $expected_items; an incomplete window is a setup failure, not a measurement"
      batch_entries=$field_value
      require_uint_field "$pair" "$label" "$line" totalWindows
      [ "$field_value" -eq $(( warmup_items + expected_items )) ] ||
        setup_error "pair $pair ($label) recorded totalWindows=$field_value, expected the structural total of $(( warmup_items + expected_items )); the warm-up and measured phases must not cross"
      batch_total_windows=$field_value
      [ "$batch_total_windows" -eq $(( batch_warmup_windows + batch_windows )) ] ||
        setup_error "pair $pair ($label) reports totalWindows=$batch_total_windows, which is not warmupWindows=$batch_warmup_windows plus measuredWindows=$batch_windows"
      require_uint_field "$pair" "$label" "$line" totalEntries
      [ "$field_value" -eq $(( warmup_items + expected_items )) ] ||
        setup_error "pair $pair ($label) recorded totalEntries=$field_value, expected the structural total of $(( warmup_items + expected_items )); the warm-up and measured phases must not cross"
      batch_total_entries=$field_value
      [ "$batch_total_entries" -eq $(( batch_warmup_entries + batch_entries )) ] ||
        setup_error "pair $pair ($label) reports totalEntries=$batch_total_entries, which is not warmupEntries=$batch_warmup_entries plus measuredEntries=$batch_entries"
      require_uint_field "$pair" "$label" "$line" elapsedNs
      batch_elapsed=$field_value
      require_uint_field "$pair" "$label" "$line" nsPerDelivery
      batch_ns=$field_value
      [ "$batch_items" -gt 0 ] ||
        setup_error "pair $pair ($label) reported items=0, so its per-delivery figure has no divisor"
      [ "$batch_ns" -eq $(( batch_elapsed / batch_items )) ] ||
        setup_error "pair $pair ($label) reports nsPerDelivery=$batch_ns, which is not elapsedNs=$batch_elapsed over items=$batch_items"
      ;;
    owner-work-only)
      require_field "$pair" "$label" "$line" load owner-work-only
      require_field "$pair" "$label" "$line" ownerWork "$owner_work"
      require_uint_field "$pair" "$label" "$line" items
      [ "$field_value" -eq "$expected_items" ] ||
        setup_error "pair $pair ($label) calibrated $field_value work cycles, expected $expected_items"
      batch_items=$field_value
      require_uint_field "$pair" "$label" "$line" elapsedNs
      batch_elapsed=$field_value
      require_uint_field "$pair" "$label" "$line" nsPerCycle
      batch_ns=$field_value
      [ "$batch_items" -gt 0 ] ||
        setup_error "pair $pair ($label) calibrated items=0 cycles, so its per-cycle figure has no divisor"
      [ "$batch_ns" -eq $(( batch_elapsed / batch_items )) ] ||
        setup_error "pair $pair ($label) reports nsPerCycle=$batch_ns, which is not elapsedNs=$batch_elapsed over items=$batch_items"
      ;;
    owner-work-gate-only)
      require_field "$pair" "$label" "$line" load owner-work-gate-only
      require_field "$pair" "$label" "$line" ownerWork "$owner_work"
      require_field "$pair" "$label" "$line" gate oneOpPrefixMutexWindow
      require_field "$pair" "$label" "$line" staging producerSpinReady
      require_field "$pair" "$label" "$line" prefix 1
      require_field "$pair" "$label" "$line" remaining "$(( owner_work - 1 ))"
      require_uint_field "$pair" "$label" "$line" items
      [ "$field_value" -eq "$expected_items" ] ||
        setup_error "pair $pair ($label) calibrated $field_value gate cycles, expected $expected_items"
      batch_items=$field_value
      require_uint_field "$pair" "$label" "$line" cycles
      [ "$field_value" -eq "$expected_items" ] ||
        setup_error "pair $pair ($label) recorded $field_value gate cycles, expected $expected_items"
      require_uint_field "$pair" "$label" "$line" cycleEntries
      [ "$field_value" -eq "$expected_items" ] ||
        setup_error "pair $pair ($label) recorded $field_value accepted producer entries, expected exactly one per cycle ($expected_items)"
      batch_entries=$field_value
      require_uint_field "$pair" "$label" "$line" cycleWindows
      [ "$field_value" -eq "$expected_items" ] ||
        setup_error "pair $pair ($label) opened $field_value gate windows, expected $expected_items"
      batch_windows=$field_value
      require_uint_field "$pair" "$label" "$line" cycleAcked
      [ "$field_value" -eq "$expected_items" ] ||
        setup_error "pair $pair ($label) acknowledged $field_value gate cycles, expected $expected_items"
      require_uint_field "$pair" "$label" "$line" elapsedNs
      batch_elapsed=$field_value
      require_uint_field "$pair" "$label" "$line" nsPerCycle
      batch_ns=$field_value
      [ "$batch_items" -gt 0 ] ||
        setup_error "pair $pair ($label) calibrated items=0 cycles, so its per-cycle figure has no divisor"
      [ "$batch_ns" -eq $(( batch_elapsed / batch_items )) ] ||
        setup_error "pair $pair ($label) reports nsPerCycle=$batch_ns, which is not elapsedNs=$batch_elapsed over items=$batch_items"
      ;;
    *)
      setup_error "unknown validation kind '$kind'"
      ;;
  esac
}

# Harness self-test, no arguments and no measurement: PINNED_LANE_BENCH_TIMEOUT_TEST=<arm> checks the watchdog
# diagnostic. A stub prints an arm that already completed, then the chosen arm's start banner, then overruns a
# one-second timeout. The same parser and handler decide the outcome, and the self-test exits 0 only when the
# handler exits 2 and names exactly the chosen arm, including the no-banner case where it must fall back to
# the requested arm rather than to an unobserved placeholder.
if [ -n "${PINNED_LANE_BENCH_TIMEOUT_TEST:-}" ]; then
  self_arm=$PINNED_LANE_BENCH_TIMEOUT_TEST
  self_seconds=1
  case "$self_arm" in
    owner-take | foreign-take | owner-work | owner-work-only | owner-work-gate-only) ;;
    *)
      printf 'pinned-lane-bench: SELF-TEST FAILED: unknown load arm %s (expected owner-take, foreign-take, owner-work, owner-work-only or owner-work-gate-only)\n' \
        "$self_arm" >&2
      exit 1
      ;;
  esac
  self_out=$(timeout "$self_seconds" bash -c '
    printf "pinnedbench|load=stub-previous-arm|items=1|attempted=1|matched=1|unmatched=0|elapsedNs=1|nsPerDelivery=1\n"
    printf "pinnedbenchstart|load=%s\n" "$1"
    exec sleep 30
  ' pinned-lane-bench-selftest "$self_arm")
  self_status=$?
  if [ "$self_status" -ne 124 ]; then
    printf 'pinned-lane-bench: SELF-TEST FAILED: the stub run exited %s, expected the watchdog status 124\n' \
      "$self_status" >&2
    exit 1
  fi
  self_message=$(timeout_setup_error 1 "arm=$self_arm" /stub/controls "$self_seconds" "$self_out" \
    "--pinned-lane-bench --component-take $self_arm --iterations 3000" "$self_arm" 2>&1)
  self_handler_status=$?
  if [ "$self_handler_status" -ne 2 ]; then
    printf 'pinned-lane-bench: SELF-TEST FAILED: the timeout handler exited %s, expected 2\n%s\n' \
      "$self_handler_status" "$self_message" >&2
    exit 1
  fi
  case "$self_message" in
    *"load=${self_arm}:"*) ;;
    *)
      printf 'pinned-lane-bench: SELF-TEST FAILED: the timeout handler did not name load=%s\n%s\n' \
        "$self_arm" "$self_message" >&2
      exit 1
      ;;
  esac
  case "$self_message" in
    *"load=stub-previous-arm"*)
      printf 'pinned-lane-bench: SELF-TEST FAILED: the timeout handler attributed the timeout to an arm other than load=%s\n%s\n' \
        "$self_arm" "$self_message" >&2
      exit 1
      ;;
  esac
  self_unobserved=$(timeout_setup_error 1 "arm=$self_arm" /stub/controls "$self_seconds" "" \
    "--pinned-lane-bench --component-take $self_arm --iterations 3000" "$self_arm" 2>&1)
  self_unobserved_status=$?
  if [ "$self_unobserved_status" -ne 2 ]; then
    printf 'pinned-lane-bench: SELF-TEST FAILED: the timeout handler exited %s without a start banner, expected 2\n%s\n' \
      "$self_unobserved_status" "$self_unobserved" >&2
    exit 1
  fi
  case "$self_unobserved" in
    *"load=${self_arm}"*) ;;
    *)
      printf 'pinned-lane-bench: SELF-TEST FAILED: output without a start banner did not fall back to load=%s\n%s\n' \
        "$self_arm" "$self_unobserved" >&2
      exit 1
      ;;
  esac
  printf 'pinned-lane-bench: SELF-TEST PASSED: a timeout during load=%s exits 2 and names that arm\n' "$self_arm"
  exit 0
fi

# Harness self-test, no arguments and no measurement: PINNED_LANE_BENCH_RECORD_TEST=1 checks the strict record
# parser and the loadavg field helper. A well-formed measured record must validate, while a record repeating a
# key and a record carrying a second `=` inside a value must each be refused with exit 2 and a diagnostic
# naming the offending field. A valid loadavg line must parse, while a malformed line, a missing file and an
# unreadable path must each be refused with exit 2 naming the field; the normal run path still reads
# /proc/loadavg, and only this self-test calls the helper with another path.
if [ -n "${PINNED_LANE_BENCH_RECORD_TEST:-}" ]; then
  self_record='pinnedbench|load=owner-take|items=3000|attempted=3000|matched=3000|unmatched=0|pairing=exactId|elapsedNs=3000000|nsPerDelivery=1000'
  self_duplicate='pinnedbench|load=owner-take|items=3000|items=3000|attempted=3000|matched=3000|unmatched=0|pairing=exactId|elapsedNs=3000000|nsPerDelivery=1000'
  self_extra='pinnedbench|load=owner-take|items=3000|attempted=3000|matched=3000|unmatched=0|pairing=exactId|elapsedNs=3000000|nsPerDelivery=1000=0'
  self_accepted=$( (validate_batch 1 owner-take "$self_record" 3000 component) 2>&1 )
  self_accepted_status=$?
  if [ "$self_accepted_status" -ne 0 ]; then
    printf 'pinned-lane-bench: SELF-TEST FAILED: a well-formed record was refused with status %s\n%s\n' \
      "$self_accepted_status" "$self_accepted" >&2
    exit 1
  fi
  self_duplicate_out=$( (validate_batch 1 owner-take "$self_duplicate" 3000 component) 2>&1 )
  self_duplicate_status=$?
  if [ "$self_duplicate_status" -ne 2 ] ||
    ! printf '%s\n' "$self_duplicate_out" | grep -q 'repeats the field items'; then
    printf 'pinned-lane-bench: SELF-TEST FAILED: a record repeating items did not exit 2 naming items (status %s)\n%s\n' \
      "$self_duplicate_status" "$self_duplicate_out" >&2
    exit 1
  fi
  self_extra_out=$( (validate_batch 1 owner-take "$self_extra" 3000 component) 2>&1 )
  self_extra_status=$?
  if [ "$self_extra_status" -ne 2 ] ||
    ! printf '%s\n' "$self_extra_out" | grep -q "extra '=' in the value of nsPerDelivery"; then
    printf 'pinned-lane-bench: SELF-TEST FAILED: a record with a second = in a value did not exit 2 naming nsPerDelivery (status %s)\n%s\n' \
      "$self_extra_status" "$self_extra_out" >&2
    exit 1
  fi
  printf 'pinned-lane-bench: SELF-TEST PASSED: the record parser accepts a measured record and refuses a repeated key and a second = in a value\n'
  # The owner-work record must name its gate counts per phase: a record with 500 warm-up and 3,000 measured
  # windows/entries and a 3,500 total validates, while a record whose total is not the sum and the superseded
  # ambiguous record with only `windows`/`entries` are each refused with exit 2 naming the offending field.
  owner_work=4096
  warmup_items=500
  self_owner='pinnedbench|load=owner-work|ownerWork=4096|gate=oneOpPrefixMutexWindow|staging=producerSpinReady|prefix=1|remaining=4095|items=3000|attempted=3000|matched=3000|unmatched=0|pairing=exactId|warmupWindows=500|warmupEntries=500|measuredWindows=3000|measuredEntries=3000|totalWindows=3500|totalEntries=3500|elapsedNs=3000000|nsPerDelivery=1000'
  self_owner_nostaging='pinnedbench|load=owner-work|ownerWork=4096|gate=oneOpPrefixMutexWindow|prefix=1|remaining=4095|items=3000|attempted=3000|matched=3000|unmatched=0|pairing=exactId|warmupWindows=500|warmupEntries=500|measuredWindows=3000|measuredEntries=3000|totalWindows=3500|totalEntries=3500|elapsedNs=3000000|nsPerDelivery=1000'
  self_owner_badtotal='pinnedbench|load=owner-work|ownerWork=4096|gate=oneOpPrefixMutexWindow|staging=producerSpinReady|prefix=1|remaining=4095|items=3000|attempted=3000|matched=3000|unmatched=0|pairing=exactId|warmupWindows=500|warmupEntries=500|measuredWindows=3000|measuredEntries=3000|totalWindows=3000|totalEntries=3500|elapsedNs=3000000|nsPerDelivery=1000'
  self_owner_legacy='pinnedbench|load=owner-work|ownerWork=4096|gate=oneOpPrefixMutexWindow|staging=producerSpinReady|prefix=1|remaining=4095|items=3000|attempted=3000|matched=3000|unmatched=0|pairing=exactId|windows=3000|entries=3000|elapsedNs=3000000|nsPerDelivery=1000'
  self_owner_out=$( (validate_batch 1 owner-work "$self_owner" 3000 owner-work) 2>&1 )
  self_owner_status=$?
  if [ "$self_owner_status" -ne 0 ]; then
    printf 'pinned-lane-bench: SELF-TEST FAILED: a well-formed owner-work record with split phase counts was refused with status %s\n%s\n' \
      "$self_owner_status" "$self_owner_out" >&2
    exit 1
  fi
  self_owner_nostaging_out=$( (validate_batch 1 owner-work "$self_owner_nostaging" 3000 owner-work) 2>&1 )
  self_owner_nostaging_status=$?
  if [ "$self_owner_nostaging_status" -ne 2 ] ||
    ! printf '%s\n' "$self_owner_nostaging_out" | grep -q "staging"; then
    printf 'pinned-lane-bench: SELF-TEST FAILED: an owner-work record without staging=producerSpinReady did not exit 2 naming staging (status %s)\n%s\n' \
      "$self_owner_nostaging_status" "$self_owner_nostaging_out" >&2
    exit 1
  fi
  self_owner_badtotal_out=$( (validate_batch 1 owner-work "$self_owner_badtotal" 3000 owner-work) 2>&1 )
  self_owner_badtotal_status=$?
  if [ "$self_owner_badtotal_status" -ne 2 ] ||
    ! printf '%s\n' "$self_owner_badtotal_out" | grep -q 'totalWindows=3000'; then
    printf 'pinned-lane-bench: SELF-TEST FAILED: an owner-work record whose totalWindows is not the warm-up plus measured sum did not exit 2 naming totalWindows (status %s)\n%s\n' \
      "$self_owner_badtotal_status" "$self_owner_badtotal_out" >&2
    exit 1
  fi
  self_owner_legacy_out=$( (validate_batch 1 owner-work "$self_owner_legacy" 3000 owner-work) 2>&1 )
  self_owner_legacy_status=$?
  if [ "$self_owner_legacy_status" -ne 2 ] ||
    ! printf '%s\n' "$self_owner_legacy_out" | grep -q 'warmupWindows'; then
    printf 'pinned-lane-bench: SELF-TEST FAILED: an owner-work record without per-phase counts did not exit 2 naming warmupWindows (status %s)\n%s\n' \
      "$self_owner_legacy_status" "$self_owner_legacy_out" >&2
    exit 1
  fi
  printf 'pinned-lane-bench: SELF-TEST PASSED: the owner-work record validates split phase counts with staging=producerSpinReady and refuses a total that is not their sum, a record without per-phase counts or a record without the staging field\n'
  # The loadavg field helper: a valid line parses, while a malformed line, a missing file and a path that
  # cannot be read are each a setup failure (exit 2) naming the field. The ordinary run path always reads
  # /proc/loadavg; only this self-test calls the helper with another path.
  self_load_ok=$( (loadavg_from_raw '1.25 0.75 0.50 1/100 42' /proc/loadavg selftest && printf '%s' "$loadavg_value") 2>&1 )
  self_load_ok_status=$?
  if [ "$self_load_ok_status" -ne 0 ] || [ "$self_load_ok" != '1.25,0.75,0.50' ]; then
    printf 'pinned-lane-bench: SELF-TEST FAILED: a valid loadavg line did not parse to 1.25,0.75,0.50 (status %s output %s)\n' \
      "$self_load_ok_status" "$self_load_ok" >&2
    exit 1
  fi
  self_load_bad=$( (loadavg_from_raw 'garbage' /proc/loadavg selftest) 2>&1 )
  self_load_bad_status=$?
  if [ "$self_load_bad_status" -ne 2 ] ||
    ! printf '%s\n' "$self_load_bad" | grep -q 'loadavg field is malformed'; then
    printf 'pinned-lane-bench: SELF-TEST FAILED: a malformed loadavg line did not exit 2 naming the malformed field (status %s)\n%s\n' \
      "$self_load_bad_status" "$self_load_bad" >&2
    exit 1
  fi
  self_load_missing=$( (loadavg_from_file /nonexistent/pinned-bench-loadavg selftest) 2>&1 )
  self_load_missing_status=$?
  if [ "$self_load_missing_status" -ne 2 ] ||
    ! printf '%s\n' "$self_load_missing" | grep -q 'loadavg field is unreadable'; then
    printf 'pinned-lane-bench: SELF-TEST FAILED: a missing loadavg file did not exit 2 naming the unreadable field (status %s)\n%s\n' \
      "$self_load_missing_status" "$self_load_missing" >&2
    exit 1
  fi
  self_load_unread=$( (loadavg_from_file / selftest) 2>&1 )
  self_load_unread_status=$?
  if [ "$self_load_unread_status" -ne 2 ] ||
    ! printf '%s\n' "$self_load_unread" | grep -q 'cannot read'; then
    printf 'pinned-lane-bench: SELF-TEST FAILED: an unreadable loadavg path did not exit 2 naming the unreadable field (status %s)\n%s\n' \
      "$self_load_unread_status" "$self_load_unread" >&2
    exit 1
  fi
  printf 'pinned-lane-bench: SELF-TEST PASSED: the loadavg helper accepts a valid line and refuses a malformed line, a missing file and an unreadable path\n'
  exit 0
fi

# Harness self-test, no measurement: PINNED_LANE_BENCH_CAPS_TEST=1 invokes the built controls executable's
# cap-inspection mode and asserts the seconds-to-nanoseconds conversion through the driver's own output, so
# the asserted value is the one the benchmark's cap check uses rather than a copy of the multiplication. The
# self-test builds nothing: a missing or stale executable fails it.
if [ -n "${PINNED_LANE_BENCH_CAPS_TEST:-}" ]; then
  caps_bin=$script_root/.lake/build/bin/controls
  if [ ! -x "$caps_bin" ]; then
    printf 'pinned-lane-bench: SELF-TEST FAILED: the built controls executable is missing at %s; build it with `nix develop -c lake build controls` before running the caps self-test\n' \
      "$caps_bin" >&2
    exit 1
  fi
  caps_expected='pinnedbenchcaps|warmupCapNs=1000000000|sampleCapNs=3000000000'
  caps_out=$(timeout 30 "$caps_bin" --pinned-lane-bench --show-caps --warmup-seconds 1 --sample-seconds 3)
  caps_status=$?
  if [ "$caps_status" -ne 0 ]; then
    printf 'pinned-lane-bench: SELF-TEST FAILED: controls --show-caps exited %s, expected 0\n%s\n' \
      "$caps_status" "$caps_out" >&2
    exit 1
  fi
  if [ "$caps_out" != "$caps_expected" ]; then
    printf 'pinned-lane-bench: SELF-TEST FAILED: the driver printed %s for 1s and 3s caps, expected %s\n' \
      "$caps_out" "$caps_expected" >&2
    exit 1
  fi
  printf 'pinned-lane-bench: SELF-TEST PASSED: the driver converts 1s and 3s caps to 1000000000ns and 3000000000ns\n'
  exit 0
fi

# Harness self-test, no measurement: PINNED_LANE_BENCH_STAGE_TEST=1 drives the built controls executable
# through the healthy owner-work cycle and both staged producer breaks, asserting exit statuses and parsed
# record fields: the healthy record validates with staging=producerSpinReady, no-ready exits 2 with
# kind=producerNotReady, drop-push-at=2 exits 2 with kind=stagedProducerDrop and itemId=2, and an unknown
# value is refused naming the variable. No break may emit a measurement row. The self-test builds nothing: a
# missing or stale executable fails it.
if [ -n "${PINNED_LANE_BENCH_STAGE_TEST:-}" ]; then
  stage_bin=$script_root/.lake/build/bin/controls
  if [ ! -x "$stage_bin" ]; then
    printf 'pinned-lane-bench: SELF-TEST FAILED: the built controls executable is missing at %s; build it with `nix develop -c lake build controls` before running the stage self-test\n' \
      "$stage_bin" >&2
    exit 1
  fi
  stage_healthy=$(timeout 30 env -u PINNED_LANE_BENCH_STAGE_BREAK "$stage_bin" \
    --pinned-lane-bench --owner-work 4096 --items 2)
  stage_status=$?
  if [ "$stage_status" -ne 0 ]; then
    printf 'pinned-lane-bench: SELF-TEST FAILED: the healthy owner-work run exited %s, expected 0\n%s\n' \
      "$stage_status" "$stage_healthy" >&2
    exit 1
  fi
  owner_work=4096
  warmup_items=0
  stage_valid=$( (validate_batch 1 "stage=healthy" "$stage_healthy" 2 owner-work) 2>&1 )
  stage_valid_status=$?
  if [ "$stage_valid_status" -ne 0 ]; then
    printf 'pinned-lane-bench: SELF-TEST FAILED: the healthy owner-work record did not validate with staging=producerSpinReady (status %s)\n%s\n' \
      "$stage_valid_status" "$stage_valid" >&2
    exit 1
  fi
  stage_noready=$(timeout 30 env PINNED_LANE_BENCH_STAGE_BREAK=no-ready "$stage_bin" \
    --pinned-lane-bench --owner-work 4096 --items 2)
  stage_noready_status=$?
  if [ "$stage_noready_status" -ne 2 ]; then
    printf 'pinned-lane-bench: SELF-TEST FAILED: the staged no-ready break exited %s, expected 2\n%s\n' \
      "$stage_noready_status" "$stage_noready" >&2
    exit 1
  fi
  stage_noready_record=$(printf '%s\n' "$stage_noready" | grep -m1 '^pinnedbenchpairingerror|' || true)
  if [ -z "$stage_noready_record" ]; then
    printf 'pinned-lane-bench: SELF-TEST FAILED: the staged no-ready break printed no pinnedbenchpairingerror record\n%s\n' \
      "$stage_noready" >&2
    exit 1
  fi
  field "$stage_noready_record" load "stage no-ready"
  stage_load=$field_value
  field "$stage_noready_record" kind "stage no-ready"
  stage_kind=$field_value
  if [ "$stage_load" != owner-work ] || [ "$stage_kind" != producerNotReady ]; then
    printf 'pinned-lane-bench: SELF-TEST FAILED: the staged no-ready break recorded load=%s kind=%s, expected load=owner-work kind=producerNotReady\n' \
      "$stage_load" "$stage_kind" >&2
    exit 1
  fi
  if printf '%s\n' "$stage_noready" | grep -q '^pinnedbench|load='; then
    printf 'pinned-lane-bench: SELF-TEST FAILED: the staged no-ready break emitted a measurement row\n%s\n' \
      "$stage_noready" >&2
    exit 1
  fi
  stage_drop=$(timeout 30 env PINNED_LANE_BENCH_STAGE_BREAK=drop-push-at=2 "$stage_bin" \
    --pinned-lane-bench --owner-work 4096 --warmup-items 1 --items 2)
  stage_drop_status=$?
  if [ "$stage_drop_status" -ne 2 ]; then
    printf 'pinned-lane-bench: SELF-TEST FAILED: the staged drop-push-at=2 break exited %s, expected 2\n%s\n' \
      "$stage_drop_status" "$stage_drop" >&2
    exit 1
  fi
  stage_drop_record=$(printf '%s\n' "$stage_drop" | grep -m1 '^pinnedbenchpairingerror|' || true)
  if [ -z "$stage_drop_record" ]; then
    printf 'pinned-lane-bench: SELF-TEST FAILED: the staged drop-push-at=2 break printed no pinnedbenchpairingerror record\n%s\n' \
      "$stage_drop" >&2
    exit 1
  fi
  field "$stage_drop_record" load "stage drop-push-at=2"
  stage_load=$field_value
  field "$stage_drop_record" kind "stage drop-push-at=2"
  stage_kind=$field_value
  field "$stage_drop_record" itemId "stage drop-push-at=2"
  stage_item=$field_value
  if [ "$stage_load" != owner-work ] || [ "$stage_kind" != stagedProducerDrop ] || [ "$stage_item" != 2 ]; then
    printf 'pinned-lane-bench: SELF-TEST FAILED: the staged drop-push-at=2 break recorded load=%s kind=%s itemId=%s, expected load=owner-work kind=stagedProducerDrop itemId=2\n' \
      "$stage_load" "$stage_kind" "$stage_item" >&2
    exit 1
  fi
  if printf '%s\n' "$stage_drop" | grep -q '^pinnedbench|load='; then
    printf 'pinned-lane-bench: SELF-TEST FAILED: the staged drop-push-at=2 break emitted a measurement row\n%s\n' \
      "$stage_drop" >&2
    exit 1
  fi
  stage_bogus=$(timeout 30 env PINNED_LANE_BENCH_STAGE_BREAK=bogus "$stage_bin" \
    --pinned-lane-bench --owner-work 4096 --items 2 2>&1)
  stage_bogus_status=$?
  if [ "$stage_bogus_status" -eq 0 ]; then
    printf 'pinned-lane-bench: SELF-TEST FAILED: the unknown staging value exited 0, expected a refusal naming PINNED_LANE_BENCH_STAGE_BREAK\n%s\n' \
      "$stage_bogus" >&2
    exit 1
  fi
  if ! printf '%s\n' "$stage_bogus" | grep -q 'PINNED_LANE_BENCH_STAGE_BREAK'; then
    printf 'pinned-lane-bench: SELF-TEST FAILED: the unknown staging value refusal did not name PINNED_LANE_BENCH_STAGE_BREAK\n%s\n' \
      "$stage_bogus" >&2
    exit 1
  fi
  if printf '%s\n' "$stage_bogus" | grep -q '^pinnedbench|load='; then
    printf 'pinned-lane-bench: SELF-TEST FAILED: the unknown staging value emitted a measurement row\n%s\n' \
      "$stage_bogus" >&2
    exit 1
  fi
  printf 'pinned-lane-bench: SELF-TEST PASSED: the healthy cycle validates with staging=producerSpinReady, no-ready exits 2 kind=producerNotReady, drop-push-at=2 exits 2 kind=stagedProducerDrop itemId=2, and an unknown value is refused naming the variable\n'
  exit 0
fi

component_mode=false
pool_step_mode=false
pool_pair_mode=false
owner_work=""
component_bin=""
component_commit=""
base_bin=""
base_commit=""
candidate_bin=""
candidate_commit=""
baseline_run=""
pairs=""
workers=""
warmup_items=""
iterations=""
items=""
warmup_seconds=""
sample_seconds=""
watchdog=300

while [ "$#" -gt 0 ]; do
  case "$1" in
    --component-entry) component_mode=true; shift ;;
    --pool-step) pool_step_mode=true; shift ;;
    --pool-pair) pool_pair_mode=true; shift ;;
    --owner-work) expect_value "$@"; owner_work=$2; shift 2 ;;
    --bin) expect_value "$@"; component_bin=$2; shift 2 ;;
    --commit) expect_value "$@"; component_commit=$2; shift 2 ;;
    --base-bin) expect_value "$@"; base_bin=$2; shift 2 ;;
    --base-commit) expect_value "$@"; base_commit=$2; shift 2 ;;
    --candidate-bin) expect_value "$@"; candidate_bin=$2; shift 2 ;;
    --candidate-commit) expect_value "$@"; candidate_commit=$2; shift 2 ;;
    --baseline-run) expect_value "$@"; baseline_run=$2; shift 2 ;;
    --pairs) expect_value "$@"; pairs=$2; shift 2 ;;
    --workers) expect_value "$@"; workers=$2; shift 2 ;;
    --warmup-items) expect_value "$@"; warmup_items=$2; shift 2 ;;
    --iterations) expect_value "$@"; iterations=$2; shift 2 ;;
    --items) expect_value "$@"; items=$2; shift 2 ;;
    --warmup-seconds) expect_value "$@"; warmup_seconds=$2; shift 2 ;;
    --sample-seconds) expect_value "$@"; sample_seconds=$2; shift 2 ;;
    -h | --help) usage; exit 0 ;;
    *) setup_error "unknown argument: $1" ;;
  esac
done

if [ "$pool_step_mode" = true ] || [ "$pool_pair_mode" = true ]; then
  [ "$pool_step_mode" = true ] && [ "$pool_pair_mode" = true ] &&
    setup_error "--pool-step and --pool-pair are separate modes; give one"
  [ "$component_mode" = true ] &&
    setup_error "--component-entry and --pool-step/--pool-pair are separate modes; give one"
  [ -z "$owner_work" ] ||
    setup_error "--owner-work and --pool-step/--pool-pair are separate modes; give one"
  [ -z "$baseline_run" ] ||
    setup_error "--baseline-run belongs to --owner-work, not --pool-step/--pool-pair"
  [ -z "$base_bin" ] && [ -z "$base_commit" ] && [ -z "$candidate_bin" ] && [ -z "$candidate_commit" ] ||
    setup_error "--pool-step and --pool-pair measure one binary; give --bin/--commit, not --base-*/--candidate-*"
  [ -n "$component_bin" ] || setup_error "--bin is required"
  [ -n "$component_commit" ] || setup_error "--commit is required"
  is_absolute "$component_bin" || setup_error "--bin must be absolute, got '$component_bin'"
  [ -x "$component_bin" ] || setup_error "binary is not executable: $component_bin"
  is_commit "$component_commit" ||
    setup_error "--commit must be a full 40- or 64-character hex id, got '$component_commit'"
  if [ "$pool_step_mode" = true ]; then
    [ -z "$pairs" ] || setup_error "--pool-step takes no --pairs; --pairs belongs to --pool-pair"
    if [ -n "$workers" ]; then
      is_uint "$workers" && [ "$workers" -ge 2 ] ||
        setup_error "--pool-step --workers selects the multi-worker variant and needs at least 2 workers, got '$workers'"
    fi
    if [ -z "$iterations" ]; then iterations=10000; fi
    is_uint "$iterations" && [ "$iterations" -gt 0 ] ||
      setup_error "--pool-step needs a positive --iterations, got '$iterations'"
  else
    [ -z "$workers" ] || setup_error "--workers belongs to --pool-step, not --pool-pair"
    if [ -z "$iterations" ]; then iterations=20000; fi
    if [ -z "$pairs" ]; then pairs=9; fi
    is_uint "$iterations" && [ "$iterations" -gt 0 ] ||
      setup_error "--pool-pair needs a positive --iterations, got '$iterations'"
    is_uint "$pairs" && [ "$pairs" -gt 0 ] ||
      setup_error "--pool-pair needs a positive --pairs, got '$pairs'"
  fi
  if [ -n "$warmup_items" ]; then
    is_uint "$warmup_items" || setup_error "--warmup-items must be a whole number, got '$warmup_items'"
  else
    warmup_items=0
  fi
  if [ -n "$warmup_seconds" ]; then
    is_uint "$warmup_seconds" && [ "$warmup_seconds" -gt 0 ] ||
      setup_error "--warmup-seconds must be positive, got '$warmup_seconds'"
    [ "$warmup_items" -gt 0 ] ||
      setup_error "--warmup-seconds caps a warm-up, but --warmup-items is 0; give a warm-up count or drop the cap"
  fi
  if [ -n "$sample_seconds" ]; then
    is_uint "$sample_seconds" && [ "$sample_seconds" -gt 0 ] ||
      setup_error "--sample-seconds must be positive, got '$sample_seconds'"
  fi
elif [ "$component_mode" = true ]; then
  [ -z "$workers" ] || setup_error "--workers belongs to --pool-step, not --component-entry"
  [ -z "$owner_work" ] || setup_error "--component-entry and --owner-work are separate modes; give one"
  [ -z "$baseline_run" ] ||
    setup_error "--baseline-run belongs to --owner-work, not --component-entry"
  [ -z "$base_bin" ] && [ -z "$base_commit" ] && [ -z "$candidate_bin" ] && [ -z "$candidate_commit" ] ||
    setup_error "--component-entry measures one binary; give --bin/--commit, not --base-*/--candidate-*"
  [ -z "$items" ] ||
    setup_error "--component-entry takes --iterations, not --items; the measured batch is the same fixed count under either spelling, so the frozen option is required"
  [ -n "$component_bin" ] || setup_error "--bin is required"
  [ -n "$component_commit" ] || setup_error "--commit is required"
  is_absolute "$component_bin" || setup_error "--bin must be absolute, got '$component_bin'"
  [ -x "$component_bin" ] || setup_error "binary is not executable: $component_bin"
  is_commit "$component_commit" ||
    setup_error "--commit must be a full 40- or 64-character hex id, got '$component_commit'"
  is_uint "$pairs" && [ "$pairs" -eq 9 ] ||
    setup_error "the frozen protocol is nine pairs, got --pairs '${pairs}'"
  is_uint "$warmup_items" && [ "$warmup_items" -eq 500 ] ||
    setup_error "the frozen protocol warms up 500 pairs, got --warmup-items '${warmup_items}'"
  is_uint "$iterations" && [ "$iterations" -eq 3000 ] ||
    setup_error "the frozen protocol measures 3,000 pairs, got --iterations '${iterations}'"
  is_uint "$warmup_seconds" && [ "$warmup_seconds" -eq 1 ] ||
    setup_error "the frozen protocol caps the warm-up at one second, got --warmup-seconds '${warmup_seconds}'"
  is_uint "$sample_seconds" && [ "$sample_seconds" -eq 3 ] ||
    setup_error "the frozen protocol caps the measured batch at three seconds, got --sample-seconds '${sample_seconds}'"
else
  [ -z "$workers" ] || setup_error "--workers belongs to --pool-step, not --owner-work"
  [ -n "$owner_work" ] ||
    setup_error "expected --component-entry, --owner-work 4096, --pool-step or --pool-pair; no mode was selected"
  [ -z "$component_bin" ] && [ -z "$component_commit" ] ||
    setup_error "--owner-work pairs two binaries; give --base-*/--candidate-*, not --bin/--commit"
  [ -z "$iterations" ] ||
    setup_error "--owner-work takes --items, not --iterations; the frozen option is required"
  is_uint "$owner_work" && [ "$owner_work" -eq 4096 ] ||
    setup_error "the frozen owner-work size is 4,096 dependent operations, got --owner-work '${owner_work}'"
  [ -n "$base_bin" ] || setup_error "--base-bin is required"
  [ -n "$base_commit" ] || setup_error "--base-commit is required"
  [ -n "$candidate_bin" ] || setup_error "--candidate-bin is required"
  [ -n "$candidate_commit" ] || setup_error "--candidate-commit is required"
  is_absolute "$base_bin" || setup_error "--base-bin must be absolute, got '$base_bin'"
  is_absolute "$candidate_bin" || setup_error "--candidate-bin must be absolute, got '$candidate_bin'"
  [ -x "$base_bin" ] || setup_error "base binary is not executable: $base_bin"
  [ -x "$candidate_bin" ] || setup_error "candidate binary is not executable: $candidate_bin"
  is_commit "$base_commit" ||
    setup_error "--base-commit must be a full 40- or 64-character hex id, got '$base_commit'"
  is_commit "$candidate_commit" ||
    setup_error "--candidate-commit must be a full 40- or 64-character hex id, got '$candidate_commit'"
  if [ -n "$baseline_run" ]; then
    is_absolute "$baseline_run" ||
      setup_error "--baseline-run must be absolute, got '$baseline_run'"
  fi
  is_uint "$pairs" && [ "$pairs" -eq 9 ] ||
    setup_error "the frozen protocol is nine pairs, got --pairs '${pairs}'"
  is_uint "$warmup_items" && [ "$warmup_items" -eq 500 ] ||
    setup_error "the frozen protocol warms up 500 cycles, got --warmup-items '${warmup_items}'"
  is_uint "$items" && [ "$items" -eq 3000 ] ||
    setup_error "the frozen protocol measures 3,000 cycles, got --items '${items}'"
  is_uint "$warmup_seconds" && [ "$warmup_seconds" -eq 1 ] ||
    setup_error "the frozen protocol caps the warm-up at one second, got --warmup-seconds '${warmup_seconds}'"
  is_uint "$sample_seconds" && [ "$sample_seconds" -eq 3 ] ||
    setup_error "the frozen protocol caps the measured phase at three seconds, got --sample-seconds '${sample_seconds}'"
fi

harness_sha=$(harness_digest "$script_root") || exit 2
git_head_sha=$(git_head "$script_root") || exit 2

# The median, first quartile and third quartile of nine values, left in `median_value`, `q1_value` and
# `q3_value`: the fifth, third and seventh of the sorted nine, so IQR = q3 - q1. Called directly rather than
# in a command substitution, so a wrong round count is a real setup failure and not a subshell's empty
# output.
stats_of() {
  local -n stats_values=$1
  local -a sorted
  [ "${#stats_values[@]}" -eq 9 ] ||
    setup_error "expected 9 round values for ${2:-rounds}, got ${#stats_values[@]}"
  mapfile -t sorted < <(printf '%s\n' "${stats_values[@]}" | sort -n)
  [ "${#sorted[@]}" -eq 9 ] ||
    setup_error "expected 9 sorted round values for ${2:-rounds}, got ${#sorted[@]}"
  median_value=${sorted[4]}
  q1_value=${sorted[2]}
  q3_value=${sorted[6]}
}

# The median of nine values, left in `median_value` for the caller's record.
median_of() {
  stats_of "$@"
}

# The predeclared one-sided gate: `delta` positive in at least 8 of 9 pairs, and median(delta) > IQR(delta),
# where IQR = q3 - q1 over the sorted nine deltas. `$1` mode, `$2` direction label, `$3` the deltas array,
# `$4` verdict field name, `$5` pass word, `$6` fail word.
gate_summary() {
  local mode=$1 direction=$2 dname=$3 verdict_key=$4 pass_word=$5 fail_word=$6
  local -n round_deltas=$dname
  stats_of "$dname" "$mode"
  local median=$median_value q1=$q1_value q3=$q3_value
  local iqr=$(( q3 - q1 )) positives=0 d
  for d in "${round_deltas[@]}"; do
    if [ "$d" -gt 0 ]; then positives=$(( positives + 1 )); fi
  done
  local median_gt_iqr=false verdict=$fail_word
  if [ "$median" -gt "$iqr" ]; then median_gt_iqr=true; fi
  if [ "$positives" -ge 8 ] && [ "$median_gt_iqr" = true ]; then verdict=$pass_word; fi
  printf 'pinnedbenchsummary|mode=%s|direction=%s|pairs=%s|positivePairs=%s|positiveRequired=8|medianDeltaNsPerDelivery=%s|q1DeltaNsPerDelivery=%s|q3DeltaNsPerDelivery=%s|iqrDeltaNsPerDelivery=%s|medianGreaterThanIQR=%s|%s=%s\n' \
    "$mode" "$direction" "${#round_deltas[@]}" "$positives" "$median" "$q1" "$q3" "$iqr" \
    "$median_gt_iqr" "$verdict_key" "$verdict"
}

# The owner-work summary, self-contained: `$1` is `baseline-only` or `candidate`, `$2` the nine paired deltas.
# A baseline-only self-pair prints `status=baseline-only` with its delta median and IQR, and never a verdict.
# A candidate run prints its own delta median/IQR, the keep gate, and every field it validated from the
# baseline-only log, so the log alone identifies the comparison.
retention_summary() {
  local role=$1 dname=$2
  local -n summary_deltas=$dname
  stats_of "$dname" owner-work
  local median=$median_value q1=$q1_value q3=$q3_value
  local iqr=$(( q3 - q1 )) positives=0 d
  for d in "${summary_deltas[@]}"; do
    if [ "$d" -gt 0 ]; then positives=$(( positives + 1 )); fi
  done
  if [ "$role" = baseline-only ]; then
    printf 'pinnedbenchsummary|mode=owner-work|role=baseline-only|status=baseline-only|baseBinarySha256=%s|candidateBinarySha256=%s|harnessSha256=%s|rounds=%s|selfPairDeltaMedianNs=%s|selfPairDeltaIqrNs=%s|gitHead=%s|baseCommit=%s|candidateCommit=%s|ownerWork=%s|warmupItems=%s|measuredItems=%s\n' \
      "$base_sha" "$candidate_sha" "$harness_sha" "${#summary_deltas[@]}" "$median" "$iqr" \
      "$git_head_sha" "$base_commit" "$candidate_commit" "$owner_work" "$warmup_items" "$items"
    return 0
  fi
  local median_gt_iqr=false verdict=revert
  if [ "$median" -gt "$iqr" ]; then median_gt_iqr=true; fi
  if [ "$positives" -ge 8 ] && [ "$median_gt_iqr" = true ]; then verdict=keep; fi
  printf 'pinnedbenchsummary|mode=owner-work|role=retention|status=candidate|rounds=%s|baselineRounds=%s|baselineRunSha256=%s|baselineBaseBinarySha256=%s|baseBinarySha256=%s|candidateBinarySha256=%s|baselineHarnessSha256=%s|harnessSha256=%s|gitHead=%s|baseCommit=%s|candidateCommit=%s|ownerWork=%s|warmupItems=%s|measuredItems=%s|selfPairDeltaMedianNs=%s|candidateDeltaMedianNs=%s|selfPairDeltaIqrNs=%s|candidateDeltaIqrNs=%s|positivePairs=%s|positiveRequired=8|medianGreaterThanIQR=%s|retention=%s\n' \
    "${#summary_deltas[@]}" "$baseline_rounds" "$baseline_run_sha" "$baseline_base_sha" "$base_sha" \
    "$candidate_sha" "$baseline_harness_sha" "$harness_sha" "$git_head_sha" "$base_commit" \
    "$candidate_commit" "$owner_work" "$warmup_items" "$items" "$baseline_self_median" "$median" \
    "$baseline_self_iqr" "$iqr" "$positives" "$median_gt_iqr" "$verdict"
}

# ---------------------------------------------------------------------------------------------------------
# Component entry
# ---------------------------------------------------------------------------------------------------------

# Run one component arm once and validate its one measured record. The arm's nsPerDelivery is left in
# `batch_ns` after validation.
run_component_arm() {
  local pair=$1 order=$2 arm=$3
  local -a args=(--pinned-lane-bench --component-take "$arm" --warmup-items "$warmup_items"
                 --iterations "$iterations" --warmup-seconds "$warmup_seconds"
                 --sample-seconds "$sample_seconds")
  local before after out status
  loadavg "pair $pair arm=$arm loadavgBefore"
  before=$loadavg_value
  out=$(timeout "$watchdog" "$component_bin" "${args[@]}")
  status=$?
  loadavg "pair $pair arm=$arm loadavgAfter"
  after=$loadavg_value
  report_driver_status "$pair" "arm=$arm" "$component_bin" "$status" "$out" "${args[*]}" "$arm"
  printf 'pinnedbenchrun|pair=%s|mode=component-entry|arm=%s|order=%s|commit=%s|binarySha256=%s|bin=%s|args=%s|loadavgBefore=%s|loadavgAfter=%s\n' \
    "$pair" "$arm" "$order" "$component_commit" "$component_sha" "$component_bin" "${args[*]}" "$before" "$after"
  printf '%s\n' "$out"
  validate_batch "$pair" "$arm" "$out" "$iterations" component
  printf 'pinnedbenchcoverage|pair=%s|arm=%s|load=%s|items=%s|attempted=%s|matched=%s|unmatched=0|pairing=exactId|elapsedNs=%s|nsPerDelivery=%s\n' \
    "$pair" "$arm" "$arm" "$batch_items" "$batch_attempted" "$batch_matched" "$batch_elapsed" "$batch_ns"
}

run_component_entry() {
  local pair first_arm second_arm arm owner_ns foreign_ns delta
  local -a deltas=()
  local -a owner_values=()
  local -a foreign_values=()
  component_sha=$(sha256_file "$component_bin") || exit 2
  loadavg "mode=component-entry hostLoadAverage"
  printf 'pinnedbenchprovenance|mode=component-entry|gitHead=%s|commit=%s|harnessSha256=%s|binarySha256=%s|hostLoadAverage=%s\n' \
    "$git_head_sha" "$component_commit" "$harness_sha" "$component_sha" "$loadavg_value"
  printf 'pinnedbenchthreshold|mode=component-entry|rule=delta=foreignNsPerDelivery-ownerNsPerDelivery|deltaPositiveRequiredPairs=8|median>IQR|median=5th of nine sorted|q1=3rd|q3=7th|iqr=q3-q1|oneSidedExactP=10/512|timedBatch=oneMonotonicStartAndEnd|warmupItems=%s|measuredItems=%s\n' \
    "$warmup_items" "$iterations"
  for (( pair = 1; pair <= pairs; pair++ )); do
    if (( pair % 2 == 1 )); then
      first_arm=owner-take
      second_arm=foreign-take
    else
      first_arm=foreign-take
      second_arm=owner-take
    fi
    loadavg "pair $pair loadavgBefore"
    printf 'pinnedbenchpair|pair=%s|mode=component-entry|order=%s-first|loadavgBefore=%s\n' \
      "$pair" "$first_arm" "$loadavg_value"
    for arm in "$first_arm" "$second_arm"; do
      run_component_arm "$pair" "$first_arm" "$arm"
      if [ "$arm" = owner-take ]; then
        owner_ns=$batch_ns
      else
        foreign_ns=$batch_ns
      fi
    done
    delta=$(( foreign_ns - owner_ns ))
    deltas+=("$delta")
    owner_values+=("$owner_ns")
    foreign_values+=("$foreign_ns")
    printf 'pinnedbenchround|pair=%s|mode=component-entry|order=%s-first|ownerNsPerDelivery=%s|foreignNsPerDelivery=%s|delta=%s\n' \
      "$pair" "$first_arm" "$owner_ns" "$foreign_ns" "$delta"
    loadavg "pair $pair loadavgAfter"
    printf 'pinnedbenchpair|pair=%s|mode=component-entry|loadavgAfter=%s\n' "$pair" "$loadavg_value"
  done
  median_of owner_values component-entry
  local owner_median=$median_value
  median_of foreign_values component-entry
  printf 'pinnedbenchsummary|mode=component-entry|role=owner-take|rounds=%s|medianNsPerDelivery=%s\n' \
    "$pairs" "$owner_median"
  printf 'pinnedbenchsummary|mode=component-entry|role=foreign-take|rounds=%s|medianNsPerDelivery=%s\n' \
    "$pairs" "$median_value"
  gate_summary component-entry foreignMinusOwner deltas entryWallSubgate pass fail
}

# ---------------------------------------------------------------------------------------------------------
# Pool step and pool pair
# ---------------------------------------------------------------------------------------------------------

# Validate the one pool-step record a driver invocation prints and leave its figures in the `pool_step_*`
# globals. The fixed count, the wall figure over it, the callgrind slope's total over steps, and every
# attribution bucket must be present and numeric; a missing or inconsistent field is a setup failure (exit 2).
validate_pool_step() {
  local label=$1 captured=$2 expected_items=$3 expected_workers=$4 count line key
  count=$(printf '%s\n' "$captured" | grep -c '^pinnedbench|load=pool-step|' || true)
  [ "$count" -eq 1 ] || setup_error "$label printed $count pool-step measured records, expected exactly 1"
  line=$(printf '%s\n' "$captured" | grep -m1 '^pinnedbench|load=pool-step|' || true)
  require_field 1 "$label" "$line" load pool-step
  for key in steps items attempted matched; do
    require_uint_field 1 "$label" "$line" "$key"
    [ "$field_value" -eq "$expected_items" ] ||
      setup_error "$label recorded $key=$field_value, expected the fixed count $expected_items"
  done
  require_field 1 "$label" "$line" unmatched 0
  require_uint_field 1 "$label" "$line" elapsedNs
  pool_step_elapsed=$field_value
  require_uint_field 1 "$label" "$line" nsPerStep
  pool_step_ns=$field_value
  [ "$pool_step_ns" -eq $(( pool_step_elapsed / expected_items )) ] ||
    setup_error "$label reports nsPerStep=$pool_step_ns, not elapsedNs=$pool_step_elapsed over steps=$expected_items"
  require_field 1 "$label" "$line" instructionSource callgrindSlope
  require_field 1 "$label" "$line" bucketBasis callgrindSelfCostSymbolBuckets
  require_uint_field 1 "$label" "$line" totalInstructions
  pool_step_total=$field_value
  require_uint_field 1 "$label" "$line" totalPerStep
  pool_step_total_per=$field_value
  [ "$pool_step_total_per" -eq $(( pool_step_total / expected_items )) ] ||
    setup_error "$label reports totalPerStep=$pool_step_total_per, not totalInstructions=$pool_step_total over steps=$expected_items"
  for key in poolOwnerVerbsPerStep tickPerStep stealFlushPerStep injectPerStep \
      joinCancelSpawnPerStep itemAllocApplyPerStep mutexPrimitivesPerStep otherPerStep; do
    require_uint_field 1 "$label" "$line" "$key"
  done
  if [ -n "${expected_workers:-}" ]; then
    require_uint_field 1 "$label" "$line" workers
    [ "$field_value" -eq "$expected_workers" ] ||
      setup_error "$label recorded workers=$field_value, expected $expected_workers"
    require_field 1 "$label" "$line" callerAttribution separateCallers1
    require_uint_field 1 "$label" "$line" steals
    [ "$field_value" -gt 0 ] || setup_error "$label recorded steals=0 for the multi-worker workload"
    require_uint_field 1 "$label" "$line" flushes
    [ "$field_value" -gt 0 ] || setup_error "$label recorded flushes=0 for the multi-worker workload"
    require_uint_field 1 "$label" "$line" victimCellMutexPerStep
  fi
}

# Validate the one pool-pair record and leave the per-arm minima and medians in the `pool_pair_*` globals.
# Four arms, alternating order, the requested iterations and pair count, per-arm elapsed and ns-per-pair
# (or ns-per-steal for the thief arm) figures consistent with the count, and the same-run ratio fields numeric.
validate_pool_pair() {
  local label=$1 captured=$2 expected_iterations=$3 expected_pairs=$4 count line key arm suffix
  local min_el min_pair med_el med_pair per_suffix
  count=$(printf '%s\n' "$captured" | grep -c '^pinnedbench|load=pool-pair|' || true)
  [ "$count" -eq 1 ] || setup_error "$label printed $count pool-pair measured records, expected exactly 1"
  line=$(printf '%s\n' "$captured" | grep -m1 '^pinnedbench|load=pool-pair|' || true)
  require_field 1 "$label" "$line" load pool-pair
  require_field 1 "$label" "$line" arms 4
  require_field 1 "$label" "$line" order alternatingForwardReverse
  require_field 1 "$label" "$line" warmupItems "$warmup_items"
  require_uint_field 1 "$label" "$line" iterations
  [ "$field_value" -eq "$expected_iterations" ] ||
    setup_error "$label recorded iterations=$field_value, expected $expected_iterations"
  require_uint_field 1 "$label" "$line" pairs
  [ "$field_value" -eq "$expected_pairs" ] ||
    setup_error "$label recorded pairs=$field_value, expected $expected_pairs"
  for arm in production baseMutex privateRef thief; do
    if [ "$arm" = thief ]; then per_suffix=Steal; else per_suffix=Pair; fi
    for suffix in MinElapsedNs MedianElapsedNs "MinNsPer${per_suffix}" "MedianNsPer${per_suffix}"; do
      require_uint_field 1 "$label" "$line" "${arm}${suffix}"
    done
    field "$line" "${arm}MinElapsedNs" "$label"
    min_el=$field_value
    field "$line" "${arm}MinNsPer${per_suffix}" "$label"
    min_pair=$field_value
    [ "$min_pair" -eq $(( min_el / expected_iterations )) ] ||
      setup_error "$label reports ${arm}MinNsPer${per_suffix}=$min_pair, not ${arm}MinElapsedNs=$min_el over iterations=$expected_iterations"
    field "$line" "${arm}MedianElapsedNs" "$label"
    med_el=$field_value
    field "$line" "${arm}MedianNsPer${per_suffix}" "$label"
    med_pair=$field_value
    [ "$med_pair" -eq $(( med_el / expected_iterations )) ] ||
      setup_error "$label reports ${arm}MedianNsPer${per_suffix}=$med_pair, not ${arm}MedianElapsedNs=$med_el over iterations=$expected_iterations"
  done
  for key in minRatioProductionOverBaseMutex medianRatioProductionOverBaseMutex \
      minRatioProductionOverPrivateRef medianRatioProductionOverPrivateRef \
      minRatioBaseMutexOverPrivateRef medianRatioBaseMutexOverPrivateRef \
      minRatioThiefOverProduction medianRatioThiefOverProduction \
      minRatioProductionOverThief medianRatioProductionOverThief; do
    field "$line" "$key" "$label"
    printf '%s' "$field_value" | grep -Eq '^-?[0-9]+([.][0-9]+)?$' ||
      setup_error "$label ratio $key is missing or not numeric: '${field_value}'"
  done
  field "$line" productionMinNsPerPair "$label"; pool_pair_prod_min=$field_value
  field "$line" productionMedianNsPerPair "$label"; pool_pair_prod_med=$field_value
  field "$line" baseMutexMinNsPerPair "$label"; pool_pair_base_min=$field_value
  field "$line" baseMutexMedianNsPerPair "$label"; pool_pair_base_med=$field_value
  field "$line" privateRefMinNsPerPair "$label"; pool_pair_ref_min=$field_value
  field "$line" privateRefMedianNsPerPair "$label"; pool_pair_ref_med=$field_value
  field "$line" thiefMinNsPerSteal "$label"; pool_pair_thief_min=$field_value
  field "$line" thiefMedianNsPerSteal "$label"; pool_pair_thief_med=$field_value
}

run_pool_step() {
  local -a args=(--pinned-lane-bench --pool-step --iterations "$iterations")
  local before after out status host_load
  if [ -n "$workers" ]; then args+=(--workers "$workers"); fi
  if [ "$warmup_items" -gt 0 ]; then args+=(--warmup-items "$warmup_items"); fi
  if [ -n "$warmup_seconds" ]; then args+=(--warmup-seconds "$warmup_seconds"); fi
  if [ -n "$sample_seconds" ]; then args+=(--sample-seconds "$sample_seconds"); fi
  component_sha=$(sha256_file "$component_bin") || exit 2
  loadavg "pool-step hostLoadAverage"
  host_load=$loadavg_value
  printf 'pinnedbenchprovenance|mode=pool-step|gitHead=%s|commit=%s|harnessSha256=%s|binarySha256=%s|hostLoadAverage=%s\n' \
    "$git_head_sha" "$component_commit" "$harness_sha" "$component_sha" "$host_load"
  loadavg "pool-step loadavgBefore"
  before=$loadavg_value
  out=$(timeout "$watchdog" "$component_bin" "${args[@]}")
  status=$?
  loadavg "pool-step loadavgAfter"
  after=$loadavg_value
  report_driver_status 1 "pool-step" "$component_bin" "$status" "$out" "${args[*]}" pool-step
  printf 'pinnedbenchrun|pair=1|mode=pool-step|arm=pool-step|commit=%s|binarySha256=%s|bin=%s|args=%s|loadavgBefore=%s|loadavgAfter=%s\n' \
    "$component_commit" "$component_sha" "$component_bin" "${args[*]}" "$before" "$after"
  printf '%s\n' "$out"
  validate_pool_step "pool-step" "$out" "$iterations" "$workers"
  printf 'pinnedbenchcoverage|pair=1|mode=pool-step|load=pool-step|steps=%s|elapsedNs=%s|nsPerStep=%s|totalInstructions=%s|totalPerStep=%s|bucketBasis=callgrindSelfCostSymbolBuckets\n' \
    "$iterations" "$pool_step_elapsed" "$pool_step_ns" "$pool_step_total" "$pool_step_total_per"
  printf 'pinnedbenchsummary|mode=pool-step|status=attribution|steps=%s|nsPerStep=%s|totalInstructions=%s|totalPerStep=%s\n' \
    "$iterations" "$pool_step_ns" "$pool_step_total" "$pool_step_total_per"
}

run_pool_pair() {
  local -a args=(--pinned-lane-bench --pool-pair --iterations "$iterations" --pairs "$pairs")
  local before after out status host_load
  if [ "$warmup_items" -gt 0 ]; then args+=(--warmup-items "$warmup_items"); fi
  if [ -n "$warmup_seconds" ]; then args+=(--warmup-seconds "$warmup_seconds"); fi
  if [ -n "$sample_seconds" ]; then args+=(--sample-seconds "$sample_seconds"); fi
  component_sha=$(sha256_file "$component_bin") || exit 2
  loadavg "pool-pair hostLoadAverage"
  host_load=$loadavg_value
  printf 'pinnedbenchprovenance|mode=pool-pair|gitHead=%s|commit=%s|harnessSha256=%s|binarySha256=%s|hostLoadAverage=%s\n' \
    "$git_head_sha" "$component_commit" "$harness_sha" "$component_sha" "$host_load"
  loadavg "pool-pair loadavgBefore"
  before=$loadavg_value
  out=$(timeout "$watchdog" "$component_bin" "${args[@]}")
  status=$?
  loadavg "pool-pair loadavgAfter"
  after=$loadavg_value
  report_driver_status 1 "pool-pair" "$component_bin" "$status" "$out" "${args[*]}" pool-pair
  printf 'pinnedbenchrun|pair=1|mode=pool-pair|arm=pool-pair|commit=%s|binarySha256=%s|bin=%s|args=%s|loadavgBefore=%s|loadavgAfter=%s\n' \
    "$component_commit" "$component_sha" "$component_bin" "${args[*]}" "$before" "$after"
  printf '%s\n' "$out"
  validate_pool_pair "pool-pair" "$out" "$iterations" "$pairs"
  printf 'pinnedbenchcoverage|pair=1|mode=pool-pair|load=pool-pair|iterations=%s|pairs=%s|productionMinNsPerPair=%s|productionMedianNsPerPair=%s|baseMutexMinNsPerPair=%s|baseMutexMedianNsPerPair=%s|privateRefMinNsPerPair=%s|privateRefMedianNsPerPair=%s|thiefMinNsPerSteal=%s|thiefMedianNsPerSteal=%s\n' \
    "$iterations" "$pairs" "$pool_pair_prod_min" "$pool_pair_prod_med" "$pool_pair_base_min" \
    "$pool_pair_base_med" "$pool_pair_ref_min" "$pool_pair_ref_med" "$pool_pair_thief_min" "$pool_pair_thief_med"
  printf 'pinnedbenchsummary|mode=pool-pair|status=ceiling|iterations=%s|pairs=%s|productionMinNsPerPair=%s|productionMedianNsPerPair=%s\n' \
    "$iterations" "$pairs" "$pool_pair_prod_min" "$pool_pair_prod_med"
}

# ---------------------------------------------------------------------------------------------------------
# Owner-work retention
# ---------------------------------------------------------------------------------------------------------

# Run one side's owner-work phase and, immediately afterwards in the same round, the identical work-only and
# gate-only calibrations on the same binary. Leaves the side's phase, work-only, gate-only and delivery-share
# figures in `role_phase_ns`, `role_work_ns`, `role_gate_ns` and `role_share_ns`.
run_retention_role() {
  local pair=$1 role=$2 bin=$3 commit=$4 bin_sha=$5
  local -a phase_args=(--pinned-lane-bench --owner-work "$owner_work" --warmup-items "$warmup_items"
                       --items "$items" --warmup-seconds "$warmup_seconds"
                       --sample-seconds "$sample_seconds")
  local -a work_args=(--pinned-lane-bench --owner-work "$owner_work" --items "$items" --work-only)
  local -a gate_args=(--pinned-lane-bench --owner-work "$owner_work" --items "$items" --gate-only)
  local before after out status phase_ns work_ns gate_ns
  loadavg "pair $pair role=$role arm=owner-work loadavgBefore"
  before=$loadavg_value
  out=$(timeout "$watchdog" "$bin" "${phase_args[@]}")
  status=$?
  loadavg "pair $pair role=$role arm=owner-work loadavgAfter"
  after=$loadavg_value
  report_driver_status "$pair" "role=$role arm=owner-work" "$bin" "$status" "$out" "${phase_args[*]}" owner-work
  printf 'pinnedbenchrun|pair=%s|mode=owner-work|role=%s|arm=owner-work|commit=%s|binarySha256=%s|bin=%s|args=%s|loadavgBefore=%s|loadavgAfter=%s\n' \
    "$pair" "$role" "$commit" "$bin_sha" "$bin" "${phase_args[*]}" "$before" "$after"
  printf '%s\n' "$out"
  validate_batch "$pair" "role=$role arm=owner-work" "$out" "$items" owner-work
  phase_ns=$batch_ns
  printf 'pinnedbenchcoverage|pair=%s|role=%s|load=owner-work|ownerWork=%s|items=%s|attempted=%s|matched=%s|unmatched=0|pairing=exactId|warmupWindows=%s|warmupEntries=%s|measuredWindows=%s|measuredEntries=%s|totalWindows=%s|totalEntries=%s|elapsedNs=%s|nsPerDelivery=%s\n' \
    "$pair" "$role" "$owner_work" "$batch_items" "$batch_attempted" "$batch_matched" \
    "$batch_warmup_windows" "$batch_warmup_entries" "$batch_windows" "$batch_entries" \
    "$batch_total_windows" "$batch_total_entries" "$batch_elapsed" "$phase_ns"
  loadavg "pair $pair role=$role arm=owner-work-only loadavgBefore"
  before=$loadavg_value
  out=$(timeout "$watchdog" "$bin" "${work_args[@]}")
  status=$?
  loadavg "pair $pair role=$role arm=owner-work-only loadavgAfter"
  after=$loadavg_value
  report_driver_status "$pair" "role=$role arm=owner-work-only" "$bin" "$status" "$out" "${work_args[*]}" owner-work-only
  printf 'pinnedbenchrun|pair=%s|mode=owner-work|role=%s|arm=owner-work-only|commit=%s|binarySha256=%s|bin=%s|args=%s|loadavgBefore=%s|loadavgAfter=%s\n' \
    "$pair" "$role" "$commit" "$bin_sha" "$bin" "${work_args[*]}" "$before" "$after"
  printf '%s\n' "$out"
  validate_batch "$pair" "role=$role arm=owner-work-only" "$out" "$items" owner-work-only
  work_ns=$batch_ns
  printf 'pinnedbenchcoverage|pair=%s|role=%s|load=owner-work-only|ownerWork=%s|items=%s|elapsedNs=%s|nsPerCycle=%s\n' \
    "$pair" "$role" "$owner_work" "$batch_items" "$batch_elapsed" "$work_ns"
  loadavg "pair $pair role=$role arm=owner-work-gate-only loadavgBefore"
  before=$loadavg_value
  out=$(timeout "$watchdog" "$bin" "${gate_args[@]}")
  status=$?
  loadavg "pair $pair role=$role arm=owner-work-gate-only loadavgAfter"
  after=$loadavg_value
  report_driver_status "$pair" "role=$role arm=owner-work-gate-only" "$bin" "$status" "$out" \
    "${gate_args[*]}" owner-work-gate-only
  printf 'pinnedbenchrun|pair=%s|mode=owner-work|role=%s|arm=owner-work-gate-only|commit=%s|binarySha256=%s|bin=%s|args=%s|loadavgBefore=%s|loadavgAfter=%s\n' \
    "$pair" "$role" "$commit" "$bin_sha" "$bin" "${gate_args[*]}" "$before" "$after"
  printf '%s\n' "$out"
  validate_batch "$pair" "role=$role arm=owner-work-gate-only" "$out" "$items" owner-work-gate-only
  gate_ns=$batch_ns
  printf 'pinnedbenchcoverage|pair=%s|role=%s|load=owner-work-gate-only|ownerWork=%s|items=%s|cycleEntries=%s|cycleWindows=%s|elapsedNs=%s|nsPerCycle=%s\n' \
    "$pair" "$role" "$owner_work" "$batch_items" "$batch_entries" "$batch_windows" "$batch_elapsed" "$gate_ns"
  role_share_ns=$(( phase_ns - gate_ns ))
  printf 'pinnedbenchrate|pair=%s|role=%s|phaseNsPerDelivery=%s|workOnlyNsPerCycle=%s|gateOnlyNsPerCycle=%s|estimatedGateOverheadNs=%s|deliveryShareNsPerDelivery=%s|shareBasis=phaseNsPerDelivery-gateOnlyNsPerCycle|shareIsContext=notAGate\n' \
    "$pair" "$role" "$phase_ns" "$work_ns" "$gate_ns" "$(( gate_ns - work_ns ))" "$role_share_ns"
  role_phase_ns=$phase_ns
  role_work_ns=$work_ns
  role_gate_ns=$gate_ns
}

# Validate the captured baseline-only log a distinct-binary candidate run must supply. The log must contain
# exactly one `status=baseline-only` summary, a nine-pair count, equal base/candidate binary digests, a
# harness digest and the self-pair delta median/IQR; those values are left in the `baseline_*` globals and the
# log's own SHA-256 in `baseline_run_sha`. A missing, equal or mismatched field is a setup failure (exit 2)
# naming the field.
validate_baseline_run() {
  local path=$1 count line
  [ -r "$path" ] ||
    setup_error "--baseline-run path is unreadable: $path"
  count=$(grep -c 'pinnedbenchsummary|.*|status=baseline-only' -- "$path" 2>/dev/null || true)
  count=${count:-0}
  [ "$count" -eq 1 ] ||
    setup_error "baseline run $path has $count pinnedbenchsummary records with status=baseline-only, expected exactly 1"
  line=$(grep -m1 'pinnedbenchsummary|.*|status=baseline-only' -- "$path" 2>/dev/null || true)
  [ -n "$line" ] ||
    setup_error "baseline run $path has no pinnedbenchsummary record with status=baseline-only"
  if grep -qE '\|retention=(keep|revert)(\||$)' -- "$path" 2>/dev/null; then
    setup_error "baseline run $path contains a retention keep/revert verdict; a baseline-only log never records one"
  fi
  field "$line" status "baseline run $path"
  [ "$field_value" = baseline-only ] ||
    setup_error "baseline run $path records status='${field_value}', expected baseline-only"
  field "$line" rounds "baseline run $path"
  is_uint "$field_value" && [ "$field_value" -eq "$pairs" ] ||
    setup_error "baseline run $path records rounds='${field_value}', expected $pairs"
  baseline_rounds=$field_value
  field "$line" baseBinarySha256 "baseline run $path"
  baseline_base_sha=$field_value
  is_sha256 "$baseline_base_sha" ||
    setup_error "baseline run $path records a missing or invalid baseBinarySha256: '${baseline_base_sha}'"
  field "$line" candidateBinarySha256 "baseline run $path"
  baseline_candidate_sha=$field_value
  is_sha256 "$baseline_candidate_sha" ||
    setup_error "baseline run $path records a missing or invalid candidateBinarySha256: '${baseline_candidate_sha}'"
  [ "$baseline_base_sha" = "$baseline_candidate_sha" ] ||
    setup_error "baseline run $path records baseBinarySha256=$baseline_base_sha and candidateBinarySha256=$baseline_candidate_sha; a baseline-only self-pair requires equal binary digests"
  field "$line" harnessSha256 "baseline run $path"
  baseline_harness_sha=$field_value
  is_sha256 "$baseline_harness_sha" ||
    setup_error "baseline run $path records a missing or invalid harnessSha256: '${baseline_harness_sha}'"
  field "$line" selfPairDeltaMedianNs "baseline run $path"
  baseline_self_median=$field_value
  is_int "$baseline_self_median" ||
    setup_error "baseline run $path records a missing or non-integer selfPairDeltaMedianNs: '${baseline_self_median}'"
  field "$line" selfPairDeltaIqrNs "baseline run $path"
  baseline_self_iqr=$field_value
  is_int "$baseline_self_iqr" ||
    setup_error "baseline run $path records a missing or non-integer selfPairDeltaIqrNs: '${baseline_self_iqr}'"
  [ "$baseline_base_sha" = "$base_sha" ] ||
    setup_error "baseline run $path records baseBinarySha256=$baseline_base_sha but --base-bin digests to $base_sha"
  [ "$baseline_harness_sha" = "$harness_sha" ] ||
    setup_error "baseline run $path records harnessSha256=$baseline_harness_sha but the current harness digests to $harness_sha"
  [ "$candidate_sha" != "$baseline_candidate_sha" ] ||
    setup_error "candidate binary digests to $candidate_sha, the same value baseline run $path records; a candidate comparison requires a distinct candidateBinarySha256"
  baseline_run_sha=$(sha256_file "$path") || exit 2
}

run_owner_work() {
  local pair role
  local base_phase_pair candidate_phase_pair delta
  local baseline_only=false
  local -a deltas=()
  local -a base_phase=()
  local -a candidate_phase=()
  local -a base_work=()
  local -a candidate_work=()
  local -a base_gate=()
  local -a candidate_gate=()
  local -a base_overhead=()
  local -a candidate_overhead=()
  local -a base_share=()
  local -a candidate_share=()
  local -a roles=()
  base_sha=$(sha256_file "$base_bin") || exit 2
  candidate_sha=$(sha256_file "$candidate_bin") || exit 2
  if [ "$base_sha" = "$candidate_sha" ]; then
    baseline_only=true
    [ -z "$baseline_run" ] ||
      setup_error "--baseline-run belongs to a distinct-binary candidate comparison; this run's base and candidate both digest to $base_sha, so it is a baseline-only self-pair"
  else
    [ -n "$baseline_run" ] ||
      setup_error "--baseline-run is required for a distinct-binary candidate comparison (base=$base_sha candidate=$candidate_sha); give the captured baseline-only log"
    validate_baseline_run "$baseline_run"
  fi
  loadavg "mode=owner-work hostLoadAverage"
  if [ "$baseline_only" = true ]; then
    printf 'pinnedbenchprovenance|mode=owner-work|status=baseline-only|gitHead=%s|baseCommit=%s|candidateCommit=%s|harnessSha256=%s|baseBinarySha256=%s|candidateBinarySha256=%s|ownerWork=%s|hostLoadAverage=%s\n' \
      "$git_head_sha" "$base_commit" "$candidate_commit" "$harness_sha" "$base_sha" "$candidate_sha" \
      "$owner_work" "$loadavg_value"
  else
    printf 'pinnedbenchprovenance|mode=owner-work|status=candidate|gitHead=%s|baseCommit=%s|candidateCommit=%s|harnessSha256=%s|baseBinarySha256=%s|candidateBinarySha256=%s|ownerWork=%s|baselineRunSha256=%s|baselineBaseBinarySha256=%s|baselineHarnessSha256=%s|baselineRounds=%s|hostLoadAverage=%s\n' \
      "$git_head_sha" "$base_commit" "$candidate_commit" "$harness_sha" "$base_sha" "$candidate_sha" \
      "$owner_work" "$baseline_run_sha" "$baseline_base_sha" "$baseline_harness_sha" "$baseline_rounds" \
      "$loadavg_value"
  fi
  printf 'pinnedbenchthreshold|mode=owner-work|rule=delta=baseNsPerDelivery-candidateNsPerDelivery|deltaPositiveRequiredPairs=8|median>IQR|median=5th of nine sorted|q1=3rd|q3=7th|iqr=q3-q1|oneSidedExactP=10/512|timedPhase=oneMonotonicStartAndEnd|warmupItems=%s|measuredItems=%s|ownerWork=%s|gate=oneOpPrefixMutexWindow|staging=producerSpinReady|context=workOnlyNsPerCycle,gateOnlyNsPerCycle,deliveryShareNsPerDelivery\n' \
    "$warmup_items" "$items" "$owner_work"
  for (( pair = 1; pair <= pairs; pair++ )); do
    if (( pair % 2 == 1 )); then
      roles=(base candidate)
    else
      roles=(candidate base)
    fi
    loadavg "pair $pair loadavgBefore"
    printf 'pinnedbenchpair|pair=%s|mode=owner-work|order=%s-first|loadavgBefore=%s\n' \
      "$pair" "${roles[0]}" "$loadavg_value"
    for role in "${roles[@]}"; do
      if [ "$role" = base ]; then
        run_retention_role "$pair" base "$base_bin" "$base_commit" "$base_sha"
        base_phase_pair=$role_phase_ns
        base_phase+=("$role_phase_ns")
        base_work+=("$role_work_ns")
        base_gate+=("$role_gate_ns")
        base_overhead+=("$(( role_gate_ns - role_work_ns ))")
        base_share+=("$role_share_ns")
      else
        run_retention_role "$pair" candidate "$candidate_bin" "$candidate_commit" "$candidate_sha"
        candidate_phase_pair=$role_phase_ns
        candidate_phase+=("$role_phase_ns")
        candidate_work+=("$role_work_ns")
        candidate_gate+=("$role_gate_ns")
        candidate_overhead+=("$(( role_gate_ns - role_work_ns ))")
        candidate_share+=("$role_share_ns")
      fi
    done
    delta=$(( base_phase_pair - candidate_phase_pair ))
    deltas+=("$delta")
    printf 'pinnedbenchround|pair=%s|mode=owner-work|order=%s-first|baseNsPerDelivery=%s|candidateNsPerDelivery=%s|delta=%s\n' \
      "$pair" "${roles[0]}" "$base_phase_pair" "$candidate_phase_pair" "$delta"
    loadavg "pair $pair loadavgAfter"
    printf 'pinnedbenchpair|pair=%s|mode=owner-work|loadavgAfter=%s\n' "$pair" "$loadavg_value"
  done
  median_of base_phase owner-work
  local base_phase_median=$median_value
  median_of base_work owner-work
  local base_work_median=$median_value
  median_of base_gate owner-work
  local base_gate_median=$median_value
  median_of base_overhead owner-work
  local base_overhead_median=$median_value
  median_of base_share owner-work
  local base_share_median=$median_value
  median_of candidate_phase owner-work
  local candidate_phase_median=$median_value
  median_of candidate_work owner-work
  local candidate_work_median=$median_value
  median_of candidate_gate owner-work
  local candidate_gate_median=$median_value
  median_of candidate_overhead owner-work
  local candidate_overhead_median=$median_value
  median_of candidate_share owner-work
  local candidate_share_median=$median_value
  printf 'pinnedbenchsummary|mode=owner-work|role=base|rounds=%s|medianNsPerDelivery=%s|medianWorkOnlyNsPerCycle=%s|medianGateOnlyNsPerCycle=%s|medianEstimatedGateOverheadNs=%s|medianDeliveryShareNsPerDelivery=%s\n' \
    "$pairs" "$base_phase_median" "$base_work_median" "$base_gate_median" "$base_overhead_median" \
    "$base_share_median"
  printf 'pinnedbenchsummary|mode=owner-work|role=candidate|rounds=%s|medianNsPerDelivery=%s|medianWorkOnlyNsPerCycle=%s|medianGateOnlyNsPerCycle=%s|medianEstimatedGateOverheadNs=%s|medianDeliveryShareNsPerDelivery=%s\n' \
    "$pairs" "$candidate_phase_median" "$candidate_work_median" "$candidate_gate_median" \
    "$candidate_overhead_median" "$candidate_share_median"
  if [ "$baseline_only" = true ]; then
    retention_summary baseline-only deltas
  else
    retention_summary candidate deltas
  fi
}

if [ "$pool_step_mode" = true ]; then
  run_pool_step
elif [ "$pool_pair_mode" = true ]; then
  run_pool_pair
elif [ "$component_mode" = true ]; then
  run_component_entry
else
  run_owner_work
fi
