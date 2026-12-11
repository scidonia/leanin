#!/usr/bin/env bash
#
# Paired pinned-lane measurements: nine rounds over two already-built `controls` binaries.
#
# The benchmark is the `controls` executable's `--pinned-lane-bench` mode. One invocation measures owner-only
# push/take, foreign push/drain at one and four producers, and the parked wake at one and four carriers, and
# ends with a summary line carrying F, W1, W4 and D=(W4-W1)/3. This runner builds nothing and changes no
# binary: it runs the two it is given, labels every record with the supplied commit, and records
# /proc/loadavg around each run and each pair.
#
# Frozen protocol: nine pairs (`--pairs 9`), a one-second warm-up (`--warmup-seconds 1`) and a three-second
# sample (`--sample-seconds 3`). Each invocation measures the two wake loads in the order given by
# `--wake-order`; the runner alternates that order per pair (w1-first on odd pairs, w4-first on even) and
# alternates the two binaries' order per pair (base first on odd pairs, candidate first on even). Both
# binaries of a pair get the same wake order, so a round is not biased by which load ran first.
#
# The compared values are per completed delivery:
#   F  = foreign-1 per-delivery span from the producer's own push to the owner's draining take, with no
#        parked carrier (lane and shared cell, no broadcast); the round handshake is outside the span
#   W1 = push to one parked target, timed from the push to the target's lane take
#   W4 = the same push with four parked carriers: the target plus three decoys on distinct empty lanes
#   D  = (W4 - W1) / 3, nanoseconds per additional parked carrier per delivery
#
# Each wake push is gated on the readiness token every named actor publishes immediately before it parks and
# only then on the public `snapshot.parked` count being exactly 1 or 4. The driver prints the actor labels
# and the token it observed for each in the wake record it emits.
#
# Predeclared Stage-2 threshold, evaluated per side over the nine rounds:
#
#   all nine D_j > 0   and   median(D) >= median(F) + IQR(D)
#
# where F is the foreign-1 `nsPerDelivery` of the same round, the median is the fifth of the nine sorted
# values, Q1 is the third and Q3 the seventh (the median of each five-value half), and IQR = Q3 - Q1. If the
# rule does not hold, including when the deltas are too noisy to separate, stop after Stage 1. The gate is
# read from the candidate's summary; the base's summary is printed for the paired comparison.
#
# Stage 1 is compared by passing the unoptimized binary as base and the Stage-1 binary as candidate. The
# Stage-2 gate must self-pair the post-Stage-1 binary: pass that one binary as both base and candidate and
# append `--stage2-decision --baseline-digest <recorded baseline SHA-256>`, so every F/W1/W4/D in the
# threshold comes from that artifact. The runner issues `stage2=proceed|stop` only when all of the following
# hold: `--stage2-decision` was given, both binary digests were computed and validated, the two digests match
# (a true self-pair), and the self-paired digest differs from `--baseline-digest`. Supplying the flag for a
# non-self-pair, for the baseline artifact itself, or without a valid digest is a setup error (exit 2) and
# never produces a threshold result. Without the flag the candidate's summary carries
# `stage2=not-applicable` and the base's `stage2=not-evaluated`, so no decision is issued; if Stage 1
# does not land, skip Stage 2.
#
# Usage (the binary paths must be absolute; commits are full 40- or 64-character ids):
#
#   nix develop -c bash tests/pinned-lane-bench.sh \
#     --base-bin <absolute controls path> --base-commit <full commit> \
#     --candidate-bin <absolute controls path> --candidate-commit <full commit> \
#     --pairs 9 --warmup-seconds 1 --sample-seconds 3
#
# Harness self-test (no arguments, no binary, no measurement): PINNED_LANE_BENCH_TIMEOUT_TEST=<load> checks
# the watchdog diagnostic. A stub prints an arm that completed and then the chosen arm's flushed start
# banner, then overruns a one-second timeout; the self-test exits 0 only when the same handler exits 2 and
# names exactly that arm. It writes nothing and takes about a second.
#
# For the initial baseline self-pair, pass the same binary and commit on both sides. Before a later stage,
# save the prior stage's `controls` binary outside the worktree and pair it with the newly built one. The
# Stage-2 decision is taken only on a self-pair of the post-Stage-1 artifact, appending
# `--stage2-decision --baseline-digest <recorded baseline SHA-256>`, never on the baseline self-pair.
#
# Output is pipe-delimited on stdout: `pinnedbenchrunner` and `pinnedbenchthreshold` for the setup,
# `pinnedbenchpair` and `pinnedbenchrun` for the pairing, `pinnedbenchround` for each side's per-round
# values, and `pinnedbenchsummary` for the median/IQR, the Stage-2 inputs and — only under the conditions
# above — the Stage-2 decision. `pinnedbenchstart` names each load arm as it begins, flushed before its
# warm-up, so a watchdog timeout is attributed to the arm that was running rather than to the last arm that
# finished. The mode's own `pinnedbench|...` records are printed in between, including each wake record's actor
# labels and per-actor tokens. No file is written: the measurement record belongs outside this repository.
#
# This can falsify a reading and cannot establish adequacy, and it cannot separate the change from the
# machine: a pair is evidence about this host at this time. Exit 1 is a failed measurement; exit 2 is a
# setup error, including a digest that is missing, unreadable or not 64 hex characters, an invalid Stage-2
# flag combination, and a run that exceeds the watchdog (the arm whose start banner was last read is named,
# or `load=unobserved` when none was).

set -u -o pipefail

setup_error() {
  printf 'pinned-lane-bench: SETUP ERROR: %s\n' "$1" >&2
  exit 2
}

usage() {
  cat >&2 <<'EOF'
usage: tests/pinned-lane-bench.sh --base-bin ABS --base-commit SHA
                                  --candidate-bin ABS --candidate-commit SHA
                                  [--pairs 9] [--warmup-seconds 1] [--sample-seconds 3]
                                  [--stage2-decision --baseline-digest SHA256]

--stage2-decision is issued only for a true self-pair (the same binary in both slots) whose
verified SHA-256 differs from --baseline-digest, the recorded unoptimized baseline digest.
It must be given together with --baseline-digest; either flag alone is a setup error.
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

loadavg() {
  if [ -r /proc/loadavg ]; then
    awk '{ printf "%s,%s,%s", $1, $2, $3 }' /proc/loadavg
  else
    printf 'unavailable'
  fi
}

# The SHA-256 of one binary, checked at every step: an unavailable `sha256sum`, an unreadable file, a nonzero
# status, or any output that is not exactly 64 hex characters is a setup failure (exit 2), never a measurement.
digest() {
  local path=$1 out status
  if ! command -v sha256sum >/dev/null 2>&1; then
    printf 'pinned-lane-bench: SETUP ERROR: sha256sum is unavailable; cannot verify binary digests\n' >&2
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

# The value of one pipe-delimited field of one record line.
field() {
  printf '%s\n' "$1" | tr '|' '\n' | awk -F= -v key="$2" '$1 == key { print $2; exit }'
}

# The load arm named by the last start banner in one run's captured output, or empty when the run printed
# none before the watchdog ended it. The arms run in sequence, so the last banner is the arm that was
# running. A completion record is deliberately not consulted: an arm prints its `pinnedbench|load=` record
# only after it ends, so a killed arm never has one and any record seen here belongs to an earlier arm.
last_started_arm() {
  printf '%s\n' "$1" | sed -n 's/^pinnedbenchstart|load=\([^|]*\).*/\1/p' | tail -n 1
}

# Report one watchdog timeout as a setup failure (exit 2), naming the arm whose start banner was last read,
# or `load=unobserved` when the run printed none.
timeout_setup_error() {
  local pair=$1 role=$2 bin=$3 seconds=$4 captured=$5 args=$6 arm
  arm=$(last_started_arm "$captured")
  if [ -n "$arm" ]; then
    setup_error "pair $pair $role timed out after ${seconds}s during load=${arm}: setup failure, not a measurement (binary=$bin args=${args})"
  fi
  setup_error "pair $pair $role timed out after ${seconds}s with no started load arm observed (load=unobserved): setup failure, not a measurement (binary=$bin args=${args})"
}

# Harness self-test, no arguments and no measurement: PINNED_LANE_BENCH_TIMEOUT_TEST=<load> checks the
# watchdog diagnostic above. A stub stands in for one run: it prints an arm that already completed, then the
# chosen arm's start banner (the driver flushes that line before its warm-up), then overruns a one-second
# timeout. The same parser and handler decide the outcome, and the self-test exits 0 only when the handler
# exits 2 and names exactly the chosen arm. It writes nothing and takes about a second.
if [ -n "${PINNED_LANE_BENCH_TIMEOUT_TEST:-}" ]; then
  self_arm=$PINNED_LANE_BENCH_TIMEOUT_TEST
  self_seconds=1
  case "$self_arm" in
    owner | foreign-1 | foreign-4 | wake-1 | wake-4) ;;
    *)
      printf 'pinned-lane-bench: SELF-TEST FAILED: unknown load arm %s (expected owner, foreign-1, foreign-4, wake-1 or wake-4)\n' \
        "$self_arm" >&2
      exit 1
      ;;
  esac
  self_out=$(timeout "$self_seconds" bash -c '
    printf "pinnedbench|load=stub-previous-arm|items=1|ops=2|nsPerDelivery=1\n"
    printf "pinnedbenchstart|load=%s\n" "$1"
    exec sleep 30
  ' pinned-lane-bench-selftest "$self_arm")
  self_status=$?
  if [ "$self_status" -ne 124 ]; then
    printf 'pinned-lane-bench: SELF-TEST FAILED: the stub run exited %s, expected the watchdog status 124\n' \
      "$self_status" >&2
    exit 1
  fi
  self_message=$(timeout_setup_error 1 base /stub/controls "$self_seconds" "$self_out" \
    "--pinned-lane-bench --warmup-seconds 1 --sample-seconds 3 --wake-order w1-first" 2>&1)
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
    *"load=stub-previous-arm"* | *"load=unobserved"*)
      printf 'pinned-lane-bench: SELF-TEST FAILED: the timeout handler attributed the timeout to an arm other than load=%s\n%s\n' \
        "$self_arm" "$self_message" >&2
      exit 1
      ;;
  esac
  self_unobserved=$(timeout_setup_error 1 base /stub/controls "$self_seconds" "" \
    "--pinned-lane-bench" 2>&1)
  self_unobserved_status=$?
  if [ "$self_unobserved_status" -ne 2 ]; then
    printf 'pinned-lane-bench: SELF-TEST FAILED: the timeout handler exited %s without a start banner, expected 2\n%s\n' \
      "$self_unobserved_status" "$self_unobserved" >&2
    exit 1
  fi
  case "$self_unobserved" in
    *"load=unobserved"*) ;;
    *)
      printf 'pinned-lane-bench: SELF-TEST FAILED: output without a start banner did not report load=unobserved\n%s\n' \
        "$self_unobserved" >&2
      exit 1
      ;;
  esac
  printf 'pinned-lane-bench: SELF-TEST PASSED: a timeout during load=%s exits 2 and names that arm\n' "$self_arm"
  exit 0
fi

base_bin=""
base_commit=""
candidate_bin=""
candidate_commit=""
pairs=9
warmup_seconds=1
sample_seconds=3
watchdog=300
stage2_decision=false
baseline_digest=""
baseline_sha=""

while [ "$#" -gt 0 ]; do
  case "$1" in
    --base-bin) expect_value "$@"; base_bin=$2; shift 2 ;;
    --base-commit) expect_value "$@"; base_commit=$2; shift 2 ;;
    --candidate-bin) expect_value "$@"; candidate_bin=$2; shift 2 ;;
    --candidate-commit) expect_value "$@"; candidate_commit=$2; shift 2 ;;
    --pairs) expect_value "$@"; pairs=$2; shift 2 ;;
    --warmup-seconds) expect_value "$@"; warmup_seconds=$2; shift 2 ;;
    --sample-seconds) expect_value "$@"; sample_seconds=$2; shift 2 ;;
    --stage2-decision) stage2_decision=true; shift ;;
    --baseline-digest) expect_value "$@"; baseline_digest=$2; shift 2 ;;
    -h | --help) usage; exit 0 ;;
    *) setup_error "unknown argument: $1" ;;
  esac
done

[ -n "$base_bin" ] || setup_error "--base-bin is required"
[ -n "$base_commit" ] || setup_error "--base-commit is required"
[ -n "$candidate_bin" ] || setup_error "--candidate-bin is required"
[ -n "$candidate_commit" ] || setup_error "--candidate-commit is required"
is_absolute "$base_bin" || setup_error "--base-bin must be absolute, got '$base_bin'"
is_absolute "$candidate_bin" || setup_error "--candidate-bin must be absolute, got '$candidate_bin'"
[ -x "$base_bin" ] || setup_error "base binary is not executable: $base_bin"
[ -x "$candidate_bin" ] || setup_error "candidate binary is not executable: $candidate_bin"
is_commit "$base_commit" || setup_error "--base-commit must be a full 40- or 64-character hex id, got '$base_commit'"
is_commit "$candidate_commit" || setup_error "--candidate-commit must be a full 40- or 64-character hex id, got '$candidate_commit'"
is_uint "$pairs" && [ "$pairs" -eq 9 ] || setup_error "the frozen protocol is nine pairs, got --pairs '$pairs'"
is_uint "$warmup_seconds" && [ "$warmup_seconds" -eq 1 ] ||
  setup_error "the frozen protocol is a one-second warm-up, got --warmup-seconds '$warmup_seconds'"
is_uint "$sample_seconds" && [ "$sample_seconds" -eq 3 ] ||
  setup_error "the frozen protocol is a three-second sample, got --sample-seconds '$sample_seconds'"

if [ "$stage2_decision" = true ] && [ -z "$baseline_digest" ]; then
  setup_error "--stage2-decision requires --baseline-digest <recorded baseline SHA-256>"
fi
if [ "$stage2_decision" != true ] && [ -n "$baseline_digest" ]; then
  setup_error "--baseline-digest is only meaningful with --stage2-decision; add the flag or drop the digest"
fi
if [ -n "$baseline_digest" ]; then
  is_sha256 "$baseline_digest" ||
    setup_error "--baseline-digest must be 64 hex characters, got '$baseline_digest'"
  baseline_sha=$(printf '%s' "$baseline_digest" | tr 'A-F' 'a-f')
fi

base_sha=$(digest "$base_bin") || exit 2
candidate_sha=$(digest "$candidate_bin") || exit 2
self_paired=false
if [ "$base_sha" = "$candidate_sha" ]; then
  self_paired=true
fi
if [ "$stage2_decision" = true ]; then
  [ "$self_paired" = true ] ||
    setup_error "--stage2-decision needs a true self-pair, but the binary digests differ (base $base_sha, candidate $candidate_sha); pass the post-Stage-1 binary in both slots"
  [ "$candidate_sha" != "$baseline_sha" ] ||
    setup_error "--stage2-decision refuses the baseline artifact: the self-paired digest $candidate_sha equals --baseline-digest; measure the post-Stage-1 artifact instead"
fi

declare -a base_f=() base_d=() cand_f=() cand_d=()

# Run one binary once for one pair and one role; print its records, then the round line the summary reads.
run_one() {
  local pair=$1 role=$2 commit=$3 bin=$4 order=$5
  local -a args=(--pinned-lane-bench --warmup-seconds "$warmup_seconds"
                 --sample-seconds "$sample_seconds" --wake-order "$order")
  local before after out status line f w1 w4 d value arm
  before=$(loadavg)
  out=$(timeout "$watchdog" "$bin" "${args[@]}")
  status=$?
  after=$(loadavg)
  if [ "$status" -ne 0 ]; then
    if [ "$status" -eq 124 ]; then
      timeout_setup_error "$pair" "$role" "$bin" "$watchdog" "$out" "${args[*]}"
    fi
    printf 'pinned-lane-bench: MEASUREMENT FAILED: pair=%s role=%s status=%s binary=%s args=%s\n' \
      "$pair" "$role" "$status" "$bin" "${args[*]}" >&2
    exit 1
  fi
  printf 'pinnedbenchrun|pair=%s|role=%s|commit=%s|wakeOrder=%s|bin=%s|args=%s|loadavgBefore=%s\n' \
    "$pair" "$role" "$commit" "$order" "$bin" "${args[*]}" "$before"
  printf '%s\n' "$out"
  printf 'pinnedbenchrun|pair=%s|role=%s|commit=%s|wakeOrder=%s|loadavgAfter=%s\n' \
    "$pair" "$role" "$commit" "$order" "$after"
  line=$(printf '%s\n' "$out" | grep -m1 '^pinnedbenchsummary|' || true)
  if [ -z "$line" ]; then
    printf 'pinned-lane-bench: MEASUREMENT FAILED: pair=%s role=%s printed no pinnedbenchsummary line\n' \
      "$pair" "$role" >&2
    exit 1
  fi
  f=$(field "$line" F)
  w1=$(field "$line" W1)
  w4=$(field "$line" W4)
  d=$(field "$line" D)
  for value in "$f" "$w1" "$w4" "$d"; do
    if ! [[ "$value" =~ ^-?[0-9]+$ ]]; then
      printf 'pinned-lane-bench: MEASUREMENT FAILED: pair=%s role=%s summary has a malformed numeric field (%s)\n' \
        "$pair" "$role" "$line" >&2
      exit 1
    fi
  done
  printf 'pinnedbenchround|pair=%s|role=%s|commit=%s|wakeOrder=%s|F=%s|W1=%s|W4=%s|D=%s|loadavgBefore=%s|loadavgAfter=%s\n' \
    "$pair" "$role" "$commit" "$order" "$f" "$w1" "$w4" "$d" "$before" "$after"
  if [ "$role" = base ]; then
    base_f+=("$f")
    base_d+=("$d")
  else
    cand_f+=("$f")
    cand_d+=("$d")
  fi
}

# Median and IQR over the nine rounds of one side, then the predeclared threshold. The Stage-2 decision is
# issued only for the candidate side and only when --stage2-decision was given, which the setup checks
# confined to a true self-pair of an artifact whose digest differs from --baseline-digest. Every other
# combination stays not-applicable; a baseline self-pair never yields a decision.
summarize() {
  local role=$1 dname=$2 fname=$3
  local -n ds=$dname
  local -n fs=$fname
  if [ "${#ds[@]}" -ne "$pairs" ] || [ "${#fs[@]}" -ne "$pairs" ]; then
    setup_error "summary for $role expected $pairs rounds, got ${#ds[@]} D and ${#fs[@]} F"
  fi
  local -a sd sf
  mapfile -t sd < <(printf '%s\n' "${ds[@]}" | sort -n)
  mapfile -t sf < <(printf '%s\n' "${fs[@]}" | sort -n)
  local median_d=${sd[4]} q1_d=${sd[2]} q3_d=${sd[6]}
  local median_f=${sf[4]}
  local iqr_d=$(( q3_d - q1_d ))
  local all_positive=true met=false stage=not-applicable v
  for v in "${ds[@]}"; do
    if [ "$v" -le 0 ]; then all_positive=false; fi
  done
  if [ "$all_positive" = true ] && [ "$median_d" -ge $(( median_f + iqr_d )) ]; then
    met=true
  fi
  if [ "$role" = candidate ] && [ "$stage2_decision" = true ]; then
    if [ "$met" = true ]; then stage=proceed; else stage=stop; fi
  elif [ "$role" = base ]; then
    stage=not-evaluated
  fi
  printf 'pinnedbenchsummary|role=%s|rounds=%s|selfPaired=%s|stage2Decision=%s|baselineSha256=%s|medianD=%s|q1D=%s|q3D=%s|iqrD=%s|medianF=%s|allPositive=%s|thresholdMet=%s|stage2=%s\n' \
    "$role" "$pairs" "$self_paired" "$stage2_decision" "$baseline_field" \
    "$median_d" "$q1_d" "$q3_d" "$iqr_d" "$median_f" "$all_positive" "$met" "$stage"
}

baseline_field=none
if [ -n "$baseline_sha" ]; then baseline_field=$baseline_sha; fi

printf 'pinnedbenchrunner|pairs=%s|warmupSeconds=%s|sampleSeconds=%s|selfPaired=%s|stage2Decision=%s|baselineSha256=%s|baseBin=%s|baseCommit=%s|baseSha256=%s|candidateBin=%s|candidateCommit=%s|candidateSha256=%s\n' \
  "$pairs" "$warmup_seconds" "$sample_seconds" "$self_paired" "$stage2_decision" "$baseline_field" \
  "$base_bin" "$base_commit" "$base_sha" \
  "$candidate_bin" "$candidate_commit" "$candidate_sha"
printf 'pinnedbenchthreshold|stage2=all nine D_j > 0 and median(D) >= median(F) + IQR(D)|units=ns per completed delivery, D ns per additional parked carrier per delivery|D=(W4-W1)/3|F=foreign-1 per-delivery push-to-drain-take span, no parked carrier|wakeGate=per-actor readiness token then snapshot.parked|median=5th of nine sorted|q1=3rd|q3=7th|iqr=q3-q1|gate=stage2-decision on a true self-pair whose digest differs from baseline-digest, otherwise no decision\n'

for (( pair = 1; pair <= pairs; pair++ )); do
  if (( pair % 2 == 1 )); then
    order=w1-first
    roles=(base candidate)
  else
    order=w4-first
    roles=(candidate base)
  fi
  printf 'pinnedbenchpair|pair=%s|wakeOrder=%s|order=%s-first|loadavgBefore=%s\n' \
    "$pair" "$order" "${roles[0]}" "$(loadavg)"
  for role in "${roles[@]}"; do
    if [ "$role" = base ]; then
      run_one "$pair" base "$base_commit" "$base_bin" "$order"
    else
      run_one "$pair" candidate "$candidate_commit" "$candidate_bin" "$order"
    fi
  done
  printf 'pinnedbenchpair|pair=%s|wakeOrder=%s|loadavgAfter=%s\n' "$pair" "$order" "$(loadavg)"
done

summarize base base_d base_f
summarize candidate cand_d cand_f
