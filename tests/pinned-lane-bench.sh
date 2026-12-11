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
#   F  = foreign-1 per-delivery span from the producer's own push to the owner's take that returned that
#        ID, with no parked carrier (lane and shared cell, no broadcast); the phase gate, the producer
#        quiescence and the log join are outside the span, and the producers push freely while it is open
#   W1 = push to one parked target, timed from the push to the target's take that returned the pushed ID
#   W4 = the same push with four parked carriers: the target plus three decoys on distinct empty lanes
#   D  = (W4 - W1) / 3, nanoseconds per additional parked carrier per delivery
#
# Only a delivery whose take returned the ID the load pushed contributes to its average. Every load record
# carries that coverage: `attempted` deliveries, `matched` takes that returned the pushed ID and were
# averaged, `unmatched` takes that did not pair and were excluded, and `emptyPolls` between them. The loads
# whose deliveries carry an item ID also record a bounded witness of the pairing — at most eight exact
# `(itemId, t0, t1)` triples as `witnessCap=8|witnessCount=…|witness=id,t0,t1;…` — so the record names the
# IDs and stamps it paired rather than only how many; the owner load pairs each take's value and records no
# ID witness. A foreign load whose item IDs do not pair does not record at all: it prints one
# `pinnedbenchpairingerror` record and exits 2. The runner prints one `pinnedbenchcoverage` line per load per
# run, tagged with the pair and role and carrying that witness, so a round whose pairing was incomplete or
# unnamed is visible in the output rather than silently averaged.
#
# Each wake push is gated on the carriers' current park state: every named actor must be inside its own
# `Executor.park` call — the target having entered a new call since the previous push, a decoy possibly still
# inside the call that a broadcast released and re-waited — and only then on the public `snapshot.parked`
# count being exactly 1 or 4. A decoy's readiness token therefore may stay unchanged while its call has not
# returned. A gate that does not converge is a setup failure: the driver prints a `pinnedbenchgateerror`
# record naming the arm, the actors not at their park and the tokens it read, and exits 2, which this runner
# reports as a setup error (exit 2) naming the same arm and actors — never as a measurement failure. The
# driver prints the actor labels and the token it observed for each in the wake record it emits.
#
# Predeclared fan-out materiality rule, evaluated per side over the nine rounds:
#
#   all nine D_j > 0   and   median(D) >= median(F) + IQR(D)
#
# where F is the foreign-1 `nsPerDelivery` of the same round, the median is the fifth of the nine sorted
# values, Q1 is the third and Q3 the seventh (the median of each five-value half), and IQR = Q3 - Q1. The rule
# is advisory only: the runner reports whether the arithmetic would motivate a fan-out change, and never a
# go/no-go decision. The result is read from the candidate's summary; the base's summary is printed for the
# paired comparison.
#
# The unoptimized binary is compared as base against a candidate by passing one in each slot. The fan-out
# diagnostic must self-pair a single binary: pass that one binary as both base and candidate and append
# `--stage2-diagnostic --baseline-run <log> --rejected-run <log>`, so every F/W1/W4/D in the rule comes from
# that artifact. `--baseline-run` is the captured output of a baseline run that completed all nine pairs —
# the only kind of run that prints a `pinnedbenchbaseline` record — and `--rejected-run` is the captured
# output of the attempt that failed, whose artifact must never be reused as a baseline.
#
# Every successful run ends by printing four `pinnedbenchbaseline|` lines, one field each, and nothing else
# claims to be a baseline:
#
#   pinnedbenchbaseline|gitHead=<commit>
#   pinnedbenchbaseline|harnessSha256=<64 hex characters>
#   pinnedbenchbaseline|binarySha256=<64 hex characters>
#   pinnedbenchbaseline|hostLoadAverage=<load1,load5,load15>
#
# `harnessSha256` is one SHA-256 over the contents of the harness's own sources in a fixed order —
# `LeanIn/Exe/Controls.lean`, `LeanIn/Exe/PinnedLaneBench.lean`, then this runner — so an uncommitted harness
# edit between a baseline run and a fan-out diagnostic run changes the digest. `gitHead` records the commit
# the run happened on, for orientation only: it is not compared, because a commit id cannot distinguish a
# committed harness from an edited one. `binarySha256` names the measured artifact, the candidate slot; a
# self-pair makes that the only binary in the run, which is why only a self-paired baseline log is accepted as
# provenance.
#
# The runner reports the advisory diagnostic `fanout=would-motivate|would-not-motivate` only when all of the
# following hold: `--stage2-diagnostic` was given with both logs; the baseline log is a completed nine-pair
# self-pair and its four-field record parsed with every field valid; the current `harnessSha256` equals the
# record's; both binary digests were computed and validated and match each other (a true self-pair); and the
# self-paired digest differs from both the record's `binarySha256` and the digest the rejected log's
# `pinnedbenchrunner` header names. A missing or invalid record field, an incomplete or non-self-paired
# baseline log, a baseline that equals the rejected attempt's digest, a changed harness, a non-self-pair, and
# a self-paired digest equal to either the baseline or the rejected artifact are all setup errors (exit 2) and
# never produce a diagnostic result. Without the flag the candidate's summary carries
# `fanout=not-applicable` and the base's `fanout=not-evaluated`, so no diagnostic is reported.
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
# names exactly that arm. It writes nothing and takes about a second. PINNED_LANE_BENCH_GATE_TEST=1 feeds a
# synthetic `pinnedbenchgateerror` record through the gate handler and exits 0 only when that handler exits 2
# naming the record's load arm and missing actors.
#
# For the initial baseline self-pair, pass the same binary and commit on both sides, capture the run's output,
# and keep that capture: its `pinnedbenchbaseline` record is the only valid baseline provenance, and the log
# of an attempt that failed carries none. To compare two builds, save the prior build's `controls` binary
# outside the worktree and pair it with the newly built one. The advisory fan-out diagnostic is taken only on
# a self-pair of one binary, appending
# `--stage2-diagnostic --baseline-run <baseline capture> --rejected-run <failed attempt capture>`, never on the
# baseline self-pair.
#
# Output is pipe-delimited on stdout: `pinnedbenchrunner` and `pinnedbenchthreshold` for the setup,
# `pinnedbenchpair` and `pinnedbenchrun` for the pairing, `pinnedbenchcoverage` for each measured load's
# attempted/matched/unmatched delivery coverage and exact-ID witness within a run, `pinnedbenchround` for
# each side's per-round values, `pinnedbenchsummary` for the median/IQR and the fan-out diagnostic's inputs
# and — only under the conditions above — its advisory `fanout=would-motivate|would-not-motivate` result, and
# `pinnedbenchbaseline` for the four provenance fields,
# printed once after the last pair and both summaries. `pinnedbenchstart` names each load arm as it begins,
# flushed before its warm-up, so a watchdog timeout is attributed to the arm that was running rather than to
# the last arm that finished. A wake load whose readiness gate does not converge ends the driver with exit 2
# and one `pinnedbenchgateerror` record carrying `load`, `missingActors`, `atPark`, `actorTokens` and the last
# public state; a foreign load whose item IDs do not pair ends it with exit 2 and one
# `pinnedbenchpairingerror` record carrying the load, the defect and the offending ID or count. The runner
# reports both as setup errors. The mode's own `pinnedbench|...` records are printed
# in between, including each load's `attempted`, `matched`, `unmatched` counts and its exact-ID witness, and
# each wake record's actor labels and per-actor tokens. No file is written: the measurement record belongs
# outside this repository.
#
# This can falsify a reading and cannot establish adequacy, and it cannot separate the change from the
# machine: a pair is evidence about this host at this time. Exit 1 is a failed measurement; exit 2 is a
# setup error, including a binary digest or harness path that is missing, unreadable or not 64 hex characters,
# a baseline record with a missing, repeated or malformed field, a baseline that is the rejected attempt's
# artifact, a harness whose content digest differs from the baseline's, an invalid fan-out diagnostic flag
# combination, a wake readiness gate that did not converge (the arm and the actors not at their park are
# named), a foreign item-ID pairing defect (the load, the defect and the ID or count are named), a completed
# run whose five load records do not carry their matched-ID coverage and exact-ID witness (the average would
# otherwise hide which deliveries it paired), and a run that exceeds the watchdog (the arm whose start banner
# was last read is named, or `load=unobserved` when none was).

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
                                  [--stage2-diagnostic --baseline-run LOG --rejected-run LOG]

--stage2-diagnostic reports the advisory fanout=would-motivate|would-not-motivate result, and only for a
true self-pair (the same binary in both slots) whose verified SHA-256 differs from both the binarySha256 of a
completed baseline run and the SHA-256 the rejected attempt's log records, while the harness content digest
still matches the baseline's. --baseline-run and --rejected-run are both required with it; either flag alone
is a setup error. The result is a diagnostic, not a go/no-go decision.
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

# The three load figures `/proc/loadavg` starts with, as `loadavg()` renders them. A baseline record binds a
# real reading, so the explicit `unavailable` fallback is not a provenance value here.
is_loadavg() {
  printf '%s' "$1" | grep -Eq '^[0-9]+\.[0-9]+,[0-9]+\.[0-9]+,[0-9]+\.[0-9]+$'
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

# The repository root this runner belongs to, so the harness digest describes the tree that holds the driver
# and this script rather than whatever directory the caller happened to run from.
script_dir=$(dirname -- "${BASH_SOURCE[0]}")
script_root=$(cd -- "$script_dir/.." && pwd) ||
  setup_error "cannot resolve the repository root from ${BASH_SOURCE[0]}"

# The harness's own sources, in the fixed order the content digest consumes them: the mode's entry point, the
# driver that implements the measurements, then this runner.
harness_paths=(LeanIn/Exe/Controls.lean LeanIn/Exe/PinnedLaneBench.lean tests/pinned-lane-bench.sh)

# One SHA-256 over the harness's own sources, fed as `path NUL contents NUL` for each path in the fixed order
# above. The path and the NUL after each file keep the stream unambiguous — no two different harnesses can
# concatenate to the same bytes — and the digest names the content that produced a run's numbers, which a
# commit id cannot, because a commit id stays the same across an uncommitted harness edit. An unreadable path
# or an unusable `sha256sum` is a setup failure (exit 2): the callers report the return status and exit,
# because a value that is not a digest must never be recorded.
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

# The repository's HEAD as this run saw it, recorded beside the digest for orientation. The fan-out
# diagnostic's provenance guard compares the content digest rather than this commit id, because a commit id
# names a whole tree and does not change when the harness is edited without committing.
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

# The value of one pipe-delimited field of one record line.
field() {
  printf '%s\n' "$1" | tr '|' '\n' | awk -F= -v key="$2" '$1 == key { print $2; exit }'
}

# One coverage line per measured load in a completed run: the deliveries the load attempted, the takes that
# returned the ID it pushed — only those contributed a span to that load's average — the takes that did not
# pair, which the driver counted and excluded rather than averaging, and the bounded witness of the pairing:
# up to eight exact `(itemId, t0, t1)` triples. Tagged with the pair and role, so each round's coverage is
# attributable; the load record itself carries the same counts, and this line makes an incomplete or unnamed
# round visible in the run's output instead of leaving it inside an average.
#
# A completed run prints five measured loads — owner, foreign-1, foreign-4, wake-1 and wake-4 — and each of
# them carries the three coverage counts. The four loads whose deliveries carry item IDs also carry
# `witnessCap`, `witnessCount` and `witness`; the witness must hold exactly `min(matched, witnessCap)` exact
# triples, each of them `itemId,t0,t1`. The owner load pairs each take's value instead, so its witness reads
# `valueCheckedAtTake`. A binary that leaves the counts or the witness out is reporting an average without
# saying which deliveries it paired, so its records are refused as a setup error rather than summarized.
print_coverage() {
  local pair=$1 role=$2 captured=$3 line load attempted matched unmatched wcap wcount witness fraction expected loads=0 entry
  local -a entries=()
  while IFS= read -r line; do
    case "$line" in
      'pinnedbench|load='*) ;;
      *) continue ;;
    esac
    loads=$(( loads + 1 ))
    load=$(field "$line" load)
    attempted=$(field "$line" attempted)
    matched=$(field "$line" matched)
    unmatched=$(field "$line" unmatched)
    [ -n "$load" ] ||
      setup_error "pair $pair $role printed a pinnedbench load record without a load field: $line"
    case "$attempted" in '' | *[!0-9]*)
      setup_error "pair $pair $role load=$load printed no numeric attempted coverage, so its average cannot say which deliveries it paired"
      ;;
    esac
    case "$matched" in '' | *[!0-9]*)
      setup_error "pair $pair $role load=$load printed no numeric matched coverage, so its average cannot say which deliveries it paired"
      ;;
    esac
    case "$unmatched" in '' | *[!0-9]*)
      setup_error "pair $pair $role load=$load printed no numeric unmatched coverage, so its average cannot say which deliveries it excluded"
      ;;
    esac
    if [ "$load" = owner ]; then
      # The owner load pairs each take's value with the push it serves; it has no item IDs to witness.
      wcap=n/a
      wcount=0
      witness=valueCheckedAtTake
    else
      wcap=$(field "$line" witnessCap)
      wcount=$(field "$line" witnessCount)
      witness=$(field "$line" witness)
      [ "$wcap" = 8 ] ||
        setup_error "pair $pair $role load=$load printed witnessCap='$wcap', expected the frozen cap of 8"
      case "$wcount" in '' | *[!0-9]*)
        setup_error "pair $pair $role load=$load printed no numeric witnessCount, so its record names no exact item ID it paired"
        ;;
      esac
      expected=$matched
      if [ "$expected" -gt 8 ]; then expected=8; fi
      [ "$wcount" -eq "$expected" ] ||
        setup_error "pair $pair $role load=$load printed witnessCount=$wcount, expected min(matched=$matched, witnessCap=8)"
      entries=()
      if [ -n "$witness" ]; then
        IFS=';' read -r -a entries <<< "$witness"
      fi
      [ "${#entries[@]}" -eq "$wcount" ] ||
        setup_error "pair $pair $role load=$load names ${#entries[@]} witness entries but witnessCount=$wcount"
      for entry in "${entries[@]}"; do
        if ! [[ "$entry" =~ ^[0-9]+,[0-9]+,[0-9]+$ ]]; then
          setup_error "pair $pair $role load=$load witness entry '$entry' is not an exact itemId,t0,t1 triple"
        fi
      done
    fi
    fraction=undefined
    if [ "$attempted" -gt 0 ]; then
      fraction=$(awk -v m="$matched" -v a="$attempted" 'BEGIN { printf "%.6f", m / a }')
    fi
    printf 'pinnedbenchcoverage|pair=%s|role=%s|load=%s|attempted=%s|matched=%s|unmatched=%s|witnessCap=%s|witnessCount=%s|witness=%s|rateBasis=matched/attempted|matchedFraction=%s\n' \
      "$pair" "$role" "$load" "$attempted" "$matched" "$unmatched" "$wcap" "$wcount" "$witness" "$fraction"
  done < <(printf '%s\n' "$captured")
  [ "$loads" -eq 5 ] ||
    setup_error "pair $pair $role printed $loads measured load records, expected 5 (owner, foreign-1, foreign-4, wake-1, wake-4)"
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

# Report one wake-gate failure as a setup failure (exit 2): the driver exits 2 and prints one
# `pinnedbenchgateerror` record naming the load arm, the actors not at their park and the generations it last
# read. The runner names the same arm and actors, so a gate that never converged is never read as a
# measurement failure.
gate_setup_error() {
  local pair=$1 role=$2 bin=$3 status=$4 record=$5 load missing
  load=$(field "$record" load)
  missing=$(field "$record" missingActors)
  [ -n "$load" ] || load=unknown
  [ -n "$missing" ] || missing=none
  setup_error "pair $pair $role exited $status at the wake readiness gate (load=$load missingActors=$missing): setup failure, not a measurement (binary=$bin record=$record)"
}

# Report one foreign item-ID pairing defect as a setup failure (exit 2): the driver exits 2 and prints one
# `pinnedbenchpairingerror` record naming the load, the defect and the offending ID or count. The runner names
# the same load, defect and ID or count, so a missing, duplicate or unpaired ID is never read as a
# measurement.
pairing_setup_error() {
  local pair=$1 role=$2 bin=$3 status=$4 record=$5 load kind id
  load=$(field "$record" load)
  kind=$(field "$record" kind)
  id=$(field "$record" itemId)
  [ -n "$load" ] || load=unknown
  [ -n "$kind" ] || kind=unknown
  [ -n "$id" ] || id=none
  setup_error "pair $pair $role exited $status with a foreign item-ID pairing defect (load=$load kind=$kind itemId=$id): setup failure, not a measurement (binary=$bin record=$record)"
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

# Harness self-test for the wake-gate handler: PINNED_LANE_BENCH_GATE_TEST=1 feeds one synthetic
# `pinnedbenchgateerror` record through the same handler and exits 0 only when it exits 2 and names that arm
# and the actors the record listed as missing. It writes nothing and runs no binary.
if [ -n "${PINNED_LANE_BENCH_GATE_TEST:-}" ]; then
  gate_record='pinnedbenchgateerror|load=wake-4|expected=4|parked=1|held=0|stopping=false|gateRounds=200000|missingActors=decoy:lane2,decoy:lane4|atPark=target:lane1@park,decoy:lane2@away,decoy:lane3@park,decoy:lane4@away|actorTokens=lane1:2,lane2:1,lane3:1,lane4:1'
  gate_message=$(gate_setup_error 1 base /stub/controls 2 "$gate_record" 2>&1)
  gate_status=$?
  if [ "$gate_status" -ne 2 ]; then
    printf 'pinned-lane-bench: SELF-TEST FAILED: the gate handler exited %s, expected 2\n%s\n' \
      "$gate_status" "$gate_message" >&2
    exit 1
  fi
  for gate_expect in 'SETUP ERROR' 'load=wake-4' 'missingActors=decoy:lane2,decoy:lane4'; do
    case "$gate_message" in
      *"$gate_expect"*) ;;
      *)
        printf 'pinned-lane-bench: SELF-TEST FAILED: the gate handler did not report %s\n%s\n' \
          "$gate_expect" "$gate_message" >&2
        exit 1
        ;;
    esac
  done
  case "$gate_message" in
    *"MEASUREMENT FAILED"*)
      printf 'pinned-lane-bench: SELF-TEST FAILED: the gate handler reported a measurement failure\n%s\n' \
        "$gate_message" >&2
      exit 1
      ;;
  esac
  gate_empty_record='pinnedbenchgateerror|load=wake-1|expected=1|parked=0|held=0|stopping=false|gateRounds=200000|missingActors=|atPark=target:lane1@away|actorTokens=lane1:2'
  gate_empty_message=$(gate_setup_error 1 base /stub/controls 2 "$gate_empty_record" 2>&1)
  gate_empty_status=$?
  if [ "$gate_empty_status" -ne 2 ]; then
    printf 'pinned-lane-bench: SELF-TEST FAILED: the gate handler exited %s for an empty missingActors list, expected 2\n%s\n' \
      "$gate_empty_status" "$gate_empty_message" >&2
    exit 1
  fi
  case "$gate_empty_message" in
    *"missingActors=none"*) ;;
    *)
      printf 'pinned-lane-bench: SELF-TEST FAILED: an empty missingActors list was not reported as none\n%s\n' \
        "$gate_empty_message" >&2
      exit 1
      ;;
  esac
  printf 'pinned-lane-bench: SELF-TEST PASSED: a wake-gate failure exits 2, names load=wake-4 and the missing actors\n'
  exit 0
fi

# Read the four-field baseline record a completed run prints. Every field is required and validated, and the
# record must come from a completed nine-pair self-pair: only then does its `binarySha256` name the whole
# measured artifact rather than the candidate side of a pair, and only then is there a measurement behind the
# record. A missing or malformed field, a header naming another protocol, or a missing role summary is a setup
# failure naming that field — a partial or edited record is not provenance, and the failed attempt's log
# carries no record at all.
read_baseline_record() {
  local log=$1 block header count key status summaries line role
  local header_base header_candidate
  [ -r "$log" ] || setup_error "--baseline-run is not a readable file: $log"
  count=$(grep -c '^pinnedbenchbaseline|' "$log" || true)
  [ "$count" -eq 4 ] ||
    setup_error "--baseline-run $log holds $count pinnedbenchbaseline lines, expected exactly 4 (gitHead, harnessSha256, binarySha256, hostLoadAverage); a completed run prints that record once, after its last pair"
  block=$(grep '^pinnedbenchbaseline|' "$log")
  for key in gitHead harnessSha256 binarySha256 hostLoadAverage; do
    [ "$(printf '%s\n' "$block" | grep -c "|${key}=" || true)" -eq 1 ] ||
      setup_error "--baseline-run $log repeats or omits the pinnedbenchbaseline field $key"
  done
  baseline_git_head=$(field "$block" gitHead)
  baseline_harness=$(field "$block" harnessSha256)
  baseline_sha=$(field "$block" binarySha256)
  baseline_load=$(field "$block" hostLoadAverage)
  is_commit "$baseline_git_head" ||
    setup_error "--baseline-run $log has an invalid gitHead field: '$baseline_git_head' (expected a full 40- or 64-character hex id)"
  is_sha256 "$baseline_harness" ||
    setup_error "--baseline-run $log has an invalid harnessSha256 field: '$baseline_harness' (expected 64 hex characters)"
  is_sha256 "$baseline_sha" ||
    setup_error "--baseline-run $log has an invalid binarySha256 field: '$baseline_sha' (expected 64 hex characters)"
  is_loadavg "$baseline_load" ||
    setup_error "--baseline-run $log has an invalid hostLoadAverage field: '$baseline_load' (expected load1,load5,load15 as decimal numbers)"
  baseline_harness=$(printf '%s' "$baseline_harness" | tr 'A-F' 'a-f')
  baseline_sha=$(printf '%s' "$baseline_sha" | tr 'A-F' 'a-f')
  header=$(grep -m1 '^pinnedbenchrunner|' "$log" || true)
  [ -n "$header" ] ||
    setup_error "--baseline-run $log has no pinnedbenchrunner header; the record cannot be attributed to a run"
  status=$(field "$header" selfPaired)
  [ "$status" = true ] ||
    setup_error "--baseline-run $log records a run that was not a self-pair (selfPaired=${status:-missing}); a baseline record's binarySha256 names the measured artifact only when both slots hold it"
  status=$(field "$header" pairs)
  [ "$status" = 9 ] ||
    setup_error "--baseline-run $log records a run of ${status:-missing} pairs, expected the frozen protocol's 9; the record is only issued by a completed nine-pair run"
  summaries=$(grep '^pinnedbenchsummary|' "$log" || true)
  status=$(printf '%s\n' "$summaries" | grep -c . || true)
  [ "$status" -eq 2 ] ||
    setup_error "--baseline-run $log holds $status pinnedbenchsummary lines, expected the base and candidate summaries of a completed run"
  for role in base candidate; do
    line=$(printf '%s\n' "$summaries" | grep -m1 "|role=${role}|" || true)
    [ -n "$line" ] ||
      setup_error "--baseline-run $log has no pinnedbenchsummary for role=$role; the run did not reach its summary"
    status=$(field "$line" rounds)
    [ "$status" = 9 ] ||
      setup_error "--baseline-run $log's $role summary covers ${status:-missing} rounds, expected 9"
    status=$(field "$line" selfPaired)
    [ "$status" = true ] ||
      setup_error "--baseline-run $log's $role summary records selfPaired=${status:-missing}, expected a self-pair"
  done
  header_base=$(printf '%s' "$(field "$header" baseSha256)" | tr 'A-F' 'a-f')
  header_candidate=$(printf '%s' "$(field "$header" candidateSha256)" | tr 'A-F' 'a-f')
  if [ "$header_base" != "$baseline_sha" ] || [ "$header_candidate" != "$baseline_sha" ]; then
    setup_error "--baseline-run $log's binarySha256=$baseline_sha is not the digest its own header measured (baseSha256=${header_base:-missing} candidateSha256=${header_candidate:-missing})"
  fi
}

# The digest the rejected attempt measured, read from its own `pinnedbenchrunner` header. The attempt this
# guard exists for is the baseline self-pair that failed, so both header slots name one artifact; a header
# whose two slots disagree names no single rejected digest and is refused. A missing or malformed digest is a
# setup failure naming the field, never a reason to fall back to another value.
read_rejected_digest() {
  local log=$1 header rejected_base rejected_candidate
  [ -r "$log" ] || setup_error "--rejected-run is not a readable file: $log"
  header=$(grep -m1 '^pinnedbenchrunner|' "$log" || true)
  [ -n "$header" ] ||
    setup_error "--rejected-run $log has no pinnedbenchrunner header, so it names no rejected attempt"
  rejected_base=$(field "$header" baseSha256)
  rejected_candidate=$(field "$header" candidateSha256)
  is_sha256 "$rejected_base" ||
    setup_error "--rejected-run $log has an invalid baseSha256 field: '$rejected_base' (expected 64 hex characters)"
  is_sha256 "$rejected_candidate" ||
    setup_error "--rejected-run $log has an invalid candidateSha256 field: '$rejected_candidate' (expected 64 hex characters)"
  if [ "$rejected_base" != "$rejected_candidate" ]; then
    setup_error "--rejected-run $log names two different artifacts (baseSha256=$rejected_base candidateSha256=$rejected_candidate); the rejected attempt is one self-paired artifact"
  fi
  rejected_sha=$(printf '%s' "$rejected_base" | tr 'A-F' 'a-f')
}

base_bin=""
base_commit=""
candidate_bin=""
candidate_commit=""
pairs=9
warmup_seconds=1
sample_seconds=3
watchdog=300
fanout_diagnostic=false
baseline_run=""
rejected_run=""
baseline_sha=""
baseline_harness=""
baseline_git_head=""
baseline_load=""
rejected_sha=""
harness_sha=""
git_head_sha=""

while [ "$#" -gt 0 ]; do
  case "$1" in
    --base-bin) expect_value "$@"; base_bin=$2; shift 2 ;;
    --base-commit) expect_value "$@"; base_commit=$2; shift 2 ;;
    --candidate-bin) expect_value "$@"; candidate_bin=$2; shift 2 ;;
    --candidate-commit) expect_value "$@"; candidate_commit=$2; shift 2 ;;
    --pairs) expect_value "$@"; pairs=$2; shift 2 ;;
    --warmup-seconds) expect_value "$@"; warmup_seconds=$2; shift 2 ;;
    --sample-seconds) expect_value "$@"; sample_seconds=$2; shift 2 ;;
    --stage2-diagnostic) fanout_diagnostic=true; shift ;;
    --baseline-run) expect_value "$@"; baseline_run=$2; shift 2 ;;
    --rejected-run) expect_value "$@"; rejected_run=$2; shift 2 ;;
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

if [ "$fanout_diagnostic" = true ]; then
  [ -n "$baseline_run" ] ||
    setup_error "--stage2-diagnostic requires --baseline-run <log of a completed baseline run>"
  [ -n "$rejected_run" ] ||
    setup_error "--stage2-diagnostic requires --rejected-run <log of the attempt that failed>"
else
  [ -z "$baseline_run" ] ||
    setup_error "--baseline-run is only meaningful with --stage2-diagnostic; add the flag or drop the log"
  [ -z "$rejected_run" ] ||
    setup_error "--rejected-run is only meaningful with --stage2-diagnostic; add the flag or drop the log"
fi

harness_sha=$(harness_digest "$script_root") || exit 2
git_head_sha=$(git_head "$script_root") || exit 2

if [ "$fanout_diagnostic" = true ]; then
  read_baseline_record "$baseline_run"
  read_rejected_digest "$rejected_run"
fi

base_sha=$(digest "$base_bin") || exit 2
candidate_sha=$(digest "$candidate_bin") || exit 2
self_paired=false
if [ "$base_sha" = "$candidate_sha" ]; then
  self_paired=true
fi
if [ "$fanout_diagnostic" = true ]; then
  [ "$baseline_sha" != "$rejected_sha" ] ||
    setup_error "--baseline-run records the rejected attempt's binarySha256 $baseline_sha, which is not a valid baseline: $baseline_run names the failed artifact, not a completed baseline run"
  [ "$harness_sha" = "$baseline_harness" ] ||
    setup_error "--stage2-diagnostic refuses a changed harness: the current harnessSha256 $harness_sha differs from the baseline's $baseline_harness; the baseline and the fan-out diagnostic's measurements must come from the same harness content"
  [ "$self_paired" = true ] ||
    setup_error "--stage2-diagnostic needs a true self-pair, but the binary digests differ (base $base_sha, candidate $candidate_sha); pass one binary in both slots"
  [ "$candidate_sha" != "$baseline_sha" ] ||
    setup_error "--stage2-diagnostic refuses the baseline artifact: the self-paired digest $candidate_sha equals the baseline record's binarySha256; measure the candidate artifact instead"
  [ "$candidate_sha" != "$rejected_sha" ] ||
    setup_error "--stage2-diagnostic refuses the rejected attempt: the self-paired digest $candidate_sha equals the failed attempt's SHA-256 from $rejected_run; measure the candidate artifact instead"
fi

declare -a base_f=() base_d=() cand_f=() cand_d=()

# Run one binary once for one pair and one role; print its records, then the round line the summary reads.
run_one() {
  local pair=$1 role=$2 commit=$3 bin=$4 order=$5
  local -a args=(--pinned-lane-bench --warmup-seconds "$warmup_seconds"
                 --sample-seconds "$sample_seconds" --wake-order "$order")
  local before after out status line f w1 w4 d value arm gate pairing
  before=$(loadavg)
  out=$(timeout "$watchdog" "$bin" "${args[@]}")
  status=$?
  after=$(loadavg)
  if [ "$status" -ne 0 ]; then
    if [ "$status" -eq 124 ]; then
      timeout_setup_error "$pair" "$role" "$bin" "$watchdog" "$out" "${args[*]}"
    fi
    gate=$(printf '%s\n' "$out" | grep -m1 '^pinnedbenchgateerror|' || true)
    if [ -n "$gate" ]; then
      gate_setup_error "$pair" "$role" "$bin" "$status" "$gate"
    fi
    pairing=$(printf '%s\n' "$out" | grep -m1 '^pinnedbenchpairingerror|' || true)
    if [ -n "$pairing" ]; then
      pairing_setup_error "$pair" "$role" "$bin" "$status" "$pairing"
    fi
    if [ "$status" -eq 2 ]; then
      setup_error "pair $pair $role exited 2 without a named error record: setup failure, not a measurement (binary=$bin args=${args[*]})"
    fi
    printf 'pinned-lane-bench: MEASUREMENT FAILED: pair=%s role=%s status=%s binary=%s args=%s\n' \
      "$pair" "$role" "$status" "$bin" "${args[*]}" >&2
    exit 1
  fi
  printf 'pinnedbenchrun|pair=%s|role=%s|commit=%s|wakeOrder=%s|bin=%s|args=%s|loadavgBefore=%s\n' \
    "$pair" "$role" "$commit" "$order" "$bin" "${args[*]}" "$before"
  printf '%s\n' "$out"
  print_coverage "$pair" "$role" "$out"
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

# Median and IQR over the nine rounds of one side, then the predeclared fan-out materiality rule. The advisory
# would-motivate/would-not-motivate result is reported only for the candidate side and only when
# --stage2-diagnostic was given, which the setup checks confined to a true self-pair of the baseline harness
# content whose digest differs from both the recorded baseline and the rejected attempt. Every other
# combination stays not-applicable; a baseline self-pair never yields a diagnostic.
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
  local all_positive=true met=false fanout=not-applicable v
  for v in "${ds[@]}"; do
    if [ "$v" -le 0 ]; then all_positive=false; fi
  done
  if [ "$all_positive" = true ] && [ "$median_d" -ge $(( median_f + iqr_d )) ]; then
    met=true
  fi
  if [ "$role" = candidate ] && [ "$fanout_diagnostic" = true ]; then
    if [ "$met" = true ]; then fanout=would-motivate; else fanout=would-not-motivate; fi
  elif [ "$role" = base ]; then
    fanout=not-evaluated
  fi
  printf 'pinnedbenchsummary|role=%s|rounds=%s|selfPaired=%s|fanoutDiagnostic=%s|baselineSha256=%s|medianD=%s|q1D=%s|q3D=%s|iqrD=%s|medianF=%s|allPositive=%s|thresholdMet=%s|fanout=%s\n' \
    "$role" "$pairs" "$self_paired" "$fanout_diagnostic" "$baseline_field" \
    "$median_d" "$q1_d" "$q3_d" "$iqr_d" "$median_f" "$all_positive" "$met" "$fanout"
}

baseline_field=none
baseline_harness_field=none
baseline_git_head_field=none
baseline_load_field=none
rejected_field=none
if [ "$fanout_diagnostic" = true ]; then
  baseline_field=$baseline_sha
  baseline_harness_field=$baseline_harness
  baseline_git_head_field=$baseline_git_head
  baseline_load_field=$baseline_load
  rejected_field=$rejected_sha
fi

printf 'pinnedbenchrunner|pairs=%s|warmupSeconds=%s|sampleSeconds=%s|selfPaired=%s|fanoutDiagnostic=%s|gitHead=%s|harnessSha256=%s|baselineSha256=%s|baselineHarnessSha256=%s|baselineGitHead=%s|baselineHostLoadAverage=%s|rejectedSha256=%s|baseBin=%s|baseCommit=%s|baseSha256=%s|candidateBin=%s|candidateCommit=%s|candidateSha256=%s\n' \
  "$pairs" "$warmup_seconds" "$sample_seconds" "$self_paired" "$fanout_diagnostic" \
  "$git_head_sha" "$harness_sha" \
  "$baseline_field" "$baseline_harness_field" "$baseline_git_head_field" "$baseline_load_field" \
  "$rejected_field" \
  "$base_bin" "$base_commit" "$base_sha" \
  "$candidate_bin" "$candidate_commit" "$candidate_sha"
printf 'pinnedbenchthreshold|rule=all nine D_j > 0 and median(D) >= median(F) + IQR(D)|units=ns per completed delivery, D ns per additional parked carrier per delivery|D=(W4-W1)/3|F=foreign-1 per-delivery push-to-drain-take span, no parked carrier|wakeGate=per-actor activeAtPark, the target on a new generation, then snapshot.parked|median=5th of nine sorted|q1=3rd|q3=7th|iqr=q3-q1|gate=stage2-diagnostic on a true self-pair of the baseline harness content, whose digest differs from both the baseline record binarySha256 and the rejected attempt, otherwise not reported\n'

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

# The baseline record, printed only here: every pair ran and both summaries resolved, so its presence is this
# run's own claim that the measurement completed. One line per field, in the same pipe-delimited shape as the
# rest, and the only lines that ever claim to describe a baseline. `binarySha256` names the candidate slot;
# `read_baseline_record` accepts the record as provenance only from a self-paired log, where both slots hold
# that artifact. This is written on stdout with the rest of the run's records, so the caller captures it by
# capturing the run.
printf 'pinnedbenchbaseline|gitHead=%s\n' "$git_head_sha"
printf 'pinnedbenchbaseline|harnessSha256=%s\n' "$harness_sha"
printf 'pinnedbenchbaseline|binarySha256=%s\n' "$candidate_sha"
printf 'pinnedbenchbaseline|hostLoadAverage=%s\n' "$(loadavg)"
