#!/usr/bin/env bash
#
# Paired placement measurement driver for the chosen-worker placement and rehome surfaces.
#
# One invocation runs one or more paired arms and rounds, alternating arm order AB on odd rounds and
# BA on even rounds. Every arm/round runs the compiled temporary public caller `bench/placement.lean`
# as a fresh process; each process prints exactly one `placement|protocol=1|...` record. The shell
# validates every emitted record with the same strict grammar parser exercised by `--self-test` before
# printing or writing it. Records are printed, never asserted for timing.
#
# Run under one external machine-wide lock (the script takes no lock of its own):
#
#   flock -x /tmp/maren-heavy-build.lock -c \
#     'nix develop -c bash bench/placement.sh --build --workload all --rounds 5 \
#        --workers 3 --targets 2 --connections 8 --requests 1000 \
#        --out bench/results/placement-<sha>.txt'
#
# Exit: 0 when every selected arm/round produced and validated its record; 1 on a placement/byte/
# client correctness failure; 2 on bad options, failed preflight, build/compile/link failure,
# watchdog expiry, missing/repeated/malformed record, or any other setup error.

set -uo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root" || { printf 'placement.sh: cannot cd to %s\n' "$repo_root" >&2; exit 2; }

tmp=""
out_tmp=""
child_pid=""

cleanup() {
  stop_child
  if [ -n "$out_tmp" ] && [ -e "$out_tmp" ]; then
    rm -f "$out_tmp"
  fi
  if [ -n "$tmp" ] && [ -d "$tmp" ]; then
    rm -rf "$tmp"
  fi
}

stop_child() {
  if [ -n "$child_pid" ]; then
    kill "$child_pid" 2>/dev/null || true
    wait "$child_pid" 2>/dev/null || true
    child_pid=""
  fi
}

die() {
  printf 'placement.sh: %s\n' "$*" >&2
  exit 2
}

setup_error() {
  local msg="$1"
  shift
  printf 'placement.sh: setup error: %s\n' "$msg" >&2
  local line
  for line in "$@"; do
    [ -n "$line" ] && printf '%s\n' "$line" >&2
  done
  exit 2
}

correctness_error() {
  local msg="$1"
  shift
  printf 'placement.sh: correctness failure: %s\n' "$msg" >&2
  local line
  for line in "$@"; do
    [ -n "$line" ] && printf '%s\n' "$line" >&2
  done
  exit 1
}

trap cleanup EXIT

# ----------------------------------------------------------------------------------------------------------
# Strict placement record grammar parser
# ----------------------------------------------------------------------------------------------------------

readonly -a FIELDS=(
  protocol workload pair round order arm commit kernel cpuPlatform cores pinning
  workers targets requests connections accepted settled placedByWorker
  bodyTargetWorkerMatches bodyTargetTidMatch bodyTargetTids directHits fallbacks
  bytesIn bytesOut loadBefore loadAfter elapsedNs nsPerOp dirty
)

declare -A PARSED=()
parse_error=""

is_uint() {
  [[ "$1" =~ ^(0|[1-9][0-9]*)$ ]]
}

is_pos() {
  [[ "$1" =~ ^[1-9][0-9]*$ ]]
}

is_worker_map() {
  local value="$1" kind="$2"
  [ -n "$value" ] || return 1
  local rest="$value" entry prev=-1 w num done=0
  while :; do
    if [[ "$rest" == *,* ]]; then
      entry="${rest%%,*}"
      rest="${rest#*,}"
    else
      entry="$rest"
      done=1
    fi
    [[ "$entry" =~ ^w(0|[1-9][0-9]*):(0|[1-9][0-9]*)$ ]] || return 1
    w="${BASH_REMATCH[1]}"
    num="${BASH_REMATCH[2]}"
    if [ "$kind" = "tids" ]; then
      [ "$num" -gt 0 ] || return 1
    fi
    [ "$w" -gt "$prev" ] || return 1
    prev="$w"
    [ "$done" -eq 1 ] && break
  done
  return 0
}

# validate_placement_line <line> — strict placement| record grammar; populates PARSED on success.
validate_placement_line() {
  local line="$1"
  PARSED=()
  parse_error=""
  if [ -z "$line" ]; then
    parse_error="empty record"
    return 1
  fi
  if [[ "$line" == *$'\n'* || "$line" == *$'\r'* || "$line" == *' '* || "$line" == *$'\t'* ]]; then
    parse_error="record contains whitespace or newline"
    return 1
  fi
  local -a tokens=()
  local rest="$line" tok
  while :; do
    if [[ "$rest" == *"|"* ]]; then
      tok="${rest%%|*}"
      rest="${rest#*|}"
      tokens+=("$tok")
    else
      tokens+=("$rest")
      break
    fi
  done
  if [ "${#tokens[@]}" -ne 31 ]; then
    parse_error="field count ${#tokens[@]}, expected 31 tokens including placement prefix"
    return 1
  fi
  if [ "${tokens[0]}" != "placement" ]; then
    parse_error="prefix is [${tokens[0]}], expected placement"
    return 1
  fi
  local i key val expected_key
  for ((i = 1; i < 31; i++)); do
    tok="${tokens[$i]}"
    expected_key="${FIELDS[$((i - 1))]}"
    if [[ "$tok" != *=* ]]; then
      parse_error="field $i has no = separator: [$tok]"
      return 1
    fi
    key="${tok%%=*}"
    val="${tok#*=}"
    if [ "$key" != "$expected_key" ]; then
      parse_error="field $i key [$key], expected [$expected_key]"
      return 1
    fi
    if [ -z "$val" ]; then
      parse_error="field $expected_key has an empty value"
      return 1
    fi
    if [[ "$val" == *=* ]]; then
      parse_error="field $expected_key value contains an extra ="
      return 1
    fi
    PARSED["$key"]="$val"
  done
  if [ "${PARSED[protocol]}" != "1" ]; then
    parse_error="protocol must be 1"
    return 1
  fi
  case "${PARSED[workload]}" in
    queued-placement | rehomed-serve) ;;
    *) parse_error="unknown workload [${PARSED[workload]}]"; return 1 ;;
  esac
  case "${PARSED[pair]}" in
    queued-single | queued-multi | serve-single | serve-multi) ;;
    *) parse_error="unknown pair [${PARSED[pair]}]"; return 1 ;;
  esac
  case "${PARSED[arm]}" in
    queued-spawn-shared | queued-spawn-home-single | queued-spawn-home-multi | \
      serve-general | serve-rehomed-single | serve-rehomed-multi) ;;
    *) parse_error="unknown arm [${PARSED[arm]}]"; return 1 ;;
  esac
  case "${PARSED[order]}" in
    AB | BA) ;;
    *) parse_error="order must be AB or BA"; return 1 ;;
  esac
  case "${PARSED[workload]}:${PARSED[pair]}" in
    queued-placement:queued-single | queued-placement:queued-multi | \
      rehomed-serve:serve-single | rehomed-serve:serve-multi) ;;
    *) parse_error="pair does not match workload"; return 1 ;;
  esac
  case "${PARSED[pair]}:${PARSED[arm]}" in
    queued-single:queued-spawn-shared | queued-single:queued-spawn-home-single | \
      queued-multi:queued-spawn-shared | queued-multi:queued-spawn-home-multi | \
      serve-single:serve-general | serve-single:serve-rehomed-single | \
      serve-multi:serve-general | serve-multi:serve-rehomed-multi) ;;
    *) parse_error="arm does not match pair"; return 1 ;;
  esac
  is_pos "${PARSED[round]}" || { parse_error="round must be positive"; return 1; }
  [[ "${PARSED[commit]}" =~ ^[0-9a-f]{7,40}$ ]] || {
    parse_error="commit must be 7-40 lowercase hex chars"
    return 1
  }
  is_pos "${PARSED[cores]}" || { parse_error="cores must be positive"; return 1; }
  is_pos "${PARSED[workers]}" || { parse_error="workers must be positive"; return 1; }
  is_pos "${PARSED[targets]}" || { parse_error="targets must be positive"; return 1; }
  is_pos "${PARSED[requests]}" || { parse_error="requests must be positive"; return 1; }
  is_pos "${PARSED[connections]}" || { parse_error="connections must be positive"; return 1; }
  if [ "${PARSED[workers]}" -lt 3 ]; then
    parse_error="workers must be >= 3"
    return 1
  fi
  if [ "${PARSED[targets]}" -gt $((PARSED[workers] - 1)) ]; then
    parse_error="targets must be <= workers - 1"
    return 1
  fi
  case "${PARSED[arm]}" in
    queued-spawn-home-multi | serve-rehomed-multi)
      if [ "${PARSED[targets]}" -lt 2 ]; then
        parse_error="multi-target arm requires targets >= 2"
        return 1
      fi
      if [ "${PARSED[connections]}" -lt "${PARSED[targets]}" ]; then
        parse_error="multi-target arm requires connections >= targets"
        return 1
      fi
      ;;
  esac
  is_uint "${PARSED[accepted]}" || { parse_error="accepted must be a nonnegative integer"; return 1; }
  is_uint "${PARSED[settled]}" || { parse_error="settled must be a nonnegative integer"; return 1; }
  is_worker_map "${PARSED[placedByWorker]}" counts || {
    parse_error="placedByWorker must be ascending w<idx>:<count> entries"
    return 1
  }
  if [[ ! "${PARSED[bodyTargetWorkerMatches]}" =~ ^(0|[1-9][0-9]*)/(0|[1-9][0-9]*)$ ]]; then
    parse_error="bodyTargetWorkerMatches must be matched/total"
    return 1
  fi
  local matched="${BASH_REMATCH[1]}" total="${BASH_REMATCH[2]}"
  if [ "$total" -lt 1 ] || [ "$matched" -gt "$total" ]; then
    parse_error="bodyTargetWorkerMatches must satisfy 0 <= matched <= total and total >= 1"
    return 1
  fi
  case "${PARSED[bodyTargetTidMatch]}" in
    0 | 1) ;;
    *) parse_error="bodyTargetTidMatch must be 0 or 1"; return 1 ;;
  esac
  is_worker_map "${PARSED[bodyTargetTids]}" tids || {
    parse_error="bodyTargetTids must be ascending w<idx>:<tid> entries"
    return 1
  }
  is_uint "${PARSED[directHits]}" || { parse_error="directHits must be a nonnegative integer"; return 1; }
  is_uint "${PARSED[fallbacks]}" || { parse_error="fallbacks must be a nonnegative integer"; return 1; }
  is_uint "${PARSED[bytesIn]}" || { parse_error="bytesIn must be a nonnegative integer"; return 1; }
  is_uint "${PARSED[bytesOut]}" || { parse_error="bytesOut must be a nonnegative integer"; return 1; }
  [[ "${PARSED[loadBefore]}" =~ ^[0-9]+\.[0-9]+/[0-9]+\.[0-9]+/[0-9]+\.[0-9]+$ ]] || {
    parse_error="loadBefore must be 1m/5m/15m"
    return 1
  }
  [[ "${PARSED[loadAfter]}" =~ ^[0-9]+\.[0-9]+/[0-9]+\.[0-9]+/[0-9]+\.[0-9]+$ ]] || {
    parse_error="loadAfter must be 1m/5m/15m"
    return 1
  }
  is_uint "${PARSED[elapsedNs]}" || { parse_error="elapsedNs must be a nonnegative integer"; return 1; }
  is_uint "${PARSED[nsPerOp]}" || { parse_error="nsPerOp must be a nonnegative integer"; return 1; }
  case "${PARSED[dirty]}" in
    0 | 1) ;;
    *) parse_error="dirty must be 0 or 1"; return 1 ;;
  esac
  return 0
}

canonical_record() {
  local arm="$1"
  case "$arm" in
    queued-spawn-shared)
      printf '%s' 'placement|protocol=1|workload=queued-placement|pair=queued-single|round=1|order=AB|arm=queued-spawn-shared|commit=abcdef0|kernel=6.18.0|cpuPlatform=Test_CPU|cores=8|pinning=0-7|workers=3|targets=2|requests=20|connections=2|accepted=20|settled=20|placedByWorker=w0:20|bodyTargetWorkerMatches=20/20|bodyTargetTidMatch=1|bodyTargetTids=w0:1001|directHits=0|fallbacks=0|bytesIn=0|bytesOut=0|loadBefore=0.10/0.05/0.02|loadAfter=0.11/0.05/0.02|elapsedNs=1000|nsPerOp=50|dirty=0'
      ;;
    queued-spawn-home-single)
      printf '%s' 'placement|protocol=1|workload=queued-placement|pair=queued-single|round=1|order=AB|arm=queued-spawn-home-single|commit=abcdef0|kernel=6.18.0|cpuPlatform=Test_CPU|cores=8|pinning=0-7|workers=3|targets=2|requests=20|connections=2|accepted=20|settled=20|placedByWorker=w1:20|bodyTargetWorkerMatches=20/20|bodyTargetTidMatch=1|bodyTargetTids=w1:1002|directHits=0|fallbacks=0|bytesIn=0|bytesOut=0|loadBefore=0.10/0.05/0.02|loadAfter=0.11/0.05/0.02|elapsedNs=1000|nsPerOp=50|dirty=0'
      ;;
    queued-spawn-home-multi)
      printf '%s' 'placement|protocol=1|workload=queued-placement|pair=queued-multi|round=1|order=AB|arm=queued-spawn-home-multi|commit=abcdef0|kernel=6.18.0|cpuPlatform=Test_CPU|cores=8|pinning=0-7|workers=3|targets=2|requests=20|connections=2|accepted=20|settled=20|placedByWorker=w1:10,w2:10|bodyTargetWorkerMatches=20/20|bodyTargetTidMatch=1|bodyTargetTids=w1:1002,w2:1003|directHits=0|fallbacks=0|bytesIn=0|bytesOut=0|loadBefore=0.10/0.05/0.02|loadAfter=0.11/0.05/0.02|elapsedNs=1000|nsPerOp=50|dirty=0'
      ;;
    serve-general)
      printf '%s' 'placement|protocol=1|workload=rehomed-serve|pair=serve-single|round=1|order=AB|arm=serve-general|commit=abcdef0|kernel=6.18.0|cpuPlatform=Test_CPU|cores=8|pinning=0-7|workers=3|targets=2|requests=20|connections=2|accepted=2|settled=2|placedByWorker=w0:2|bodyTargetWorkerMatches=2/2|bodyTargetTidMatch=1|bodyTargetTids=w0:2001|directHits=160|fallbacks=0|bytesIn=720|bytesOut=640|loadBefore=0.10/0.05/0.02|loadAfter=0.11/0.05/0.02|elapsedNs=4000|nsPerOp=100|dirty=0'
      ;;
    serve-rehomed-single)
      printf '%s' 'placement|protocol=1|workload=rehomed-serve|pair=serve-single|round=1|order=AB|arm=serve-rehomed-single|commit=abcdef0|kernel=6.18.0|cpuPlatform=Test_CPU|cores=8|pinning=0-7|workers=3|targets=2|requests=20|connections=2|accepted=2|settled=2|placedByWorker=w1:2|bodyTargetWorkerMatches=2/2|bodyTargetTidMatch=1|bodyTargetTids=w1:2002|directHits=160|fallbacks=0|bytesIn=720|bytesOut=640|loadBefore=0.10/0.05/0.02|loadAfter=0.11/0.05/0.02|elapsedNs=4000|nsPerOp=100|dirty=0'
      ;;
    serve-rehomed-multi)
      printf '%s' 'placement|protocol=1|workload=rehomed-serve|pair=serve-multi|round=1|order=AB|arm=serve-rehomed-multi|commit=abcdef0|kernel=6.18.0|cpuPlatform=Test_CPU|cores=8|pinning=0-7|workers=3|targets=2|requests=20|connections=2|accepted=2|settled=2|placedByWorker=w1:1,w2:1|bodyTargetWorkerMatches=2/2|bodyTargetTidMatch=1|bodyTargetTids=w1:2002,w2:2003|directHits=160|fallbacks=0|bytesIn=720|bytesOut=640|loadBefore=0.10/0.05/0.02|loadAfter=0.11/0.05/0.02|elapsedNs=4000|nsPerOp=100|dirty=0'
      ;;
    *) return 2 ;;
  esac
}

run_selftest() {
  if [ "${#FIELDS[@]}" -ne 30 ] || ! declare -F validate_placement_line >/dev/null 2>&1; then
    printf 'placement-selftest: parser control failure\n' >&2
    exit 2
  fi
  local -a arms=(
    queued-spawn-shared queued-spawn-home-single queued-spawn-home-multi
    serve-general serve-rehomed-single serve-rehomed-multi
  )
  local arm line canonical=0
  for arm in "${arms[@]}"; do
    line="$(canonical_record "$arm")" || {
      printf 'placement-selftest: parser control failure building canonical for %s\n' "$arm" >&2
      exit 2
    }
    if ! validate_placement_line "$line"; then
      printf 'placement-selftest: canonical record for %s rejected: %s\n' "$arm" "$parse_error" >&2
      exit 1
    fi
    canonical=$((canonical + 1))
  done

  local base m1 m2 m3 m4 m5 m6 m7 m8 m9
  base="$(canonical_record queued-spawn-shared)" || exit 2
  m1="${base/|nsPerOp=50/}"
  m2="${base/|round=1|order=AB/|order=AB|round=1}"
  m3="${base/|targets=2/|workers=3}"
  m4="${base/|placedByWorker=w0:20/|placedByWorker=w0:20=extra}"
  m5="${base/|cpuPlatform=Test_CPU/|cpuPlatform=Test CPU}"
  m6="${base/|cpuPlatform=Test_CPU/|cpuPlatform=Test$'\n'CPU}"
  m7="bench${base#placement}"
  m8="${base/|bodyTargetWorkerMatches=20\/20/|bodyTargetWorkerMatches=20}"
  m9="${base}|extra=1"
  local -a mutants=("$m1" "$m2" "$m3" "$m4" "$m5" "$m6" "$m7" "$m8" "$m9")
  local idx=0 mutant
  for mutant in "${mutants[@]}"; do
    idx=$((idx + 1))
    if validate_placement_line "$mutant"; then
      printf 'placement-selftest: mutant %d was accepted\n' "$idx" >&2
      exit 1
    fi
  done
  printf 'placement-selftest|status=ok|canonical=%d|mutants=%d\n' "$canonical" "$idx"
  exit 0
}

print_help() {
  cat <<'EOF'
bench/placement.sh — paired chosen-worker placement / rehome measurement driver

Run under one external machine-wide lock (the script takes no lock of its own):

  flock -x /tmp/maren-heavy-build.lock -c \
    'nix develop -c bash bench/placement.sh --build --workload all --rounds 5 \
       --workers 3 --targets 2 --connections 8 --requests 1000 \
       --out bench/results/placement-<sha>.txt'

Record grammar (one terminating newline per record, fields in this exact order):

  placement|protocol=1|workload=<queued-placement|rehomed-serve>|pair=<queued-single|queued-multi|serve-single|serve-multi>|round=<n>|order=<AB|BA>|arm=<arm-name>|commit=<sha>|kernel=<release>|cpuPlatform=<model>|cores=<n>|pinning=<cpus_allowed_list>|workers=<n>|targets=<n>|requests=<n>|connections=<n>|accepted=<n>|settled=<n>|placedByWorker=<w<idx>:<count>,...>|bodyTargetWorkerMatches=<matched>/<total>|bodyTargetTidMatch=<0|1>|bodyTargetTids=<w<idx>:<tid>,...>|directHits=<n>|fallbacks=<n>|bytesIn=<n>|bytesOut=<n>|loadBefore=<1m/5m/15m>|loadAfter=<1m/5m/15m>|elapsedNs=<n>|nsPerOp=<n>|dirty=<0|1>

  Values contain no |, = or whitespace. Host-derived values replace | and = with / and whitespace
  with _. Metadata (protocol..pinning), shape/identity (workers..connections), placement correctness
  (accepted..bytesOut), host load, timing (elapsedNs/nsPerOp) and provenance (dirty) are separate
  groups. Timing fields are printed, never compared to a threshold or ratio.

Options:
  --workload <queued-placement|rehomed-serve|all>  (default all)
  --arm <name[,name...]|all>                       selected arms (default all; invalid name exits 2)
  --rounds <N>                                     paired rounds, default 5, positive
  --requests <N>                                   roots per queued arm / framed request-reply exchanges
                                                   per connection in serve arms, default 1000, positive
  --connections <N>                                loopback connections per serve arm, default 4, positive;
                                                   multi-target arms require N >= --targets
  --targets <N>                                    started target workers 1..N (round-robin list length
                                                   for multi arms), default 2; 1 <= N <= workers-1;
                                                   multi arms require N >= 2
  --workers <N>                                    executor worker count, default 3; N >= 3
  --out <path>                                     write validated records atomically to path
                                                   (absent: print records to stdout)
  --build                                          force `lake build controls` (also runs when build
                                                   artifacts are absent)
  --commit <sha>                                   override measured commit (7-40 lowercase hex)
  --allow-dirty                                    allow a dirty working tree; stamps dirty=1
  --self-test                                      pure grammar self-test (no build/run/clock)
  --list                                           print workloads, pair arms and pairs
  --help                                           print this text

Workloads, pairs and arms (record pairs are always A then B for order=AB, B then A for order=BA;
odd rounds use AB, even rounds BA):
  queued-placement:
    queued-single: queued-spawn-shared (A, baseline) vs queued-spawn-home-single (B)
    queued-multi:  queued-spawn-shared (A, baseline) vs queued-spawn-home-multi (B)
  rehomed-serve:
    serve-single:  serve-general (A, baseline serveSingleOwner) vs serve-rehomed-single (B)
    serve-multi:   serve-general (A, baseline serveSingleOwner) vs serve-rehomed-multi (B)

Queued arms run N roots behind one release gate; elapsedNs spans gate release through every root's
completion and join observation; nsPerOp = floor(elapsedNs / requests). Serve arms run `requests`
framed request-reply exchanges per loopback connection (total exchanges = requests * connections);
elapsedNs spans the announce callback through the serving call's return after draining all bodies;
nsPerOp = floor(elapsedNs / (requests * connections)). Serve-general uses Runtime.serveSingleOwner
because it shares the inline `Conn → CompletionOf IO.Error Unit → IO Unit` body and direct-view
eligibility with Runtime.serveRehomed.

Watchdogs: LEANIN_PLACEMENT_WATCHDOG (default 300s, caller invocation),
LEANIN_PLACEMENT_BUILD_WATCHDOG (default 1800s, controls build/compile/link),
LEANIN_PLACEMENT_CLIENT_WATCHDOG (default 60s, loopback Python client). Any watchdog expiry is a
setup error (exit 2), never a record.
EOF
}

print_list() {
  printf 'placement-list|workload=queued-placement|pair=queued-single|arm=queued-spawn-shared\n'
  printf 'placement-list|workload=queued-placement|pair=queued-single|arm=queued-spawn-home-single\n'
  printf 'placement-list|workload=queued-placement|pair=queued-multi|arm=queued-spawn-shared\n'
  printf 'placement-list|workload=queued-placement|pair=queued-multi|arm=queued-spawn-home-multi\n'
  printf 'placement-list|workload=rehomed-serve|pair=serve-single|arm=serve-general\n'
  printf 'placement-list|workload=rehomed-serve|pair=serve-single|arm=serve-rehomed-single\n'
  printf 'placement-list|workload=rehomed-serve|pair=serve-multi|arm=serve-general\n'
  printf 'placement-list|workload=rehomed-serve|pair=serve-multi|arm=serve-rehomed-multi\n'
}

# ----------------------------------------------------------------------------------------------------------
# Command line
# ----------------------------------------------------------------------------------------------------------

workload="all"
arm_arg="all"
rounds=5
requests=1000
connections=4
targets=2
workers=3
out=""
build=0
commit_override=""
allow_dirty=0
self_test=0
list_mode=0
help_mode=0

while [ "$#" -gt 0 ]; do
  case "$1" in
    --workload)
      [ "$#" -ge 2 ] || die "--workload requires a value"
      workload="$2"; shift 2 ;;
    --arm)
      [ "$#" -ge 2 ] || die "--arm requires a value"
      arm_arg="$2"; shift 2 ;;
    --rounds)
      [ "$#" -ge 2 ] || die "--rounds requires a value"
      rounds="$2"; shift 2 ;;
    --requests)
      [ "$#" -ge 2 ] || die "--requests requires a value"
      requests="$2"; shift 2 ;;
    --connections)
      [ "$#" -ge 2 ] || die "--connections requires a value"
      connections="$2"; shift 2 ;;
    --targets)
      [ "$#" -ge 2 ] || die "--targets requires a value"
      targets="$2"; shift 2 ;;
    --workers)
      [ "$#" -ge 2 ] || die "--workers requires a value"
      workers="$2"; shift 2 ;;
    --out)
      [ "$#" -ge 2 ] || die "--out requires a value"
      out="$2"; shift 2 ;;
    --commit)
      [ "$#" -ge 2 ] || die "--commit requires a value"
      commit_override="$2"; shift 2 ;;
    --build)
      build=1; shift ;;
    --allow-dirty)
      allow_dirty=1; shift ;;
    --self-test)
      self_test=1; shift ;;
    --list)
      list_mode=1; shift ;;
    --help)
      help_mode=1; shift ;;
    *)
      die "unknown option or argument: $1" ;;
  esac
done

if [ "$help_mode" -eq 1 ]; then
  print_help
  exit 0
fi
if [ "$list_mode" -eq 1 ]; then
  print_list
  exit 0
fi
if [ "$self_test" -eq 1 ]; then
  run_selftest
fi

is_pos "$rounds" || die "--rounds must be a positive integer, got [$rounds]"
is_pos "$requests" || die "--requests must be a positive integer, got [$requests]"
is_pos "$connections" || die "--connections must be a positive integer, got [$connections]"
is_pos "$targets" || die "--targets must be a positive integer, got [$targets]"
is_pos "$workers" || die "--workers must be a positive integer, got [$workers]"
[ "$workers" -ge 3 ] || die "--workers must be at least 3"
[ "$targets" -le $((workers - 1)) ] || die "--targets must be <= workers - 1"
case "$workload" in
  queued-placement | rehomed-serve | all) ;;
  *) die "unknown --workload [$workload]" ;;
esac
if [ -n "$commit_override" ]; then
  [[ "$commit_override" =~ ^[0-9a-f]{7,40}$ ]] ||
    die "--commit must be 7-40 lowercase hex chars, got [$commit_override]"
fi
if [ "$out" = "" ] && [ "$#" -gt 0 ]; then
  die "--out must be nonempty"
fi

declare -A selected_arm=()
all_arms=(queued-spawn-shared queued-spawn-home-single queued-spawn-home-multi
  serve-general serve-rehomed-single serve-rehomed-multi)
arm_in_workload() {
  case "$1:$2" in
    queued-placement:queued-spawn-shared | queued-placement:queued-spawn-home-single | \
      queued-placement:queued-spawn-home-multi | rehomed-serve:serve-general | \
      rehomed-serve:serve-rehomed-single | rehomed-serve:serve-rehomed-multi) return 0 ;;
    *) return 1 ;;
  esac
}
if [ "$arm_arg" = "all" ]; then
  for a in "${all_arms[@]}"; do
    if [ "$workload" = "all" ] || arm_in_workload "$workload" "$a"; then
      selected_arm["$a"]=1
    fi
  done
else
  IFS=',' read -r -a arm_parts <<< "$arm_arg"
  [ "${#arm_parts[@]}" -gt 0 ] || die "--arm is empty"
  for a in "${arm_parts[@]}"; do
    [ -n "$a" ] || die "--arm has an empty entry"
    case "$a" in
      queued-spawn-shared | queued-spawn-home-single | queued-spawn-home-multi | \
        serve-general | serve-rehomed-single | serve-rehomed-multi) ;;
      *) die "unknown arm [$a]" ;;
    esac
    if [ "$workload" != "all" ] && ! arm_in_workload "$workload" "$a"; then
      die "arm $a is not in workload $workload"
    fi
    selected_arm["$a"]=1
  done
fi

multi_selected=0
serve_selected=0
for a in "${!selected_arm[@]}"; do
  case "$a" in
    queued-spawn-home-multi | serve-rehomed-multi) multi_selected=1 ;;
  esac
  case "$a" in
    serve-general | serve-rehomed-single | serve-rehomed-multi) serve_selected=1 ;;
  esac
done
if [ "$multi_selected" -eq 1 ]; then
  [ "$targets" -ge 2 ] || die "multi-target arm requires --targets >= 2"
  [ "$connections" -ge "$targets" ] || die "multi-target arm requires --connections >= --targets"
fi
if [ "$serve_selected" -eq 1 ] && ! command -v python3 >/dev/null 2>&1; then
  die "python3 is required for the serve workload's loopback client"
fi

# ----------------------------------------------------------------------------------------------------------
# Preflight: clean committed tree, commit, out path
# ----------------------------------------------------------------------------------------------------------

if [ "$allow_dirty" -eq 1 ]; then
  dirty=1
else
  git diff --quiet HEAD -- LeanIn bench tests docs AGENTS.md ||
    setup_error "working tree has uncommitted changes under LeanIn/bench/tests/docs/AGENTS.md; commit them or pass --allow-dirty"
  git diff --cached --quiet ||
    setup_error "index has staged changes; commit them or pass --allow-dirty"
  status_text="$(git status --porcelain --untracked-files=all -- LeanIn bench tests docs AGENTS.md)" ||
    setup_error "git status failed"
  while IFS= read -r status_line; do
    case "$status_line" in
      '?? '*) setup_error "untracked changes under owned paths: ${status_line#?? } (commit them or pass --allow-dirty)" ;;
    esac
  done <<< "$status_text"
  dirty=0
fi

if [ -n "$commit_override" ]; then
  commit_sha="$commit_override"
else
  commit_sha="$(git rev-parse --short=7 HEAD 2>/dev/null)" ||
    setup_error "cannot read HEAD commit with git rev-parse --short=7 HEAD"
  [[ "$commit_sha" =~ ^[0-9a-f]{7}$ ]] ||
    setup_error "git rev-parse --short=7 HEAD returned invalid commit [$commit_sha]"
fi

if [ -n "$out" ]; then
  out_dir="$(dirname "$out")"
  [ -d "$out_dir" ] || setup_error "--out directory does not exist: $out_dir"
  if [ -d "$out" ]; then
    setup_error "--out path is a directory: $out"
  fi
fi

# ----------------------------------------------------------------------------------------------------------
# Scratch, watchdogs, build and link the temporary public caller
# ----------------------------------------------------------------------------------------------------------

readonly watchdog="${LEANIN_PLACEMENT_WATCHDOG:-300}"
readonly build_watchdog="${LEANIN_PLACEMENT_BUILD_WATCHDOG:-1800}"
readonly client_watchdog="${LEANIN_PLACEMENT_CLIENT_WATCHDOG:-60}"
is_pos "$watchdog" || setup_error "LEANIN_PLACEMENT_WATCHDOG must be a positive integer"
is_pos "$build_watchdog" || setup_error "LEANIN_PLACEMENT_BUILD_WATCHDOG must be a positive integer"
is_pos "$client_watchdog" || setup_error "LEANIN_PLACEMENT_CLIENT_WATCHDOG must be a positive integer"

tmp="$(mktemp -d "${TMPDIR:-/tmp}/placement.XXXXXX")" || setup_error "cannot create a temporary directory"

bounded_build() {
  timeout "$build_watchdog" "$@"
}

build_controls() {
  if command -v lake >/dev/null 2>&1; then
    bounded_build lake build controls
  else
    bounded_build nix develop -c lake build controls
  fi
}

run_lake() {
  if command -v lake >/dev/null 2>&1; then
    bounded_build lake "$@"
  else
    bounded_build nix develop -c lake "$@"
  fi
}

driver=""
build_caller() {
  local rsp="$repo_root/.lake/build/bin/controls.rsp"
  local link="$tmp/link.rsp" obj name atomic_obj netuv_lib loader
  if [ "$build" -eq 1 ] || [ ! -f "$rsp" ] ||
      [ ! -f "$repo_root/.lake/build/ir/LeanIn/Runtime/AtomicUInt64.c.o.export" ] ||
      [ ! -f "$repo_root/.lake/build/lib/libnetuv.a" ]; then
    build_controls >"$tmp/build.log" 2>&1 ||
      setup_error "lake build controls failed" "$(tail -n 40 "$tmp/build.log")"
  fi
  [ -f "$rsp" ] ||
    setup_error "missing link response file: $rsp" "run: nix develop -c lake build controls"
  grep -v 'LeanIn/Exe/Controls\.c\.o\.export' "$rsp" >"$link" ||
    setup_error "could not read the link response file: $rsp"
  for name in Runtime/Net Runtime/Basic Runtime/Io Runtime/Multi Runtime/VM Runtime/Leaf \
    Runtime/Clock Runtime/Time Runtime/AtomicUInt64 Task/Basic Task/Send Task/Error \
    Sched/Basic Sched/Executor; do
    if ! grep -q "LeanIn/$name\.c\.o\.export" "$link"; then
      obj="$repo_root/.lake/build/ir/LeanIn/$name.c.o.export"
      [ -f "$obj" ] ||
        setup_error "the $name object is absent from the link response and the build tree" "$obj"
      printf '"%s"\n' "$obj" >>"$link"
    fi
  done
  atomic_obj="$repo_root/.lake/build/ir/LeanIn/Runtime/AtomicUInt64.c.o.export"
  netuv_lib="$repo_root/.lake/build/lib/libnetuv.a"
  [ -f "$atomic_obj" ] ||
    setup_error "missing interpreter object: $atomic_obj" "run: nix develop -c lake build controls"
  [ -f "$netuv_lib" ] ||
    setup_error "missing socket shim archive: $netuv_lib" "run: nix develop -c lake build controls"
  loader="$tmp/lp-atomic.so"
  bounded_build "${CC:-cc}" -shared -fPIC -o "$loader" "$atomic_obj" "$netuv_lib" -luv \
    >"$tmp/dynlib.log" 2>&1 ||
    setup_error "the placement caller interpreter library did not build" "$(tail -n 20 "$tmp/dynlib.log")"
  run_lake env lean --load-dynlib="$loader" --stdin -c "$tmp/Placement.c" \
    <"$repo_root/bench/placement.lean" >"$tmp/lean.log" 2>&1 ||
    setup_error "the placement caller did not compile" "$(tail -n 100 "$tmp/lean.log")"
  [ -s "$tmp/Placement.c" ] ||
    setup_error "the placement caller produced no C output"
  run_lake env leanc -o "$tmp/placement" "$tmp/Placement.c" "@$link" >"$tmp/link.log" 2>&1 ||
    setup_error "the placement caller did not link" "$(tail -n 50 "$tmp/link.log")"
  [ -x "$tmp/placement" ] ||
    setup_error "the placement caller was not produced"
  driver="$tmp/placement"
}

build_caller

if [ -n "$out" ]; then
  out_tmp="$(mktemp "$out_dir/.placement-out.XXXXXX")" ||
    setup_error "cannot create a temporary output next to $out"
  : > "$out_tmp"
fi

# ----------------------------------------------------------------------------------------------------------
# Loopback Python client for serve arms (deterministic, sequential connections)
# ----------------------------------------------------------------------------------------------------------

client_py="$tmp/placement-client.py"
cat >"$client_py" <<'PY'
import socket
import sys

REQUEST = b"placement-request\n"
REPLY = b"placement-reply\n"


def read_exact(sock, n):
    buf = b""
    while len(buf) < n:
        chunk = sock.recv(n - len(buf))
        if not chunk:
            raise RuntimeError("eof after %d of %d reply bytes" % (len(buf), n))
        buf += chunk
    return buf


def read_to_eof(sock):
    buf = b""
    while True:
        chunk = sock.recv(4096)
        if not chunk:
            return buf
        buf += chunk


def main():
    port = int(sys.argv[1])
    connections = int(sys.argv[2])
    requests = int(sys.argv[3])
    bound = float(sys.argv[4])
    for cidx in range(connections):
        sock = socket.socket()
        try:
            sock.settimeout(bound)
            sock.connect(("127.0.0.1", port))
            for r in range(requests):
                sock.sendall(REQUEST)
                got = read_exact(sock, len(REPLY))
                if got != REPLY:
                    sys.stderr.write(
                        "client: connection %d exchange %d: reply mismatch %r\n"
                        % (cidx, r, got)
                    )
                    return 1
            try:
                sock.shutdown(socket.SHUT_WR)
            except OSError:
                pass
            extra = read_to_eof(sock)
            if extra:
                sys.stderr.write(
                    "client: connection %d: unexpected trailing %d bytes\n"
                    % (cidx, len(extra))
                )
                return 1
        except Exception as err:
            sys.stderr.write("client: connection %d: %s\n" % (cidx, err))
            return 1
        finally:
            try:
                sock.close()
            except OSError:
                pass
    sys.stdout.write(
        "placement-client|status=ok|connections=%d|requests=%d\n"
        % (connections, requests)
    )
    return 0


if __name__ == "__main__":
    sys.exit(main())
PY

wait_announce_file() {
  local file="$1"
  local deadline=$((SECONDS + watchdog))
  while [ "$SECONDS" -lt "$deadline" ]; do
    if [ -s "$file" ] && [ -z "$(tail -c 1 "$file" 2>/dev/null)" ]; then
      return 0
    fi
    if [ -n "$child_pid" ] && ! kill -0 "$child_pid" 2>/dev/null; then
      return 1
    fi
    sleep 0.02
  done
  return 1
}

parse_announce_port() {
  local file="$1" text port
  announce_port=""
  [ -s "$file" ] || return 1
  [ -z "$(tail -c 1 "$file" 2>/dev/null)" ] || return 1
  text="$(head -n 1 "$file")"
  case "$text" in
    127.0.0.1:*) port="${text#127.0.0.1:}" ;;
    *) return 1 ;;
  esac
  case "$port" in
    '' | *[!0-9]*) return 1 ;;
  esac
  announce_port="$port"
  return 0
}

# ----------------------------------------------------------------------------------------------------------
# Record validation against the invocation and placement correctness relations
# ----------------------------------------------------------------------------------------------------------

require_parsed() {
  local key="$1" expected="$2" label="$3"
  local got="${PARSED[$key]:-<none>}"
  [ "$got" = "$expected" ] ||
    setup_error "$label: $key mismatch (expected [$expected], observed [$got])"
}

expected_placed_by_worker() {
  local arm="$1" total="$2" targets="$3"
  case "$arm" in
    queued-spawn-shared) printf 'w0:%s' "$total" ;;
    queued-spawn-home-single) printf 'w1:%s' "$total" ;;
    serve-general) printf 'w0:%s' "$total" ;;
    serve-rehomed-single) printf 'w1:%s' "$total" ;;
    queued-spawn-home-multi | serve-rehomed-multi)
      local q=$((total / targets)) r=$((total % targets)) k w c out=""
      for ((k = 0; k < targets; k++)); do
        w=$((k + 1))
        c="$q"
        [ "$k" -lt "$r" ] && c=$((c + 1))
        if [ -n "$out" ]; then out="$out,w$w:$c"; else out="w$w:$c"; fi
      done
      printf '%s' "$out"
      ;;
    *) return 1 ;;
  esac
}

validate_tid_worker_shape() {
  local value="$1" arm="$2" targets="$3"
  local pat k w
  case "$arm" in
    queued-spawn-shared | serve-general) pat='^w0:[0-9]+$' ;;
    queued-spawn-home-single | serve-rehomed-single) pat='^w1:[0-9]+$' ;;
    queued-spawn-home-multi | serve-rehomed-multi)
      pat='^'
      for ((k = 0; k < targets; k++)); do
        w=$((k + 1))
        if [ "$k" -eq 0 ]; then pat="${pat}w${w}:[0-9]+"; else pat="${pat},w${w}:[0-9]+"; fi
      done
      pat="${pat}$"
      ;;
    *) return 1 ;;
  esac
  [[ "$value" =~ $pat ]]
}

validate_record_for_invocation() {
  local exp_workload="$1" exp_pair="$2" exp_round="$3" exp_order="$4" exp_arm="$5"
  require_parsed workload "$exp_workload" "record identities"
  require_parsed pair "$exp_pair" "record identities"
  require_parsed round "$exp_round" "record identities"
  require_parsed order "$exp_order" "record identities"
  require_parsed arm "$exp_arm" "record identities"
  require_parsed commit "$commit_sha" "record identities"
  require_parsed workers "$workers" "record shape"
  require_parsed targets "$targets" "record shape"
  require_parsed requests "$requests" "record shape"
  require_parsed connections "$connections" "record shape"
  require_parsed dirty "$dirty" "record provenance"

  local total denom exp_in exp_out
  case "$exp_arm" in
    queued-*)
      total="$requests"
      denom="$requests"
      exp_in=0
      exp_out=0
      require_parsed accepted "$requests" "queued placement"
      require_parsed settled "$requests" "queued placement"
      ;;
    serve-*)
      total="$connections"
      denom=$((requests * connections))
      exp_in=$((18 * requests * connections))
      exp_out=$((16 * requests * connections))
      require_parsed accepted "$connections" "serve placement"
      require_parsed settled "$connections" "serve placement"
      ;;
    *) setup_error "internal: unexpected arm $exp_arm" ;;
  esac
  require_parsed bodyTargetWorkerMatches "${total}/${total}" "placement relation"
  require_parsed bodyTargetTidMatch 1 "placement relation"
  local exp_placed exp_tids
  exp_placed="$(expected_placed_by_worker "$exp_arm" "$total" "$targets")" ||
    setup_error "internal: cannot compute placedByWorker for $exp_arm"
  require_parsed placedByWorker "$exp_placed" "placement relation"
  validate_tid_worker_shape "${PARSED[bodyTargetTids]}" "$exp_arm" "$targets" ||
    setup_error "placement relation: bodyTargetTids worker shape does not match arm $exp_arm"
  require_parsed bytesIn "$exp_in" "byte totals"
  require_parsed bytesOut "$exp_out" "byte totals"

  local elapsed ns
  elapsed="${PARSED[elapsedNs]}"
  ns=$((elapsed / denom))
  require_parsed nsPerOp "$ns" "derived field"
}

# ----------------------------------------------------------------------------------------------------------
# Run one arm/round invocation and validate its record
# ----------------------------------------------------------------------------------------------------------

record_count=0
expected_records=0

run_arm() {
  local workload_arg="$1" pair_arg="$2" round_arg="$3" order_arg="$4" arm_arg_one="$5"
  local outlog="$tmp/caller.out" errlog="$tmp/caller.err"
  local -a args=(--workload "$workload_arg" --pair "$pair_arg" --round "$round_arg"
    --order "$order_arg" --arm "$arm_arg_one" --workers "$workers" --targets "$targets"
    --requests "$requests" --connections "$connections" --commit "$commit_sha" --dirty "$dirty")
  local is_serve=0
  case "$arm_arg_one" in serve-*) is_serve=1 ;; esac
  local st=0

  if [ "$is_serve" -eq 1 ]; then
    local announce="$tmp/announce.$record_count"
    rm -f "$announce"
    args+=(--announce "$announce")
    : > "$outlog"; : > "$errlog"
    timeout -k 5 "$watchdog" "$driver" "${args[@]}" >"$outlog" 2>"$errlog" &
    child_pid=$!
    if ! wait_announce_file "$announce"; then
      local st_ann=0
      wait "$child_pid" || st_ann=$?
      child_pid=""
      if [ "$st_ann" -eq 124 ] || [ "$st_ann" -eq 137 ]; then
        setup_error "caller did not announce within ${watchdog}s (watchdog) (round=$round_arg arm=$arm_arg_one)" \
          "$(tr '\n' ' ' <"$errlog" | cut -c1-800)"
      elif [ "$st_ann" -eq 1 ]; then
        correctness_error "caller correctness failure before announce (round=$round_arg arm=$arm_arg_one)" \
          "$(tr '\n' ' ' <"$errlog" | cut -c1-800)"
      else
        setup_error "caller exited $st_ann before announcing (round=$round_arg arm=$arm_arg_one)" \
          "$(tr '\n' ' ' <"$errlog" | cut -c1-800)"
      fi
    fi
    if ! parse_announce_port "$announce"; then
      stop_child
      setup_error "caller announced an unusable loopback address file (round=$round_arg arm=$arm_arg_one)" \
        "file: $(tr '\n' ' ' <"$announce" 2>/dev/null | cut -c1-200)"
    fi
    local client_st=0
    timeout "$client_watchdog" python3 "$client_py" "$announce_port" "$connections" "$requests" \
      "$client_watchdog" >"$tmp/client.out" 2>"$tmp/client.err" || client_st=$?
    if [ "$client_st" -ne 0 ]; then
      if [ "$client_st" -eq 124 ] || [ "$client_st" -eq 137 ]; then
        stop_child
        setup_error "loopback client did not finish within ${client_watchdog}s (watchdog) (round=$round_arg arm=$arm_arg_one)" \
          "$(tr '\n' ' ' <"$tmp/client.err" | cut -c1-800)"
      else
        stop_child
        correctness_error "loopback client verification failed (round=$round_arg arm=$arm_arg_one)" \
          "$(tr '\n' ' ' <"$tmp/client.err" | cut -c1-800)"
      fi
    fi
    wait "$child_pid" || st=$?
    child_pid=""
    if [ "$st" -eq 124 ] || [ "$st" -eq 137 ]; then
      setup_error "caller did not finish within ${watchdog}s (watchdog) (round=$round_arg arm=$arm_arg_one)" \
        "$(tr '\n' ' ' <"$errlog" | cut -c1-800)"
    elif [ "$st" -eq 1 ]; then
      correctness_error "caller correctness failure (round=$round_arg arm=$arm_arg_one)" \
        "$(tr '\n' ' ' <"$errlog" | cut -c1-800)"
    elif [ "$st" -ne 0 ]; then
      setup_error "caller exited $st (round=$round_arg arm=$arm_arg_one)" \
        "$(tr '\n' ' ' <"$errlog" | cut -c1-800)"
    fi
  else
    : > "$outlog"; : > "$errlog"
    timeout -k 5 "$watchdog" "$driver" "${args[@]}" >"$outlog" 2>"$errlog"
    st=$?
    if [ "$st" -eq 124 ] || [ "$st" -eq 137 ]; then
      setup_error "caller did not finish within ${watchdog}s (watchdog) (round=$round_arg arm=$arm_arg_one)" \
        "$(tr '\n' ' ' <"$errlog" | cut -c1-800)"
    elif [ "$st" -eq 1 ]; then
      correctness_error "caller correctness failure (round=$round_arg arm=$arm_arg_one)" \
        "$(tr '\n' ' ' <"$errlog" | cut -c1-800)"
    elif [ "$st" -ne 0 ]; then
      setup_error "caller exited $st (round=$round_arg arm=$arm_arg_one)" \
        "$(tr '\n' ' ' <"$errlog" | cut -c1-800)"
    fi
  fi

  local lines
  lines="$(wc -l < "$outlog" | tr -d ' ')"
  [ "$lines" -eq 1 ] ||
    setup_error "expected one placement record, got $lines lines (round=$round_arg arm=$arm_arg_one)" \
      "$(head -c 500 "$outlog" | tr '\n' ' ')"
  [ -z "$(tail -c 1 "$outlog")" ] ||
    setup_error "placement record is not newline-terminated (round=$round_arg arm=$arm_arg_one)"
  local line
  line="$(head -n 1 "$outlog")"
  validate_placement_line "$line" ||
    setup_error "malformed placement record (round=$round_arg arm=$arm_arg_one): $parse_error" \
      "record: [$line]"
  validate_record_for_invocation "$workload_arg" "$pair_arg" "$round_arg" "$order_arg" "$arm_arg_one"
  printf '%s\n' "$line" >>"$tmp/records.txt"
  record_count=$((record_count + 1))
}

: >"$tmp/records.txt"

run_pair() {
  local workload_arg="$1" pair_arg="$2" arm_a="$3" arm_b="$4"
  if [ -z "${selected_arm[$arm_a]:-}" ] && [ -z "${selected_arm[$arm_b]:-}" ]; then
    return
  fi
  local round order first second arm
  for ((round = 1; round <= rounds; round++)); do
    if [ $((round % 2)) -eq 1 ]; then
      order="AB"; first="$arm_a"; second="$arm_b"
    else
      order="BA"; first="$arm_b"; second="$arm_a"
    fi
    for arm in "$first" "$second"; do
      if [ -n "${selected_arm[$arm]:-}" ]; then
        expected_records=$((expected_records + 1))
        run_arm "$workload_arg" "$pair_arg" "$round" "$order" "$arm"
      fi
    done
  done
}

if [ "$workload" = "all" ] || [ "$workload" = "queued-placement" ]; then
  run_pair queued-placement queued-single queued-spawn-shared queued-spawn-home-single
  run_pair queued-placement queued-multi queued-spawn-shared queued-spawn-home-multi
fi
if [ "$workload" = "all" ] || [ "$workload" = "rehomed-serve" ]; then
  run_pair rehomed-serve serve-single serve-general serve-rehomed-single
  run_pair rehomed-serve serve-multi serve-general serve-rehomed-multi
fi

[ "$record_count" -eq "$expected_records" ] ||
  setup_error "produced $record_count records, expected $expected_records"
[ "$record_count" -gt 0 ] || setup_error "no arms selected"

if [ -n "$out" ]; then
  cat "$tmp/records.txt" >"$out_tmp" || setup_error "cannot write validated records to temporary output"
  mv -f "$out_tmp" "$out" || setup_error "cannot move validated records into $out"
  out_tmp=""
else
  cat "$tmp/records.txt"
fi
exit 0
