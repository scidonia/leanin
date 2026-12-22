#!/usr/bin/env bash
#
# Behaviour contract for exact per-worker ownership bindings, owner sessions and chosen-worker stream jobs.
# See tests/stream-job-ownership-contract.md.
#
# Setup builds the controls executable once (the guard below checks that the build tree exists):
#
#   nix develop -c lake build controls
#
# Then run one scenario from the repository root:
#
#   nix develop -c bash tests/stream-job-ownership-contract.sh SJ1
#   ...
#   nix develop -c bash tests/stream-job-ownership-contract.sh SJ6
#
# SJ1-SJ5 compile the checked-in public-API Lean caller over the tree this fixture sits in, link it with
# the filtered controls response, and run it under a bounded watchdog. SJ6 is a pure text, pin and
# selector check over the owned documents and contract files; it runs no Lean build or scenario.
#
# Exit: 0 when the selected scenario's record/controls or static check hold; 1 when the scenario's own
# Then fails; 2 on a setup error (build, compile, link, run, watchdog, missing/repeated/malformed record,
# unknown selector, or a failed detector self-control).

set -uo pipefail
export LC_ALL=C

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)" || {
  printf 'stream-job-ownership-contract: SETUP ERROR: cannot locate the repository root\n' >&2
  exit 2
}
cd "$repo_root" || {
  printf 'stream-job-ownership-contract: SETUP ERROR: cannot enter the repository root\n' >&2
  exit 2
}

readonly scenario="${1:-}"
readonly watchdog="${LEANIN_SJO_WATCHDOG:-300}"
readonly build_watchdog="${LEANIN_SJO_BUILD_WATCHDOG:-1800}"
readonly announce_bound="${LEANIN_SJO_ANNOUNCE_BOUND:-30}"

case "$scenario" in
  SJ1 | SJ2 | SJ3 | SJ4 | SJ5 | SJ6) ;;
  *)
    printf 'stream-job-ownership-contract: SETUP ERROR: usage: %s SJ1|SJ2|SJ3|SJ4|SJ5|SJ6\n' "$0" >&2
    exit 2
    ;;
esac

setup_error() {
  printf 'stream-job-ownership-contract: SETUP ERROR: %s\n' "$1" >&2
  shift
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 2
}

assertion_failed() {
  printf 'stream-job-ownership-contract: %s Then failed: %s\n' "$scenario" "$1" >&2
  shift
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 1
}

bounded_build() {
  timeout "$build_watchdog" "$@"
}

tmp="$(mktemp -d)" || setup_error "cannot create a temporary directory"
driver_pid=""
cleanup() {
  if [ -n "$driver_pid" ]; then
    kill -TERM "$driver_pid" 2>/dev/null || true
    wait "$driver_pid" 2>/dev/null || true
  fi
  rm -rf "$tmp"
}
trap cleanup EXIT

# --- record grammar and parsers ---------------------------------------------------------------------

tokens() { printf '%s\n' "$1" | tr '|' '\n'; }

field() {
  local rec="$1" key="$2" tok n=0 val=""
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

record_is() {
  local body="$1"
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
  done < <(tokens "$body")
  [ "$n" -eq "${#want[@]}" ]
}

record_value_is() {
  local body="$1" key="$2" want="$3" got
  got="$(field "$body" "$key")" || return 1
  [ "$got" = "$want" ]
}

is_nat() {
  case "$1" in
    '' | *[!0-9]*) return 1 ;;
    *) return 0 ;;
  esac
}

one_row() {
  local pattern="$1" what="$2" count line
  count="$(grep -Ec "$pattern" "$out" 2>/dev/null || true)"
  [ "$count" -eq 1 ] ||
    setup_error "$what: expected exactly one record (found $count)" "output: $(tail -n 30 "$out")"
  line="$(grep -E "$pattern" "$out" | head -1)"
  printf '%s' "$line"
}

require_shape() {
  local rec="$1" head="$2"
  shift 2
  [ "${rec%%|*}" = "$head" ] ||
    setup_error "$scenario record has the wrong prefix" "record: $rec"
  record_is "${rec#*|}" "$@" ||
    setup_error "$scenario record fields are absent, repeated, extra, reordered or empty" \
      "expected: $*" "record: $rec"
}

self_test_record() {
  local rec="$1"
  shift
  local -a keys=("$@")
  local body="${rec#*|}" tok
  record_is "$body" "${keys[@]}" ||
    setup_error "parser self-test: canonical record was rejected" "record: $rec"
  local -a toks=()
  mapfile -t toks < <(tokens "$body")
  local n="${#toks[@]}"
  # Missing, duplicate, extra and empty-value near misses.
  local bad="${toks[0]}"
  local i
  for ((i = 1; i < n - 1; i++)); do bad="${bad}|${toks[$i]}"; done
  if record_is "$bad" "${keys[@]}"; then
    setup_error "parser self-test: accepted a missing field"
  fi
  bad="$body|${toks[0]}"
  if record_is "$bad" "${keys[@]}"; then
    setup_error "parser self-test: accepted a duplicate field"
  fi
  bad="$body|extra=1"
  if record_is "$bad" "${keys[@]}"; then
    setup_error "parser self-test: accepted an extra field"
  fi
  local first="${toks[0]%%=*}"
  bad="${first}="
  for ((i = 1; i < n; i++)); do bad="${bad}|${toks[$i]}"; done
  if record_is "$bad" "${keys[@]}"; then
    setup_error "parser self-test: accepted an empty field value"
  fi
  # Value comparator near miss: a changed field value must not compare equal to the canonical one.
  record_value_is "$body" "${keys[0]}" "$(field "$body" "${keys[0]}")" ||
    setup_error "parser self-test: value comparator rejected the canonical field"
  if record_value_is "$body" "${keys[0]}" "sentinel-changed-value"; then
    setup_error "parser self-test: value comparator accepted a changed field value"
  fi
}

require_nat() {
  local rec="$1" what="$2"
  shift 2
  local key val
  for key in "$@"; do
    val="$(field "$rec" "$key")" ||
      setup_error "$what: field '$key' is absent or repeated" "record: $rec"
    if [ "$val" = "none" ]; then
      assertion_failed "$what: field '$key' recorded the sentinel none, not a decimal observation" \
        "record: $rec"
    fi
    is_nat "$val" ||
      setup_error "$what: field '$key' is not a decimal observation (got '$val')" "record: $rec"
  done
}

require_eq() {
  local rec="$1" key="$2" want="$3" what="$4" got
  got="$(field "$rec" "$key")" ||
    setup_error "$scenario: field '$key' is absent or repeated" "record: $rec"
  [ "$got" = "$want" ] ||
    assertion_failed "$what: $key was '$got', expected '$want'" "record: $rec"
}

require_same() {
  local rec="$1" k1="$2" k2="$3" what="$4" a b
  a="$(field "$rec" "$k1")" || setup_error "field '$k1' absent" "record: $rec"
  b="$(field "$rec" "$k2")" || setup_error "field '$k2' absent" "record: $rec"
  [ "$a" = "$b" ] ||
    assertion_failed "$what: $k1 '$a' differs from $k2 '$b'" "record: $rec"
}

require_diff() {
  local rec="$1" k1="$2" k2="$3" what="$4" a b
  a="$(field "$rec" "$k1")" || setup_error "field '$k1' absent" "record: $rec"
  b="$(field "$rec" "$k2")" || setup_error "field '$k2' absent" "record: $rec"
  [ "$a" != "$b" ] ||
    assertion_failed "$what: $k1 and $k2 are both '$a'" "record: $rec"
}

require_error_none() {
  local rec="$1" val
  val="$(field "$rec" error)" || setup_error "error field is absent or repeated" "record: $rec"
  case "$val" in
    none) ;;
    assertion:*)
      assertion_failed "the recorded tid assertion failed" "error=$val" "record: $rec"
      ;;
    *)
      setup_error "the scenario caller recorded a setup/detector error" "error=$val"
      ;;
  esac
}

# --- build and run the public-API caller (SJ1-SJ5) ---------------------------------------------------

[[ -f lakefile.lean ]] || setup_error "lakefile.lean is absent"
[[ -f lake-manifest.json ]] || setup_error "lake-manifest.json is absent"
[[ -f tests/stream-job-ownership-contract.lean ]] ||
  setup_error "tests/stream-job-ownership-contract.lean is absent"
[[ -d .lake ]] ||
  setup_error ".lake is absent; run 'nix develop -c lake build controls' in this checkout first"

driver=""
build_driver() {
  local rsp="$repo_root/.lake/build/bin/controls.rsp"
  local link="$tmp/link.rsp" obj name atomic_obj netuv_lib loader
  bounded_build lake build controls >"$tmp/build.log" 2>&1 ||
    setup_error "the controls executable did not build" "$(tail -n 30 "$tmp/build.log")"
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
    setup_error "the fixture's interpreter library did not build" "$(tail -n 20 "$tmp/dynlib.log")"
  bounded_build lake env lean --load-dynlib="$loader" --stdin -c \
    "$tmp/StreamJobOwnershipContract.c" \
    <tests/stream-job-ownership-contract.lean >"$tmp/lean.log" 2>&1 ||
    setup_error "the scenario caller did not compile" "$(tail -n 80 "$tmp/lean.log")"
  [ -s "$tmp/StreamJobOwnershipContract.c" ] ||
    setup_error "the scenario caller produced no C output"
  bounded_build lake env leanc -o "$tmp/streamJobOwnership" \
    "$tmp/StreamJobOwnershipContract.c" "@$link" >"$tmp/link.log" 2>&1 ||
    setup_error "the scenario caller did not link" "$(tail -n 40 "$tmp/link.log")"
  [ -x "$tmp/streamJobOwnership" ] ||
    setup_error "the scenario caller was not produced"
  driver="$tmp/streamJobOwnership"
}

run_plain_scenario() {
  local announce=""
  if [ "$scenario" = "SJ5" ]; then
    announce="$tmp/sjo5.announce"
  fi
  out="$tmp/$scenario.log"
  err="$tmp/$scenario.err"
  : >"$out"
  : >"$err"
  if [ -n "$announce" ]; then
    rm -f "$announce"
    timeout -k 5 "$watchdog" "$driver" "$scenario" "$announce" >"$out" 2>"$err" &
    driver_pid=$!
    local deadline=$((SECONDS + announce_bound)) line port=""
    while [ "$SECONDS" -lt "$deadline" ]; do
      if [ -s "$announce" ]; then
        line="$(head -n 1 "$announce" 2>/dev/null)"
        case "$line" in
          127.0.0.1:*)
            port="${line#127.0.0.1:}"
            case "$port" in
              '' | *[!0-9]*) port="" ;;
              *) break ;;
            esac
            ;;
        esac
      fi
      if ! kill -0 "$driver_pid" 2>/dev/null; then break; fi
      sleep 0.02
    done
    [ -n "$port" ] ||
      setup_error "the SJ5 caller did not announce a loopback address within ${announce_bound}s" \
        "announce file: [$(head -n 1 "$announce" 2>/dev/null)]" \
        "stderr: $(tail -n 10 "$err" | tr '\n' ' ')"
    cat >"$tmp/sjo5-client.py" <<'PY'
import socket, sys, time
port = int(sys.argv[1])
s = None
deadline = time.time() + 20.0
while True:
    try:
        s = socket.create_connection(("127.0.0.1", port), timeout=2.0)
        break
    except OSError as err:
        if time.time() > deadline:
            sys.stderr.write("client: connect failed: %s\n" % (err,))
            sys.exit(1)
        time.sleep(0.02)
s.settimeout(20.0)
s.sendall(b"sjo5-request\n")
data = b""
while True:
    chunk = s.recv(4096)
    if not chunk:
        break
    data += chunk
s.close()
sys.stdout.buffer.write(data)
sys.stdout.buffer.flush()
PY
    local client_rc=0
    timeout "$watchdog" python3 -u "$tmp/sjo5-client.py" "$port" \
      >"$tmp/sjo5-client.out" 2>"$tmp/sjo5-client.err" || client_rc=$?
    if [ "$client_rc" -eq 124 ]; then
      setup_error "the SJ5 loopback client did not finish within ${watchdog}s"
    fi
    if [ "$client_rc" -ne 0 ]; then
      setup_error "the SJ5 loopback client exited $client_rc" \
        "stderr: $(tail -n 10 "$tmp/sjo5-client.err" | tr '\n' ' ')"
    fi
    local rc=0
    wait "$driver_pid" || rc=$?
    driver_pid=""
    if [ "$rc" -eq 124 ] || [ "$rc" -eq 137 ]; then
      setup_error "the scenario caller did not finish within ${watchdog}s" "$(tail -n 20 "$out")"
    fi
    [ "$rc" -eq 0 ] ||
      setup_error "the scenario caller exited $rc" "$(tail -n 30 "$err")"
  else
    timeout "$watchdog" "$driver" "$scenario" >"$out" 2>"$err"
    local rc=$?
    if [ "$rc" -eq 124 ]; then
      setup_error "the scenario caller did not finish within ${watchdog}s" "$(tail -n 20 "$out")"
    fi
    [ "$rc" -eq 0 ] ||
      setup_error "the scenario caller exited $rc" "$(tail -n 30 "$err")"
  fi
}

if [ "$scenario" != "SJ6" ]; then
  build_driver
  run_plain_scenario
fi

# --- SJ1 ----------------------------------------------------------------------------------------------

if [ "$scenario" = "SJ1" ]; then
  line="$(one_row '^sjo1\|' "SJ1 record")"
  require_shape "$line" sjo1 forW1 worker1 forW3 forW99 run runWorker runTokenSame runTid \
    runContWorker runTokenSameCont runContTid runBodyRuns runWorker0Runs spawnOnControl \
    spawnOnControlWorker spawnOnControlTokenSame spawnOnControlTid currentAt1 currentAt2 \
    currentAt2TokenSame currentAt2Tid currentWrongExec currentUnbound requireCurrentAt1 \
    requireCurrentAt2 ownsCurrentAt1 ownsCurrentAt2 postStopForW postStopRun postStopRunBodyRuns \
    postStopCurrent error
  self_test_record "$line" forW1 worker1 forW3 forW99 run runWorker runTokenSame runTid \
    runContWorker runTokenSameCont runContTid runBodyRuns runWorker0Runs spawnOnControl \
    spawnOnControlWorker spawnOnControlTokenSame spawnOnControlTid currentAt1 currentAt2 \
    currentAt2TokenSame currentAt2Tid currentWrongExec currentUnbound requireCurrentAt1 \
    requireCurrentAt2 ownsCurrentAt1 ownsCurrentAt2 postStopForW postStopRun postStopRunBodyRuns \
    postStopCurrent error
  require_error_none "$line"
  require_eq "$line" forW1 ok "SJ1 forWorker e 1 was not accepted"
  require_eq "$line" worker1 1 "SJ1 binding worker is not 1"
  require_eq "$line" forW3 err:invalidWorker "SJ1 forWorker e 3 did not return invalidWorker"
  require_eq "$line" forW99 err:invalidWorker "SJ1 forWorker e 99 did not return invalidWorker"
  require_eq "$line" run ok:sjo1-body "SJ1 b1.run did not return the body value"
  require_eq "$line" runWorker 1 "SJ1 bound body did not run on worker 1"
  require_eq "$line" runTokenSame yes "SJ1 bound body lane token is not e's"
  require_eq "$line" runContWorker 1 "SJ1 bound body continuation did not stay on worker 1"
  require_eq "$line" runTokenSameCont yes "SJ1 continuation lane token is not e's"
  require_eq "$line" runBodyRuns 1 "SJ1 bound body did not run exactly once"
  require_eq "$line" runWorker0Runs 0 "SJ1 bound body ran on worker 0"
  require_eq "$line" spawnOnControl ok "SJ1 control Spawn.spawnOn was refused"
  require_eq "$line" spawnOnControlWorker 1 "SJ1 control body lane worker is not 1"
  require_eq "$line" spawnOnControlTokenSame yes "SJ1 control body lane token is not e's"
  require_eq "$line" currentAt1 ok:1 "SJ1 current on worker 1 did not bind worker 1"
  require_eq "$line" currentAt2 ok:2 "SJ1 current on worker 2 did not bind worker 2"
  require_eq "$line" currentAt2TokenSame yes "SJ1 current worker 2 lane token is not e's"
  require_eq "$line" currentWrongExec err:foreignWorker "SJ1 current on another executor did not refuse foreignWorker"
  require_eq "$line" currentUnbound err:foreignWorker "SJ1 current on an unbound context did not refuse foreignWorker"
  require_eq "$line" requireCurrentAt1 ok "SJ1 requireCurrent on worker 1 failed"
  require_eq "$line" requireCurrentAt2 err:foreignWorker "SJ1 requireCurrent on worker 2 did not refuse foreignWorker"
  require_eq "$line" ownsCurrentAt1 yes "SJ1 ownsCurrent on worker 1 is not yes"
  require_eq "$line" ownsCurrentAt2 no "SJ1 ownsCurrent on worker 2 is not no"
  require_eq "$line" postStopForW err:stoppedLane "SJ1 forWorker after stop did not return stoppedLane"
  require_eq "$line" postStopRun err:stoppedLane "SJ1 bound run after stop did not return stoppedLane"
  require_eq "$line" postStopRunBodyRuns 0 "SJ1 refused post-stop run executed a body"
  require_eq "$line" postStopCurrent err:stoppedLane "SJ1 in-flight current during stop did not return stoppedLane"
  require_nat "$line" "SJ1 observations" runTid runContTid spawnOnControlTid currentAt2Tid
  require_same "$line" runTid spawnOnControlTid "SJ1 bound body tid differs from worker 1's spawnOn control"
  require_same "$line" runContTid runTid "SJ1 continuation tid differs from the bound body tid"
  require_diff "$line" currentAt2Tid runTid "SJ1 worker 2 observation tid equals worker 1's tid"
  printf '%s\n' "$line"
  printf '%s: fields and controls hold\n' "$scenario" >&2
  exit 0
fi

# --- SJ2 ----------------------------------------------------------------------------------------------

if [ "$scenario" = "SJ2" ]; then
  line="$(one_row '^sjo2\|' "SJ2 record")"
  require_shape "$line" sjo2 new worker wrongLane wrongRuns stateAfterWrong stepFrom2 \
    step1Worker step1TokenSame step1Tid step1Runs stateAfterStep1 acceptedStart closeClosed \
    postClose postCloseRuns acceptedAfterRelease acceptedRuns acceptedWorker acceptedTokenSame \
    acceptedTid stateAfterClose stopAcceptedStart stopOutcome stopDeliveries stopPostRelease \
    stopDeliveriesAfterRelease stopRunsAfterRelease stopStateAfter stopNew stopNewRuns \
    stopIsClosed controlSpawnOn controlSpawnOnWorker controlSpawnOnTokenSame error
  self_test_record "$line" new worker wrongLane wrongRuns stateAfterWrong stepFrom2 \
    step1Worker step1TokenSame step1Tid step1Runs stateAfterStep1 acceptedStart closeClosed \
    postClose postCloseRuns acceptedAfterRelease acceptedRuns acceptedWorker acceptedTokenSame \
    acceptedTid stateAfterClose stopAcceptedStart stopOutcome stopDeliveries stopPostRelease \
    stopDeliveriesAfterRelease stopRunsAfterRelease stopStateAfter stopNew stopNewRuns \
    stopIsClosed controlSpawnOn controlSpawnOnWorker controlSpawnOnTokenSame error
  require_error_none "$line"
  require_eq "$line" new ok "SJ2 OwnerSession.new was refused"
  require_eq "$line" worker 1 "SJ2 session worker is not 1"
  require_eq "$line" wrongLane err:foreignWorker "SJ2 wrong-lane stepOnOwner did not refuse foreignWorker"
  require_eq "$line" wrongRuns 0 "SJ2 wrong-lane closure ran"
  require_eq "$line" stateAfterWrong 0 "SJ2 wrong-lane step mutated state"
  require_eq "$line" stepFrom2 ok:1 "SJ2 foreign-lane step did not return ok:1"
  require_eq "$line" step1Worker 1 "SJ2 foreign-lane step closure did not run on worker 1"
  require_eq "$line" step1TokenSame yes "SJ2 step closure lane token is not e's"
  require_eq "$line" step1Runs 1 "SJ2 step closure did not run once"
  require_eq "$line" stateAfterStep1 1 "SJ2 state after first step is not 1"
  require_eq "$line" acceptedStart yes "SJ2 close-phase gated step did not start"
  require_eq "$line" closeClosed yes "SJ2 isClosed? after close is not yes"
  require_eq "$line" postClose err:stoppedLane "SJ2 post-close step did not return stoppedLane"
  require_eq "$line" postCloseRuns 0 "SJ2 post-close closure ran"
  require_eq "$line" acceptedAfterRelease ok:2 "SJ2 accepted gated step did not complete with ok:2"
  require_eq "$line" acceptedRuns 1 "SJ2 accepted step closure did not run once"
  require_eq "$line" acceptedWorker 1 "SJ2 accepted step did not run on worker 1"
  require_eq "$line" acceptedTokenSame yes "SJ2 accepted step lane token is not e's"
  require_eq "$line" stateAfterClose 2 "SJ2 state after close phase is not 2"
  require_eq "$line" stopAcceptedStart yes "SJ2 stop-phase gated step did not start"
  require_eq "$line" stopOutcome err:stoppedLane "SJ2 stop settlement is not stoppedLane"
  require_eq "$line" stopDeliveries 1 "SJ2 stop result was not delivered once"
  require_eq "$line" stopPostRelease err:stoppedLane "SJ2 post-release outcome changed"
  require_eq "$line" stopDeliveriesAfterRelease 1 "SJ2 stop result delivered a duplicate after release"
  require_eq "$line" stopRunsAfterRelease 1 "SJ2 stopped closure did not run once after release"
  require_eq "$line" stopStateAfter 0 "SJ2 stop phase observed a mutated state"
  require_eq "$line" stopNew err:stoppedLane "SJ2 step after stop did not return stoppedLane"
  require_eq "$line" stopNewRuns 0 "SJ2 post-stop closure ran"
  require_eq "$line" stopIsClosed yes "SJ2 isClosed? after stop is not yes"
  require_eq "$line" controlSpawnOn ok "SJ2 control Spawn.spawnOn was refused"
  require_eq "$line" controlSpawnOnWorker 1 "SJ2 control body lane worker is not 1"
  require_eq "$line" controlSpawnOnTokenSame yes "SJ2 control body lane token is not e's"
  require_nat "$line" "SJ2 tids" step1Tid acceptedTid
  require_same "$line" step1Tid acceptedTid "SJ2 session closures ran on different worker 1 tids"
  printf '%s\n' "$line"
  printf '%s: fields and controls hold\n' "$scenario" >&2
  exit 0
fi

# --- SJ3 ----------------------------------------------------------------------------------------------

if [ "$scenario" = "SJ3" ]; then
  line="$(one_row '^sjo3\|' "SJ3 record")"
  require_shape "$line" sjo3 forW1 start ownerWorker blockerStarted blockerHeld \
    submitStepWorker acceptedSubmit fullTry blockerReleased gateStarted gateTicket gateWorker \
    gateTokenSame gateTid secondSubmit secondTicket secondWorker secondTokenSame secondTid \
    jobRuns worker0JobRuns worker1JobRuns worker2JobRuns awaitDoneAfterClose controlSpawnOn \
    controlWorker controlTokenSame error
  self_test_record "$line" forW1 start ownerWorker blockerStarted blockerHeld \
    submitStepWorker acceptedSubmit fullTry blockerReleased gateStarted gateTicket gateWorker \
    gateTokenSame gateTid secondSubmit secondTicket secondWorker secondTokenSame secondTid \
    jobRuns worker0JobRuns worker1JobRuns worker2JobRuns awaitDoneAfterClose controlSpawnOn \
    controlWorker controlTokenSame error
  require_error_none "$line"
  require_eq "$line" forW1 ok "SJ3 forWorker e 1 was refused"
  require_eq "$line" start ok "SJ3 StreamJobOwner.start was refused"
  require_eq "$line" ownerWorker 1 "SJ3 owner worker is not 1"
  require_eq "$line" blockerStarted yes "SJ3 worker-1 lane blocker did not start"
  require_eq "$line" blockerHeld yes "SJ3 full probe was not observed while the lane blocker held"
  require_eq "$line" submitStepWorker 2 "SJ3 submit step did not run on worker 2"
  require_eq "$line" acceptedSubmit submitted "SJ3 first trySubmit was not submitted"
  require_eq "$line" fullTry full "SJ3 capacity-1 trySubmit while the queued job was untaken was not full"
  require_eq "$line" blockerReleased yes "SJ3 lane blocker was not released after the full probe"
  require_eq "$line" gateStarted yes "SJ3 gated handler did not start after lane release"
  require_eq "$line" gateTicket ok:sjo3-gate "SJ3 gate ticket result is wrong"
  require_eq "$line" gateWorker 1 "SJ3 gate job did not run on worker 1"
  require_eq "$line" gateTokenSame yes "SJ3 gate job lane token is not e's"
  require_eq "$line" secondSubmit submitted "SJ3 second submit was not submitted"
  require_eq "$line" secondTicket ok:sjo3-next "SJ3 second ticket result is wrong"
  require_eq "$line" secondWorker 1 "SJ3 second job did not run on worker 1"
  require_eq "$line" secondTokenSame yes "SJ3 second job lane token is not e's"
  require_eq "$line" jobRuns 2 "SJ3 handler did not run exactly twice"
  require_eq "$line" worker0JobRuns 0 "SJ3 a job ran on worker 0"
  require_eq "$line" worker1JobRuns 2 "SJ3 jobs did not both run on worker 1"
  require_eq "$line" worker2JobRuns 0 "SJ3 a job ran on worker 2"
  require_eq "$line" awaitDoneAfterClose ok "SJ3 awaitDone after close did not return ok"
  require_eq "$line" controlSpawnOn ok "SJ3 control Spawn.spawnOn was refused"
  require_eq "$line" controlWorker 0 "SJ3 control body lane worker is not 0"
  require_eq "$line" controlTokenSame yes "SJ3 control body lane token is not e's"
  require_nat "$line" "SJ3 tids" gateTid secondTid
  require_same "$line" gateTid secondTid "SJ3 jobs ran on different worker-1 tids"
  printf '%s\n' "$line"
  printf '%s: fields and controls hold\n' "$scenario" >&2
  exit 0
fi

# --- SJ4 ----------------------------------------------------------------------------------------------

if [ "$scenario" = "SJ4" ]; then
  stopped_msg="WorkerBinding: the bound executor's home lane has stopped admitting work, so the operation was refused; create the binding with WorkerBinding.forWorker while the executor is live, or use the bound worker's live owner lane before stop"
  mailbox_msg='StreamMailbox: the mailbox closed before the job completed'
  cancel_pair="err:userError:${mailbox_msg},err:userError:${mailbox_msg}"
  stop_pair="err:userError:${stopped_msg},err:userError:${stopped_msg}"
  line="$(one_row '^sjo4\|' "SJ4 record")"
  require_shape "$line" sjo4 closeSubmit closeTryAfter closeSubmitAfter closeTickets closeDone \
    closeJobRuns closeDeliveries closeOnce cancelSubmit cancelStarted cancelTickets cancelAgain \
    cancelPostReleaseTickets cancelDeliveriesAfterRelease cancelDone cancelTryAfter \
    cancelSubmitAfter stopSubmit stopStarted stopTickets stopPostReleaseTickets \
    stopDeliveriesAfterRelease stopDone stopTryAfter stopSubmitAfter controlPreStop \
    controlPreStopDone error
  self_test_record "$line" closeSubmit closeTryAfter closeSubmitAfter closeTickets closeDone \
    closeJobRuns closeDeliveries closeOnce cancelSubmit cancelStarted cancelTickets cancelAgain \
    cancelPostReleaseTickets cancelDeliveriesAfterRelease cancelDone cancelTryAfter \
    cancelSubmitAfter stopSubmit stopStarted stopTickets stopPostReleaseTickets \
    stopDeliveriesAfterRelease stopDone stopTryAfter stopSubmitAfter controlPreStop \
    controlPreStopDone error
  require_error_none "$line"
  require_eq "$line" closeSubmit submitted,submitted "SJ4 close submits were not both submitted"
  require_eq "$line" closeTryAfter closed "SJ4 trySubmit after close was not closed"
  require_eq "$line" closeSubmitAfter closed "SJ4 submit after close was not closed"
  require_eq "$line" closeTickets ok:sjo4-close-1,ok:sjo4-close-2 "SJ4 close tickets are wrong"
  require_eq "$line" closeDone ok "SJ4 close awaitDone failed"
  require_eq "$line" closeJobRuns 2 "SJ4 close handler did not run twice"
  require_eq "$line" closeDeliveries 1,1 "SJ4 close ticket deliveries are not 1,1"
  require_eq "$line" closeOnce yes "SJ4 second close failed"
  require_eq "$line" cancelSubmit submitted,submitted "SJ4 cancel submits were not both submitted"
  require_eq "$line" cancelStarted yes "SJ4 cancel gated handler did not start"
  require_eq "$line" cancelTickets "$cancel_pair" "SJ4 cancel tickets while held are wrong"
  require_eq "$line" cancelAgain ok "SJ4 second cancel failed"
  require_eq "$line" cancelPostReleaseTickets "$cancel_pair" "SJ4 cancel tickets changed after release"
  require_eq "$line" cancelDeliveriesAfterRelease 1,1 "SJ4 cancel deliveries are not 1,1"
  require_eq "$line" cancelDone ok "SJ4 cancel awaitDone failed"
  require_eq "$line" cancelTryAfter closed "SJ4 trySubmit after cancel was not closed"
  require_eq "$line" cancelSubmitAfter closed "SJ4 submit after cancel was not closed"
  require_eq "$line" stopSubmit submitted,submitted "SJ4 stop submits were not both submitted"
  require_eq "$line" stopStarted yes "SJ4 stop gated handler did not start"
  require_eq "$line" stopTickets "$stop_pair" "SJ4 stop tickets while held are wrong"
  require_eq "$line" stopPostReleaseTickets "$stop_pair" "SJ4 stop tickets changed after release"
  require_eq "$line" stopDeliveriesAfterRelease 1,1 "SJ4 stop deliveries are not 1,1"
  require_eq "$line" stopDone ok "SJ4 stop awaitDone failed"
  require_eq "$line" stopTryAfter closed "SJ4 trySubmit after stop was not closed"
  require_eq "$line" stopSubmitAfter closed "SJ4 submit after stop was not closed"
  require_eq "$line" controlPreStop ok:sjo4-pre "SJ4 pre-stop control job result is wrong"
  require_eq "$line" controlPreStopDone ok "SJ4 pre-stop control job did not finish before stop"
  printf '%s\n' "$line"
  printf '%s: fields and controls hold\n' "$scenario" >&2
  exit 0
fi

# --- SJ5 ----------------------------------------------------------------------------------------------

if [ "$scenario" = "SJ5" ]; then
  line="$(one_row '^sjo5\|' "SJ5 record")"
  require_shape "$line" sjo5 handlerLane binding bindingWorker bindingTokenSame bindingOwns \
    session sessionWorker sessionStep sessionStepWorker sessionStepTokenSame jobWorker job \
    jobExecWorker jobExecTokenSame jobExecTid jobExecWorker0Runs jobExecWorker1Runs \
    handlerTotalRuns handlerWorker0Runs handlerWorker1Runs groupOutcome reply controlSpawnOn \
    controlWorker controlTokenSame error
  self_test_record "$line" handlerLane binding bindingWorker bindingTokenSame bindingOwns \
    session sessionWorker sessionStep sessionStepWorker sessionStepTokenSame jobWorker job \
    jobExecWorker jobExecTokenSame jobExecTid jobExecWorker0Runs jobExecWorker1Runs \
    handlerTotalRuns handlerWorker0Runs handlerWorker1Runs groupOutcome reply controlSpawnOn \
    controlWorker controlTokenSame error
  require_error_none "$line"
  require_nat "$line" "SJ5 lane and counters" handlerLane bindingWorker sessionWorker \
    sessionStepWorker jobWorker jobExecWorker jobExecTid jobExecWorker0Runs jobExecWorker1Runs \
    handlerTotalRuns handlerWorker0Runs handlerWorker1Runs controlWorker
  case "$(field "$line" handlerLane)" in
    0 | 1) ;;
    *) assertion_failed "SJ5 handlerLane is not 0 or 1" "record: $line" ;;
  esac
  require_eq "$line" binding ok "SJ5 WorkerBinding.current was refused"
  require_eq "$line" bindingTokenSame yes "SJ5 binding lane token is not e's"
  require_eq "$line" bindingOwns yes "SJ5 binding ownsCurrent is not yes"
  require_same "$line" bindingWorker handlerLane "SJ5 binding worker differs from handler lane"
  require_eq "$line" session ok "SJ5 OwnerSession.new was refused"
  require_eq "$line" sessionStep ok:sjo5-session "SJ5 session step result is wrong"
  require_eq "$line" sessionStepTokenSame yes "SJ5 session step lane token is not e's"
  require_same "$line" sessionWorker handlerLane "SJ5 session worker differs from handler lane"
  require_same "$line" sessionStepWorker handlerLane "SJ5 session step worker differs from handler lane"
  require_eq "$line" jobWorker 1 "SJ5 job owner worker is not 1"
  require_eq "$line" job ok:sjo5-job "SJ5 job ticket result is wrong"
  require_eq "$line" jobExecWorker 1 "SJ5 job did not execute on worker 1"
  require_eq "$line" jobExecTokenSame yes "SJ5 job lane token is not e's"
  require_eq "$line" jobExecWorker0Runs 0 "SJ5 job ran on worker 0"
  require_eq "$line" jobExecWorker1Runs 1 "SJ5 job did not run once on worker 1"
  require_eq "$line" handlerTotalRuns 1 "SJ5 handler did not run exactly once"
  hw0="$(field "$line" handlerWorker0Runs)"
  hw1="$(field "$line" handlerWorker1Runs)"
  [ $((hw0 + hw1)) -eq 1 ] ||
    assertion_failed "SJ5 handler worker run counts do not sum to 1" "record: $line"
  if [ "$(field "$line" handlerLane)" = "0" ]; then
    require_eq "$line" handlerWorker0Runs 1 "SJ5 handler lane 0 run count is not 1"
    require_eq "$line" handlerWorker1Runs 0 "SJ5 handler lane 1 run count is not 0"
  else
    require_eq "$line" handlerWorker0Runs 0 "SJ5 handler lane 0 run count is not 0"
    require_eq "$line" handlerWorker1Runs 1 "SJ5 handler lane 1 run count is not 1"
  fi
  require_eq "$line" groupOutcome ok "SJ5 group serve outcome is not ok"
  require_eq "$line" reply "ok:sjo5-reply:$(field "$line" handlerLane)" "SJ5 reply is not derived from handler lane"
  require_eq "$line" controlSpawnOn ok "SJ5 control Spawn.spawnOn was refused"
  require_eq "$line" controlWorker 0 "SJ5 control body lane worker is not 0"
  require_eq "$line" controlTokenSame yes "SJ5 control body lane token is not its executor's"
  printf 'sjo5-reply:%s\n' "$(field "$line" handlerLane)" >"$tmp/sjo5.expected"
  cmp -s "$tmp/sjo5.expected" "$tmp/sjo5-client.out" ||
    assertion_failed "SJ5 loopback client bytes do not match the derived reply followed by EOF" \
      "expected: [$(od -An -tx1 "$tmp/sjo5.expected" | tr '\n' ' ')]" \
      "actual: [$(od -An -tx1 "$tmp/sjo5-client.out" | tr '\n' ' ')]" "record: $line"
  printf '%s\n' "$line"
  printf '%s: fields and controls hold\n' "$scenario" >&2
  exit 0
fi

# --- SJ6: static documentation, awaitability/refusal and pin consistency check -----------------------

if [ "$scenario" = "SJ6" ]; then
  for file in docs/interface.md docs/async-guide.md docs/design/04-pinning.md \
    docs/design/06-io-and-timers.md docs/design/13-runtime-contract.md docs/decisions.md \
    AGENTS.md README.md tests/stream-job-ownership-contract.md \
    tests/stream-job-ownership-contract.sh tests/stream-job-ownership-contract.lean \
    tests/compiled-item-guard-contract.sh tests/compiled-item-guard-contract.md \
    tests/direct-machine-fast-path-contract.sh tests/direct-machine-fast-path-contract.md \
    tests/machine-direct-connection-contract.sh tests/machine-direct-connection-contract.md \
    tests/dogfood-census-contract.sh tests/dogfood-census-contract.md \
    tests/lock-executor-hotpath-contract.sh tests/lock-executor-hotpath-contract.md; do
    [ -f "$file" ] || setup_error "SJ6 required file is absent: $file"
  done
  : >"$tmp/sjo6.fail"
  sjo6_fail() { printf '%s\n' "$1" >>"$tmp/sjo6.fail"; }

  # Awaitability table extraction identical to CIG4/DM6/MD7.
  awk '/^### Awaitability table$/{f=1;next} f && /^### /{exit} f && (/^#### / || /^\| /){print}' \
    docs/interface.md >"$tmp/sjo6.iface.table"
  iface_rows="$(grep -c '^| ' "$tmp/sjo6.iface.table" || true)"
  iface_sha="$(sha256sum "$tmp/sjo6.iface.table" | awk '{print $1}')"
  headings="$(grep -c '^#### ' "$tmp/sjo6.iface.table" || true)"
  awk -F'|' '
    /^\|/ {
      name=$2; cls=$3
      gsub(/^[ \t]+|[ \t]+$/, "", name); gsub(/`/, "", name)
      gsub(/^[ \t]+|[ \t]+$/, "", cls)
      if (name ~ /^LeanIn\./) print name "\t" cls
    }' "$tmp/sjo6.iface.table" >"$tmp/sjo6.iface.rows.tsv"
  leanin_rows="$(wc -l <"$tmp/sjo6.iface.rows.tsv" | tr -d ' ')"

  # Required new awaitability rows: exact name and class, one each.
  cat >"$tmp/sjo6.new.rows.tsv" <<'EOF'
LeanIn.Runtime.WorkerBinding.forWorker	task-op
LeanIn.Runtime.WorkerBinding.current	machine-op
LeanIn.Runtime.WorkerBinding.ownsCurrent	machine-op
LeanIn.Runtime.WorkerBinding.requireCurrent	machine-op
LeanIn.Runtime.WorkerBinding.run	task-op
LeanIn.Runtime.OwnerSession.new	io
LeanIn.Runtime.OwnerSession.step	task-op
LeanIn.Runtime.OwnerSession.stepOnOwner	task-op
LeanIn.Runtime.OwnerSession.close	io
LeanIn.Runtime.OwnerSession.isClosed?	io
LeanIn.Runtime.StreamJobOwner.start	io
LeanIn.Runtime.StreamJobOwner.submit	machine-op
LeanIn.Runtime.StreamJobOwner.trySubmit	io
LeanIn.Runtime.StreamJobOwner.awaitDone	task-op
LeanIn.Runtime.StreamJobOwner.close	io
LeanIn.Runtime.StreamJobOwner.cancel	io
EOF

  sjo6_check_new_rows() {
    # sjo6_check_new_rows <tsv> <label> <fail-file>
    local tsv="$1" label="$2" fail="$3" name cls count got
    while IFS=$'\t' read -r name cls; do
      count="$(awk -F'\t' -v n="$name" '$1 == n { c++ } END { print c + 0 }' "$tsv")"
      if [ "$count" -ne 1 ]; then
        printf '%s: awaitability row %s appears %s time(s), expected 1\n' "$label" "$name" "$count" >>"$fail"
        continue
      fi
      got="$(awk -F'\t' -v n="$name" '$1 == n { print $2; exit }' "$tsv")"
      if [ "$got" != "$cls" ]; then
        printf '%s: awaitability row %s has class %s, expected %s\n' "$label" "$name" "$got" "$cls" >>"$fail"
      fi
    done <"$tmp/sjo6.new.rows.tsv"
    for pure in LeanIn.Runtime.WorkerBinding.worker LeanIn.Runtime.OwnerSession.worker \
      LeanIn.Runtime.StreamJobOwner.worker; do
      if awk -F'\t' -v n="$pure" '$1 == n { found = 1 } END { exit found ? 0 : 1 }' "$tsv"; then
        printf '%s: pure accessor %s must not have an awaitability row\n' "$label" "$pure" >>"$fail"
      fi
    done
  }

  # Detector self-control on a temporary static table: canonical passes, missing-row and class-change mutants fail.
  cp "$tmp/sjo6.new.rows.tsv" "$tmp/sjo6.self.good.tsv"
  : >"$tmp/sjo6.self.good.fail"
  sjo6_check_new_rows "$tmp/sjo6.self.good.tsv" "self-good" "$tmp/sjo6.self.good.fail"
  [ ! -s "$tmp/sjo6.self.good.fail" ] ||
    setup_error "SJ6 detector self-control: canonical fixture table was rejected" "$(cat "$tmp/sjo6.self.good.fail")"
  sed '1d' "$tmp/sjo6.new.rows.tsv" >"$tmp/sjo6.self.missing.tsv"
  : >"$tmp/sjo6.self.missing.fail"
  sjo6_check_new_rows "$tmp/sjo6.self.missing.tsv" "self-missing" "$tmp/sjo6.self.missing.fail"
  [ -s "$tmp/sjo6.self.missing.fail" ] ||
    setup_error "SJ6 detector self-control: missing-row mutant was not detected"
  sed '1s/\ttask-op$/\tio/' "$tmp/sjo6.new.rows.tsv" >"$tmp/sjo6.self.class.tsv"
  : >"$tmp/sjo6.self.class.fail"
  sjo6_check_new_rows "$tmp/sjo6.self.class.tsv" "self-class" "$tmp/sjo6.self.class.fail"
  [ -s "$tmp/sjo6.self.class.fail" ] ||
    setup_error "SJ6 detector self-control: class-change mutant was not detected"

  # Same-run affirmative controls: existing Spawn.spawnOn row and refusal table are found by the same detectors.
  awk -F'\t' '$1 == "LeanIn.Runtime.Spawn.spawnOn" && $2 == "task-op" { c++ } END { exit c == 1 ? 0 : 1 }' \
    "$tmp/sjo6.iface.rows.tsv" ||
    setup_error "SJ6 affirmative control: existing LeanIn.Runtime.Spawn.spawnOn task-op row was not found"
  awk '/^## 9\. Refusal messages/{f=1} f && /^\| MT/{print}' docs/interface.md >"$tmp/sjo6.refusal.mt"
  refusal_rows="$(wc -l <"$tmp/sjo6.refusal.mt" | tr -d ' ')"
  refusal_sha="$(sha256sum "$tmp/sjo6.refusal.mt" | awk '{print $1}')"
  grep -q '^| MT01 |' "$tmp/sjo6.refusal.mt" ||
    setup_error "SJ6 affirmative control: existing MT01 refusal row was not found"

  # Structure pins and measured-value assertions against the owned documentation pins.
  [ "$headings" -eq 10 ] || sjo6_fail "awaitability class headings are $headings, expected 10"
  machine_direct_rows="$(awk -F'\t' '$2 == "machine-direct" { c++ } END { print c + 0 }' "$tmp/sjo6.iface.rows.tsv")"
  [ "$machine_direct_rows" -eq 21 ] ||
    sjo6_fail "machine-direct rows are $machine_direct_rows, expected 21"
  [ "$refusal_rows" -eq 82 ] || sjo6_fail "refusal rows are $refusal_rows, expected 82"
  [ "$refusal_sha" = "1908c85047ba3591a8b2a0f37fdeff873e44cae29b477b81abc7a5d29e2fb719" ] ||
    sjo6_fail "refusal table hash changed: $refusal_sha"
  sjo6_check_new_rows "$tmp/sjo6.iface.rows.tsv" "docs/interface.md" "$tmp/sjo6.fail"
  new_rows_present="$(awk -F'\t' '
    NR == FNR { want[$1] = $2; next }
    $1 in want && $2 == want[$1] { c++ }
    END { print c + 0 }' "$tmp/sjo6.new.rows.tsv" "$tmp/sjo6.iface.rows.tsv")"
  [ "$new_rows_present" -eq 16 ] ||
    sjo6_fail "awaitability table has $new_rows_present of the 16 required new rows"

  # Owned pin expectations agree with the measured table (CIG4, DM6, MD7): each script carries the
  # measured region hash and the measured table row count in its awaitability-table expectation.
  pins_agree="yes"
  for pinfile in tests/compiled-item-guard-contract.sh tests/direct-machine-fast-path-contract.sh \
    tests/machine-direct-connection-contract.sh; do
    grep -Fq "$iface_sha" "$pinfile" || pins_agree="no"
    grep -Eq "awaitability[^\n]*($iface_rows)|($iface_rows)[^\n]*table|table[^\n]*($iface_rows)" "$pinfile" ||
      pins_agree="no"
  done
  [ "$pins_agree" = "yes" ] ||
    sjo6_fail "owned awaitability pins disagree with measured rows=$iface_rows sha=$iface_sha"

  # Narrative anchors in the owned documents.
  para_has_all() {
    local file="$1" label="$2"
    shift 2
    local -a pats=("$@")
    local line pat ok found=0
    while IFS= read -r line; do
      ok=1
      for pat in "${pats[@]}"; do
        if ! printf '%s\n' "$line" | grep -Eiq -- "$pat"; then ok=0; break; fi
      done
      if [ "$ok" -eq 1 ]; then found=1; break; fi
    done < <(awk 'BEGIN { RS = ""; ORS = "\n" } { gsub(/\n/, " "); print }' "$file")
    [ "$found" -eq 1 ] ||
      sjo6_fail "$label: no paragraph contains all of: $*"
  }
  text_has() {
    local file="$1" label="$2" pattern="$3" text
    text="$(awk 'BEGIN { RS = ""; ORS = "\n" } { gsub(/\n/, " "); print }' "$file")"
    grep -Eiq -- "$pattern" <<<"$text" ||
      sjo6_fail "$label: missing pattern $pattern"
  }
  para_has_all docs/interface.md "interface forWorker" \
    'WorkerBinding\.forWorker' '(exact|in-range)' '(no modulo|without modulo|not normalize|never modul)'
  para_has_all docs/interface.md "interface current" \
    'WorkerBinding\.current' '(registered|owner lane|owner-lane)'
  para_has_all docs/interface.md "interface typed refusals" \
    'invalidWorker' 'foreignWorker' 'stoppedLane'
  para_has_all docs/interface.md "interface OwnerSession" \
    'OwnerSession' '(owner lane|owner-lane)' '(wrong-lane|wrong lane|foreignWorker)' \
    '(close|closed)' '(stoppedLane|stop)'
  para_has_all docs/interface.md "interface StreamJobOwner" \
    'StreamJobOwner' '(chosen|explicit)' '(home lane|home-lane|worker)'
  para_has_all docs/interface.md "interface stream job lifecycle" \
    'StreamJobOwner' '(close|cancel|stop)' '(first-wins|no-loss|no loss|loss|drain)'
  text_has docs/interface.md "interface no proxy route" 'no (direct )?proxy route'
  text_has docs/interface.md "interface no timing guarantee" \
    'no (timing|throughput) (promise|guarantee)|(no|not) (a )?(timing|throughput) (promise|guarantee)'
  para_has_all docs/async-guide.md "async-guide ownership example" \
    'WorkerBinding' 'OwnerSession' 'StreamJobOwner'
  para_has_all docs/design/04-pinning.md "design pinning ownership" \
    '(WorkerBinding|StreamJobOwner)' '(exact|home lane|home-lane|owner lane|owner-lane)'
  para_has_all docs/design/06-io-and-timers.md "design io ownership" \
    '(StreamJobOwner|OwnerSession)' '(StreamMailbox|owner wake|drain|stop|close)'
  para_has_all docs/design/13-runtime-contract.md "design runtime contract ownership" \
    'WorkerBinding' 'OwnerSession' 'StreamJobOwner'
  text_has docs/decisions.md "decisions ownership entry" \
    '(WorkerBinding|OwnerSession|StreamJobOwner)'
  text_has docs/decisions.md "decisions no proxy/timing" \
    'no (direct )?proxy route'
  grep -q 'stream-job-ownership-contract' AGENTS.md ||
    sjo6_fail "AGENTS.md does not name the stream-job-ownership contract"
  grep -q 'SJ6' AGENTS.md ||
    sjo6_fail "AGENTS.md does not name the SJ selector fixture"
  grep -Eqi 'WorkerBinding|OwnerSession|StreamJobOwner' README.md ||
    sjo6_fail "README.md does not name the public ownership/stream-job surface"

  # Selector refusal control: SJ6 accepted (we are running it) and UNKNOWN refused with exit 2.
  self_script="tests/stream-job-ownership-contract.sh"
  unknown_rc=0
  unknown_out="$(bash "$self_script" UNKNOWN 2>&1)" || unknown_rc=$?
  selector_refusal=yes
  [ "$unknown_rc" -eq 2 ] || selector_refusal=no
  printf '%s\n' "$unknown_out" | grep -q 'SJ1|SJ2|SJ3|SJ4|SJ5|SJ6' || selector_refusal=no
  [ "$selector_refusal" = "yes" ] ||
    sjo6_fail "selector did not refuse UNKNOWN with exit 2 and expose SJ1-SJ6"
  grep -q 'SJ1|SJ2|SJ3|SJ4|SJ5|SJ6' "$self_script" ||
    sjo6_fail "fixture selector list does not expose SJ1-SJ6"

  if [ -s "$tmp/sjo6.fail" ]; then
    local -a details=()
    local dline
    while IFS= read -r dline; do details+=("$dline"); done <"$tmp/sjo6.fail"
    assertion_failed "static documentation, awaitability and pin check failed" "${details[@]}"
  fi
  printf 'sjo6|status=ok|newRows=16|awaitabilityRows=%s|awaitabilitySha=%s|refusalRows=%s|refusalSha=%s|classHeadings=%s|machineDirectRows=%s|pinsAgree=%s|selectorRefusal=%s|error=none\n' \
    "$iface_rows" "$iface_sha" "$refusal_rows" "$refusal_sha" "$headings" \
    "$machine_direct_rows" "$pins_agree" "$selector_refusal"
  exit 0
fi

exit 2
