#!/usr/bin/env bash
#
# The plain-executor read-only carrier snapshot contract. See tests/carrier-snapshot-contract.md.
#
# Resolve the local packages and build the controls executable once in a clean checkout; the guard below
# checks `.lake/packages`, which this setup step creates:
#
#   nix develop -c lake build controls
#
# Then run one scenario:
#
#   nix develop -c bash tests/carrier-snapshot-contract.sh CS1
#
# CS1: on a plain two-worker executor, the initial snapshot rows are worker 0 and 1 with zero counters and
# depths; two pool submits and one pinned push give worker 0 queueDepth=2/pinnedDepth=1 while worker 1 stays
# zero and two reads agree; on a fresh one-worker executor a parked thread moves parkCount to 1, a shared
# push wakes it to parkResult=true with unparkCount=1 and queueDepth=0 (the item is inject-only); a fast park
# refusal on a non-empty pool returns false without moving the counters and shows queueDepth=1; a started
# carrier's joined snapshot binds ownerTid and pollCount to the worker-0 loop observation; and plain metrics
# report carriers=none.
#
# CS2: one plain and one metered one-worker executor each run a single-step program. The metered counters are
# some with one row and fired=1 before and after two snapshot reads; the plain carriers are none; both
# snapshots have one worker-0 row with the five fields (plain park/unpark zero), two consecutive reads agree,
# no snapshot record carries fired or busyNanos, and the fixture source names parkCount but not fired or
# busyNanos on its snapshot print line.
#
# CS3: the checked-in docs/interface.md contains the pinned approximation/cadence/limits literals (with the
# existing "No consistent counter snapshot" phrase as detector control); LeanIn/Sched/Executor.lean keeps the
# boundary helpers only in the helper definitions and Executor.park/Executor.waitForWork, the item-path
# bodies free of boundary/snapshot calls and new clock reads, and the snapshot readers free of clock/sleep/
# atomic adds (with Executor.park and Executor.fireMetered positive controls); and three submitInto/takeFor
# steps on a plain one-worker executor leave parkCount/unparkCount zero and final queueDepth zero.
#
# Exit: 0 when the selected scenario's records and controls hold; 1 when the scenario's own Then fails;
# 2 on a setup error (build, compile, link, run, watchdog, malformed record, missing/malformed run output, or
# a detector control that did not hold).

set -uo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root" || {
  printf 'setup error: cannot enter %s\n' "$repo_root" >&2
  exit 2
}

readonly scenario="${1:-}"
readonly watchdog="${LEANIN_CARRIER_SNAPSHOT_WATCHDOG:-300}"
readonly build_watchdog="${LEANIN_CARRIER_SNAPSHOT_BUILD_WATCHDOG:-1800}"

case "$scenario" in
  CS1 | CS2 | CS3) ;;
  *)
    printf 'setup error: usage: %s CS1|CS2|CS3\n' "$0" >&2
    exit 2
    ;;
esac

setup_error() {
  printf 'carrier-snapshot-contract: SETUP ERROR: %s\n' "$1" >&2
  shift
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 2
}

assertion_failed() {
  printf 'carrier-snapshot-contract: %s assertion failed: %s\n' "$scenario" "$1" >&2
  shift
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 1
}

[[ -f lakefile.lean ]] || setup_error "lakefile.lean is absent"
[[ -f lake-manifest.json ]] || setup_error "lake-manifest.json is absent"
[[ -f LeanIn/Sched/Executor.lean ]] || setup_error "LeanIn/Sched/Executor.lean is absent"
[[ -f docs/interface.md ]] || setup_error "docs/interface.md is absent"
if grep -Eq '"packages"[[:space:]]*:[[:space:]]*\[\]' lake-manifest.json; then
  [[ -d .lake ]] ||
    setup_error ".lake is absent; run 'nix develop -c lake build controls' in this checkout first" \
      "a built checkout is required (no fetch, no lake update, no manifest mutation)"
else
  [[ -d .lake/packages ]] ||
    setup_error ".lake/packages is absent; run 'nix develop -c lake build controls' in this checkout first" \
      "resolved local dependencies are required (no fetch, no lake update, no manifest mutation)"
fi

tmp="$(mktemp -d)" || setup_error "cannot create a temporary directory"
driver=""
cleanup() { rm -rf "$tmp"; }
trap cleanup EXIT

is_nat() {
  case "$1" in
    '' | *[!0-9]*) return 1 ;;
    *) return 0 ;;
  esac
}

# field_exact <record> <key> — sets FVAL to the value of the record's single exact `key=value` member.
# Returns 0 when exactly one member exists, 1 when absent, 2 when duplicated.
FVAL=""
field_exact() {
  local line="$1" key="$2" tok val="" count=0
  while IFS= read -r tok; do
    case "$tok" in
      "$key="*) count=$((count + 1)); val="${tok#"$key="}" ;;
    esac
  done < <(printf '%s\n' "$line" | tr '|' '\n')
  FVAL="$val"
  if [ "$count" -eq 0 ]; then return 1; fi
  if [ "$count" -gt 1 ]; then return 2; fi
  return 0
}

# nat_field <record> <what> <key> — sets NVAL to the record's decimal field or exits (missing is exit 1,
# duplicate or non-decimal is setup exit 2).
NVAL=""
nat_field() {
  local line="$1" what="$2" key="$3" rc
  field_exact "$line" "$key"
  rc=$?
  if [ "$rc" -eq 2 ]; then setup_error "$what: duplicated key '$key'" "record: $line"; fi
  if [ "$rc" -ne 0 ]; then assertion_failed "$what: missing key '$key'" "record: $line"; fi
  if ! is_nat "$FVAL"; then
    setup_error "$what: field '$key' is '$FVAL', not a decimal observation" "record: $line"
  fi
  NVAL="$FVAL"
}

# check_nat <record> <what> <key>...
check_nat() {
  local line="$1" what="$2" key
  shift 2
  for key in "$@"; do nat_field "$line" "$what" "$key"; done
}

# check_eq <record> <what> <key> <expected>
check_eq() {
  local line="$1" what="$2" key="$3" expected="$4" rc
  field_exact "$line" "$key"
  rc=$?
  if [ "$rc" -eq 2 ]; then setup_error "$what: duplicated key '$key'" "record: $line"; fi
  if [ "$rc" -ne 0 ]; then assertion_failed "$what: missing key '$key'" "record: $line"; fi
  [ "$FVAL" = "$expected" ] ||
    assertion_failed "$what: $key is '$FVAL', expected '$expected'" "record: $line"
}

# check_no_key <record> <what> <key> — a snapshot record must not carry the named key.
check_no_key() {
  local line="$1" what="$2" key="$3" rc
  field_exact "$line" "$key"
  rc=$?
  if [ "$rc" -eq 2 ]; then setup_error "$what: duplicated key '$key'" "record: $line"; fi
  [ "$rc" -eq 1 ] ||
    assertion_failed "$what: record carries forbidden key '$key'" "record: $line"
}

# check_same_fields <record A> <record B> <what> <key>... — both records hold the same value for each key.
check_same_fields() {
  local line_a="$1" line_b="$2" what="$3" key rc va
  shift 3
  for key in "$@"; do
    field_exact "$line_a" "$key"
    rc=$?
    if [ "$rc" -eq 2 ]; then setup_error "$what: duplicated key '$key' in first record" "record: $line_a"; fi
    if [ "$rc" -ne 0 ]; then assertion_failed "$what: first record missing key '$key'" "record: $line_a"; fi
    va="$FVAL"
    field_exact "$line_b" "$key"
    rc=$?
    if [ "$rc" -eq 2 ]; then setup_error "$what: duplicated key '$key' in second record" "record: $line_b"; fi
    if [ "$rc" -ne 0 ]; then assertion_failed "$what: second record missing key '$key'" "record: $line_b"; fi
    [ "$va" = "$FVAL" ] ||
      assertion_failed "$what: $key differs between the two reads ('$va' vs '$FVAL')" \
        "first: $line_a" "second: $line_b"
  done
}

# control_one <record> <what> <key> — an affirmative control must be 1; anything else is setup exit 2.
control_one() {
  local line="$1" what="$2" key="$3" rc
  field_exact "$line" "$key"
  rc=$?
  if [ "$rc" -eq 2 ]; then setup_error "$what: duplicated key '$key'" "record: $line"; fi
  if [ "$rc" -ne 0 ]; then setup_error "$what: missing key '$key'" "record: $line"; fi
  [ "$FVAL" = "1" ] ||
    setup_error "$what: affirmative control did not hold ($key=$FVAL)" "record: $line"
}

# select_row <regex> <exact-token>... — sets ROW to the single matching record; a missing or repeated
# record is a Then failure, as the contract states.
ROW=""
select_row() {
  local pattern="$1"
  shift
  local line tok want ok found count=0 first=""
  while IFS= read -r line; do
    ok=1
    for want in "$@"; do
      found=0
      while IFS= read -r tok; do
        [ "$tok" = "$want" ] && found=1
      done < <(printf '%s\n' "$line" | tr '|' '\n')
      [ "$found" -eq 1 ] || ok=0
    done
    if [ "$ok" -eq 1 ]; then
      count=$((count + 1))
      [ "$count" -eq 1 ] && first="$line"
    fi
  done < <(grep -E "$pattern" "$out" || true)
  if [ "$count" -eq 0 ]; then
    assertion_failed "missing record matching '$pattern' with [$*]" \
      "output: $(tail -n 25 "$out" | tr '\n' ' ')"
  fi
  if [ "$count" -gt 1 ]; then
    assertion_failed "repeated record matching '$pattern' with [$*] (found $count)" "first: $first"
  fi
  ROW="$first"
}

ROW_COUNT=0
count_rows() {
  local pattern="$1"
  ROW_COUNT="$(grep -Ec "$pattern" "$out" || true)"
}

# select_line <regex> <what> — sets ROW to the single matching line.
select_line() {
  local pattern="$1" what="$2" line count=0 first=""
  while IFS= read -r line; do
    count=$((count + 1))
    [ "$count" -eq 1 ] && first="$line"
  done < <(grep -E "$pattern" "$out" || true)
  if [ "$count" -eq 0 ]; then
    assertion_failed "missing $what (pattern '$pattern')" "output: $(tail -n 20 "$out" | tr '\n' ' ')"
  fi
  if [ "$count" -gt 1 ]; then
    assertion_failed "repeated $what (found $count)" "first: $first"
  fi
  ROW="$first"
}

# validate_records <regex> — every matching record has at least a first and second kind token and each
# remaining token is `key=value`; a malformed record is setup exit 2.
validate_records() {
  local pattern="$1" line tok idx
  while IFS= read -r line; do
    idx=0
    while IFS= read -r tok; do
      idx=$((idx + 1))
      if [ "$idx" -le 2 ]; then
        [ -n "$tok" ] || setup_error "$scenario: malformed record (empty kind token)" "record: $line"
      else
        case "$tok" in
          ?*=*) ;;
          *) setup_error "$scenario: malformed record token '$tok' (expected key=value)" "record: $line" ;;
        esac
      fi
    done < <(printf '%s\n' "$line" | tr '|' '\n')
    [ "$idx" -ge 2 ] || setup_error "$scenario: malformed record (too few tokens)" "record: $line"
  done < <(grep -E "$pattern" "$out" || true)
}

write_caller_source() {
  cat >"$tmp/CarrierSnapshotContract.lean" <<'LEAN'
import LeanIn.Runtime.Basic
import LeanIn.Sched.Executor

open LeanIn

private def say (line : String) : IO Unit := do
  IO.println line
  (← IO.getStdout).flush

private def newItem : LeanIn.Task.Item := LeanIn.Task.Item.ofAction (pure ())

private def optNat (o : Option Nat) : String :=
  match o with
  | some n => toString n
  | none   => "none"

private def carriersTag (o : Option (List LeanIn.Sched.CarrierCounters)) : String :=
  match o with
  | some _ => "some"
  | none   => "none"

private def boolText (b : Bool) : String := if b then "true" else "false"

private def snapSuffix (s : LeanIn.Sched.CarrierSnapshot) : String :=
  s!"worker={s.workerIndex}|parkCount={s.parkCount}|unparkCount={s.unparkCount}|queueDepth={s.queueDepth}|pinnedDepth={s.pinnedDepth}"

private def loopSnapSuffix (s : Runtime.CarrierLoopSnapshot) : String :=
  s!"worker={s.workerIndex}|parkCount={s.parkCount}|unparkCount={s.unparkCount}|queueDepth={s.queueDepth}|pinnedDepth={s.pinnedDepth}"

private def selectWorker (rows : List LeanIn.Sched.CarrierSnapshot) (w : Nat) :
    IO LeanIn.Sched.CarrierSnapshot := do
  match rows.find? (fun r => r.workerIndex == w) with
  | some r => pure r
  | none   => throw (IO.userError s!"carrier-snapshot-contract: snapshot has no row for worker {w}")

private def runCS1 : IO UInt32 := do
  let e : Runtime.Executor 256 ← Sched.Executor.new LeanIn.Task.Item 256 2
  let initRows ← Sched.Executor.carrierSnapshots e
  for row in initRows do
    say s!"cs1|snap|phase=init|source=executor|op=list|{snapSuffix row}"
  let norm ← Sched.Executor.carrierSnapshot e 5
  say s!"cs1|snap|phase=init|source=executor|op=norm|arg=5|{snapSuffix norm}"
  Sched.Executor.submitInto e 0 newItem
  Sched.Executor.submitInto e 0 newItem
  let _ ← Sched.Executor.tryPushPinnedRaw e 0 newItem
  let rows1 ← Sched.Executor.carrierSnapshots e
  for row in rows1 do
    say s!"cs1|snap|phase=queued|source=executor|op=list|read=1|{snapSuffix row}"
  let rows2 ← Sched.Executor.carrierSnapshots e
  for row in rows2 do
    say s!"cs1|snap|phase=queued|source=executor|op=list|read=2|{snapSuffix row}"

  let e1 : Runtime.Executor 256 ← Sched.Executor.new LeanIn.Task.Item 256 1
  let parkTask ← IO.asTask (Sched.Executor.park e1 0) _root_.Task.Priority.dedicated
  let mut parked : Option LeanIn.Sched.CarrierSnapshot := none
  let mut tries := 0
  while parked.isNone do
    tries := tries + 1
    if 60000 < tries then
      throw (IO.userError "carrier-snapshot-contract: bounded poll for a recorded park expired")
    let rows ← Sched.Executor.carrierSnapshots e1
    let row ← selectWorker rows 0
    if row.parkCount == 1 && row.unparkCount == 0 then
      parked := some row
    else
      IO.sleep 1
  let parkedRow ← match parked with
    | some r => pure r
    | none => throw (IO.userError "carrier-snapshot-contract: no parked row after poll")
  say s!"cs1|snap|phase=parked|source=executor|{snapSuffix parkedRow}"
  Sched.Executor.pushItems e1 [newItem]
  let waitRes ← IO.wait parkTask
  let parkResult ← match waitRes with
    | .ok b => pure b
    | .error err => throw err
  say s!"cs1|park|round=parked|parkResult={boolText parkResult}"
  let wokeRows ← Sched.Executor.carrierSnapshots e1
  for row in wokeRows do
    say s!"cs1|snap|phase=woke|source=executor|{snapSuffix row}"

  Sched.Executor.submitInto e1 0 newItem
  let refused ← Sched.Executor.park e1 0
  say s!"cs1|park|round=refused|parkResult={boolText refused}"
  let refusedRows ← Sched.Executor.carrierSnapshots e1
  for row in refusedRows do
    say s!"cs1|snap|phase=refused|source=executor|{snapSuffix row}"

  let e2 : Runtime.Executor 256 ← Sched.Executor.new LeanIn.Task.Item 256 1
  let carriers ← Runtime.startCarriers e2 1
  let mut adopted := false
  let mut tries2 := 0
  while !adopted do
    tries2 := tries2 + 1
    if 60000 < tries2 then
      throw (IO.userError "carrier-snapshot-contract: bounded poll for loop adoption expired")
    let obs ← Runtime.Carriers.loopObservations carriers
    match obs.find? (fun o => o.workerIndex == 0) with
    | some o =>
        if o.ownerTid.isSome then
          adopted := true
        else
          IO.sleep 1
    | none => IO.sleep 1
  let obsAgain ← Runtime.Carriers.loopObservations carriers
  let O ← match obsAgain.find? (fun o => o.workerIndex == 0) with
    | some o => pure o
    | none => throw (IO.userError "carrier-snapshot-contract: no loop observation for worker 0")
  say s!"cs1|loop|worker={O.workerIndex}|owner={optNat O.ownerTid}|pollCount={O.pollCount}"
  let carrierRows ← Runtime.Carriers.carrierSnapshots carriers
  for row in carrierRows do
    say s!"cs1|snap|phase=carriers|source=carrier|{loopSnapSuffix row}|owner={optNat row.ownerTid}|pollCount={row.pollCount}"
  let cm ← Runtime.Carriers.metrics carriers
  say s!"cs1|metrics|source=carriers|carriers={carriersTag cm.carriers}|ready={cm.ready}|parked={cm.parked}"
  Runtime.Carriers.stop carriers
  Runtime.Carriers.join carriers

  let em ← Sched.Executor.metrics e
  let (readyE, parkedE) ← Sched.Executor.observe e
  say s!"cs1|metrics|source=executor|carriers={carriersTag em}|ready={readyE}|parked={parkedE}"
  let h := Runtime.handle e
  let hm ← Runtime.Handle.metrics h
  say s!"cs1|metrics|source=handle|carriers={carriersTag hm.carriers}|ready={hm.ready}|parked={hm.parked}"
  return 0

private def recordKindCS2 (kind : String) (e : Runtime.Executor 256) : IO Unit := do
  let cs ← Sched.Executor.metrics e
  let isM := Sched.Executor.isMetered e
  let (tag, len, tid, fired, busy) :=
    match cs with
    | none => ("none", 0, "none", "none", "none")
    | some rows =>
        match rows with
        | [] => ("some", 0, "none", "none", "none")
        | c :: _ =>
            ("some", rows.length, toString c.tid.toNat, toString c.fired, toString c.busyNanos)
  say s!"cs2|kind={kind}|isMetered={boolText isM}|carriers={tag}|len={len}|worker=0|tid={tid}|fired={fired}|busyNanos={busy}|source=executor"

private def snapshotCS2 (kind : String) (pass : Nat) (s : LeanIn.Sched.CarrierSnapshot) : String :=
  s!"cs2|snap|kind={kind}|pass={pass}|worker={s.workerIndex}|parkCount={s.parkCount}|unparkCount={s.unparkCount}|queueDepth={s.queueDepth}|pinnedDepth={s.pinnedDepth}"

private def recordAfterCS2 (kind : String) (e : Runtime.Executor 256) : IO Unit := do
  let h := Runtime.handle e
  let ms ← Runtime.Handle.metrics h
  let (tag, fired, busy) :=
    match ms.carriers with
    | none => ("none", "none", "none")
    | some rows =>
        match rows with
        | [] => ("some", "none", "none")
        | c :: _ => ("some", toString c.fired, toString c.busyNanos)
  say s!"cs2|after|kind={kind}|carriers={tag}|fired={fired}|busyNanos={busy}|source=handle"

private def runCS2 : IO UInt32 := do
  let plain : Runtime.Executor 256 ← Sched.Executor.new LeanIn.Task.Item 256 1
  let metered : Runtime.Executor 256 ← Sched.Executor.newMetered LeanIn.Task.Item 256 1
  let prog : LeanIn.Task.Async Unit := pure ()
  let _ ← Runtime.run plain prog
  let _ ← Runtime.run metered prog
  recordKindCS2 "plain" plain
  recordKindCS2 "metered" metered
  let p1 ← Sched.Executor.carrierSnapshots plain
  let p1r ← selectWorker p1 0
  say (snapshotCS2 "plain" 1 p1r)
  let m1 ← Sched.Executor.carrierSnapshots metered
  let m1r ← selectWorker m1 0
  say (snapshotCS2 "metered" 1 m1r)
  let p2 ← Sched.Executor.carrierSnapshots plain
  let p2r ← selectWorker p2 0
  say (snapshotCS2 "plain" 2 p2r)
  let m2 ← Sched.Executor.carrierSnapshots metered
  let m2r ← selectWorker m2 0
  say (snapshotCS2 "metered" 2 m2r)
  recordAfterCS2 "plain" plain
  recordAfterCS2 "metered" metered
  return 0

private def runCS3 : IO UInt32 := do
  let e : Runtime.Executor 256 ← Sched.Executor.new LeanIn.Task.Item 256 1
  let mut steps := 0
  let mut maxPark := 0
  let mut maxUnpark := 0
  let mut lastQueue := 0
  let mut lastWorker := 0
  let mut snapReads := 0
  let mut i := 0
  while i < 3 do
    i := i + 1
    Sched.Executor.submitInto e 0 newItem
    let taken ← Sched.Executor.takeFor e 0
    match taken with
    | some _ => pure ()
    | none => throw (IO.userError "carrier-snapshot-contract: takeFor returned none for a queued item")
    steps := steps + 1
    let rows ← Sched.Executor.carrierSnapshots e
    let row ← selectWorker rows 0
    snapReads := snapReads + 1
    maxPark := max maxPark row.parkCount
    maxUnpark := max maxUnpark row.unparkCount
    lastQueue := row.queueDepth
    lastWorker := row.workerIndex
  say s!"cs3|run|steps={steps}|parkCount={maxPark}|unparkCount={maxUnpark}|queueDepth={lastQueue}|snapReads={snapReads}|worker={lastWorker}"
  return 0

def main (args : List String) : IO UInt32 := do
  match args with
  | ["CS1"] => runCS1
  | ["CS2"] => runCS2
  | ["CS3"] => runCS3
  | _ =>
      IO.eprintln "carrier-snapshot-contract: expected one argument: CS1, CS2 or CS3"
      return 2
LEAN
}

build_driver() {
  local rsp="$repo_root/.lake/build/bin/controls.rsp"
  local link="$tmp/link.rsp" obj name
  timeout "$build_watchdog" lake build controls >"$tmp/build.log" 2>&1
  local st=$?
  if [ "$st" -eq 124 ]; then
    setup_error "the controls executable did not build within ${build_watchdog}s"
  fi
  if [ "$st" -ne 0 ]; then
    setup_error "the controls executable did not build" "$(tail -n 20 "$tmp/build.log" | tr '\n' ' ')"
  fi
  [ -f "$rsp" ] ||
    setup_error "missing link response file: $rsp" "run: nix develop -c lake build controls"
  grep -v 'LeanIn/Exe/Controls\.c\.o\.export' "$rsp" >"$link" ||
    setup_error "could not read the link response file: $rsp"
  for name in Runtime/Basic Runtime/Io Runtime/Multi Runtime/VM Runtime/Leaf Runtime/Clock \
    Runtime/Time Runtime/Net Task/Basic Task/Send Task/Error Sched/Basic Sched/Executor; do
    if ! grep -q "LeanIn/$name\.c\.o\.export" "$link"; then
      obj="$repo_root/.lake/build/ir/LeanIn/$name.c.o.export"
      [ -f "$obj" ] ||
        setup_error "the $name object is absent from the link response and the build tree" "$obj"
      printf '"%s"\n' "$obj" >>"$link"
    fi
  done
  # Test-only import support: the interpreter runs imported module initializers while it elaborates the
  # caller, and `Task.Basic` creates its atomic cell through a native extern. Load the built interpreter
  # implementation of `AtomicUInt64` (plus the shim providing its C symbol) for the compile step; the linked
  # caller uses the ordinary target response.
  local loader_so="$tmp/lp-atomic.so"
  local atomic_obj="$repo_root/.lake/build/ir/LeanIn/Runtime/AtomicUInt64.c.o.export"
  local netuv_lib="$repo_root/.lake/build/lib/libnetuv.a"
  timeout "$build_watchdog" lake build LeanIn.Runtime.AtomicUInt64:c.o.export netuv \
    >"$tmp/loader-build.log" 2>&1 ||
    setup_error "the loader's native dependencies did not build" \
      "$(tail -n 20 "$tmp/loader-build.log" | tr '\n' ' ')"
  [ -f "$atomic_obj" ] ||
    setup_error "missing interpreter object: $atomic_obj" "run: lake build LeanIn.Runtime.AtomicUInt64"
  [ -f "$netuv_lib" ] ||
    setup_error "missing socket shim archive: $netuv_lib" "run: lake build netuv"
  timeout 300 "${CC:-cc}" -shared -fPIC -o "$loader_so" "$atomic_obj" "$netuv_lib" -luv \
    >"$tmp/loader.log" 2>&1 ||
    setup_error "the fixture's interpreter library did not build" \
      "$(tail -n 20 "$tmp/loader.log" | tr '\n' ' ')"
  write_caller_source
  timeout "$build_watchdog" lake env lean --load-dynlib="$loader_so" --stdin -c \
    "$tmp/CarrierSnapshotContract.c" <"$tmp/CarrierSnapshotContract.lean" >"$tmp/lean.log" 2>&1
  st=$?
  if [ "$st" -eq 124 ]; then
    setup_error "the scenario caller did not compile within ${build_watchdog}s"
  fi
  if [ "$st" -ne 0 ]; then
    setup_error "the scenario caller did not compile" "$(tail -n 40 "$tmp/lean.log" | tr '\n' ' ')"
  fi
  [ -s "$tmp/CarrierSnapshotContract.c" ] || setup_error "the scenario caller produced no C output"
  timeout "$build_watchdog" lake env leanc -o "$tmp/carrierSnapshotDriver" \
    "$tmp/CarrierSnapshotContract.c" "@$link" >"$tmp/link.log" 2>&1
  st=$?
  if [ "$st" -eq 124 ]; then
    setup_error "the scenario caller did not link within ${build_watchdog}s"
  fi
  if [ "$st" -ne 0 ]; then
    setup_error "the scenario caller did not link" "$(tail -n 30 "$tmp/link.log" | tr '\n' ' ')"
  fi
  [ -x "$tmp/carrierSnapshotDriver" ] || setup_error "the scenario caller was not produced"
  driver="$tmp/carrierSnapshotDriver"
}

run_caller() {
  timeout "$watchdog" "$driver" "$scenario" >"$tmp/caller.out" 2>"$tmp/caller.err"
  local st=$?
  if [ "$st" -eq 124 ]; then
    setup_error "$scenario: the caller did not finish within ${watchdog}s; a bounded wait is not the assertion" \
      "caller stdout: $(tail -n 10 "$tmp/caller.out" | tr '\n' ' ')" \
      "caller stderr: $(tail -n 10 "$tmp/caller.err" | tr '\n' ' ')"
  fi
  if [ "$st" -ne 0 ]; then
    setup_error "$scenario: the caller exited $st" \
      "caller stdout: $(tail -n 10 "$tmp/caller.out" | tr '\n' ' ')" \
      "caller stderr: $(tail -n 20 "$tmp/caller.err" | tr '\n' ' ')"
  fi
}

# --- CS3 documentation and source scans ————————————————————————————————————————————————————————

doc_file="$repo_root/docs/interface.md"
src_file="$repo_root/LeanIn/Sched/Executor.lean"

doc_needle() {
  local id="$1" literal="$2" v=0
  if grep -qF -- "$literal" "$doc_file"; then v=1; fi
  printf 'cs3|doc|%s=%s\n' "$id" "$v"
}

doc_control_phrase() {
  local literal="$1" v=0
  if grep -qF -- "$literal" "$doc_file"; then v=1; fi
  printf 'cs3|doc|control=%s\n' "$v"
}

# fn_body <name> — the definition line and indented body of `Executor.<name>` from Executor.lean.
fn_body() {
  local name="$1"
  awk -v name="$name" '
    $0 ~ "^(private )?def Executor\\." name "([ (:]|$)" { on = 1; print; next }
    on && $0 ~ /^[^[:space:]]/ { exit }
    on { print }
  ' "$src_file"
}

# count_occ <pattern> — occurrences of an extended regex in stdin, one decimal.
count_occ() {
  local pat="$1" hits
  hits="$(grep -oE "$pat" || true)"
  if [ -z "$hits" ]; then
    printf '0'
  else
    printf '%s\n' "$hits" | wc -l | tr -d ' '
  fi
}

emit_cs3_records() {
  doc_needle approx 'A plain executor also exposes an approximate per-carrier snapshot through boundary-updated counters.'
  doc_needle cadence 'There is no background sampler: snapshots are read at caller cadence'
  doc_needle independentReads 'each record is a sequence of independent reads'
  doc_needle notAtomic 'not one globally atomic view and not a claimed reachable `Model.Multi` state'
  doc_needle noClock 'No clock is read for these fields, and there is no `busyNanos` or `fired` field'
  doc_needle noItemOverhead 'the plain item path (`takeFor`, `fireMetered`, submit/spawn/push) gains no clock read, lock, allocation or counter write'
  doc_needle plainOnly 'On a plain executor `Metrics.carriers` is `none` and the snapshot is the only per-carrier view'
  doc_needle meteredCoexist 'on a metered executor (`Executor.newMetered`) it coexists with and does not replace, alter or reset `Metrics.carriers`/`CarrierCounters`'
  doc_needle parkUnparkAtomics 'its `parkCount` and `unparkCount` are independent relaxed atomics'
  doc_needle noModelProof 'has no proved relation to a `Model.Multi` state'
  doc_needle parkVsPoll '`parkCount` counts executor condition-variable waits, not native carrier-loop polls (`pollCount`)'
  doc_control_phrase 'No consistent counter snapshot'

  local total_b in_sites c b
  total_b="$(count_occ 'noteBoundary(Park|Unpark)' <"$src_file")"
  in_sites=0
  for fn in noteBoundaryPark noteBoundaryUnpark park waitForWork; do
    b="$(fn_body "$fn")"
    c="$(printf '%s\n' "$b" | count_occ 'noteBoundary(Park|Unpark)')"
    in_sites=$((in_sites + c))
  done
  local boundary_sites=0
  if [ "$total_b" -eq "$in_sites" ] && [ "$total_b" -gt 0 ]; then boundary_sites=1; fi

  local park_b fire_b control_note=0 control_clock=0
  park_b="$(fn_body park)"
  fire_b="$(fn_body fireMetered)"
  c="$(printf '%s\n' "$park_b" | count_occ 'noteBoundaryPark')"
  if [ "$c" -gt 0 ]; then control_note=1; fi
  c="$(printf '%s\n' "$fire_b" | count_occ 'IO\.monoNanosNow')"
  if [ "$c" -gt 0 ]; then control_clock=1; fi

  local clean=1 bad
  for fn in takeFor submitLocalRaw spawnLocalRaw pushItems pushInjectRaw tryPushPinnedRaw; do
    b="$(fn_body "$fn")"
    [ -n "$b" ] || clean=0
    bad="$(printf '%s\n' "$b" | count_occ 'noteBoundaryPark|noteBoundaryUnpark|carrierSnapshot|monoNanosNow')"
    [ "$bad" -eq 0 ] || clean=0
  done
  [ -n "$fire_b" ] || clean=0
  bad="$(printf '%s\n' "$fire_b" | count_occ 'noteBoundaryPark|noteBoundaryUnpark|carrierSnapshot')"
  [ "$bad" -eq 0 ] || clean=0
  local clk_total else_line clk_after
  clk_total="$(printf '%s\n' "$fire_b" | count_occ 'monoNanosNow')"
  else_line="$(printf '%s\n' "$fire_b" | grep -nE '^[[:space:]]*else fire i x' | head -1 | cut -d: -f1 || true)"
  clk_after=0
  if [ -n "$else_line" ]; then
    clk_after="$(printf '%s\n' "$fire_b" | tail -n +"$((else_line + 1))" | count_occ 'monoNanosNow')"
  fi
  if [ "$clk_total" -ne 2 ] || [ -z "$else_line" ] || [ "$clk_after" -ne 0 ]; then clean=0; fi

  local ro=1
  for fn in carrierSnapshot carrierSnapshots; do
    b="$(fn_body "$fn")"
    [ -n "$b" ] || ro=0
    bad="$(printf '%s\n' "$b" | count_occ 'monoNanosNow|IO\.sleep|fetchAddRelaxed')"
    [ "$bad" -eq 0 ] || ro=0
  done

  printf 'cs3|source|boundarySites=%s\n' "$boundary_sites"
  printf 'cs3|source|itemPathClean=%s\n' "$clean"
  printf 'cs3|source|snapshotReadOnly=%s\n' "$ro"
  printf 'cs3|source|controlNotePark=%s\n' "$control_note"
  printf 'cs3|source|controlClock=%s\n' "$control_clock"
}

# --- scenario assertions ———————————————————————————————————————————————————————————————————————

check_cs1() {
  validate_records '^cs1\|'
  # Initial list: exactly two rows in worker order, each with zero counters and depths.
  count_rows '^cs1\|snap\|phase=init\|source=executor\|op=list\|'
  [ "$ROW_COUNT" -eq 2 ] ||
    assertion_failed "CS1: initial carrierSnapshots returned $ROW_COUNT row(s), expected exactly 2" \
      "output: $(grep -E '^cs1\|' "$out" | tr '\n' ' ')"
  local first_init second_init
  first_init="$(grep -E '^cs1\|snap\|phase=init\|source=executor\|op=list\|' "$out" | sed -n '1p')"
  second_init="$(grep -E '^cs1\|snap\|phase=init\|source=executor\|op=list\|' "$out" | sed -n '2p')"
  check_eq "$first_init" "CS1 initial row 1" worker "0"
  check_eq "$second_init" "CS1 initial row 2" worker "1"
  select_row '^cs1\|snap\|' phase=init source=executor op=list worker=0
  local init_w0="$ROW"
  select_row '^cs1\|snap\|' phase=init source=executor op=list worker=1
  local init_w1="$ROW"
  local row
  for row in "$init_w0" "$init_w1"; do
    check_eq "$row" "CS1 initial row" parkCount "0"
    check_eq "$row" "CS1 initial row" unparkCount "0"
    check_eq "$row" "CS1 initial row" queueDepth "0"
    check_eq "$row" "CS1 initial row" pinnedDepth "0"
  done
  # Normalized single read: arg 5 on a two-worker executor names worker 1.
  select_row '^cs1\|snap\|' phase=init source=executor op=norm
  row="$ROW"
  check_eq "$row" "CS1 normalized read" arg "5"
  check_eq "$row" "CS1 normalized read" worker "1"
  check_eq "$row" "CS1 normalized read" parkCount "0"
  check_eq "$row" "CS1 normalized read" unparkCount "0"
  check_eq "$row" "CS1 normalized read" queueDepth "0"
  check_eq "$row" "CS1 normalized read" pinnedDepth "0"

  # Occupancy: worker 0 pool depth 2 and pinned depth 1; worker 1 stays zero; two reads agree.
  count_rows '^cs1\|snap\|phase=queued\|source=executor\|op=list\|read=1\|'
  [ "$ROW_COUNT" -eq 2 ] ||
    assertion_failed "CS1: queued read 1 returned $ROW_COUNT row(s), expected exactly 2"
  count_rows '^cs1\|snap\|phase=queued\|source=executor\|op=list\|read=2\|'
  [ "$ROW_COUNT" -eq 2 ] ||
    assertion_failed "CS1: queued read 2 returned $ROW_COUNT row(s), expected exactly 2"
  select_row '^cs1\|snap\|' phase=queued source=executor op=list read=1 worker=0
  local q10="$ROW"
  select_row '^cs1\|snap\|' phase=queued source=executor op=list read=1 worker=1
  local q11="$ROW"
  select_row '^cs1\|snap\|' phase=queued source=executor op=list read=2 worker=0
  local q20="$ROW"
  select_row '^cs1\|snap\|' phase=queued source=executor op=list read=2 worker=1
  local q21="$ROW"
  for row in "$q10" "$q20"; do
    check_eq "$row" "CS1 queued worker 0" queueDepth "2"
    check_eq "$row" "CS1 queued worker 0" pinnedDepth "1"
    check_eq "$row" "CS1 queued worker 0" parkCount "0"
    check_eq "$row" "CS1 queued worker 0" unparkCount "0"
  done
  for row in "$q11" "$q21"; do
    check_eq "$row" "CS1 queued worker 1" queueDepth "0"
    check_eq "$row" "CS1 queued worker 1" pinnedDepth "0"
    check_eq "$row" "CS1 queued worker 1" parkCount "0"
    check_eq "$row" "CS1 queued worker 1" unparkCount "0"
  done
  check_same_fields "$q10" "$q20" "CS1 consecutive read worker 0" \
    worker parkCount unparkCount queueDepth pinnedDepth
  check_same_fields "$q11" "$q21" "CS1 consecutive read worker 1" \
    worker parkCount unparkCount queueDepth pinnedDepth

  # Park/unpark cycle.
  select_row '^cs1\|snap\|' phase=parked source=executor worker=0
  row="$ROW"
  check_eq "$row" "CS1 parked row" parkCount "1"
  check_eq "$row" "CS1 parked row" unparkCount "0"
  check_eq "$row" "CS1 parked row" queueDepth "0"
  check_eq "$row" "CS1 parked row" pinnedDepth "0"
  select_row '^cs1\|park\|' round=parked
  check_eq "$ROW" "CS1 parked park call" parkResult "true"
  select_row '^cs1\|snap\|' phase=woke source=executor worker=0
  row="$ROW"
  check_eq "$row" "CS1 woke row" parkCount "1"
  check_eq "$row" "CS1 woke row" unparkCount "1"
  check_eq "$row" "CS1 woke row" queueDepth "0"
  check_eq "$row" "CS1 woke row" pinnedDepth "0"

  # Fast refusal is not a park; the queued item stays in the pool.
  select_row '^cs1\|park\|' round=refused
  check_eq "$ROW" "CS1 refused park call" parkResult "false"
  select_row '^cs1\|snap\|' phase=refused source=executor worker=0
  row="$ROW"
  check_eq "$row" "CS1 refused row" parkCount "1"
  check_eq "$row" "CS1 refused row" unparkCount "1"
  check_eq "$row" "CS1 refused row" queueDepth "1"
  check_eq "$row" "CS1 refused row" pinnedDepth "0"

  # Loop join.
  select_row '^cs1\|loop\|' worker=0
  local loop_row="$ROW"
  nat_field "$loop_row" "CS1 loop row" pollCount
  local opoll="$NVAL"
  field_exact "$loop_row" owner
  local rc=$?
  if [ "$rc" -eq 2 ]; then setup_error "CS1 loop row: duplicated key 'owner'" "record: $loop_row"; fi
  if [ "$rc" -ne 0 ]; then assertion_failed "CS1 loop row: missing key 'owner'" "record: $loop_row"; fi
  local loop_owner="$FVAL"
  if [ "$loop_owner" = "none" ] || ! is_nat "$loop_owner"; then
    assertion_failed "CS1 loop row: owner '$loop_owner' is not a recorded carrier thread id" "record: $loop_row"
  fi
  count_rows '^cs1\|snap\|phase=carriers\|source=carrier\|'
  [ "$ROW_COUNT" -eq 1 ] ||
    assertion_failed "CS1: Carriers.carrierSnapshots returned $ROW_COUNT row(s), expected exactly 1"
  select_row '^cs1\|snap\|' phase=carriers source=carrier
  local carrier_row="$ROW"
  check_eq "$carrier_row" "CS1 carrier row" worker "0"
  check_eq "$carrier_row" "CS1 carrier row" owner "$loop_owner"
  check_nat "$carrier_row" "CS1 carrier row" parkCount unparkCount queueDepth pinnedDepth pollCount
  check_eq "$carrier_row" "CS1 carrier row" queueDepth "0"
  check_eq "$carrier_row" "CS1 carrier row" pinnedDepth "0"
  nat_field "$carrier_row" "CS1 carrier row" pollCount
  local rpoll="$NVAL"
  [ "$rpoll" -ge "$opoll" ] ||
    assertion_failed "CS1: CarrierLoopSnapshot.pollCount $rpoll is below the loop observation's $opoll" \
      "loop: $loop_row" "carrier: $carrier_row"
  nat_field "$carrier_row" "CS1 carrier row" parkCount
  local rpark="$NVAL"
  nat_field "$carrier_row" "CS1 carrier row" unparkCount
  local runpark="$NVAL"
  [ "$rpark" -ge "$runpark" ] ||
    assertion_failed "CS1: CarrierLoopSnapshot.parkCount $rpark is below unparkCount $runpark" \
      "carrier: $carrier_row"

  # Plain metrics on all three routes.
  for source in executor handle carriers; do
    select_row '^cs1\|metrics\|' source="$source"
    row="$ROW"
    check_eq "$row" "CS1 metrics $source" carriers "none"
    check_nat "$row" "CS1 metrics $source" ready parked
  done
}

check_cs2() {
  validate_records '^cs2\|'
  # The fixture source detector: the snapshot print line names parkCount and no fired/busyNanos.
  local snap_src_line
  snap_src_line="$(grep -F 'cs2|snap|' "$tmp/CarrierSnapshotContract.lean" | head -1 || true)"
  [ -n "$snap_src_line" ] ||
    setup_error "CS2: the fixture source has no snapshot record print line"
  if ! printf '%s\n' "$snap_src_line" | grep -q 'parkCount'; then
    setup_error "CS2: snapshot field detector control did not see parkCount in the snapshot print line" \
      "line: $snap_src_line"
  fi
  if printf '%s\n' "$snap_src_line" | grep -qE 'fired|busyNanos'; then
    assertion_failed "CS2: the snapshot print line names fired or busyNanos" "line: $snap_src_line"
  fi

  select_row '^cs2\|kind=' kind=plain
  local plain_kind="$ROW"
  check_eq "$plain_kind" "CS2 plain kind" isMetered "false"
  check_eq "$plain_kind" "CS2 plain kind" carriers "none"
  check_eq "$plain_kind" "CS2 plain kind" len "0"
  check_eq "$plain_kind" "CS2 plain kind" worker "0"
  check_eq "$plain_kind" "CS2 plain kind" tid "none"
  check_eq "$plain_kind" "CS2 plain kind" fired "none"
  check_eq "$plain_kind" "CS2 plain kind" busyNanos "none"

  select_row '^cs2\|kind=' kind=metered
  local metered_kind="$ROW"
  check_eq "$metered_kind" "CS2 metered kind" isMetered "true"
  check_eq "$metered_kind" "CS2 metered kind" carriers "some"
  check_eq "$metered_kind" "CS2 metered kind" len "1"
  check_eq "$metered_kind" "CS2 metered kind" worker "0"
  check_eq "$metered_kind" "CS2 metered kind" fired "1"
  check_nat "$metered_kind" "CS2 metered kind" tid busyNanos

  select_row '^cs2\|snap\|' kind=plain pass=1
  local p1="$ROW"
  select_row '^cs2\|snap\|' kind=plain pass=2
  local p2="$ROW"
  select_row '^cs2\|snap\|' kind=metered pass=1
  local m1="$ROW"
  select_row '^cs2\|snap\|' kind=metered pass=2
  local m2="$ROW"
  local row
  for row in "$p1" "$p2" "$m1" "$m2"; do
    check_eq "$row" "CS2 snapshot" worker "0"
    check_nat "$row" "CS2 snapshot" parkCount unparkCount queueDepth pinnedDepth
    check_no_key "$row" "CS2 snapshot" fired
    check_no_key "$row" "CS2 snapshot" busyNanos
  done
  for row in "$p1" "$p2"; do
    check_eq "$row" "CS2 plain snapshot" parkCount "0"
    check_eq "$row" "CS2 plain snapshot" unparkCount "0"
  done
  check_same_fields "$p1" "$p2" "CS2 plain snapshot reads" \
    worker parkCount unparkCount queueDepth pinnedDepth
  check_same_fields "$m1" "$m2" "CS2 metered snapshot reads" \
    worker parkCount unparkCount queueDepth pinnedDepth

  select_row '^cs2\|after\|' kind=plain
  local plain_after="$ROW"
  check_eq "$plain_after" "CS2 plain after" carriers "none"
  check_eq "$plain_after" "CS2 plain after" fired "none"
  check_eq "$plain_after" "CS2 plain after" busyNanos "none"

  select_row '^cs2\|after\|' kind=metered
  local metered_after="$ROW"
  check_eq "$metered_after" "CS2 metered after" carriers "some"
  check_eq "$metered_after" "CS2 metered after" fired "1"
  nat_field "$metered_kind" "CS2 metered kind" busyNanos
  local mt_busy="$NVAL"
  check_eq "$metered_after" "CS2 metered after" busyNanos "$mt_busy"
}

check_cs3() {
  validate_records '^cs3\|'
  local id
  for id in approx cadence independentReads notAtomic noClock noItemOverhead plainOnly \
    meteredCoexist parkUnparkAtomics noModelProof parkVsPoll; do
    select_line "^cs3\\|doc\\|$id=" "the doc record for $id"
    check_eq "$ROW" "CS3 doc $id" "$id" "1"
  done
  select_line '^cs3\|doc\|control=' "the doc detector control record"
  control_one "$ROW" "CS3 doc detector" control

  local check
  for check in boundarySites itemPathClean snapshotReadOnly; do
    select_line "^cs3\\|source\\|$check=" "the source record for $check"
    check_eq "$ROW" "CS3 source $check" "$check" "1"
  done
  for check in controlNotePark controlClock; do
    select_line "^cs3\\|source\\|$check=" "the source control record for $check"
    control_one "$ROW" "CS3 source detector" "$check"
  done

  select_line '^cs3\|run\|' "the CS3 behavior run record"
  local run_row="$ROW"
  check_eq "$run_row" "CS3 run" steps "3"
  check_eq "$run_row" "CS3 run" parkCount "0"
  check_eq "$run_row" "CS3 run" unparkCount "0"
  check_eq "$run_row" "CS3 run" queueDepth "0"
  check_eq "$run_row" "CS3 run" snapReads "3"
  check_eq "$run_row" "CS3 run" worker "0"
}

build_driver
run_caller

out="$tmp/records.out"
if [ "$scenario" = "CS3" ]; then
  emit_cs3_records >"$out"
  cat "$tmp/caller.out" >>"$out"
else
  cp "$tmp/caller.out" "$out"
fi

case "$scenario" in
  CS1) check_cs1 ;;
  CS2) check_cs2 ;;
  CS3) check_cs3 ;;
esac

printf 'carrier-snapshot-contract|%s|ok\n' "$scenario"
