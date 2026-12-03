#!/usr/bin/env bash
#
# Per-carrier loop contract. See tests/per-carrier-loop-contract.md.
#
# SC28 drives the public carrier capability — `Runtime.startCarriers`, `Executor.spawnInto`,
# `Runtime.awaitSignal` and `Carriers.loopObservations` — from a temporary native caller compiled
# against the library. The caller binds one unused loopback listener (no traffic), queues one
# one-shot `.sigterm` waiter in each worker's LIFO slot before the carriers exist, and holds a
# `Std.BaseMutex` gate that worker 1's waiter takes and releases before registering. Worker 0's
# waiter registers first; only after its signal resolves does the caller release the gate, so the
# two registrations stay serial. A queued waiter takes its worker's LIFO slot, queues a separate
# readiness successor back into the same slot, then submits its signal watch and suspends; the
# successor records the submission thread and signals a one-shot event. The caller waits on that
# event, then reads that carrier's own row until its completed poll count advances twice, and for the
# awaited result on a second event. It then publishes a ready marker by writing its pid into a pipe
# the shell fixture is blocked reading, and the fixture delivers one process signal per marker. The
# records the caller prints pair each submission thread with the loop row for the worker it was
# queued on.
#
# A failure before SC28's own Then — the library or the caller did not build, the caller did not
# run, a ready marker never appeared, the invocation outlived the watchdog, or the caller exited
# non-zero — is a setup error with exit 2. SC28's own Then that does not hold exits 1, including a
# missing, repeated or malformed row. The registration and result waits park on events and the
# two-advance poll wait is a read-only spin; no scenario action or assertion consumes elapsed time.
# The `timeout` wrapper is a watchdog only, and its expiry is a setup error, not the Then.
#
# SC29 checks the startup and ownership promise of `Runtime.runCarriers e 2`: one readiness task is
# queued in each worker's LIFO slot before the run, each records the thread it actually ran on and
# signals a one-shot event, and the program the entry runs awaits both before returning its sentinel.
# The caller then reads the full list `Carriers.loopObservations` returns and prints one record per row,
# in the capability's own order; each record's row worker index selects the fixture cell the readiness
# task queued on that worker recorded, so the record pairs the row with the task that actually ran there,
# and a row whose worker index has no such task prints `taskTid=none`. The list must be exactly the two
# rows for workers 0 and 1, each owned by its worker's own task thread, each reporting a positive count
# of returned bounded native polls on its own loop, with distinct native handles.
# SC29 starts no signal and binds no listener; the `timeout` wrapper is a watchdog only.
# A failure before SC29's own Then — the caller did not build, did not run, did not print the sentinel,
# exited non-zero, or outlived the watchdog — is a setup error with exit 2. After the sentinel is
# printed and the process exits 0, a missing, repeated, malformed or mismatched row is SC29's own Then
# and exits 1.
#
# SC30 observes the successful-completion return boundary of `Runtime.runCarriers e 2`: one readiness task
# is queued in each worker's LIFO slot before the run, each records the thread it actually ran on and signals
# a one-shot event, and the program the entry runs awaits both, publishes the calling process's tgid and the
# two readiness-task threads into the gate pipe, then holds at that gate. While the program is held there,
# the fixture probes both readiness-task threads with `tgkill(tgid, tid, 0)` and requires both live — the
# affirmative control. It then releases the gate, the program completes, `runCarriers` returns, and the caller
# publishes the caller's tgid, the same two readiness-task threads, and the ids `Carriers.tids` reports into
# the post-return pipe. The fixture holds the caller at a second event pipe while it probes every returned id
# with the same detector and requires each absent. The two returned ids must be exactly the two
# readiness-task ids. A failure before SC30's own Then — the caller did not build or run, published no gate or
# post-return record, exited non-zero, or outlived the watchdog — is a setup error with exit 2; a liveness or
# identity reading that does not hold is SC30's own Then and exits 1. No assertion consumes elapsed time: the
# two event pipes are what hold the caller at the gate and after the return, and the `timeout` wrapper is a
# watchdog only.
#
# Usage, from the repository root:
#   nix develop -c bash tests/per-carrier-loop-contract.sh SC28
#   nix develop -c bash tests/per-carrier-loop-contract.sh SC29
#   nix develop -c bash tests/per-carrier-loop-contract.sh SC30

set -uo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root" || {
  printf 'setup error: cannot enter %s\n' "$repo_root" >&2
  exit 2
}

readonly scenario="${1:-}"
case "$scenario" in
SC28)
  readonly then_text='SC28 Then: for each carrier, the signal task'"'"'s registration thread is that carrier row'"'"'s owner, the two carriers'"'"' native loop handles are distinct, both poll counts are positive, and both awaited results are SIGTERM (15)'
  ;;
SC29)
  readonly then_text='SC29 Then: the observation list has exactly one row for each of workers 0 and 1; each row'"'"'s owner is the thread id the readiness task queued on that row'"'"'s worker recorded, its poll count is positive, and the two rows'"'"' native handles differ'
  ;;
SC30)
  readonly then_text='SC30 Then: the two carrier thread ids runCarriers returns are the two readiness-task thread ids; the same tgkill liveness detector finds both readiness-task threads live while the program is held at the gate, and finds every returned carrier thread absent after the public call returns'
  ;;
*)
  printf 'setup error: usage: %s SC28|SC29|SC30\n' "$0" >&2
  exit 2
  ;;
esac

watchdog_seconds="${LEANIN_WATCHDOG:-300}"
build_watchdog="${LEANIN_BUILD_WATCHDOG:-1800}"
driver=""
run_pid=""
reader_pid=""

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

# bounded <command...> — run the invocation under the scenario watchdog.
bounded() {
  timeout "$watchdog_seconds" "$@"
}

# bounded_build <command...> — the build and link steps get their own, wider bound: they are setup,
# not the invocation whose wait the scenario watchdog bounds.
bounded_build() {
  timeout "$build_watchdog" "$@"
}

tmp="$(mktemp -d)" || {
  printf 'setup error: cannot create a temporary directory\n' >&2
  exit 2
}

cleanup() {
  if [ -n "$reader_pid" ] && kill -0 "$reader_pid" 2>/dev/null; then
    kill "$reader_pid" 2>/dev/null || true
    wait "$reader_pid" 2>/dev/null || true
  fi
  if [ -n "$run_pid" ] && kill -0 "$run_pid" 2>/dev/null; then
    kill "$run_pid" 2>/dev/null || true
    wait "$run_pid" 2>/dev/null || true
  fi
  rm -rf "$tmp"
}
trap cleanup EXIT

# tokens <record> — the |-separated fields of a record, one per line, the final line newline
# terminated so a `read` loop delivers the last field instead of stopping at EOF without it.
tokens() {
  printf '%s\n' "$1" | tr '|' '\n'
}

# field <key> <record> — print the value of the record's single `key=` field. Exits nonzero when the
# key is absent, repeated or empty, so a value is never bound from a neighbouring field, from a
# repeat of the key, or from the tail of a longer one.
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

# record_is <record> <field>... — true when <record> splits into exactly the named `key=value`
# fields, in that order, each nonempty and appearing once. An extra, missing, empty, reordered or
# duplicated field is rejected, so a near miss that keeps the expected tokens cannot pass.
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

# is_nat <value> — a decimal natural number, the only spelling the caller prints for a tid, handle
# or count.
is_nat() {
  case "$1" in
  '' | *[!0-9]*) return 1 ;;
  *) return 0 ;;
  esac
}

# strip_record_prefix <record> — the row without its `carrierLoop|` name, so `record_is` checks
# the fields the record promises and not the prefix's presence.
strip_record_prefix() {
  local rec="$1"
  printf '%s' "${rec#carrierLoop|}"
}

# thread_state <tgid> <tid> — the liveness detector: one `tgkill(tgid, tid, 0)` call from libc, the same
# call for every reading the SC30 run takes. Prints `live` when the call returns 0 and `absent` when it
# fails with ESRCH; any other errno means the probe itself could not be made, and exits 2.
thread_state() {
  python3 - "$1" "$2" <<'PY'
import ctypes, errno, os, sys

tgid = int(sys.argv[1])
tid = int(sys.argv[2])
try:
    libc = ctypes.CDLL("libc.so.6", use_errno=True)
except OSError:
    libc = ctypes.CDLL(None, use_errno=True)
if hasattr(libc, "tgkill"):
    tgkill = libc.tgkill
else:
    nr = {"x86_64": 234, "aarch64": 131}.get(os.uname().machine)
    if nr is None:
        sys.stderr.write("thread_state: no tgkill number for %s\n" % os.uname().machine)
        sys.exit(2)
    tgkill = lambda a, b, c: libc.syscall(nr, a, b, c)
ctypes.set_errno(0)
rc = tgkill(tgid, tid, 0)
if rc == 0:
    print("live")
    sys.exit(0)
e = ctypes.get_errno()
if e == errno.ESRCH:
    print("absent")
    sys.exit(0)
sys.stderr.write("thread_state: tgkill(%d,%d,0) failed: %s\n" % (tgid, tid, os.strerror(e)))
sys.exit(2)
PY
}

# rows_ok <record A> <record B> — the SC28 Then, as one detector over the two observation rows.
#
# Each row names the worker the waiter was queued on (`taskWorker`) and the worker its loop row
# reports (`worker`); the two must agree, and the two rows must cover workers 0 and 1. For each row
# the signal task's registration thread is bound to the row's own `owner=some:<tid>`; the native
# loop handles must differ; each poll count must be positive; and each awaited result must be the
# SIGTERM number. Every operand is read from its own field, so a row that repeats a field, omits
# one, or carries the expected tokens in the wrong relation is rejected.
rows_ok() {
  local raw0 raw1 rec0 rec1
  local tw0 w0 rt0 o0 h0 p0 s0
  local tw1 w1 rt1 o1 h1 p1 s1
  [ "$#" -eq 2 ] || return 1
  raw0="$1"
  raw1="$2"
  case "$raw0" in carrierLoop\|*) : ;; *) return 1 ;; esac
  case "$raw1" in carrierLoop\|*) : ;; *) return 1 ;; esac
  rec0="$(strip_record_prefix "$raw0")"
  rec1="$(strip_record_prefix "$raw1")"
  record_is "$rec0" taskWorker worker registerTid owner handle polls signal || return 1
  record_is "$rec1" taskWorker worker registerTid owner handle polls signal || return 1

  tw0="$(field taskWorker "$rec0")" || return 1
  w0="$(field worker "$rec0")" || return 1
  rt0="$(field registerTid "$rec0")" || return 1
  o0="$(field owner "$rec0")" || return 1
  h0="$(field handle "$rec0")" || return 1
  p0="$(field polls "$rec0")" || return 1
  s0="$(field signal "$rec0")" || return 1
  tw1="$(field taskWorker "$rec1")" || return 1
  w1="$(field worker "$rec1")" || return 1
  rt1="$(field registerTid "$rec1")" || return 1
  o1="$(field owner "$rec1")" || return 1
  h1="$(field handle "$rec1")" || return 1
  p1="$(field polls "$rec1")" || return 1
  s1="$(field signal "$rec1")" || return 1

  # The row belongs to the carrier the waiter was queued on.
  [ "$tw0" = "$w0" ] || return 1
  [ "$tw1" = "$w1" ] || return 1
  if [ "$w0" = "0" ] && [ "$w1" = "1" ]; then :; else
    if [ "$w0" = "1" ] && [ "$w1" = "0" ]; then :; else return 1; fi
  fi

  is_nat "$rt0" || return 1
  is_nat "$rt1" || return 1
  is_nat "$h0" || return 1
  is_nat "$h1" || return 1
  is_nat "$p0" || return 1
  is_nat "$p1" || return 1
  [ "$rt0" -gt 0 ] || return 1
  [ "$rt1" -gt 0 ] || return 1
  [ "$p0" -gt 0 ] || return 1
  [ "$p1" -gt 0 ] || return 1

  # The registration thread is the row's owner: the same loop adopted and drove the watch.
  [ "$o0" = "some:$rt0" ] || return 1
  [ "$o1" = "some:$rt1" ] || return 1
  # Two carriers cannot own one native loop context.
  [ "$h0" != "$h1" ] || return 1
  # A one-shot `.sigterm` resolved with SIGTERM's number.
  [ "$s0" = "15" ] || return 1
  [ "$s1" = "15" ] || return 1
  return 0
}

# run_rows_ok <record>... — the SC29 Then, as one detector over every observation row the capability
# returned.
#
# Each record is one element of the full list, in the order the capability reported it; it carries the
# worker index read from that row, the thread id of the readiness task queued on that worker (or `none`
# when that index has no such task), the row's owner, its native handle, and that loop's completed
# poll count. The list must hold exactly two records covering workers 0 and 1 once each; for each
# record `owner` must be `some:<taskTid>`, so the row's owner is the thread of the task queued on the
# worker the row itself names; each poll count must be positive, so a bounded native-poll call returned
# on that owner-bound loop; and the two native handles must differ. Every operand is read from its own
# field, so a row that repeats a field, omits one, or carries the expected tokens in the wrong relation
# is rejected.
run_rows_ok() {
  local raw0 raw1 rec0 rec1
  local w0 tt0 o0 h0 p0
  local w1 tt1 o1 h1 p1
  [ "$#" -eq 2 ] || return 1
  raw0="$1"
  raw1="$2"
  case "$raw0" in carrierRun\|*) : ;; *) return 1 ;; esac
  case "$raw1" in carrierRun\|*) : ;; *) return 1 ;; esac
  rec0="${raw0#carrierRun|}"
  rec1="${raw1#carrierRun|}"
  record_is "$rec0" worker taskTid owner handle polls || return 1
  record_is "$rec1" worker taskTid owner handle polls || return 1

  w0="$(field worker "$rec0")" || return 1
  tt0="$(field taskTid "$rec0")" || return 1
  o0="$(field owner "$rec0")" || return 1
  h0="$(field handle "$rec0")" || return 1
  p0="$(field polls "$rec0")" || return 1
  w1="$(field worker "$rec1")" || return 1
  tt1="$(field taskTid "$rec1")" || return 1
  o1="$(field owner "$rec1")" || return 1
  h1="$(field handle "$rec1")" || return 1
  p1="$(field polls "$rec1")" || return 1

  # The complete list covers the two carriers once each: no missing, repeated or extra row.
  if [ "$w0" = "0" ] && [ "$w1" = "1" ]; then :; else
    if [ "$w0" = "1" ] && [ "$w1" = "0" ]; then :; else return 1; fi
  fi

  is_nat "$tt0" || return 1
  is_nat "$tt1" || return 1
  is_nat "$h0" || return 1
  is_nat "$h1" || return 1
  is_nat "$p0" || return 1
  is_nat "$p1" || return 1
  [ "$tt0" -gt 0 ] || return 1
  [ "$tt1" -gt 0 ] || return 1

  # The thread that ran the readiness task queued on the row's own worker owns the loop it reports.
  [ "$o0" = "some:$tt0" ] || return 1
  [ "$o1" = "some:$tt1" ] || return 1
  # Each owner-bound loop has completed a native poll of its own context.
  [ "$p0" -gt 0 ] || return 1
  [ "$p1" -gt 0 ] || return 1
  # Two carriers cannot own one native loop context.
  [ "$h0" != "$h1" ] || return 1
  return 0
}

# stopped_ok <gate0> <gate1> <taskTid0> <taskTid1> <returned> <after0> <after1> — the SC30 Then.
#
# `gate0` and `gate1` are the liveness readings of the two readiness-task threads taken while the program was
# held at the gate; `returned` is the comma-separated list of thread ids `Carriers.tids` reported after the
# public call returned; `after0` and `after1` are the readings of the two returned ids taken after that return
# and before the caller's cleanup. The two readiness-task ids must be distinct positive thread ids; the
# returned list must hold exactly two distinct ids whose set is the two readiness-task ids; both
# readiness-task threads must have been `live` at the gate; and both returned ids must be `absent` afterwards.
# Every operand is read from its own record field or its own probe, so a reading that carries the expected
# tokens in the wrong relation is rejected.
stopped_ok() {
  local gate0="$1" gate1="$2" t0="$3" t1="$4" returned="$5" after0="$6" after1="$7"
  local r0 r1
  is_nat "$t0" || return 1
  is_nat "$t1" || return 1
  [ "$t0" -gt 0 ] || return 1
  [ "$t1" -gt 0 ] || return 1
  # Two readiness tasks ran on two distinct carrier threads.
  [ "$t0" != "$t1" ] || return 1
  r0="${returned%%,*}"
  case "$returned" in
  *,*) r1="${returned#*,}" ;;
  *) return 1 ;;
  esac
  case "$r1" in
  *[,]*) return 1 ;;
  esac
  is_nat "$r0" || return 1
  is_nat "$r1" || return 1
  [ "$r0" -gt 0 ] || return 1
  [ "$r1" -gt 0 ] || return 1
  [ "$r0" != "$r1" ] || return 1
  # The returned ids are exactly the two readiness-task threads, in either reported order.
  if ! { [ "$r0" = "$t0" ] && [ "$r1" = "$t1" ]; }; then
    if ! { [ "$r0" = "$t1" ] && [ "$r1" = "$t0" ]; }; then return 1; fi
  fi
  # The affirmative control and the post-return reading, each from its own probe.
  [ "$gate0" = "live" ] && [ "$gate1" = "live" ] || return 1
  [ "$after0" = "absent" ] && [ "$after1" = "absent" ] || return 1
  return 0
}

# --- the caller fixture ——————————————————————————————————————————————————————————————————————

driver_source_sc28() {
  cat >"$1" <<'LEAN'
module

import LeanIn

open LeanIn

/-- How an owner thread is printed: `some:<tid>` or `none`. -/
private def ownerText : Option Nat → String
  | some tid => "some:" ++ toString tid
  | none     => "none"

private def someNatText : Option Nat → String
  | some n => toString n
  | none   => "none"

private def someIntText : Option Int → String
  | some n => toString n
  | none   => "none"

/-- The observation row for one worker, if the capability reports it. -/
private def rowFor (rows : List Runtime.CarrierLoopObservation) (worker : Nat) :
    Option Runtime.CarrierLoopObservation :=
  rows.find? (fun row => row.workerIndex == worker)

private def pollCountOf (rows : List Runtime.CarrierLoopObservation) (worker : Nat) : IO Nat := do
  match rowFor rows worker with
  | some row => return row.pollCount
  | none => throw (IO.userError s!"per-carrier loop: no observation row for worker {worker}")

/-- A one-shot event: a flag under a lock and a condition variable to park on. A signal sets the
flag and wakes every waiter under the same lock the waiter re-checks it under, so a signal is never
lost and a wait costs no poll and no delay. -/
private structure Event where
  state : Std.Mutex Bool
  cv    : Std.Condvar

private def Event.new : IO Event := do
  return { state := ← Std.Mutex.new false, cv := ← Std.Condvar.new }

private def Event.signal (ev : Event) : IO Unit := do
  ev.state.atomically do
    set true
    ev.cv.notifyAll

/-- Block until signalled: the waiter parks on the event and its predicate is re-checked under the
event's own lock, so no signal is missed. -/
private def Event.wait (ev : Event) : IO Unit := do
  ev.state.atomicallyOnce ev.cv (pred := do return (← get)) (k := pure ())

/-- Wait, by the registration event, for the readiness successor on this carrier to record the
thread the watch was submitted from. The event is signalled after the cell is written, so the read
below cannot see a missing value. -/
private def awaitRegistration (ev : Event) (cell : Std.Mutex (Option Nat)) : IO Nat := do
  Event.wait ev
  match ← cell.atomically do pure (← get) with
  | some tid => return tid
  | none =>
      throw (IO.userError "per-carrier loop: the registration event fired without a thread id")

/-- Wait, by reading the capability alone, until the worker's own row reports `advances` completed
poll counts above `before`. The read loop has no delay and no bound of its own: the carrier loop
under test is the only thing that moves the count, the `before` reading is taken after the readiness
successor recorded the submission thread, and the invocation's watchdog reports a hang as a setup
error. Two completed advances are required: a poll that began before the watch was submitted can
complete first, and the second advance then completes a poll that began after the submission and
applied it. -/
private def awaitPollAdvances (c : Runtime.Carriers 256) (worker : Nat) (before advances : Nat) :
    IO Unit := do
  let target := before + advances
  let mut seen := before
  while seen < target do
    let rows ← c.loopObservations
    seen ← pollCountOf rows worker

/-- Wait, by the result event, for the awaited signal value. The cell is written before the event is
signalled. -/
private def awaitSignalResult (ev : Event) (cell : Std.Mutex (Option Int)) : IO Int := do
  Event.wait ev
  match ← cell.atomically do pure (← get) with
  | some value => return value
  | none =>
      throw (IO.userError "per-carrier loop: the result event fired without a value")

public def main (args : List String) : IO UInt32 := do
  let dir := args.headD "."
  IO.println "per-carrier loop contract driver"
  let hooks ← Runtime.Hooks.new
  let e ← Sched.Executor.new LeanIn.Task.Item 256 2
  -- An unused loopback listener: no traffic. On the legacy path its bind starts the default
  -- context's pump, so a signal routed through the default context still has a driver.
  let _ ← Runtime.Listener.bind (Runtime.loopback 0)
  let reg0 ← Std.Mutex.new (none : Option Nat)
  let res0 ← Std.Mutex.new (none : Option Int)
  let reg1 ← Std.Mutex.new (none : Option Nat)
  let res1 ← Std.Mutex.new (none : Option Int)
  let regEv0 ← Event.new
  let resEv0 ← Event.new
  let regEv1 ← Event.new
  let resEv1 ← Event.new

  -- Held by the caller until worker 0's signal has resolved. Worker 1's queued task blocks acquiring it, so
  -- the legacy path's single default signal waiter still serves the two waits one after the other.
  let gate ← Std.BaseMutex.new
  Std.BaseMutex.lock gate
  let gateHeld ← IO.mkRef true

  -- One queued item per worker. Once it has been taken from that worker's LIFO slot it queues a separate
  -- readiness successor back into the same slot, submits its one-shot SIGTERM watch, and suspends; the
  -- successor records the thread the submission ran on and signals the registration event. Worker 1 first
  -- takes and releases the caller's gate, so it registers only after worker 0's wait resolved.
  let body (worker : Nat) (gate : Option Std.BaseMutex) (registered : Std.Mutex (Option Nat))
      (registration : Event) (result : Std.Mutex (Option Int)) (resolved : Event) :
      LeanIn.Task.Async Unit := do
    match gate with
    | some g =>
        let _ ← LeanIn.Task.Async.ofIO (Std.BaseMutex.lock g)
        let _ ← LeanIn.Task.Async.ofIO (Std.BaseMutex.unlock g)
    | none => pure ()
    -- The waiter has been taken, so this worker's LIFO slot is empty. Queue the readiness successor there
    -- before submitting the watch: the slot is owner-local and is never stolen, so the same worker takes
    -- this successor only after `awaitSignal` has submitted the watch and suspended.
    let readinessCancel ← LeanIn.Task.Async.ofIO LeanIn.Task.Cancel.new
    let readiness : LeanIn.Task.Async Unit := do
      let tid ← LeanIn.Task.Async.ofIO IO.getTID
      let _ ← LeanIn.Task.Async.ofIO
        (registered.atomically do set (some tid.toNat) : IO Unit)
      let _ ← LeanIn.Task.Async.ofIO (Event.signal registration)
      pure ()
    let _ ← LeanIn.Task.Async.ofIO <|
      e.spawnInto worker
        (LeanIn.Task.Item.ofIndexed (some readinessCancel)
          (Runtime.fired readinessCancel e readiness (fun _ _ => pure ())))
    let value ← Runtime.awaitSignal hooks .sigterm false
    let _ ← LeanIn.Task.Async.ofIO
      (result.atomically do set (some value) : IO Unit)
    let _ ← LeanIn.Task.Async.ofIO (Event.signal resolved)
    pure ()

  -- Place each task in its own worker's LIFO slot before the carriers exist. The slot is owner-local and is
  -- never stolen, so the worker takes this task on its first take; a submit after a worker parks owes no wake
  -- and could leave the waiter parked.
  let queueOn (worker : Nat) (gate : Option Std.BaseMutex)
      (registered : Std.Mutex (Option Nat)) (registration : Event)
      (result : Std.Mutex (Option Int)) (resolved : Event) : IO Unit := do
    let cancel ← LeanIn.Task.Cancel.new
    let item := LeanIn.Task.Item.ofIndexed (some cancel)
      (Runtime.fired cancel e (body worker gate registered registration result resolved)
        (fun _ _ => pure ()))
    e.spawnInto worker item

  queueOn 0 none reg0 regEv0 res0 resEv0
  queueOn 1 (some gate) reg1 regEv1 res1 resEv1
  let c ← Runtime.startCarriers e 2

  -- The ready marker is this process's pid written into a pipe the fixture is blocked reading: the write
  -- blocks until the fixture's read is open, and the fixture's read returns as soon as the line is
  -- written. That read is the fixture's signal to deliver SIGTERM to this process.
  let writeMarker (n : Nat) : IO Unit := do
    IO.FS.writeFile (dir ++ "/ready-" ++ toString n) (toString (← IO.Process.getPID) ++ "\n")

  -- One serial waiter: wait for the readiness successor to record the submission thread, wait for its own
  -- row's completed poll count to advance twice (so a poll began after the watch submission and applied it),
  -- publish the marker the shell answers with SIGTERM, and wait for the result event.
  let awaitOne (worker : Nat) (registered : Std.Mutex (Option Nat))
      (registration : Event) (result : Std.Mutex (Option Int)) (resolved : Event)
      (marker : Nat) : IO Unit := do
    let _ ← awaitRegistration registration registered
    let before ← do
      let rows ← c.loopObservations
      pollCountOf rows worker
    awaitPollAdvances c worker before 2
    writeMarker marker
    let _ ← awaitSignalResult resolved result

  let emit (rows : List Runtime.CarrierLoopObservation) (worker : Nat)
      (registered : Std.Mutex (Option Nat)) (result : Std.Mutex (Option Int)) : IO Unit := do
    match rowFor rows worker with
    | none => IO.println s!"carrierLoopMissing|worker={worker}"
    | some row =>
        let tid ← registered.atomically do pure (← get)
        let sig ← result.atomically do pure (← get)
        IO.println s!"carrierLoop|taskWorker={worker}|worker={row.workerIndex}|registerTid={someNatText tid}|owner={ownerText row.ownerTid}|handle={row.nativeHandle}|polls={row.pollCount}|signal={someIntText sig}"

  try
    awaitOne 0 reg0 regEv0 res0 resEv0 0
    -- Release worker 1's queued task: it takes the gate, releases it, and registers its own waiter.
    Std.BaseMutex.unlock gate
    gateHeld.set false
    awaitOne 1 reg1 regEv1 res1 resEv1 1
    -- Read both rows while both carriers are live: the stop and join below are cleanup only.
    let rows ← c.loopObservations
    emit rows 0 reg0 res0
    emit rows 1 reg1 res1
    return 0
  finally
    -- A failure before worker 1 passed the gate leaves its carrier blocked on it. Release it here, before the
    -- stop and join, so the fixture reports the failure rather than wedging in its own cleanup.
    if ← gateHeld.get then
      Std.BaseMutex.unlock gate
      gateHeld.set false
    c.stop
    try
      c.join
    finally
      LeanIn.Runtime.Io.stop
LEAN
}

# --- the SC29 caller: the public parallel entry, with one readiness task per worker ——————————

driver_source_sc29() {
  cat >"$1" <<'LEAN'
module

import LeanIn

open LeanIn

/-- How an owner thread is printed: `some:<tid>` or `none`. -/
private def ownerText : Option Nat → String
  | some tid => "some:" ++ toString tid
  | none     => "none"

/-- A one-shot readiness event: a flag under a lock and a condition variable to park on. A signal
sets the flag and wakes every waiter under the same lock the waiter re-checks it under, so a signal
is never lost and a wait costs no poll and no delay. -/
private structure Event where
  state : Std.Mutex Bool
  cv    : Std.Condvar

private def Event.new : IO Event := do
  return { state := ← Std.Mutex.new false, cv := ← Std.Condvar.new }

private def Event.signal (ev : Event) : IO Unit := do
  ev.state.atomically do
    set true
    ev.cv.notifyAll

/-- Block until signalled: the waiter parks on the event and its predicate is re-checked under the
event's own lock, so no signal is missed. -/
private def Event.wait (ev : Event) : IO Unit := do
  ev.state.atomicallyOnce ev.cv (pred := do return (← get)) (k := pure ())

public def main (_args : List String) : IO UInt32 := do
  IO.println "per-carrier loop contract driver"
  let e ← Sched.Executor.new LeanIn.Task.Item 256 2
  let ready0 ← Event.new
  let ready1 ← Event.new
  let cell0 ← Std.Mutex.new (none : Option Nat)
  let cell1 ← Std.Mutex.new (none : Option Nat)
  -- One readiness task per worker. It records the thread it actually ran on, then signals its own
  -- event; the program the entry runs does not return until both have run.
  let readiness (recorded : Std.Mutex (Option Nat)) (ev : Event) :
      LeanIn.Task.Async Unit := do
    let tid ← LeanIn.Task.Async.ofIO IO.getTID
    let _ ← LeanIn.Task.Async.ofIO
      (recorded.atomically do set (some tid.toNat) : IO Unit)
    let _ ← LeanIn.Task.Async.ofIO (Event.signal ev)
    pure ()
  -- Place each readiness task in its own worker's LIFO slot before the carriers exist. The slot is
  -- owner-local and is never stolen, so each worker runs its own task before any shared work.
  let queueOn (worker : Nat) (recorded : Std.Mutex (Option Nat)) (ev : Event) : IO Unit := do
    let cancel ← LeanIn.Task.Cancel.new
    let item := LeanIn.Task.Item.ofIndexed (some cancel)
      (Runtime.fired cancel e (readiness recorded ev) (fun _ _ => pure ()))
    e.spawnInto worker item
  queueOn 0 cell0 ready0
  queueOn 1 cell1 ready1
  -- The program the entry runs: await both readiness events, then return a sentinel. It keeps the
  -- observations from being read until both carriers have taken their own readiness task; the
  -- sentinel is a completion guard, not an outcome of this scenario.
  let program : LeanIn.Task.Async Nat := do
    let _ ← LeanIn.Task.Async.ofIO (Event.wait ready0)
    let _ ← LeanIn.Task.Async.ofIO (Event.wait ready1)
    pure 424242
  let (c, sentinel) ← Runtime.runCarriers e 2 program
  IO.println s!"carrierRunSentinel={sentinel}"
  let rows ← c.loopObservations
  -- One record per row of the full observation list, in the order the capability reports them. The
  -- row's own worker index selects the cell the readiness task queued on that worker recorded: the
  -- record's `taskTid` is the thread that task actually ran on, or `none` when no task was queued on
  -- that index. Every row is emitted, so an extra or unexpected row is visible to the shell's
  -- complete-list assertion instead of being dropped by a positional read.
  let cellFor (worker : Nat) : Option (Std.Mutex (Option Nat)) :=
    match worker with
    | 0 => some cell0
    | 1 => some cell1
    | _ => none
  let taskTidText (worker : Nat) : IO String := do
    match cellFor worker with
    | none => return "none"
    | some recorded =>
        match ← recorded.atomically do pure (← get) with
        | some tid => return toString tid
        | none => return "none"
  for row in rows do
    let tidText ← taskTidText row.workerIndex
    IO.println s!"carrierRun|worker={row.workerIndex}|taskTid={tidText}|owner={ownerText row.ownerTid}|handle={row.nativeHandle}|polls={row.pollCount}"
  -- Cleanup only: SC29 asserts nothing about the stop and join.
  c.stop
  try
    c.join
  finally
    LeanIn.Runtime.Io.stop
  return 0
LEAN
}

# --- the SC30 caller: the public parallel entry, held at a fixture-controlled event pipe ————————

driver_source_sc30() {
  cat >"$1" <<'LEAN'
module

import LeanIn

open LeanIn

/-- A one-shot readiness event: a flag under a lock and a condition variable to park on. A signal
sets the flag and wakes every waiter under the same lock the waiter re-checks it under, so a signal
is never lost and a wait costs no poll and no delay. -/
private structure Event where
  state : Std.Mutex Bool
  cv    : Std.Condvar

private def Event.new : IO Event := do
  return { state := ← Std.Mutex.new false, cv := ← Std.Condvar.new }

private def Event.signal (ev : Event) : IO Unit := do
  ev.state.atomically do
    set true
    ev.cv.notifyAll

/-- Block until signalled: the waiter parks on the event and its predicate is re-checked under the
event's own lock, so no signal is missed. -/
private def Event.wait (ev : Event) : IO Unit := do
  ev.state.atomicallyOnce ev.cv (pred := do return (← get)) (k := pure ())

/-- The thread a readiness task recorded, or a failure: a missing value would otherwise be published
as a thread id that no probe is about. -/
private def recordedTid (cell : Std.Mutex (Option Nat)) : IO Nat := do
  match ← cell.atomically do pure (← get) with
  | some tid => return tid
  | none =>
      throw (IO.userError "per-carrier loop: a readiness task did not record its thread")

public def main (args : List String) : IO UInt32 := do
  let dir := args.headD "."
  IO.println "per-carrier loop contract driver"
  let e ← Sched.Executor.new LeanIn.Task.Item 256 2
  let ready0 ← Event.new
  let ready1 ← Event.new
  let cell0 ← Std.Mutex.new (none : Option Nat)
  let cell1 ← Std.Mutex.new (none : Option Nat)
  -- One readiness task per worker. It records the thread it actually ran on — the carrier thread — and
  -- signals its own event; the program the entry runs does not return until both have run.
  let readiness (recorded : Std.Mutex (Option Nat)) (ev : Event) :
      LeanIn.Task.Async Unit := do
    let tid ← LeanIn.Task.Async.ofIO IO.getTID
    let _ ← LeanIn.Task.Async.ofIO
      (recorded.atomically do set (some tid.toNat) : IO Unit)
    let _ ← LeanIn.Task.Async.ofIO (Event.signal ev)
    pure ()
  -- Place each readiness task in its own worker's LIFO slot before the carriers exist. The slot is
  -- owner-local and is never stolen, so each worker runs its own task before any shared work.
  let queueOn (worker : Nat) (recorded : Std.Mutex (Option Nat)) (ev : Event) : IO Unit := do
    let cancel ← LeanIn.Task.Cancel.new
    let item := LeanIn.Task.Item.ofIndexed (some cancel)
      (Runtime.fired cancel e (readiness recorded ev) (fun _ _ => pure ()))
    e.spawnInto worker item
  queueOn 0 cell0 ready0
  queueOn 1 cell1 ready1
  -- What the program publishes while it is held at the gate: the calling process's tgid and the two
  -- readiness-task threads, which are the carrier threads that ran them.
  let publishGate : IO Unit := do
    let tgid ← IO.Process.getPID
    let tid0 ← recordedTid cell0
    let tid1 ← recordedTid cell1
    IO.FS.writeFile (dir ++ "/gate")
      s!"carrierGate|tgid={tgid}|taskTid0={tid0}|taskTid1={tid1}\n"
  -- The program: await both readiness tasks, publish them, then hold at the event pipe the fixture
  -- controls. The write blocks until the fixture reads, and the read blocks until the fixture writes, so
  -- the program is held at a gate the fixture can observe both carrier threads through.
  let program : LeanIn.Task.Async Nat := do
    let _ ← LeanIn.Task.Async.ofIO (Event.wait ready0)
    let _ ← LeanIn.Task.Async.ofIO (Event.wait ready1)
    let _ ← LeanIn.Task.Async.ofIO publishGate
    let _ ← LeanIn.Task.Async.ofIO (IO.FS.readFile (dir ++ "/release"))
    pure 424242
  let (c, sentinel) ← Runtime.runCarriers e 2 program
  -- The public call has returned. Publish the ids it reports, then hold this process at the second event
  -- pipe so the fixture can read those threads' liveness before this process's cleanup stops them.
  let tids ← c.tids
  let returned := String.intercalate "," (tids.map (fun tid => toString tid.toNat))
  let _ ← do
    let tgid ← IO.Process.getPID
    let tid0 ← recordedTid cell0
    let tid1 ← recordedTid cell1
    IO.FS.writeFile (dir ++ "/post")
      s!"carrierStopped|tgid={tgid}|taskTid0={tid0}|taskTid1={tid1}|returnedTids={returned}\n"
  let _ ← IO.FS.readFile (dir ++ "/resume")
  -- Cleanup only: the Then's liveness readings were taken while this process was held above.
  c.stop
  try
    c.join
  finally
    LeanIn.Runtime.Io.stop
  IO.println s!"carrierRunSentinel={sentinel}"
  return 0
LEAN
}

# driver_source <path> — emit the caller source for this scenario.
driver_source() {
  case "$scenario" in
  SC28) driver_source_sc28 "$1" ;;
  SC29) driver_source_sc29 "$1" ;;
  SC30) driver_source_sc30 "$1" ;;
  esac
}

# build_driver — build the executable whose link response the caller links against, drop that
# executable's own root object, compile the caller, and link it with the shim.
build_driver() {
  local rsp="$repo_root/.lake/build/bin/controls.rsp"
  local link="$tmp/link.rsp" obj name

  bounded_build lake build controls >"$tmp/build.log" 2>&1 ||
    setup_error "the controls executable did not build" "$(tail -n 20 "$tmp/build.log")"
  [ -f "$rsp" ] ||
    setup_error "missing link response file: $rsp" "run: nix develop -c lake build controls"
  grep -v 'LeanIn/Exe/Controls\.c\.o\.export' "$rsp" >"$link" ||
    setup_error "could not read the link response file: $rsp"
  for name in Runtime/Basic Runtime/Io Runtime/Multi Runtime/Leaf Runtime/Clock Runtime/Time \
    Task/Basic Task/Send Task/Error Sched/Basic Sched/Executor; do
    if ! grep -q "LeanIn/$name\.c\.o\.export" "$link"; then
      obj="$repo_root/.lake/build/ir/LeanIn/$name.c.o.export"
      [ -f "$obj" ] ||
        setup_error "the $name object is absent from the link response and the build tree" "$obj"
      printf '"%s"\n' "$obj" >>"$link"
    fi
  done

  driver_source "$tmp/PerCarrierLoopContract.lean"
  bounded_build lake env lean --stdin -c "$tmp/PerCarrierLoopContract.c" \
    <"$tmp/PerCarrierLoopContract.lean" >"$tmp/lean.log" 2>&1 ||
    setup_error "the scenario caller did not compile" "$(tail -n 40 "$tmp/lean.log")"
  [ -s "$tmp/PerCarrierLoopContract.c" ] || setup_error "the scenario caller produced no C output"
  bounded_build lake env leanc -o "$tmp/perCarrierLoopDriver" "$tmp/PerCarrierLoopContract.c" "@$link" \
    >"$tmp/link.log" 2>&1 ||
    setup_error "the scenario caller did not link" "$(tail -n 30 "$tmp/link.log")"
  [ -x "$tmp/perCarrierLoopDriver" ] || setup_error "the scenario caller was not produced"
  driver="$tmp/perCarrierLoopDriver"
}

# wait_marker <fifo> <capture> <pid> — wait for the caller to publish its ready marker, as an event: a
# blocking read of the marker pipe returns the moment the caller writes, and returns end-of-file if
# the caller exits without writing. The reader runs as its own job and this wait returns on whichever
# finishes first, so a caller that dies before writing is reported rather than waited on. No poll and
# no delay: the read parks. Returns 1 when the caller exited before publishing the marker and 2 when
# the marker could not be read.
wait_marker() {
  local fifo="$1" capture="$2" pid="$3"
  rm -f "$capture"
  ( cat "$fifo" >"$capture" ) &
  reader_pid=$!
  wait -n "$pid" "$reader_pid" 2>/dev/null || true
  if ! kill -0 "$pid" 2>/dev/null; then
    kill "$reader_pid" 2>/dev/null || true
    wait "$reader_pid" 2>/dev/null || true
    reader_pid=""
    return 1
  fi
  wait "$reader_pid" 2>/dev/null || true
  reader_pid=""
  [ -s "$capture" ] || return 2
  return 0
}

# --- the controls, in this invocation ————————————————————————————————————————————————————————
#
# The Then detector is exercised on a well-formed pair built from the record syntax alone and on
# near misses it must reject. A control that does not hold is a fixture defect, reported as a setup
# error separately from the scenario's Then.
if [ "$scenario" = "SC28" ]; then
row_ok0="carrierLoop|taskWorker=0|worker=0|registerTid=101|owner=some:101|handle=9001|polls=4|signal=15"
row_ok1="carrierLoop|taskWorker=1|worker=1|registerTid=202|owner=some:202|handle=9002|polls=5|signal=15"
rows_ok "$row_ok0" "$row_ok1" ||
  setup_error "SC28: the row detector rejected a well-formed pair" \
    "row A: [$row_ok0]" "row B: [$row_ok1]"
rows_ok "$row_ok1" "$row_ok0" ||
  setup_error "SC28: the row detector rejected the well-formed pair in the other order"
! rows_ok "carrierLoop|taskWorker=0|worker=0|registerTid=101|owner=some:999|handle=9001|polls=4|signal=15" "$row_ok1" ||
  setup_error "SC28: the row detector accepted an owner that is not the registration thread"
! rows_ok "$row_ok0" "carrierLoop|taskWorker=1|worker=1|registerTid=202|owner=some:202|handle=9001|polls=5|signal=15" ||
  setup_error "SC28: the row detector accepted one native handle for both carriers"
! rows_ok "carrierLoop|taskWorker=0|worker=0|registerTid=101|owner=some:101|handle=9001|polls=0|signal=15" "$row_ok1" ||
  setup_error "SC28: the row detector accepted a poll count of zero"
! rows_ok "$row_ok0" "carrierLoop|taskWorker=1|worker=1|registerTid=202|owner=some:202|handle=9002|polls=5|signal=none" ||
  setup_error "SC28: the row detector accepted an awaited result that is not SIGTERM"
! rows_ok "carrierLoop|taskWorker=1|worker=0|registerTid=101|owner=some:101|handle=9001|polls=4|signal=15" "$row_ok1" ||
  setup_error "SC28: the row detector accepted a row that does not belong to its queued worker"
! rows_ok "$row_ok0" ||
  setup_error "SC28: the row detector accepted a single row"
printf 'SC28 control: rejected an owner mismatch, one shared handle, a zero poll count, a non-SIGTERM result, and a mislabelled worker\n'
elif [ "$scenario" = "SC29" ]; then
run_ok0="carrierRun|worker=0|taskTid=101|owner=some:101|handle=9001|polls=4"
run_ok1="carrierRun|worker=1|taskTid=202|owner=some:202|handle=9002|polls=5"
run_rows_ok "$run_ok0" "$run_ok1" ||
  setup_error "SC29: the row detector rejected a well-formed pair" \
    "row A: [$run_ok0]" "row B: [$run_ok1]"
run_rows_ok "$run_ok1" "$run_ok0" ||
  setup_error "SC29: the row detector rejected the well-formed pair in the other order"
! run_rows_ok "carrierRun|worker=0|taskTid=101|owner=some:999|handle=9001|polls=4" "$run_ok1" ||
  setup_error "SC29: the row detector accepted an owner that is not the readiness task's thread"
! run_rows_ok "carrierRun|worker=0|taskTid=101|owner=some:101|handle=9001|polls=4|extra=0" "$run_ok1" ||
  setup_error "SC29: the row detector accepted a record carrying an extra field"
! run_rows_ok "$run_ok0" "carrierRun|worker=1|taskTid=202|owner=some:202|handle=9001|polls=5" ||
  setup_error "SC29: the row detector accepted one native handle for both carriers"
! run_rows_ok "$run_ok0" "carrierRun|worker=1|taskTid=202|owner=some:202|handle=9002|polls=0" ||
  setup_error "SC29: the row detector accepted a loop that completed no poll"
! run_rows_ok "carrierRun|worker=2|taskTid=none|owner=none|handle=9001|polls=1" "$run_ok1" ||
  setup_error "SC29: the row detector accepted a row whose worker has no readiness task"
! run_rows_ok "$run_ok0" "carrierRun|worker=0|taskTid=101|owner=some:101|handle=9002|polls=4" ||
  setup_error "SC29: the row detector accepted a pair that repeats one worker"
! run_rows_ok "$run_ok0" "$run_ok1" "carrierRun|worker=1|taskTid=202|owner=some:202|handle=9003|polls=5" ||
  setup_error "SC29: the row detector accepted an extra observation row"
! run_rows_ok "$run_ok0" ||
  setup_error "SC29: the row detector accepted a single row"
printf 'SC29 control: rejected an owner mismatch, an extra field, one shared handle, a zero poll count, a worker with no readiness task, a repeated worker, an extra observation row, and a single row\n'
else
# The liveness detector is exercised on this shell's own thread, which is live, and on a thread id no
# process can hold, which is absent, so a broken detector is reported as a fixture defect rather than as
# a reading of the scenario.
[ "$(thread_state "$$" "$$")" = live ] ||
  setup_error "SC30: the liveness detector did not report this shell's own thread live"
[ "$(thread_state "$$" "999999999")" = absent ] ||
  setup_error "SC30: the liveness detector did not report an impossible thread id absent"

stopped_ok live live 101 202 "101,202" absent absent ||
  setup_error "SC30: the Then detector rejected well-formed readings"
stopped_ok live live 101 202 "202,101" absent absent ||
  setup_error "SC30: the Then detector rejected the well-formed readings in the other returned order"
! stopped_ok absent live 101 202 "101,202" absent absent ||
  setup_error "SC30: the Then detector accepted a readiness thread that was not live at the gate"
! stopped_ok live live 101 202 "101,202" live absent ||
  setup_error "SC30: the Then detector accepted a returned carrier thread that was still live"
! stopped_ok live live 101 202 "101,202,303" absent absent ||
  setup_error "SC30: the Then detector accepted an extra returned thread id"
! stopped_ok live live 101 202 "101,303" absent absent ||
  setup_error "SC30: the Then detector accepted a returned id that is not a readiness-task thread"
! stopped_ok live live 101 101 "101,101" absent absent ||
  setup_error "SC30: the Then detector accepted one thread id reported twice"
printf 'SC30 control: the liveness detector read a live and an absent thread; the Then detector rejected a gate thread that was not live, a returned thread still live, an extra returned id, a returned id that is not a readiness-task thread, and one id reported twice\n'
fi

build_driver

if [ "$scenario" = "SC28" ]; then
outfile="$tmp/driver.out"
mkfifo "$tmp/ready-0" "$tmp/ready-1" ||
  setup_error "cannot create the ready-marker event pipes in $tmp"
bounded "$driver" "$tmp" >"$outfile" 2>&1 &
run_pid=$!

if ! wait_marker "$tmp/ready-0" "$tmp/pid-0" "$run_pid"; then
  wait "$run_pid" 2>/dev/null || true
  run_pid=""
  setup_error "the caller did not publish the first ready marker" \
    "invocation: $driver $tmp" \
    "output: $(tail -n 20 "$outfile" | tr '\n' ' ')"
fi
pid0="$(cat "$tmp/pid-0")"
kill -TERM "$pid0" 2>/dev/null || true

if ! wait_marker "$tmp/ready-1" "$tmp/pid-1" "$run_pid"; then
  wait "$run_pid" 2>/dev/null || true
  run_pid=""
  setup_error "the caller did not publish the second ready marker" \
    "invocation: $driver $tmp" \
    "output: $(tail -n 20 "$outfile" | tr '\n' ' ')"
fi
pid1="$(cat "$tmp/pid-1")"
kill -TERM "$pid1" 2>/dev/null || true

wait "$run_pid"
status=$?
run_pid=""
out="$(cat "$outfile")"

if [ "$status" -eq 124 ]; then
  setup_error "$scenario: the invocation did not finish within ${watchdog_seconds}s — a bounded wait, not a check result" \
    "invocation: $driver $tmp" \
    "no row was read, so nothing is asserted either way"
fi
if [ "$status" -ne 0 ]; then
  setup_error "$scenario: invocation exited $status" \
    "invocation: $driver $tmp" \
    "output tail: $(printf '%s\n' "$out" | tail -n 10 | tr '\n' ' ')"
fi

case "$out" in
*"per-carrier loop contract driver"*) : ;;
*)
  setup_error "$scenario: the caller did not print its baseline header" \
    "invocation: $driver $tmp" \
    "stdout began: $(printf '%s' "$out" | head -c 200)"
  ;;
esac

total="$(printf '%s\n' "$out" | grep -c '^carrierLoop|' || true)"
[ "$total" -eq 2 ] ||
  fail "$then_text" \
    "expected exactly two carrierLoop records, saw $total" \
    "without both rows the invocation produced no observable per-carrier loop behaviour"

mapfile -t rows < <(printf '%s\n' "$out" | grep '^carrierLoop|' || true)
if ! rows_ok "${rows[0]}" "${rows[1]}"; then
  rec0="$(strip_record_prefix "${rows[0]}")"
  rec1="$(strip_record_prefix "${rows[1]}")"
  fail "$then_text" \
    "for each worker the signal task's registration thread must be the row's owner=some:<tid>, the two native handles must differ, both poll counts must be positive, and both awaited results must be 15" \
    "row A: [${rows[0]}]" \
    "row B: [${rows[1]}]" \
    "derived: ownerA=$(field owner "$rec0" 2>/dev/null || printf '<absent>') registerA=$(field registerTid "$rec0" 2>/dev/null || printf '<absent>') handleA=$(field handle "$rec0" 2>/dev/null || printf '<absent>') pollsA=$(field polls "$rec0" 2>/dev/null || printf '<absent>') signalA=$(field signal "$rec0" 2>/dev/null || printf '<absent>')" \
    "         ownerB=$(field owner "$rec1" 2>/dev/null || printf '<absent>') registerB=$(field registerTid "$rec1" 2>/dev/null || printf '<absent>') handleB=$(field handle "$rec1" 2>/dev/null || printf '<absent>') pollsB=$(field polls "$rec1" 2>/dev/null || printf '<absent>') signalB=$(field signal "$rec1" 2>/dev/null || printf '<absent>')"
fi

printf '%s\n' "$out" | grep '^carrierLoop|'
printf '%s\n' "$then_text"
elif [ "$scenario" = "SC29" ]; then
outfile="$tmp/driver.out"
bounded "$driver" >"$outfile" 2>&1
status=$?
out="$(cat "$outfile")"

if [ "$status" -eq 124 ]; then
  setup_error "$scenario: the invocation did not finish within ${watchdog_seconds}s — a bounded wait, not a check result" \
    "invocation: $driver" \
    "no row was read, so nothing is asserted either way"
fi
if [ "$status" -ne 0 ]; then
  setup_error "$scenario: invocation exited $status" \
    "invocation: $driver" \
    "output tail: $(printf '%s\n' "$out" | tail -n 10 | tr '\n' ' ')"
fi

case "$out" in
*"per-carrier loop contract driver"*) : ;;
*)
  setup_error "$scenario: the caller did not print its baseline header" \
    "invocation: $driver" \
    "stdout began: $(printf '%s' "$out" | head -c 200)"
  ;;
esac

# The sentinel is the program's completion guard, not an outcome of the scenario.
if ! printf '%s\n' "$out" | grep -qx 'carrierRunSentinel=424242'; then
  setup_error "$scenario: the program did not return its sentinel" \
    "invocation: $driver" \
    "stdout: $(printf '%s' "$out" | head -c 300)"
fi

total="$(printf '%s\n' "$out" | grep -c '^carrierRun|' || true)"
[ "$total" -eq 2 ] ||
  fail "$then_text" \
    "expected exactly one carrierRun record for each of workers 0 and 1, saw $total" \
    "the full observation list must hold exactly two rows; an extra or missing row is the Then failure"

mapfile -t rows < <(printf '%s\n' "$out" | grep '^carrierRun|' || true)
if ! run_rows_ok "${rows[@]}"; then
  fail "$then_text" \
    "the rows must be workers 0 and 1 once each, each row's owner must be some:<the thread the readiness task queued on that row's worker recorded>, each poll count must be positive, and the two native handles must differ" \
    "records:" "${rows[@]}"
fi

printf '%s\n' "$out" | grep '^carrierRun|'
printf '%s\n' "$then_text"
else
outfile="$tmp/driver.out"
mkfifo "$tmp/gate" "$tmp/release" "$tmp/post" "$tmp/resume" ||
  setup_error "cannot create the SC30 event pipes in $tmp"
bounded "$driver" "$tmp" >"$outfile" 2>&1 &
run_pid=$!

# The program publishes its gate record from a carrier thread and then blocks on the release pipe, so
# the whole caller process, and every carrier thread in it, is alive when the record arrives.
if ! wait_marker "$tmp/gate" "$tmp/gate.rec" "$run_pid"; then
  wait "$run_pid" 2>/dev/null || true
  run_pid=""
  setup_error "the caller did not publish its gate record" \
    "invocation: $driver $tmp" \
    "output: $(tail -n 20 "$outfile" | tr '\n' ' ')"
fi
gate_rec="$(cat "$tmp/gate.rec")"
case "$gate_rec" in
carrierGate\|*) gate_body="${gate_rec#carrierGate|}" ;;
*) setup_error "SC30: the gate record is not a carrierGate record" "record: [$gate_rec]" ;;
esac
record_is "$gate_body" tgid taskTid0 taskTid1 ||
  setup_error "SC30: the gate record is not shaped as tgid/taskTid0/taskTid1" "record: [$gate_rec]"
gate_tgid="$(field tgid "$gate_body")" || setup_error "SC30: the gate record has no tgid"
gate_tid0="$(field taskTid0 "$gate_body")" || setup_error "SC30: the gate record has no taskTid0"
gate_tid1="$(field taskTid1 "$gate_body")" || setup_error "SC30: the gate record has no taskTid1"
is_nat "$gate_tgid" && [ "$gate_tgid" -gt 0 ] ||
  setup_error "SC30: the gate record's tgid is not a positive natural number" "tgid: [$gate_tgid]"
is_nat "$gate_tid0" && [ "$gate_tid0" -gt 0 ] ||
  setup_error "SC30: the gate record's taskTid0 is not a positive natural number" "taskTid0: [$gate_tid0]"
is_nat "$gate_tid1" && [ "$gate_tid1" -gt 0 ] ||
  setup_error "SC30: the gate record's taskTid1 is not a positive natural number" "taskTid1: [$gate_tid1]"

# Affirmative control: with the program held at the gate, the two threads that ran the readiness tasks
# must be live. A probe that cannot be made is a fixture failure; a reading that is not `live` is part of
# the scenario's own Then and is evaluated with the post-return readings below.
gate_live0="$(thread_state "$gate_tgid" "$gate_tid0")" ||
  setup_error "SC30: tgkill($gate_tgid,$gate_tid0,0) could not be made"
gate_live1="$(thread_state "$gate_tgid" "$gate_tid1")" ||
  setup_error "SC30: tgkill($gate_tgid,$gate_tid1,0) could not be made"

# Release the program's gate: the public call returns only after this.
printf 'release\n' >"$tmp/release"

if ! wait_marker "$tmp/post" "$tmp/post.rec" "$run_pid"; then
  wait "$run_pid" 2>/dev/null || true
  run_pid=""
  setup_error "the caller did not publish its post-return record" \
    "invocation: $driver $tmp" \
    "output: $(tail -n 20 "$outfile" | tr '\n' ' ')"
fi
post_rec="$(cat "$tmp/post.rec")"
case "$post_rec" in
carrierStopped\|*) post_body="${post_rec#carrierStopped|}" ;;
*) setup_error "SC30: the post-return record is not a carrierStopped record" "record: [$post_rec]" ;;
esac
record_is "$post_body" tgid taskTid0 taskTid1 returnedTids ||
  setup_error "SC30: the post-return record is not shaped as tgid/taskTid0/taskTid1/returnedTids" \
    "record: [$post_rec]"
post_tgid="$(field tgid "$post_body")" || setup_error "SC30: the post-return record has no tgid"
post_tid0="$(field taskTid0 "$post_body")" || setup_error "SC30: the post-return record has no taskTid0"
post_tid1="$(field taskTid1 "$post_body")" || setup_error "SC30: the post-return record has no taskTid1"
returned="$(field returnedTids "$post_body")" ||
  setup_error "SC30: the post-return record has no returnedTids"
[ "$post_tgid" = "$gate_tgid" ] && [ "$post_tid0" = "$gate_tid0" ] && [ "$post_tid1" = "$gate_tid1" ] ||
  setup_error "SC30: the gate and post-return records disagree about the caller or its readiness threads" \
    "gate: [$gate_rec]" "post: [$post_rec]"

# The returned list the entry reports is read in its own field; it must hold exactly two thread ids, and
# the post-return reading probes each of them.
ret0="${returned%%,*}"
case "$returned" in
*,*) ret1="${returned#*,}" ;;
*) ret1="" ;;
esac
case "$ret1" in
*[,]*) ret1="" ;;
esac
is_nat "$ret0" && is_nat "$ret1" ||
  setup_error "SC30: returnedTids is not a two-element thread id list" "returnedTids: [$returned]"
after0="$(thread_state "$post_tgid" "$ret0")" ||
  setup_error "SC30: tgkill($post_tgid,$ret0,0) could not be made"
after1="$(thread_state "$post_tgid" "$ret1")" ||
  setup_error "SC30: tgkill($post_tgid,$ret1,0) could not be made"

# Release the caller's cleanup: on a passing run the carriers are already joined, and on the red they are
# still running, so this is what stops and joins them and keeps the fixture from wedging.
printf 'resume\n' >"$tmp/resume"

wait "$run_pid"
status=$?
run_pid=""
out="$(cat "$outfile")"

if [ "$status" -eq 124 ]; then
  setup_error "$scenario: the invocation did not finish within ${watchdog_seconds}s — a bounded wait, not a check result" \
    "invocation: $driver $tmp" \
    "gate: [$gate_rec]" "post: [$post_rec]"
fi
if [ "$status" -ne 0 ]; then
  setup_error "$scenario: invocation exited $status" \
    "invocation: $driver $tmp" \
    "output tail: $(printf '%s\n' "$out" | tail -n 10 | tr '\n' ' ')"
fi
case "$out" in
*"per-carrier loop contract driver"*) : ;;
*)
  setup_error "$scenario: the caller did not print its baseline header" \
    "invocation: $driver $tmp" \
    "stdout began: $(printf '%s' "$out" | head -c 200)"
  ;;
esac

if ! stopped_ok "$gate_live0" "$gate_live1" "$gate_tid0" "$gate_tid1" "$returned" "$after0" "$after1"; then
  fail "$then_text" \
    "the returned ids must be exactly the two readiness-task ids, both readiness-task threads must be live while the program is held at the gate, and every returned id must be absent after runCarriers returns" \
    "gate: [$gate_rec]" \
    "post: [$post_rec]" \
    "gate liveness: taskTid0=$gate_tid0 -> $gate_live0, taskTid1=$gate_tid1 -> $gate_live1 (both must be live)" \
    "after return: returned id $ret0 -> $after0, returned id $ret1 -> $after1 (both must be absent)"
fi

printf '%s\n' "$then_text"
fi
