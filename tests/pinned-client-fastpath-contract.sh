#!/usr/bin/env bash
# Pinned client fast-path contract fixture: see tests/pinned-client-fastpath-contract.md.
#
#   nix develop -c bash tests/pinned-client-fastpath-contract.sh PFP3
#
# The caller under test is tests/pinned-client-fastpath-contract.lean, compiled as a temporary downstream caller
# against the built `tcpClient` tree, with a separately compiled temporary provider module (`Pfp3Provider`) for
# the Pinned/OwnerToken cross-module boundary controls. Peers are local loopback Python processes.
# Exit statuses: 0 every named field, relation, record parser self-test, detector control and callgrind
# wrapper-symbol slope assertion holds; 1 the scenario's own Then failed; 2 setup only (build, compile, link, peer
# staging, malformed or absent subject record shape, a callgrind parser failure, or a bounded watchdog expiry).
set -u -o pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root" || {
  printf 'pinned-client-fastpath-contract: SETUP ERROR: cannot enter %s\n' "$repo_root" >&2
  exit 2
}

readonly WATCHDOG="${LEANIN_FASTPATH_WATCHDOG:-120}"
readonly BUILD_WATCHDOG="${LEANIN_FASTPATH_BUILD_WATCHDOG:-1800}"
readonly MEASURE_WATCHDOG="${LEANIN_FASTPATH_MEASURE_WATCHDOG:-600}"
readonly scenario="${1:-}"

case "$scenario" in
PFP3) ;;
*)
  printf 'pinned-client-fastpath-contract: SETUP ERROR: usage: %s PFP3\n' "$0" >&2
  exit 2
  ;;
esac

setup_error() {
  printf 'pinned-client-fastpath-contract: SETUP ERROR: %s\n' "$1" >&2
  shift
  local detail
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 2
}

then_failed() {
  printf 'PFP3|Then failed|%s\n' "$1"
  shift
  local detail
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 1
}

bounded() { timeout "$WATCHDOG" "$@"; }
bounded_build() { timeout "$BUILD_WATCHDOG" "$@"; }

mkdir -p "$repo_root/.lake" || setup_error "cannot create the package build directory"
tmp="$(mktemp -d "$repo_root/.lake/pinned-fastpath.XXXXXX")" || setup_error "cannot create a temporary directory"
pids=()
cleanup() {
  local pid
  for pid in "${pids[@]:-}"; do kill "$pid" 2>/dev/null || true; done
  rm -rf "$tmp"
}
trap cleanup EXIT

# --- record and callgrind parsers ----------------------------------------------------------------

readonly -a PFP3_ARMS=(lift close stop-closed stop-open foreign connless)
declare -A CG_OUT=() CG_PARSED=()

arm_keys() {
  case "$1" in
  lift)
    printf '%s' "routeKind routeText done ownerTid metricTid gVal gActRuns gTid gCaught gThrowRuns gCaughtKind gCaughtMsg gPostVal gPostRuns gPostTid cVal cActRuns cTid cCaught cThrowRuns cCaughtKind cCaughtMsg cPostVal cPostRuns cPostTid xmBuilt xmThroughLift xmCaught xmCross"
    ;;
  close)
    printf '%s' "routeKind routeText done ownerTid metricTid preRuns preVal pcResult pcKind pcIsConnClosed pcMatchesConn pcMatchesPinned pcActRuns pnResult pnKind pnIsConnClosed pnMatchesConn pnMatchesPinned pnActRuns"
    ;;
  stop-closed)
    printf '%s' "routeKind routeText done ownerTid metricTid preRuns preVal closed pcActRuns pnActRuns"
    ;;
  stop-open)
    printf '%s' "routeKind routeText done ownerTid metricTid preRuns preVal stopped pcActRuns pnActRuns"
    ;;
  foreign)
    printf '%s' "routeKind routeText done ownerTid metric0Tid worker1Tid foreignSettlement foreignCallerTid foreignBodyTid foreignSendKind foreignSendMsg foreignSendMatch foreignRecvKind foreignRecvMsg foreignRecvMatch ownerRecvResult ownerRecvHex ownerRecvLen ownerSendResult ownerSendKind ownerSendMsg"
    ;;
  connless)
    printf '%s' "done callerTid worker1Tid startSettlement startLTid startLVal startLActRuns startLThrowRuns startLCaught startLCaughtKind startLCaughtMsg startLCell startLContTid startCTid startCVal startCActRuns startCThrowRuns startCCaught startCCaughtKind startCCaughtMsg startCCell startCContTid startOnSettlement startOnLTid startOnLVal startOnLActRuns startOnLThrowRuns startOnLCaught startOnLCaughtKind startOnLCaughtMsg startOnLCell startOnLContTid startOnCTid startOnCVal startOnCActRuns startOnCThrowRuns startOnCCaught startOnCCaughtKind startOnCCaughtMsg startOnCCell startOnCContTid tokSelf tokFresh xmTokSelf xmTokFresh"
    ;;
  *) return 1 ;;
  esac
}

rec_field() {
  local key="$1" rec="$2" tok n=0 val=""
  while IFS= read -r tok; do
    case "$tok" in
    "$key="*)
      n=$((n + 1))
      val="${tok#"$key="}"
      ;;
    esac
  done < <(printf '%s\n' "$rec" | tr '|' '\n')
  [ "$n" -eq 1 ] && printf '%s' "$val"
}

load_record_file() {
  local file="$1" arm="$2" line prefix body tok key k n=0
  local -a lines expected_keys=()
  local -A seen=()
  [ -f "$file" ] || setup_error "subject record file is absent: $file"
  mapfile -t lines <"$file"
  [ "${#lines[@]}" -eq 1 ] ||
    setup_error "expected exactly one subject record line, found ${#lines[@]}" \
      "file: $file" "content: [$(head -n 3 "$file" 2>/dev/null)]"
  line="${lines[0]}"
  prefix="record:pinnedFastpath|case=PFP3|arm=$arm|"
  case "$line" in
  "$prefix"*) : ;;
  *) setup_error "missing or malformed subject record prefix for arm $arm" "record: [$line]" ;;
  esac
  body="${line#"$prefix"}"
  case "$body" in
  '' | *'|' | *'||'*) setup_error "subject record has an empty field token" "record: [$line]" ;;
  esac
  IFS=' ' read -r -a expected_keys <<<"$(arm_keys "$arm")"
  while IFS= read -r tok; do
    [ -n "$tok" ] || setup_error "subject record has an empty token" "record: [$line]"
    key="${expected_keys[$n]:-}"
    [ -n "$key" ] || setup_error "subject record has an extra field [$tok]" "record: [$line]"
    case "$tok" in
    "$key="?*) : ;;
    *) setup_error "subject record field [$tok] is not nonempty $key=<value> in the declared order" "record: [$line]" ;;
    esac
    k="${tok%%=*}"
    [ -z "${seen[$k]:-}" ] || setup_error "subject record repeats field $k" "record: [$line]"
    seen[$k]=1
    n=$((n + 1))
  done < <(printf '%s\n' "$body" | tr '|' '\n')
  [ "$n" -eq "${#expected_keys[@]}" ] ||
    setup_error "subject record has $n fields, expected ${#expected_keys[@]}" "record: [$line]"
  [ "$(rec_field done "$line")" = "1" ] ||
    setup_error "subject record done field is not 1" "record: [$line]"
  PFP3_RECORD="$line"
}

bind_field() {
  local var="$1" key="$2" rec="$3" what="$4" val
  val="$(rec_field "$key" "$rec")" ||
    setup_error "$what has no single $key field" "record: [$rec]"
  [ -n "$val" ] || setup_error "$what has an empty $key field" "record: [$rec]"
  printf -v "$var" '%s' "$val"
}

require_decimal() {
  local value="$1" what="$2" rec="${3:-}"
  case "$value" in
  '' | *[!0-9]*) then_failed "$what is not decimal: [$value]" "record: [$rec]" ;;
  esac
}

expect_eq() {
  local actual="$1" expected="$2" what="$3" rec="${4:-}"
  [ "$actual" = "$expected" ] ||
    then_failed "$what is [$actual], expected [$expected]" "record: [$rec]"
}

expect_num_eq() {
  local actual="$1" expected="$2" what="$3" rec="${4:-}"
  require_decimal "$actual" "$what" "$rec"
  [ "$actual" -eq "$expected" ] ||
    then_failed "$what is [$actual], expected number [$expected]" "record: [$rec]"
}

expect_num_ne() {
  local a="$1" b="$2" what="$3" rec="${4:-}"
  require_decimal "$a" "$what" "$rec"
  require_decimal "$b" "$what" "$rec"
  [ "$a" -ne "$b" ] || then_failed "$what are equal [$a]" "record: [$rec]"
}

readonly PFP3_MEASURE_MODES="lift-connless-generic lift-connless-conn lift-conn-generic lift-conn-conn control-retbind"

readonly PFP3_POS_SYMBOL="lp_leanin_LeanIn_Runtime_Pinned_bind___redArg___lam__0___boxed"
readonly -a PFP3_COMMON_WRAPPER_SYMBOLS=(
  "lp_leanin___private_LeanIn_Runtime_Net_0__LeanIn_Runtime_Pinned_specImpl___redArg___lam__0___boxed"
  "lp_leanin___private_LeanIn_Sched_Executor_0__LeanIn_Sched_Executor_OwnerToken_specImpl___lam__0___boxed"
  "lp_leanin___private_LeanIn_Runtime_Net_0__LeanIn_Runtime_laneOwns"
  "lp_leanin_LeanIn_Sched_Executor_OwnerToken_same"
  "lp_leanin_LeanIn_Task_EAsync_ofAsync___redArg___lam__0___boxed"
  "lp_leanin_LeanIn_Task_EAsync_ofAsync___redArg___lam__1"
  "lp_leanin_LeanIn_Task_Async_ofIO___redArg___lam__0"
  "lp_leanin_LeanIn_Task_Async_ofIO___redArg___lam__0___boxed"
  "lp_leanin___private_LeanIn_Runtime_Net_0__LeanIn_Runtime_stepOwnerLane_x3f___lam__0___boxed"
)
readonly PFP3_PINNED_LIFTIO_HELPER="lp_leanin___private_LeanIn_Runtime_Net_0__LeanIn_Runtime_Pinned_liftIOError___redArg___lam__0"
readonly PFP3_NO_CONNECTION_CLOSED="lp_leanin___private_LeanIn_Runtime_Net_0__LeanIn_Runtime_noConnectionClosed___boxed"
readonly PFP3_PINNEDCONN_LIFTIO_HELPER="lp_leanin_LeanIn_Runtime_PinnedConn_liftIO___redArg___lam__7___boxed"
readonly -a PFP3_CONN_BACKED_HELPERS=(
  "lp_leanin___private_LeanIn_Runtime_Net_0__LeanIn_Runtime_PinnedConn_isClosed"
  "lp_leanin___private_LeanIn_Runtime_Net_0__LeanIn_Runtime_PinnedConn_isClosed___boxed"
  "lp_leanin___private_LeanIn_Runtime_Net_0__LeanIn_Runtime_PinnedConn_specImpl___lam__0___boxed"
)

mode_wrapper_symbols() {
  local mode="$1"
  printf '%s\n' "${PFP3_COMMON_WRAPPER_SYMBOLS[@]}"
  case "$mode" in
  lift-connless-generic)
    printf '%s\n' "$PFP3_PINNED_LIFTIO_HELPER" "$PFP3_NO_CONNECTION_CLOSED"
    ;;
  lift-connless-conn)
    printf '%s\n' "$PFP3_PINNED_LIFTIO_HELPER" "$PFP3_NO_CONNECTION_CLOSED" \
      "$PFP3_PINNEDCONN_LIFTIO_HELPER"
    ;;
  lift-conn-generic)
    printf '%s\n' "$PFP3_PINNED_LIFTIO_HELPER" "${PFP3_CONN_BACKED_HELPERS[@]}"
    ;;
  lift-conn-conn)
    printf '%s\n' "$PFP3_PINNED_LIFTIO_HELPER" "$PFP3_PINNEDCONN_LIFTIO_HELPER" \
      "${PFP3_CONN_BACKED_HELPERS[@]}"
    ;;
  *) return 1 ;;
  esac
}

load_measure_record() {
  local file="$1" line n_mode n_val m_mode sent done_tok
  local -a lines tokens
  [ -f "$file" ] || setup_error "measurement record file is absent: $file"
  mapfile -t lines <"$file"
  [ "${#lines[@]}" -eq 1 ] ||
    setup_error "expected exactly one measurement record line, found ${#lines[@]}" \
      "file: $file" "content: [$(head -n 3 "$file" 2>/dev/null)]"
  line="${lines[0]}"
  case "$line" in
  '|'* | *'|' | *'||'*) setup_error "measurement record has an empty member" "record: [$line]" ;;
  esac
  IFS='|' read -r -a tokens <<<"$line"
  [ "${#tokens[@]}" -eq 5 ] ||
    setup_error "measurement record has ${#tokens[@]} members, expected 5" "record: [$line]"
  [ "${tokens[0]}" = "pinnedFastpathMeasure" ] ||
    setup_error "measurement record does not begin with pinnedFastpathMeasure" "record: [$line]"
  case "${tokens[1]}" in n=*) n_val="${tokens[1]#n=}" ;; *) setup_error "measurement member 1 is not n=<N>" "record: [$line]" ;; esac
  case "${tokens[2]}" in mode=*) m_mode="${tokens[2]#mode=}" ;; *) setup_error "measurement member 2 is not mode=<mode>" "record: [$line]" ;; esac
  case "${tokens[3]}" in lifts=*) sent="${tokens[3]#lifts=}" ;; *) setup_error "measurement member 3 is not lifts=<N>" "record: [$line]" ;; esac
  done_tok="${tokens[4]}"
  [ "$done_tok" = "done=1" ] || setup_error "measurement record does not end with done=1" "record: [$line]"
  case "$n_val" in '' | *[!0-9]*) setup_error "measurement n is not decimal: [$n_val]" "record: [$line]" ;; esac
  case "$sent" in '' | *[!0-9]*) setup_error "measurement lifts is not decimal: [$sent]" "record: [$line]" ;; esac
  case " $PFP3_MEASURE_MODES " in
  *" $m_mode "*) : ;;
  *) setup_error "measurement mode is not known: [$m_mode]" "record: [$line]" ;;
  esac
  PFP3_MEASURE_N="$n_val"
  PFP3_MEASURE_MODE="$m_mode"
  PFP3_MEASURE_LIFTS="$sent"
  PFP3_MEASURE_LINE="$line"
}

count_errors() {
  local file="$1" n
  n="$(grep -cE 'error(\([a-zA-Z0-9._-]+\))?:' "$file" 2>/dev/null)" || n=0
  printf '%s' "${n:-0}"
}

cg_parse_file() {
  local cg="$1" qfile="$2" out="$3" rc
  [ -f "$cg" ] || setup_error "callgrind output is absent: $cg"
  [ -s "$cg" ] || setup_error "callgrind output is empty: $cg"
  awk '
    function normalize_name(s) {
      sub(/\047[0-9]+$/, "", s)
      return s
    }
    function parse_name(rest, id, rparen, tail, nm) {
      if (rest ~ /^\(/) {
        rparen = index(rest, ")")
        if (rparen == 0) { bad = 1; return "" }
        id = substr(rest, 2, rparen - 2)
        if (id !~ /^[0-9]+$/) { bad = 1; return "" }
        tail = substr(rest, rparen + 1)
        sub(/^[ \t]+/, "", tail)
        if (tail != "") { nm = normalize_name(tail); name_by_id[id] = nm; return nm }
        if (!(id in name_by_id)) { bad = 1; return "" }
        return name_by_id[id]
      }
      return normalize_name(rest)
    }
    FNR == NR {
      if ($0 == "") next
      nq++
      split($0, q, "\t")
      qk[nq] = q[1]; qa[nq] = q[2]
      next
    }
    {
      line = $0
      sub(/\r$/, "", line)
      if (line ~ /^version:/) saw_version = 1
      else if (line ~ /^events:/) saw_events = 1
      else if (line ~ /^fn=/) {
        name = parse_name(substr(line, 4))
        if (bad) {
          if (!bad_reported) print "malformed callgrind fn line: " line > "/dev/stderr"
          bad_reported = 1
          next
        }
        cur_fn = name; saw_fn = 1
      } else if (line ~ /^cfn=/) {
        name = parse_name(substr(line, 5))
        if (bad) {
          if (!bad_reported) print "malformed callgrind cfn line: " line > "/dev/stderr"
          bad_reported = 1
          next
        }
        cur_cfn = name
      } else if (line ~ /^calls=/) {
        val = substr(line, 7)
        sub(/^[ \t]+/, "", val)
        sub(/[ \t].*$/, "", val)
        if (val !~ /^[0-9]+$/ || cur_fn == "" || cur_cfn == "") {
          if (!bad_reported) print "malformed callgrind calls line: " line > "/dev/stderr"
          bad = 1
          bad_reported = 1
          next
        }
        total[cur_cfn] += val
      }
    }
    END {
      if (bad) exit 2
      if (!saw_version || !saw_events || !saw_fn) {
        print "malformed callgrind file: missing version/events/fn header" > "/dev/stderr"
        exit 2
      }
      for (i = 1; i <= nq; i++) {
        if (qk[i] == "total") {
          printf "total\t%s\t%.0f\n", qa[i], (qa[i] in total ? total[qa[i]] : 0)
        }
      }
    }
  ' "$qfile" "$cg" >"$out" 2>"$out.err"
  rc=$?
  if [ "$rc" -ne 0 ]; then
    setup_error "malformed callgrind output: $cg" "$(cat "$out.err" 2>/dev/null)"
  fi
  [ -s "$out" ] || setup_error "callgrind parser produced no query output for: $cg"
}

cg_get() {
  local out="$1" sym="$2" val rc
  val="$(awk -F '\t' -v a="$sym" '$1 == "total" && $2 == a { print $NF; found = 1; exit } END { if (!found) exit 2 }' "$out")"
  rc=$?
  if [ "$rc" -ne 0 ] || [ -z "$val" ]; then
    setup_error "callgrind query result missing in $out: total $sym"
  fi
  CG_VALUE="$val"
}

# --- parser and detector self-tests --------------------------------------------------------------

record_parser_selftest() {
  local dir="$tmp/selftest-records" arm line key v file rc
  mkdir -p "$dir" || setup_error "cannot create the record parser self-test directory"
  for arm in "${PFP3_ARMS[@]}"; do
    line="record:pinnedFastpath|case=PFP3|arm=$arm"
    for key in $(arm_keys "$arm"); do
      v="0"
      [ "$key" = done ] && v="1"
      line="$line|$key=$v"
    done
    printf '%s\n' "$line" >"$dir/valid-$arm"
    ( load_record_file "$dir/valid-$arm" "$arm" ) >/dev/null 2>&1
    rc=$?
    [ "$rc" -eq 0 ] || setup_error "record parser self-test: valid $arm record rejected (exit $rc)"
  done
  local valid_lift
  valid_lift="$(cat "$dir/valid-lift")"
  local -a bad=()
  bad+=("wrong_case:$(printf '%s\n' "${valid_lift/case=PFP3/case=PFP2}")")
  bad+=("wrong_arm:$(printf '%s\n' "${valid_lift/arm=lift/arm=close}")")
  bad+=("extra_field:$(printf '%s\n' "$valid_lift|extra=1")")
  bad+=("missing_field:$(printf '%s\n' "${valid_lift/|gVal=0/}")")
  bad+=("repeated_field:$(printf '%s\n' "${valid_lift/|gVal=0/|gVal=0|gVal=0}")")
  bad+=("empty_value:$(printf '%s\n' "${valid_lift/|gVal=0/|gVal=}")")
  bad+=("bad_done:$(printf '%s\n' "${valid_lift/|done=1/|done=0}")")
  bad+=("two_lines:$(printf '%s\n%s\n' "$valid_lift" "$valid_lift")")
  bad+=("empty_file:")
  for file in "${bad[@]}"; do
    local name="${file%%:*}" content="${file#*:}"
    printf '%s' "$content" >"$dir/$name"
    ( load_record_file "$dir/$name" lift ) >/dev/null 2>&1
    rc=$?
    [ "$rc" -eq 2 ] ||
      setup_error "record parser self-test: malformed $name was not rejected with exit 2 (got $rc)"
  done
  # Field-order swap must also be rejected.
  line="${valid_lift/|gVal=0|gActRuns=0/|gActRuns=0|gVal=0}"
  printf '%s\n' "$line" >"$dir/reordered"
  ( load_record_file "$dir/reordered" lift ) >/dev/null 2>&1
  rc=$?
  [ "$rc" -eq 2 ] ||
    setup_error "record parser self-test: reordered fields were not rejected with exit 2 (got $rc)"
  ( expect_eq 0 1 "record assertion self-test" "synthetic" ) >/dev/null 2>&1
  rc=$?
  [ "$rc" -eq 1 ] ||
    setup_error "record parser self-test: a wrong relation did not fail with exit 1 (got $rc)"
}

measure_parser_selftest() {
  local dir="$tmp/selftest-measure" mode file rc
  mkdir -p "$dir" || setup_error "cannot create the measure parser self-test directory"
  for mode in $PFP3_MEASURE_MODES; do
    printf 'pinnedFastpathMeasure|n=0|mode=%s|lifts=0|done=1\n' "$mode" >"$dir/valid-$mode"
    ( load_measure_record "$dir/valid-$mode" ) >/dev/null 2>&1
    rc=$?
    [ "$rc" -eq 0 ] || setup_error "measure parser self-test: valid $mode record rejected (exit $rc)"
  done
  printf 'pinnedFastpathMeasure|n=100|mode=lift-connless-generic|lifts=100|done=1\n' >"$dir/valid"
  local -a bad=()
  bad+=("wrong_prefix:pinnedSendMeasure|n=0|mode=lift-connless-generic|lifts=0|done=1")
  bad+=("wrong_mode:pinnedFastpathMeasure|n=0|mode=unknown-mode|lifts=0|done=1")
  bad+=("bad_nat:pinnedFastpathMeasure|n=0|mode=lift-connless-generic|lifts=abc|done=1")
  bad+=("extra_field:pinnedFastpathMeasure|n=0|mode=lift-connless-generic|lifts=0|done=1|extra=1")
  bad+=("reordered:pinnedFastpathMeasure|mode=lift-connless-generic|n=0|lifts=0|done=1")
  bad+=("empty_member:pinnedFastpathMeasure|n=0|mode=lift-connless-generic||done=1")
  bad+=("bad_done:pinnedFastpathMeasure|n=0|mode=lift-connless-generic|lifts=0|done=0")
  bad+=("two_lines:pinnedFastpathMeasure|n=0|mode=lift-connless-generic|lifts=0|done=1
pinnedFastpathMeasure|n=0|mode=lift-connless-generic|lifts=0|done=1")
  bad+=("empty_file:")
  for file in "${bad[@]}"; do
    local name="${file%%:*}" content="${file#*:}"
    printf '%s\n' "$content" >"$dir/$name"
    ( load_measure_record "$dir/$name" ) >/dev/null 2>&1
    rc=$?
    [ "$rc" -eq 2 ] ||
      setup_error "measure parser self-test: malformed $name was not rejected with exit 2 (got $rc)"
  done
  ( expect_num_eq 0 1 "measure assertion self-test" "synthetic" ) >/dev/null 2>&1
  rc=$?
  [ "$rc" -eq 1 ] ||
    setup_error "measure parser self-test: a wrong relation did not fail with exit 1 (got $rc)"
}

cg_parser_selftest() {
  local dir="$tmp/selftest-cg" q="$tmp/selftest-cg/queries" rc bad
  mkdir -p "$dir" || setup_error "cannot create the callgrind parser self-test directory"
  printf 'total\tlean_alloc_closure\ntotal\tpfp3_absent_symbol\n' >"$q"
  cat >"$dir/valid.cg" <<'CGV_EOF'
version: 1
creator: selftest
positions: instr
events: Ir
summary: 10
fl=(1) test.c
fn=(1) main
1 1
cfn=(2) lean_alloc_closure
calls=3 5
5 2
fn=(2) lean_alloc_closure
2 1
cfn=(1) main
calls=1 7
7 3
CGV_EOF
  cg_parse_file "$dir/valid.cg" "$q" "$dir/valid.out"
  cg_get "$dir/valid.out" lean_alloc_closure
  [ "$CG_VALUE" = "3" ] ||
    setup_error "callgrind parser self-test: lean_alloc_closure total is $CG_VALUE, want 3"
  cg_get "$dir/valid.out" pfp3_absent_symbol
  [ "$CG_VALUE" = "0" ] ||
    setup_error "callgrind parser self-test: absent symbol parsed as $CG_VALUE, want 0"
  printf 'total\tfoo\n' >"$dir/clone.queries"
  cat >"$dir/clone.cg" <<'CGC_EOF'
version: 1
creator: selftest
positions: instr
events: Ir
summary: 18
fl=(1) test.c
fn=(1) main
1 1
cfn=(2) foo
calls=3 5
5 2
fn=(2) foo
2 1
cfn=(3) foo'2
calls=4 6
6 2
fn=(3) foo'2
2 1
cfn=(2)
calls=5 7
7 2
cfn=(3)
calls=6 8
8 2
CGC_EOF
  cg_parse_file "$dir/clone.cg" "$dir/clone.queries" "$dir/clone.out"
  cg_get "$dir/clone.out" foo
  [ "$CG_VALUE" = "18" ] ||
    setup_error "callgrind parser self-test: clone-split foo total is $CG_VALUE, want 18"
  : >"$dir/empty.cg"
  printf 'fn=main\n' >"$dir/no_header.cg"
  sed 's/calls=3/calls=abc/' "$dir/valid.cg" >"$dir/bad_calls.cg"
  sed 's/^cfn=(2) lean_alloc_closure$/cfn=(9)/' "$dir/valid.cg" >"$dir/unresolved_id.cg"
  for bad in empty no_header bad_calls unresolved_id; do
    ( cg_parse_file "$dir/$bad.cg" "$q" "$dir/$bad.out" ) >/dev/null 2>&1
    rc=$?
    [ "$rc" -eq 2 ] ||
      setup_error "callgrind parser self-test: malformed $bad.cg was not rejected with exit 2 (got $rc)"
  done
  ( expect_num_eq 0 1 "callgrind assertion self-test" "synthetic" ) >/dev/null 2>&1
  rc=$?
  [ "$rc" -eq 1 ] ||
    setup_error "callgrind parser self-test: a wrong relation did not fail with exit 1 (got $rc)"
}

record_parser_selftest
measure_parser_selftest
cg_parser_selftest

# --- fixtures and build --------------------------------------------------------------------------

write_support_files() {
  cat >"$tmp/Pfp3Provider.lean" <<'LEAN'
import LeanIn.Runtime.Net
import LeanIn.Sched.Executor

open LeanIn

def Pfp3Provider.built : Runtime.Pinned Nat :=
  Runtime.Pinned.bind (Runtime.Pinned.ret (40 : Nat)) (fun n => Runtime.Pinned.ret (n + 2))

def Pfp3Provider.throughLift (base : Nat) : Runtime.Pinned Nat :=
  Runtime.Pinned.handle
    (Runtime.Pinned.bind (Runtime.Pinned.liftIO (α := Nat) (pure base))
      (fun v => Runtime.Pinned.ret (v + 3)))
    (fun _ => Runtime.Pinned.ret 0)

def Pfp3Provider.throughThrow (act : IO Unit) : Runtime.Pinned Nat :=
  Runtime.Pinned.handle
    (Runtime.Pinned.bind (Runtime.Pinned.liftIO (α := Unit) act) (fun _ => Runtime.Pinned.ret 1))
    (fun e =>
      match e with
      | .userError msg => Runtime.Pinned.ret (if msg == "pfp3-xm-boom" then 8 else 0)
      | _ => Runtime.Pinned.ret 0)

def Pfp3Provider.viaCaller (p : Runtime.Pinned Nat) : Runtime.Pinned Nat :=
  Runtime.Pinned.handle
    (Runtime.Pinned.bind p (fun v => Runtime.Pinned.ret (v * 2)))
    (fun _ => Runtime.Pinned.ret 0)

def Pfp3Provider.tokenSame (a b : LeanIn.Sched.Executor.OwnerToken) : Bool :=
  LeanIn.Sched.Executor.OwnerToken.same a b
LEAN

  cat >"$tmp/trigger.py" <<'PY'
import socket, sys, time
port = int(sys.argv[1])
c = None
for _ in range(500):
    try:
        c = socket.create_connection(("127.0.0.1", port), timeout=5)
        break
    except OSError:
        time.sleep(0.02)
if c is None:
    sys.exit(1)
c.settimeout(90)
try:
    while True:
        d = c.recv(4096)
        if not d:
            break
except OSError:
    pass
c.close()
PY

  cat >"$tmp/foreign_peer.py" <<'PY'
import socket, sys, time
portf, recf, donef = sys.argv[1:4]
c = None
for _ in range(500):
    try:
        c = socket.create_connection(("127.0.0.1", int(open(portf).read().strip())), timeout=5)
        break
    except OSError:
        time.sleep(0.02)
if c is None:
    sys.exit(1)
c.settimeout(90)
initial = b"pfp3-peer"
c.sendall(initial)
buf = b""
try:
    while True:
        d = c.recv(4096)
        if not d:
            break
        buf += d
except OSError:
    pass
c.close()
open(recf, "w").write("PFP3|peer|bytesHex=%s|bytesLen=%d|done=1\n" % (buf.hex() if buf else "-", len(buf)))
open(donef, "w").write("done\n")
PY
}

readonly loader_so="$tmp/loader.so"
readonly atomic_obj="$repo_root/.lake/build/ir/LeanIn/Runtime/AtomicUInt64.c.o.export"
readonly netuv_lib="$repo_root/.lake/build/lib/libnetuv.a"
readonly rsp="$repo_root/.lake/build/bin/tcpClient.rsp"

build_artifacts() {
  local base_lp
  write_support_files
  bounded_build lake build tcpClient >"$tmp/tcpClient-build.log" 2>&1 ||
    setup_error "tcpClient did not build; PFP3 never reached its assertion" \
      "$(tail -n 30 "$tmp/tcpClient-build.log")"
  bounded_build lake build LeanIn.Runtime.AtomicUInt64:c.o.export netuv >"$tmp/loader-build.log" 2>&1 ||
    setup_error "the loader's native dependencies did not build" \
      "$(tail -n 20 "$tmp/loader-build.log")"
  [ -f "$rsp" ] || setup_error "missing link response file: $rsp"
  [ -f "$atomic_obj" ] || setup_error "missing interpreter object: $atomic_obj"
  [ -f "$netuv_lib" ] || setup_error "missing socket shim archive: $netuv_lib"
  timeout 300 "${CC:-cc}" -shared -fPIC -o "$loader_so" "$atomic_obj" "$netuv_lib" -luv \
    >"$tmp/loader.log" 2>&1 ||
    setup_error "the fixture's interpreter library did not build" "$(tail -n 20 "$tmp/loader.log")"
  base_lp="$(lake env printenv LEAN_PATH 2>/dev/null)" ||
    setup_error "could not read LEAN_PATH from lake env"
  [ -n "$base_lp" ] || setup_error "lake env reported an empty LEAN_PATH"

  bounded_build lake env env LEAN_PATH="$tmp:$base_lp" lean --load-dynlib="$loader_so" \
    --root="$tmp" -o "$tmp/Pfp3Provider.olean" "$tmp/Pfp3Provider.lean" \
    >"$tmp/provider-olean.log" 2>&1 ||
    setup_error "the provider module did not elaborate" "$(tail -n 40 "$tmp/provider-olean.log")"
  bounded_build lake env env LEAN_PATH="$tmp:$base_lp" lean --load-dynlib="$loader_so" \
    --root="$tmp" -c "$tmp/Pfp3Provider.c" "$tmp/Pfp3Provider.lean" \
    >"$tmp/provider-c.log" 2>&1 ||
    setup_error "the provider module did not emit C" "$(tail -n 40 "$tmp/provider-c.log")"
  [ -s "$tmp/Pfp3Provider.c" ] || setup_error "the provider module produced no C output"

  bounded_build lake env env LEAN_PATH="$tmp:$base_lp" lean --load-dynlib="$loader_so" \
    --stdin -c "$tmp/caller.c" <"$repo_root/tests/pinned-client-fastpath-contract.lean" \
    >"$tmp/caller-lean.log" 2>&1 ||
    setup_error "the contract caller did not compile" "$(tail -n 60 "$tmp/caller-lean.log")"
  [ -s "$tmp/caller.c" ] || setup_error "the contract caller produced no C output"
  grep -v 'LeanIn/Exe/TcpClient\.c\.o\.export' "$rsp" >"$tmp/link.rsp" ||
    setup_error "could not read the link response file: $rsp"
  bounded_build lake env leanc -o "$tmp/driver" "$tmp/caller.c" "$tmp/Pfp3Provider.c" \
    "@$tmp/link.rsp" >"$tmp/link.log" 2>&1 ||
    setup_error "the contract caller did not link" "$(tail -n 60 "$tmp/link.log")"
  [ -x "$tmp/driver" ] || setup_error "the contract caller was not produced"
}

# --- PA1-style public-surface negative probes ----------------------------------------------------

run_surface_probes() {
  local dir="$tmp/probes" rc
  mkdir -p "$dir" || setup_error "cannot create the probe directory"
  cat >"$dir/surface.lean" <<'LEAN'
import LeanIn.Runtime.Net

open LeanIn

def sigRet : {α : Type} → α → Runtime.Pinned α := @Runtime.Pinned.ret
def sigBind : {α β : Type} → Runtime.Pinned α → (α → Runtime.Pinned β) → Runtime.Pinned β :=
  @Runtime.Pinned.bind
def sigHandle : {α : Type} → Runtime.Pinned α → (IO.Error → Runtime.Pinned α) → Runtime.Pinned α :=
  @Runtime.Pinned.handle
def sigLiftIO : {α : Type} → IO α → Runtime.Pinned α := @Runtime.Pinned.liftIO
def sigConnLiftIO : {α : Type} → IO α → Runtime.Pinned α := @Runtime.PinnedConn.liftIO
def sigConnClose : Runtime.PinnedConn → Runtime.Pinned Unit := @Runtime.PinnedConn.close
def sigConnSend : Runtime.PinnedConn → ByteArray → Runtime.Pinned Unit := @Runtime.PinnedConn.send
def sigConnRecv : Runtime.PinnedConn → UInt64 → Runtime.Pinned (Option ByteArray) :=
  fun pc size => Runtime.PinnedConn.recv pc size
def sigAwaitLeaf : {α : Type} → Runtime.PinnedConn →
    ((Runtime.PinnedConn.LeafResult α → IO Unit) → IO Unit) →
    Runtime.Pinned (Runtime.PinnedConn.LeafResult α) := @Runtime.PinnedConn.awaitLeaf
def sigStart : {cap : Nat} → {α : Type} → Runtime.Executor cap → Runtime.Pinned α →
    LeanIn.Task.EAsync Runtime.PinnedEntryRefusal (Runtime.PinnedEntry α) := @Runtime.Pinned.start
def sigStartOn : {cap : Nat} → {α : Type} → Runtime.Executor cap → Nat → Runtime.Pinned α →
    LeanIn.Task.EAsync Runtime.PinnedEntryRefusal (Runtime.PinnedEntry α) := @Runtime.Pinned.startOn
def sigEntryAwait : {α : Type} → Runtime.PinnedEntry α →
    LeanIn.Task.Async (Runtime.PinnedEntrySettlement α) := @Runtime.PinnedEntry.await
def sigTokenSame : LeanIn.Sched.Executor.OwnerToken → LeanIn.Sched.Executor.OwnerToken → Bool :=
  LeanIn.Sched.Executor.OwnerToken.same
def sigMonadPinned : Monad Runtime.Pinned := inferInstance
def sigMonadExceptPinned : MonadExcept IO.Error Runtime.Pinned := inferInstance
LEAN
  bounded lake env lean --load-dynlib="$loader_so" "$dir/surface.lean" \
    >"$dir/surface.out" 2>"$dir/surface.err" ||
    setup_error "the public signature probe did not compile" "$(cat "$dir/surface.out" "$dir/surface.err")"

  local name target control rendered
  while IFS=$'\t' read -r name target control rendered; do
    [ -n "$name" ] || continue
    cat >"$dir/neg-$name.lean" <<LEAN
import LeanIn.Runtime.Net

open LeanIn.Runtime

#check ${control}
#check ${target}
LEAN
    bounded lake env lean --load-dynlib="$loader_so" "$dir/neg-$name.lean" \
      >"$dir/neg-$name.out" 2>"$dir/neg-$name.err"
    rc=$?
    cat "$dir/neg-$name.out" "$dir/neg-$name.err" >"$dir/neg-$name.all"
    if [ "$rc" -eq 0 ]; then
      then_failed "public surface negative probe $name resolved $target from an external consumer module"
    fi
    if ! grep -qF "$rendered" "$dir/neg-$name.out"; then
      setup_error "the $name negative probe's positive control did not resolve" "$(cat "$dir/neg-$name.all")"
    fi
    if [ "$(count_errors "$dir/neg-$name.all")" -ne 1 ]; then
      setup_error "the $name negative probe failed with $(count_errors "$dir/neg-$name.all") errors, not one" \
        "$(cat "$dir/neg-$name.all")"
    fi
    if ! grep -qiE 'unknown constant|unknown identifier' "$dir/neg-$name.all" ||
       ! grep -qF "$target" "$dir/neg-$name.all"; then
      setup_error "the $name negative probe failed for a reason other than name resolution" \
        "$(cat "$dir/neg-$name.all")"
    fi
  done <<'PROBES_EOF'
no-run	Pinned.run	@Pinned.ret	@Pinned.ret
no-ofio	Pinned.ofIO	@Pinned.ret	@Pinned.ret
no-mk	Pinned.mk	@Pinned.ret	@Pinned.ret
no-ofrun	Pinned.ofRun	@Pinned.ret	@Pinned.ret
no-pinnedenv	LeanIn.Runtime.PinnedEnv	@Pinned.ret	@Pinned.ret
no-conn-mk	LeanIn.Runtime.PinnedConn.mk	@LeanIn.Runtime.PinnedConn.awaitLeaf	@PinnedConn.awaitLeaf
no-conn-adopt	PinnedConn.adopt	@LeanIn.Runtime.PinnedConn.awaitLeaf	@PinnedConn.awaitLeaf
no-token-toimpl	LeanIn.Sched.Executor.OwnerToken.toImpl	@LeanIn.Sched.Executor.OwnerToken.same	OwnerToken.same
no-token-serial	LeanIn.Sched.Executor.OwnerToken.serial	@LeanIn.Sched.Executor.OwnerToken.same	OwnerToken.same
PROBES_EOF

  cat >"$dir/raw-pinned.lean" <<'LEAN'
import LeanIn.Runtime.Net

open LeanIn.Runtime

#check @Pinned.ret

def leakPinned (p : Pinned Unit) : LeanIn.Task.EAsync IO.Error Unit := p
LEAN
  bounded lake env lean --load-dynlib="$loader_so" "$dir/raw-pinned.lean" \
    >"$dir/raw-pinned.out" 2>"$dir/raw-pinned.err"
  rc=$?
  cat "$dir/raw-pinned.out" "$dir/raw-pinned.err" >"$dir/raw-pinned.all"
  local flat
  flat="$(tr '\n' ' ' <"$dir/raw-pinned.all" | tr -s ' ')"
  if [ "$rc" -eq 0 ]; then
    then_failed "the Pinned token lowers to its raw runtime type"
  fi
  grep -qF '@Pinned.ret' "$dir/raw-pinned.out" ||
    setup_error "the Pinned raw probe's positive control did not resolve" "$(cat "$dir/raw-pinned.all")"
  [ "$(count_errors "$dir/raw-pinned.all")" -eq 1 ] ||
    setup_error "the Pinned raw probe failed with $(count_errors "$dir/raw-pinned.all") errors, not one" \
      "$(cat "$dir/raw-pinned.all")"
  if ! grep -qi 'type mismatch' "$dir/raw-pinned.all" ||
     ! grep -qF 'has type Pinned Unit but is expected to have type LeanIn.Task.EAsync IO.Error Unit' <<<"$flat"; then
    setup_error "the Pinned raw probe did not report the full type relation" "$(cat "$dir/raw-pinned.all")"
  fi

  cat >"$dir/raw-token.lean" <<'LEAN'
import LeanIn.Runtime.Net

open LeanIn

#check @LeanIn.Sched.Executor.OwnerToken.same

def leakToken (t : LeanIn.Sched.Executor.OwnerToken) : Nat := t
LEAN
  bounded lake env lean --load-dynlib="$loader_so" "$dir/raw-token.lean" \
    >"$dir/raw-token.out" 2>"$dir/raw-token.err"
  rc=$?
  cat "$dir/raw-token.out" "$dir/raw-token.err" >"$dir/raw-token.all"
  flat="$(tr '\n' ' ' <"$dir/raw-token.all" | tr -s ' ')"
  if [ "$rc" -eq 0 ]; then
    then_failed "the OwnerToken token lowers to its raw runtime type"
  fi
  grep -qF 'OwnerToken.same' "$dir/raw-token.out" ||
    setup_error "the OwnerToken raw probe's positive control did not resolve" "$(cat "$dir/raw-token.all")"
  [ "$(count_errors "$dir/raw-token.all")" -eq 1 ] ||
    setup_error "the OwnerToken raw probe failed with $(count_errors "$dir/raw-token.all") errors, not one" \
      "$(cat "$dir/raw-token.all")"
  if ! grep -qi 'type mismatch' "$dir/raw-token.all" ||
     ! grep -qF 'has type Sched.Executor.OwnerToken but is expected to have type Nat' <<<"$flat"; then
    setup_error "the OwnerToken raw probe did not report the full type relation" "$(cat "$dir/raw-token.all")"
  fi
}

# --- arm execution -------------------------------------------------------------------------------

wait_file() {
  local file="$1" what="$2" i
  for i in $(seq 1 1200); do
    [ -s "$file" ] && return 0
    sleep 0.025
  done
  setup_error "$what: did not appear within the bounded wait" "file: $file"
}

wait_pid() {
  local pid="$1" what="$2" rc
  wait "$pid"
  rc=$?
  case "$rc" in
  0) return 0 ;;
  124 | 137) setup_error "$what: process outlived or was killed by the watchdog" ;;
  *) setup_error "$what: process exited $rc" ;;
  esac
}

run_conn_driver() {
  local tag="$1" portf="$2"
  shift 2
  rm -f "$portf"
  bounded "$tmp/driver" "$@" >"$tmp/$tag.out" 2>"$tmp/$tag.err" &
  driver_pid=$!
  wait_file "$portf" "$tag listener port"
  local port
  port="$(head -n 1 "$portf")"
  [ -n "$port" ] || setup_error "$tag announced an empty port"
  if ! timeout "$WATCHDOG" python3 "$tmp/trigger.py" "$port" >"$tmp/$tag.trigger.log" 2>&1; then
    setup_error "$tag loopback trigger failed" "$(cat "$tmp/$tag.trigger.log" 2>/dev/null || true)"
  fi
  wait_pid "$driver_pid" "$tag caller"
  driver_pid=""
}

run_connless_driver() {
  local tag="$1"
  shift
  bounded "$tmp/driver" "$@" >"$tmp/$tag.out" 2>"$tmp/$tag.err"
  local rc=$?
  case "$rc" in
  0) : ;;
  124 | 137) setup_error "$tag caller outlived the watchdog" "$(tail -n 20 "$tmp/$tag.err" 2>/dev/null || true)" ;;
  *) setup_error "$tag caller exited $rc" "$(tail -n 20 "$tmp/$tag.err" 2>/dev/null || true)" ;;
  esac
}

assert_common_route_ok() {
  local rec="$1" what="$2" routeKind routeText
  bind_field routeKind routeKind "$rec" "$what"
  bind_field routeText routeText "$rec" "$what"
  expect_eq "$routeKind" none "$what routeKind" "$rec"
  expect_eq "$routeText" none "$what routeText" "$rec"
}

check_lift_arm() {
  local rec="$1" ownerTid metricTid v
  assert_common_route_ok "$rec" "PFP3 lift"
  bind_field ownerTid ownerTid "$rec" "PFP3 lift"
  bind_field metricTid metricTid "$rec" "PFP3 lift"
  expect_num_eq "$ownerTid" "$metricTid" "PFP3 lift ownerTid vs metricTid" "$rec"
  local gVal gActRuns gTid gCaught gThrowRuns gCaughtKind gCaughtMsg gPostVal gPostRuns gPostTid
  local cVal cActRuns cTid cCaught cThrowRuns cCaughtKind cCaughtMsg cPostVal cPostRuns cPostTid
  bind_field gVal gVal "$rec" "PFP3 lift"
  bind_field gActRuns gActRuns "$rec" "PFP3 lift"
  bind_field gTid gTid "$rec" "PFP3 lift"
  bind_field gCaught gCaught "$rec" "PFP3 lift"
  bind_field gThrowRuns gThrowRuns "$rec" "PFP3 lift"
  bind_field gCaughtKind gCaughtKind "$rec" "PFP3 lift"
  bind_field gCaughtMsg gCaughtMsg "$rec" "PFP3 lift"
  bind_field gPostVal gPostVal "$rec" "PFP3 lift"
  bind_field gPostRuns gPostRuns "$rec" "PFP3 lift"
  bind_field gPostTid gPostTid "$rec" "PFP3 lift"
  expect_eq "$gVal" 7 "PFP3 generic lift value" "$rec"
  expect_eq "$gActRuns" 1 "PFP3 generic lift action runs" "$rec"
  expect_eq "$gTid" "$ownerTid" "PFP3 generic lift continuation tid" "$rec"
  expect_eq "$gCaught" caught "PFP3 generic lift caught outcome" "$rec"
  expect_eq "$gThrowRuns" 1 "PFP3 generic lift throw runs" "$rec"
  expect_eq "$gCaughtKind" userError "PFP3 generic lift caught kind" "$rec"
  expect_eq "$gCaughtMsg" pfp3-lift-boom "PFP3 generic lift caught message" "$rec"
  expect_eq "$gPostVal" 11 "PFP3 generic lift post-catch value" "$rec"
  expect_eq "$gPostRuns" 1 "PFP3 generic lift post-catch runs" "$rec"
  expect_eq "$gPostTid" "$ownerTid" "PFP3 generic lift post-catch tid" "$rec"
  bind_field cVal cVal "$rec" "PFP3 lift"
  bind_field cActRuns cActRuns "$rec" "PFP3 lift"
  bind_field cTid cTid "$rec" "PFP3 lift"
  bind_field cCaught cCaught "$rec" "PFP3 lift"
  bind_field cThrowRuns cThrowRuns "$rec" "PFP3 lift"
  bind_field cCaughtKind cCaughtKind "$rec" "PFP3 lift"
  bind_field cCaughtMsg cCaughtMsg "$rec" "PFP3 lift"
  bind_field cPostVal cPostVal "$rec" "PFP3 lift"
  bind_field cPostRuns cPostRuns "$rec" "PFP3 lift"
  bind_field cPostTid cPostTid "$rec" "PFP3 lift"
  expect_eq "$cVal" 7 "PFP3 PinnedConn lift value" "$rec"
  expect_eq "$cActRuns" 1 "PFP3 PinnedConn lift action runs" "$rec"
  expect_eq "$cTid" "$ownerTid" "PFP3 PinnedConn lift continuation tid" "$rec"
  expect_eq "$cCaught" caught "PFP3 PinnedConn lift caught outcome" "$rec"
  expect_eq "$cThrowRuns" 1 "PFP3 PinnedConn lift throw runs" "$rec"
  expect_eq "$cCaughtKind" userError "PFP3 PinnedConn lift caught kind" "$rec"
  expect_eq "$cCaughtMsg" pfp3-lift-boom "PFP3 PinnedConn lift caught message" "$rec"
  expect_eq "$cPostVal" 11 "PFP3 PinnedConn lift post-catch value" "$rec"
  expect_eq "$cPostRuns" 1 "PFP3 PinnedConn lift post-catch runs" "$rec"
  expect_eq "$cPostTid" "$ownerTid" "PFP3 PinnedConn lift post-catch tid" "$rec"
  local xmBuilt xmThroughLift xmCaught xmCross
  bind_field xmBuilt xmBuilt "$rec" "PFP3 lift"
  bind_field xmThroughLift xmThroughLift "$rec" "PFP3 lift"
  bind_field xmCaught xmCaught "$rec" "PFP3 lift"
  bind_field xmCross xmCross "$rec" "PFP3 lift"
  expect_eq "$xmBuilt" 42 "PFP3 cross-module built value" "$rec"
  expect_eq "$xmThroughLift" 7 "PFP3 cross-module lift value" "$rec"
  expect_eq "$xmCaught" 8 "PFP3 cross-module caught value" "$rec"
  expect_eq "$xmCross" 42 "PFP3 cross-module caller value" "$rec"
}

check_close_arm() {
  local rec="$1" ownerTid metricTid preRuns preVal
  assert_common_route_ok "$rec" "PFP3 close"
  bind_field ownerTid ownerTid "$rec" "PFP3 close"
  bind_field metricTid metricTid "$rec" "PFP3 close"
  expect_num_eq "$ownerTid" "$metricTid" "PFP3 close ownerTid vs metricTid" "$rec"
  bind_field preRuns preRuns "$rec" "PFP3 close"
  bind_field preVal preVal "$rec" "PFP3 close"
  expect_eq "$preRuns" 1 "PFP3 close pre-close lift runs" "$rec"
  expect_eq "$preVal" 33 "PFP3 close pre-close lift value" "$rec"
  local key prefix
  for prefix in pc pn; do
    local result kind isConn matchesConn matchesPinned actRuns
    bind_field result "${prefix}Result" "$rec" "PFP3 close"
    bind_field kind "${prefix}Kind" "$rec" "PFP3 close"
    bind_field isConn "${prefix}IsConnClosed" "$rec" "PFP3 close"
    bind_field matchesConn "${prefix}MatchesConn" "$rec" "PFP3 close"
    bind_field matchesPinned "${prefix}MatchesPinned" "$rec" "PFP3 close"
    bind_field actRuns "${prefix}ActRuns" "$rec" "PFP3 close"
    expect_eq "$result" error "PFP3 close $prefix result" "$rec"
    expect_eq "$kind" userError "PFP3 close $prefix kind" "$rec"
    expect_eq "$isConn" 1 "PFP3 close $prefix isConnClosed" "$rec"
    expect_eq "$matchesConn" 1 "PFP3 close $prefix matches connClosedMessage" "$rec"
    expect_eq "$matchesPinned" 0 "PFP3 close $prefix matches pinnedClosedMessage" "$rec"
    expect_eq "$actRuns" 0 "PFP3 close $prefix refused action runs" "$rec"
  done
}

check_stop_arm() {
  local rec="$1" arm="$2" markerKey="$3" preValExpected="$4" ownerTid metricTid preRuns preVal marker pcRuns pnRuns routeKind routeText
  bind_field routeKind routeKind "$rec" "PFP3 $arm"
  bind_field routeText routeText "$rec" "PFP3 $arm"
  expect_eq "$routeKind" userError "PFP3 $arm routeKind" "$rec"
  expect_eq "$routeText" "pc=userError:0:1:0;pn=userError:0:1:0" "PFP3 $arm routeText" "$rec"
  bind_field ownerTid ownerTid "$rec" "PFP3 $arm"
  bind_field metricTid metricTid "$rec" "PFP3 $arm"
  expect_num_eq "$ownerTid" "$metricTid" "PFP3 $arm ownerTid vs metricTid" "$rec"
  bind_field preRuns preRuns "$rec" "PFP3 $arm"
  bind_field preVal preVal "$rec" "PFP3 $arm"
  bind_field marker "$markerKey" "$rec" "PFP3 $arm"
  bind_field pcRuns pcActRuns "$rec" "PFP3 $arm"
  bind_field pnRuns pnActRuns "$rec" "PFP3 $arm"
  expect_eq "$preRuns" 1 "PFP3 $arm pre-stop lift runs" "$rec"
  expect_eq "$preVal" "$preValExpected" "PFP3 $arm pre-stop lift value" "$rec"
  expect_eq "$marker" 1 "PFP3 $arm marker" "$rec"
  expect_eq "$pcRuns" 0 "PFP3 $arm PinnedConn refused action runs" "$rec"
  expect_eq "$pnRuns" 0 "PFP3 $arm Pinned refused action runs" "$rec"
}

check_foreign_arm() {
  local rec="$1" ownerTid metric0Tid worker1Tid foreignSettlement foreignCallerTid foreignBodyTid
  local foreignSendKind foreignSendMatch foreignRecvKind foreignRecvMatch ownerRecvResult ownerRecvHex ownerRecvLen
  local ownerSendResult ownerSendKind ownerSendMsg
  assert_common_route_ok "$rec" "PFP3 foreign"
  bind_field ownerTid ownerTid "$rec" "PFP3 foreign"
  bind_field metric0Tid metric0Tid "$rec" "PFP3 foreign"
  bind_field worker1Tid worker1Tid "$rec" "PFP3 foreign"
  expect_num_eq "$ownerTid" "$metric0Tid" "PFP3 foreign ownerTid vs metric0Tid" "$rec"
  require_decimal "$worker1Tid" "PFP3 foreign worker1Tid" "$rec"
  expect_num_ne "$worker1Tid" "$ownerTid" "PFP3 foreign worker1Tid vs ownerTid" "$rec"
  bind_field foreignSettlement foreignSettlement "$rec" "PFP3 foreign"
  bind_field foreignCallerTid foreignCallerTid "$rec" "PFP3 foreign"
  bind_field foreignBodyTid foreignBodyTid "$rec" "PFP3 foreign"
  expect_eq "$foreignSettlement" completed "PFP3 foreign settlement" "$rec"
  require_decimal "$foreignCallerTid" "PFP3 foreign foreignCallerTid" "$rec"
  expect_eq "$foreignBodyTid" "$worker1Tid" "PFP3 foreign body tid vs worker1Tid" "$rec"
  expect_num_ne "$foreignBodyTid" "$ownerTid" "PFP3 foreign body tid vs ownerTid" "$rec"
  bind_field foreignSendKind foreignSendKind "$rec" "PFP3 foreign"
  bind_field foreignSendMatch foreignSendMatch "$rec" "PFP3 foreign"
  bind_field foreignRecvKind foreignRecvKind "$rec" "PFP3 foreign"
  bind_field foreignRecvMatch foreignRecvMatch "$rec" "PFP3 foreign"
  expect_eq "$foreignSendKind" userError "PFP3 foreign send refusal kind" "$rec"
  expect_eq "$foreignSendMatch" 1 "PFP3 foreign send refusal exact message" "$rec"
  expect_eq "$foreignRecvKind" userError "PFP3 foreign recv refusal kind" "$rec"
  expect_eq "$foreignRecvMatch" 1 "PFP3 foreign recv refusal exact message" "$rec"
  bind_field ownerRecvResult ownerRecvResult "$rec" "PFP3 foreign"
  bind_field ownerRecvHex ownerRecvHex "$rec" "PFP3 foreign"
  bind_field ownerRecvLen ownerRecvLen "$rec" "PFP3 foreign"
  expect_eq "$ownerRecvResult" ok "PFP3 foreign owner recv result" "$rec"
  expect_eq "$ownerRecvHex" 706670332d70656572 "PFP3 foreign owner recv hex" "$rec"
  expect_eq "$ownerRecvLen" 9 "PFP3 foreign owner recv len" "$rec"
  bind_field ownerSendResult ownerSendResult "$rec" "PFP3 foreign"
  bind_field ownerSendKind ownerSendKind "$rec" "PFP3 foreign"
  bind_field ownerSendMsg ownerSendMsg "$rec" "PFP3 foreign"
  expect_eq "$ownerSendResult" ok "PFP3 foreign owner send result" "$rec"
  expect_eq "$ownerSendKind" none "PFP3 foreign owner send kind" "$rec"
  expect_eq "$ownerSendMsg" none "PFP3 foreign owner send msg" "$rec"
}

check_peer_record() {
  local file="$1" line tokens n
  local -a lines
  [ -f "$file" ] || setup_error "foreign peer wrote no record"
  mapfile -t lines <"$file"
  [ "${#lines[@]}" -eq 1 ] || setup_error "foreign peer wrote ${#lines[@]} lines, expected one"
  line="${lines[0]}"
  [ "$line" = "PFP3|peer|bytesHex=6f776e65722d6f6b|bytesLen=8|done=1" ] ||
    then_failed "PFP3 foreign peer received [$line], expected only the owner's affirmative send bytes"
}

check_connless_arm() {
  local rec="$1" callerTid worker1Tid
  bind_field callerTid callerTid "$rec" "PFP3 connless"
  bind_field worker1Tid worker1Tid "$rec" "PFP3 connless"
  require_decimal "$callerTid" "PFP3 connless callerTid" "$rec"
  require_decimal "$worker1Tid" "PFP3 connless worker1Tid" "$rec"
  expect_num_ne "$callerTid" "$worker1Tid" "PFP3 connless callerTid vs worker1Tid" "$rec"
  local prefix tidExpected valExpected throwMsg
  for spec in \
    "startL:$callerTid:41:pfp3-start-lift-boom" \
    "startC:$callerTid:43:pfp3-start-conn-boom" \
    "startOnL:$worker1Tid:42:pfp3-start-on-lift-boom" \
    "startOnC:$worker1Tid:44:pfp3-start-on-conn-boom"; do
    IFS=: read -r prefix tidExpected valExpected throwMsg <<<"$spec"
    local settlement tid valText actRuns throwRuns caught caughtKind caughtMsg cell contTid
    local setKey="${prefix}Settlement"
    if [ "$prefix" = startL ]; then setKey="startSettlement"; fi
    if [ "$prefix" = startC ]; then setKey="—"; fi
    if [ "$prefix" = startOnL ]; then setKey="startOnSettlement"; fi
    if [ "$prefix" = startOnC ]; then setKey="—"; fi
    if [ "$setKey" != "—" ]; then
      bind_field settlement "$setKey" "$rec" "PFP3 connless"
      expect_eq "$settlement" completed "PFP3 connless $setKey" "$rec"
    fi
    bind_field tid "${prefix}Tid" "$rec" "PFP3 connless"
    bind_field valText "${prefix}Val" "$rec" "PFP3 connless"
    bind_field actRuns "${prefix}ActRuns" "$rec" "PFP3 connless"
    bind_field throwRuns "${prefix}ThrowRuns" "$rec" "PFP3 connless"
    bind_field caught "${prefix}Caught" "$rec" "PFP3 connless"
    bind_field caughtKind "${prefix}CaughtKind" "$rec" "PFP3 connless"
    bind_field caughtMsg "${prefix}CaughtMsg" "$rec" "PFP3 connless"
    bind_field cell "${prefix}Cell" "$rec" "PFP3 connless"
    bind_field contTid "${prefix}ContTid" "$rec" "PFP3 connless"
    expect_eq "$tid" "$tidExpected" "PFP3 connless $prefix tid" "$rec"
    expect_eq "$valText" "$valExpected" "PFP3 connless $prefix value" "$rec"
    expect_eq "$actRuns" 1 "PFP3 connless $prefix action runs" "$rec"
    expect_eq "$throwRuns" 1 "PFP3 connless $prefix throw runs" "$rec"
    expect_eq "$caught" caught "PFP3 connless $prefix caught outcome" "$rec"
    expect_eq "$caughtKind" userError "PFP3 connless $prefix caught kind" "$rec"
    expect_eq "$caughtMsg" "$throwMsg" "PFP3 connless $prefix caught message" "$rec"
    expect_eq "$cell" 1 "PFP3 connless $prefix cell" "$rec"
    expect_eq "$contTid" "$tidExpected" "PFP3 connless $prefix continuation tid" "$rec"
  done
  local tokSelf tokFresh xmTokSelf xmTokFresh
  bind_field tokSelf tokSelf "$rec" "PFP3 connless"
  bind_field tokFresh tokFresh "$rec" "PFP3 connless"
  bind_field xmTokSelf xmTokSelf "$rec" "PFP3 connless"
  bind_field xmTokFresh xmTokFresh "$rec" "PFP3 connless"
  expect_eq "$tokSelf" 1 "PFP3 OwnerToken same-executor" "$rec"
  expect_eq "$tokFresh" 0 "PFP3 OwnerToken fresh-executor" "$rec"
  expect_eq "$xmTokSelf" 1 "PFP3 cross-module OwnerToken same-executor" "$rec"
  expect_eq "$xmTokFresh" 0 "PFP3 cross-module OwnerToken fresh-executor" "$rec"
}

run_behavior_arms() {
  local portf rec

  portf="$tmp/lift.port"
  run_conn_driver lift "$portf" arm lift "$portf"
  load_record_file "$tmp/lift.out" lift
  rec="$PFP3_RECORD"
  check_lift_arm "$rec"
  printf 'PFP3 arm lift ok\n'

  portf="$tmp/close.port"
  run_conn_driver close "$portf" arm close "$portf"
  load_record_file "$tmp/close.out" close
  rec="$PFP3_RECORD"
  check_close_arm "$rec"
  printf 'PFP3 arm close ok\n'

  portf="$tmp/stop-closed.port"
  run_conn_driver stop-closed "$portf" arm stop-closed "$portf"
  load_record_file "$tmp/stop-closed.out" stop-closed
  rec="$PFP3_RECORD"
  check_stop_arm "$rec" "stop-closed" closed 7
  printf 'PFP3 arm stop-closed ok\n'

  portf="$tmp/stop-open.port"
  run_conn_driver stop-open "$portf" arm stop-open "$portf"
  load_record_file "$tmp/stop-open.out" stop-open
  rec="$PFP3_RECORD"
  check_stop_arm "$rec" "stop-open" stopped 9
  printf 'PFP3 arm stop-open ok\n'

  portf="$tmp/foreign.port"
  rm -f "$portf" "$tmp/foreign.rec" "$tmp/foreign.done"
  bounded "$tmp/driver" arm foreign "$portf" >"$tmp/foreign.out" 2>"$tmp/foreign.err" &
  driver_pid=$!
  wait_file "$portf" "foreign listener port"
  timeout "$WATCHDOG" python3 "$tmp/foreign_peer.py" "$portf" "$tmp/foreign.rec" "$tmp/foreign.done" \
    >"$tmp/foreign.peer.log" 2>&1 &
  local peer_pid=$!
  wait_pid "$driver_pid" "foreign caller"
  driver_pid=""
  wait_pid "$peer_pid" "foreign peer"
  wait_file "$tmp/foreign.done" "foreign peer done"
  load_record_file "$tmp/foreign.out" foreign
  rec="$PFP3_RECORD"
  check_foreign_arm "$rec"
  check_peer_record "$tmp/foreign.rec"
  printf 'PFP3 arm foreign ok\n'

  run_connless_driver connless arm connless
  load_record_file "$tmp/connless.out" connless
  rec="$PFP3_RECORD"
  check_connless_arm "$rec"
  printf 'PFP3 arm connless ok\n'
}

# --- deterministic callgrind measurements --------------------------------------------------------

run_measure() {
  local tag="$1" mode="$2" n="$3"
  local portf="" cg="$tmp/cg-$tag.out" out="$tmp/measure-$tag.out"
  local log="$tmp/measure-$tag.log" err="$tmp/measure-$tag.err" rc parsed="$tmp/cg-$tag.parsed"
  case "$mode" in
  lift-conn-generic | lift-conn-conn)
    portf="$tmp/measure-$tag.port"
    rm -f "$portf"
    timeout "$MEASURE_WATCHDOG" valgrind --tool=callgrind --quiet --callgrind-out-file="$cg" \
      "$tmp/driver" measure "$mode" "$n" "$portf" >"$out" 2>"$err" &
    driver_pid=$!
    wait_file "$portf" "measurement $tag listener port"
    local port
    port="$(head -n 1 "$portf")"
    [ -n "$port" ] || setup_error "measurement $tag announced an empty port"
    if ! timeout "$WATCHDOG" python3 "$tmp/trigger.py" "$port" >"$tmp/measure-$tag.trigger.log" 2>&1; then
      setup_error "measurement $tag loopback trigger failed" "$(cat "$tmp/measure-$tag.trigger.log" 2>/dev/null || true)"
    fi
    wait "$driver_pid"
    rc=$?
    driver_pid=""
    ;;
  *)
    timeout "$MEASURE_WATCHDOG" valgrind --tool=callgrind --quiet --callgrind-out-file="$cg" \
      "$tmp/driver" measure "$mode" "$n" >"$out" 2>"$err"
    rc=$?
    ;;
  esac
  if [ "$rc" -eq 124 ] || [ "$rc" -eq 137 ]; then
    setup_error "callgrind measurement $tag did not finish within ${MEASURE_WATCHDOG}s" \
      "$(tail -n 20 "$out" 2>/dev/null)" "$(tail -n 20 "$err" 2>/dev/null)"
  fi
  if [ "$rc" -ne 0 ]; then
    setup_error "callgrind measurement $tag exited $rc" \
      "$(tail -n 20 "$out" 2>/dev/null)" "$(tail -n 20 "$err" 2>/dev/null)"
  fi
  [ -s "$cg" ] || setup_error "callgrind produced no dump for $tag: $cg"
  load_measure_record "$out"
  [ "$PFP3_MEASURE_MODE" = "$mode" ] ||
    setup_error "measurement $tag reported mode $PFP3_MEASURE_MODE, expected $mode"
  [ "$PFP3_MEASURE_N" = "$n" ] ||
    setup_error "measurement $tag reported n=$PFP3_MEASURE_N, expected $n"
  [ "$PFP3_MEASURE_LIFTS" = "$n" ] ||
    setup_error "measurement $tag reported lifts=$PFP3_MEASURE_LIFTS, expected $n"
  cg_parse_file "$cg" "$tmp/cg-queries" "$parsed"
  cg_get "$parsed" lean_alloc_closure
  CG_OUT["$tag"]="$CG_VALUE"
  cg_get "$parsed" pfp3_absent_symbol
  [ "$CG_VALUE" = "0" ] ||
    setup_error "callgrind absent-symbol control $tag read $CG_VALUE, expected 0"
  CG_PARSED["$tag"]="$parsed"
}

assert_measurements() {
  local -A c0 c100 slope
  local mode tag0 tag100 s sym sym0 sym100 d sum
  local -a lift_modes=(lift-connless-generic lift-connless-conn lift-conn-generic lift-conn-conn)
  {
    printf 'total\tlean_alloc_closure\n'
    printf 'total\tpfp3_absent_symbol\n'
    printf 'total\t%s\n' "$PFP3_POS_SYMBOL"
    for sym in "${PFP3_COMMON_WRAPPER_SYMBOLS[@]}" "$PFP3_PINNED_LIFTIO_HELPER" \
        "$PFP3_NO_CONNECTION_CLOSED" "$PFP3_PINNEDCONN_LIFTIO_HELPER" \
        "${PFP3_CONN_BACKED_HELPERS[@]}"; do
      printf 'total\t%s\n' "$sym"
    done
  } >"$tmp/cg-queries"
  for mode in "${lift_modes[@]}" control-retbind; do
    local base="${mode//-/_}"
    tag0="${base}_0"
    tag100="${base}_100"
    run_measure "$tag0" "$mode" 0
    c0["$mode"]="${CG_OUT[$tag0]}"
    run_measure "$tag100" "$mode" 100
    c100["$mode"]="${CG_OUT[$tag100]}"
    require_decimal "${c0[$mode]}" "callgrind $mode lean_alloc_closure N=0 count"
    require_decimal "${c100[$mode]}" "callgrind $mode lean_alloc_closure N=100 count"
    slope["$mode"]=$(( c100[$mode] - c0[$mode] ))
  done
  printf 'PFP3-control|mode=control-retbind|n0=%s|n100=%s|slope=%s\n' \
    "${c0[control-retbind]}" "${c100[control-retbind]}" "${slope[control-retbind]}"
  for s in "${c100[control-retbind]}" "${c0[control-retbind]}" "${slope[control-retbind]}"; do
    require_decimal "$s" "callgrind control-retbind relation"
  done
  if [ "${slope[control-retbind]}" -le 0 ]; then
    setup_error "PFP3 positive lean_alloc_closure detector control (control-retbind) read a non-positive slope" \
      "N=0 ${c0[control-retbind]}, N=100 ${c100[control-retbind]}, slope ${slope[control-retbind]}"
  fi
  for mode in "${lift_modes[@]}"; do
    printf 'PFP3-alloc|mode=%s|n0=%s|n100=%s|slope=%s\n' \
      "$mode" "${c0[$mode]}" "${c100[$mode]}" "${slope[$mode]}"
  done
  local -a wrapper_failures=()
  for mode in "${lift_modes[@]}"; do
    local mode_base="${mode//-/_}"
    local parsed0="${CG_PARSED[${mode_base}_0]}"
    local parsed100="${CG_PARSED[${mode_base}_100]}"
    local -a syms=()
    mapfile -t syms < <(mode_wrapper_symbols "$mode")
    [ "${#syms[@]}" -gt 0 ] ||
      setup_error "PFP3 mode $mode has no assigned wrapper/helper symbols"
    sum=0
    for sym in "${syms[@]}"; do
      cg_get "$parsed0" "$sym"
      sym0="$CG_VALUE"
      require_decimal "$sym0" "callgrind $mode $sym N=0 count"
      cg_get "$parsed100" "$sym"
      sym100="$CG_VALUE"
      require_decimal "$sym100" "callgrind $mode $sym N=100 count"
      d=$(( sym100 - sym0 ))
      printf 'PFP3-slope|mode=%s|symbol=%s|n0=%s|n100=%s|slope=%s\n' \
        "$mode" "$sym" "$sym0" "$sym100" "$d"
      sum=$(( sum + d ))
    done
    printf 'PFP3-wrapper|mode=%s|symbols=%s|sumSlope=%s\n' "$mode" "${#syms[@]}" "$sum"
    if [ "$sum" -ne 0 ]; then
      wrapper_failures+=("$mode wrapper slope sum $sum != 0")
    fi
    cg_get "$parsed0" "$PFP3_POS_SYMBOL"
    sym0="$CG_VALUE"
    require_decimal "$sym0" "callgrind $mode positive symbol N=0 count"
    cg_get "$parsed100" "$PFP3_POS_SYMBOL"
    sym100="$CG_VALUE"
    require_decimal "$sym100" "callgrind $mode positive symbol N=100 count"
    d=$(( sym100 - sym0 ))
    printf 'PFP3-symctl|mode=%s|symbol=%s|n0=%s|n100=%s|slope=%s|expected=100\n' \
      "$mode" "$PFP3_POS_SYMBOL" "$sym0" "$sym100" "$d"
    if [ "$d" -ne 100 ]; then
      setup_error "PFP3 positive symbol-detector control $PFP3_POS_SYMBOL in $mode read slope $d, expected 100" \
        "N=0 $sym0, N=100 $sym100"
    fi
  done
  if [ "${#wrapper_failures[@]}" -ne 0 ]; then
    local msg="${wrapper_failures[0]}"
    local i
    for ((i = 1; i < ${#wrapper_failures[@]}; i++)); do
      msg="$msg; ${wrapper_failures[$i]}"
    done
    then_failed "PFP3 normalized wrapper-symbol slope sum is nonzero: $msg"
  fi
}

build_artifacts
run_surface_probes
run_behavior_arms
assert_measurements
printf 'PFP3|ok|arms=6|probes=11|wrapperModes=4|positiveControl=control-retbind|positiveSymbolControl=Pinned_bind|done=1\n'
exit 0
