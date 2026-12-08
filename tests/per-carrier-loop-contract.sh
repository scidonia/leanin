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
# event, then reads that carrier's own row until its completed poll count advances twice (setting
# `LEANIN_SC28_LEGACY_POLL_PROGRESS=1` selects the legacy default pump's read-only poll-progress
# counter for that barrier instead), and for the awaited result on a second event. It then publishes
# a ready marker by writing its pid into a pipe the shell fixture is blocked reading, and the fixture
# delivers one process signal per marker. The records the caller prints pair each submission thread
# with the loop row for the worker it was queued on.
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
# SC31 arms one one-shot harness-clock timer on each of two workers before `Runtime.runCarriersWait e 2`
# starts: an arm task queued in each worker's LIFO slot calls `Clock.schedule` on its own carrier and signals
# an arm event. The caller runs the public entry on a dedicated local `_root_.Task`, waits for both arms,
# advances the shared harness clock to the 1 ms deadline, waits for worker 0's timer to fire once, advances
# once more to the 2 ms deadline, and waits for worker 1's timer to fire once. Each fire callback counts its
# own invocation under its timer's lock and, on the first invocation only, keeps that thread and virtual
# reading, wakes that timer's waiter, and resolves that timer's handle; the program awaits both handles and
# returns a sentinel, so a repeated invocation raises the count without resolving a handle again. The caller
# then prints, per timer, the returned observation row for the worker it was armed on, the invocation count,
# the first firing thread, and the reading: the firing thread must be that row's owner, the readings must be
# 1000000 and 2000000, and the count must be 1, since `Clock.schedule` is a one-shot arm. A build, run or
# watchdog failure is a setup error with exit 2; a row that does not hold the relation is SC31's own Then and
# exits 1.
#
# SC32 runs `Runtime.runCarriers` with one carrier and a static `Runtime.HarnessClock` that is never advanced:
# the program arms two future one-shot timers through the public `Clock.scheduleCancel`, so the carrier's own
# teardown retires them instead of firing them. The caller source is invoked twice: a no-throw control whose
# retirement continuations only record their ids, and a target whose continuations record their ids and then
# raise distinct sentinels. The caller prints the synchronized callback log in invocation order and, in the
# target, the error `Runtime.runCarriers` surfaced. The fixture requires both callbacks exactly once and in
# order, and binds the surfaced error to that same log: the first logged callback's sentinel must be the
# primary failure and the later callback's sentinel must be retained after it. The no-throw control exercises
# the same public route and the same detector; a control that does not hold is a setup error. In the target,
# a missing or repeated callback and an error that drops or reverses a failure are SC32's own Then and exit 1.
# Only a build, run, header, exit-status or watchdog failure is a setup error with exit 2.
#
# SC33 runs a positive fire control on a static `Runtime.HarnessClock` from the caller's own thread before any
# carrier exists: `Clock.schedule` arms one local 1 ms timer with a fire counter, the marker count is read, the
# clock is advanced once, and the marker and fire counts are read again. It then enters `Runtime.runCarriers`
# with two carriers. Worker 0's queued task arms one future target 1000 ms from the control's instant through
# the public `Clock.scheduleCancel` as that loop's first timer, publishes the returned retirement call, and
# signals a one-shot event. Worker 1's queued task waits for that event, then arms one distinct future sibling
# 2000 ms from the same instant through the same public call as its own loop's first timer; both timers carry
# the first local timer identity of their own loop. After that arm the invoke task reads the harness marker
# count, sets the target's `Task.Cancel` token, and invokes the published target call synchronously on its own
# thread. Immediately after that call returns or throws it snapshots the target outcome and callback counts, the
# after-retirement marker count, the sibling's own fire and retirement counts, and the sibling's after-retirement
# marker count, and publishes the target record from that snapshot. Only then does it invoke the sibling's own
# returned call, capture that cleanup's outcome, and snapshot the sibling retirement count and the final marker
# count before resolving the program's handle, so shutdown cannot add to any of them. Neither timer is ever
# advanced, so its only possible callback is a retirement. The control's fire must be exactly 1 with its marker
# 1 while armed and 0 after the advance; the target must fire 0 times, must run its `onCancel` exactly once, must
# return that continuation's `SC33_SENTINEL_TARGET` failure out of the explicit call, with two carrier markers
# before that retirement and only the sibling's left after it; the sibling's own fire and retirement counts must
# both still be 0 in that snapshot, and its own cleanup must then return normally with its retirement count 1 and
# no carrier marker left. No poll count or timeout is used as a hand-off proof. A build, run, header, exit-status
# or watchdog failure is a setup error with exit 2; a record that does not hold the relation is SC33's own Then
# and exits 1.
#
# SC34 builds and runs the existing `server` executable, not a compiled caller: `server 0 workers=1 count=1
# test-clock` binds an ephemeral loopback port and announces it, serves exactly one connection, and exits. The
# fixture reads the announced port, sends one `GET /sc34` request, reads the reply until the connection closes,
# and reads the one placement record the handler prints and the one carrier-loop row the test-clock run reports
# after `Runtime.runCarriersWait`. The record must name that request, its handler thread must be a decimal number
# equal to its numeric pump thread, and that pump thread must be the `owner=some:<tid>` thread of the returned
# loop row; the reply must be `HTTP/1.1 200 OK` with a `Content-Length` delimiting exactly the echo body for
# `/sc34`. The announcement wait and connection attempt are setup with bounded retries; a build, startup,
# exchange, exit-status, watchdog, or absent/malformed/repeated observation is a setup error with exit 2, while a
# payload, handler/pump or owner-member assertion that does not hold is SC34's own Then and exits 1.
#
# SC35 runs `Runtime.startCarriers e 1` and queues one task in worker 0's LIFO slot before the carrier exists. The
# task queues a readiness successor, arms a public `Runtime.awaitSignal hooks .sigterm false`, and suspends; the
# successor signals the caller, which writes a marker pipe the fixture answers with exactly one SIGTERM. The same
# task's normal continuation records one completion, queues a second readiness successor, and arms a second
# `.sigterm` wait. The caller waits for that second event, which proves the second watch was submitted and its
# waiter parked, sends no second signal, and calls the public stop, `Io.wakeCarrierLoops` and join. After the join
# it prints the normal-continuation count and a generic `reprStr` of each `Carriers.loopObservations` row, folded
# onto one line. The fixture parses the unique worker-0 row structurally: it must carry one signal-waiter record
# binding signum 15 to a `refused` disposition and `resolutionCount` 1. The returned row already carries that
# refused waiter record on base; the parser checks the required record shape and the contract must preserve it. The same-run SIGTERM continuation count of one is the
# positive control. A build, run, registration, exit-status or watchdog failure is a setup error with exit 2.
#
# Usage, from the repository root:
#   nix develop -c bash tests/per-carrier-loop-contract.sh SC28
#   nix develop -c bash tests/per-carrier-loop-contract.sh SC29
#   nix develop -c bash tests/per-carrier-loop-contract.sh SC30
#   nix develop -c bash tests/per-carrier-loop-contract.sh SC31
#   nix develop -c bash tests/per-carrier-loop-contract.sh SC32
#   nix develop -c bash tests/per-carrier-loop-contract.sh SC33
#   nix develop -c bash tests/per-carrier-loop-contract.sh SC34
#   nix develop -c bash tests/per-carrier-loop-contract.sh SC35

set -uo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root" || {
  printf 'setup error: cannot enter %s\n' "$repo_root" >&2
  exit 2
}

readonly scenario="${1:-}"
case "$scenario" in
SC28)
  readonly then_text='SC28 Then: for each carrier, the signal task'"'"'s registration thread is that carrier row'"'"'s owner, the two carriers'"'"' native loop handles are distinct, both poll counts are positive, and both awaited results are the typed successful SIGTERM result (ok:15)'
  ;;
SC29)
  readonly then_text='SC29 Then: the observation list has exactly one row for each of workers 0 and 1; each row'"'"'s owner is the thread id the readiness task queued on that row'"'"'s worker recorded, its poll count is positive, and the two rows'"'"' native handles differ'
  ;;
SC30)
  readonly then_text='SC30 Then: the two carrier thread ids runCarriers returns are the two readiness-task thread ids; the same tgkill liveness detector finds both readiness-task threads live while the program is held at the gate, and finds every returned carrier thread absent after the public call returns'
  ;;
SC31)
  readonly then_text='SC31 Then: each of the two one-shot harness timers fired exactly once, on the thread the carrier capability reports as the owner of the returned observation row for the worker it was armed on, and their virtual readings are the successive deadlines 1000000 and 2000000 ns'
  ;;
SC32)
  readonly then_text='SC32 Then: both retirement callbacks of the two never-due harness timers ran exactly once, in the order the log recorded, and the error Runtime.runCarriers surfaced reports the callback logged first as its primary failure with the later callback failure retained after it'
  ;;
SC33)
  readonly then_text='SC33 Then: the local control timer fires exactly once with its harness marker one while armed and zero after the single advance; the target timer armed through Clock.scheduleCancel on worker 0 never fires, its explicit retirement invoked on worker 1 runs onCancel exactly once and synchronously raises SC33_SENTINEL_TARGET, two carrier markers are live before that retirement and only the distinct sibling timer armed on worker 1 remains pending after it, the sibling own fire and onCancel counts are both still zero before its own cleanup, and that cleanup then returns normally with the sibling onCancel count one and no carrier marker left'
  ;;
SC34)
  readonly then_text='SC34 Then: the single server run prints one placement record naming GET /sc34 whose numeric handler thread equals its numeric pump thread and one returned carrier-loop row whose owner is that same pump thread, and the client receives HTTP/1.1 200 OK whose Content-Length delimits exactly the hello-from-leanin body for that request'
  ;;
SC35)
  readonly then_text='SC35 Then: the public teardown waiter result is the typed ok:0, the unique worker-0 carrier-loop observation carries one signal-waiter record binding signum 15 to a refused disposition and resolutionCount 1 for the second wait the caller armed and left unsignalled, while the same-run normal SIGTERM continuation completed exactly once'
  ;;
*)
  printf 'setup error: usage: %s SC28|SC29|SC30|SC31|SC32|SC33|SC34|SC35\n' "$0" >&2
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
# typed successful `ok:15`. Every operand is read from its own field, so a row that repeats a field, omits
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
  # A one-shot `.sigterm` resolved with the typed successful result for SIGTERM.
  [ "$s0" = "ok:15" ] || return 1
  [ "$s1" = "ok:15" ] || return 1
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

# timer_rows_ok <record A> <record B> — the SC31 Then, as one detector over the two timer rows.
#
# Each record pairs one one-shot timer with the returned observation row for the worker it was armed on:
# `fireWorker` is the worker the timer's arm task was queued on, `worker` is the worker index that same
# returned row reports, `fireCount` is how many times that timer's callback was invoked, `fireTid` and
# `fireInstant` are the thread and virtual reading recorded on the first invocation, and `owner` is read
# from that same returned row. The two records must cover workers 0 and 1 once each; for each record `worker`
# must be its `fireWorker`, `owner` must be `some:<fireTid>`, so the thread that ran the fire is the loop
# owner the capability reports for that row, and `fireCount` must be exactly 1, so a timer whose callback ran
# zero or more than once does not satisfy the clause; the record for worker 0 must carry the 1000000 reading
# while worker 1 carries 2000000. Every operand is read from its own field and its own row, so a near miss
# that keeps the expected tokens in the wrong relation is rejected.
timer_rows_ok() {
  local raw0 raw1 rec0 rec1
  local fw0 w0 c0 ft0 o0 i0
  local fw1 w1 c1 ft1 o1 i1
  [ "$#" -eq 2 ] || return 1
  raw0="$1"
  raw1="$2"
  case "$raw0" in carrierTimer\|*) : ;; *) return 1 ;; esac
  case "$raw1" in carrierTimer\|*) : ;; *) return 1 ;; esac
  rec0="${raw0#carrierTimer|}"
  rec1="${raw1#carrierTimer|}"
  record_is "$rec0" fireWorker worker fireCount fireTid owner fireInstant || return 1
  record_is "$rec1" fireWorker worker fireCount fireTid owner fireInstant || return 1

  fw0="$(field fireWorker "$rec0")" || return 1
  w0="$(field worker "$rec0")" || return 1
  c0="$(field fireCount "$rec0")" || return 1
  ft0="$(field fireTid "$rec0")" || return 1
  o0="$(field owner "$rec0")" || return 1
  i0="$(field fireInstant "$rec0")" || return 1
  fw1="$(field fireWorker "$rec1")" || return 1
  w1="$(field worker "$rec1")" || return 1
  c1="$(field fireCount "$rec1")" || return 1
  ft1="$(field fireTid "$rec1")" || return 1
  o1="$(field owner "$rec1")" || return 1
  i1="$(field fireInstant "$rec1")" || return 1

  # The two timers cover the two carriers once each.
  if [ "$fw0" = "0" ] && [ "$fw1" = "1" ]; then :; else
    if [ "$fw0" = "1" ] && [ "$fw1" = "0" ]; then :; else return 1; fi
  fi
  # The record is the returned observation row for the worker its timer was armed on.
  [ "$fw0" = "$w0" ] || return 1
  [ "$fw1" = "$w1" ] || return 1

  # Each timer's callback ran exactly once: the count is that timer's own invocation count, not the number
  # of records printed.
  is_nat "$c0" || return 1
  is_nat "$c1" || return 1
  [ "$c0" -eq 1 ] || return 1
  [ "$c1" -eq 1 ] || return 1

  is_nat "$ft0" || return 1
  is_nat "$ft1" || return 1
  [ "$ft0" -gt 0 ] || return 1
  [ "$ft1" -gt 0 ] || return 1

  # The firing thread is the loop owner reported by that same returned row.
  [ "$o0" = "some:$ft0" ] || return 1
  [ "$o1" = "some:$ft1" ] || return 1

  # Each timer fired at its own successive deadline, in the clock's monotone nanosecond reading.
  is_nat "$i0" || return 1
  is_nat "$i1" || return 1
  if [ "$fw0" = "0" ] && [ "$i0" = "1000000" ] && [ "$i1" = "2000000" ]; then :; else
    if [ "$fw0" = "1" ] && [ "$i0" = "2000000" ] && [ "$i1" = "1000000" ]; then :; else return 1; fi
  fi
  return 0
}

# sc32_calls_ok <record A> <record B> — the SC32 callback-log detector, shared by the no-throw control and
# the target run.
#
# Each record is one retirement continuation's append, in the order the log recorded it: the unique id the
# continuation appended, the distinct sentinel it raises in the target run, and the sequence number the append
# wrote under the log's own lock. Exactly two records are observed; the ids and the sentinels are distinct; and
# the sequence numbers are 1 and 2 in that order. A callback that never ran, ran twice, or was logged out of
# order does not satisfy the clause. Every operand is read from its own field.
sc32_calls_ok() {
  local raw0 raw1 rec0 rec1
  local id0 s0 n0 id1 s1 n1
  [ "$#" -eq 2 ] || return 1
  raw0="$1"
  raw1="$2"
  case "$raw0" in sc32Call\|*) : ;; *) return 1 ;; esac
  case "$raw1" in sc32Call\|*) : ;; *) return 1 ;; esac
  rec0="${raw0#sc32Call|}"
  rec1="${raw1#sc32Call|}"
  record_is "$rec0" id sentinel seq || return 1
  record_is "$rec1" id sentinel seq || return 1
  id0="$(field id "$rec0")" || return 1
  s0="$(field sentinel "$rec0")" || return 1
  n0="$(field seq "$rec0")" || return 1
  id1="$(field id "$rec1")" || return 1
  s1="$(field sentinel "$rec1")" || return 1
  n1="$(field seq "$rec1")" || return 1
  # Both retirements ran, each once: the ids and the sentinels are distinct.
  [ "$id0" != "$id1" ] || return 1
  [ "$s0" != "$s1" ] || return 1
  is_nat "$n0" || return 1
  is_nat "$n1" || return 1
  # The log's own sequence numbers say which callback ran first.
  [ "$n0" -eq 1 ] && [ "$n1" -eq 2 ] || return 1
  return 0
}

# sc32_error_ok <record A> <record B> <error> — the SC32 target Then.
#
# `record A` is the callback the log recorded first and `record B` the one recorded after it. The error
# `Runtime.runCarriers` surfaced must name both callbacks' sentinels, the first callback's sentinel must be the
# primary failure — the earlier of the two in the error — and the later callback's sentinel must be retained
# after it. An error carrying only the first sentinel (the pre-fix short circuit) or naming the later one first
# does not satisfy the clause.
sc32_error_ok() {
  local raw0 raw1 err rec0 rec1 first later head tail
  [ "$#" -eq 3 ] || return 1
  raw0="$1"
  raw1="$2"
  err="$3"
  sc32_calls_ok "$raw0" "$raw1" || return 1
  rec0="${raw0#sc32Call|}"
  rec1="${raw1#sc32Call|}"
  first="$(field sentinel "$rec0")" || return 1
  later="$(field sentinel "$rec1")" || return 1
  [ "$first" != "$later" ] || return 1
  case "$err" in *"$first"*) : ;; *) return 1 ;; esac
  case "$err" in *"$later"*) : ;; *) return 1 ;; esac
  # Nothing before the primary failure may name the later one.
  head="${err%%"$first"*}"
  case "$head" in *"$later"*) return 1 ;; esac
  # The later failure is retained after the primary one, not merely present.
  tail="${err#*"$first"}"
  case "$tail" in *"$later"*) : ;; *) return 1 ;; esac
  return 0
}

# sc33_ok <control record> <target record> <sibling record> — the SC33 Then, as one detector over the
# control, target and sibling records.
#
# The control record is the local positive control: `fire` is its timer's own fire count, `pendingArmed` the
# harness clock's pending count after its arm, and `pendingAfter` the count after the single advance. The
# target record is the carrier route: `fire` and `onCancel` are the target's own callback counts snapshotted
# on the invoking thread, `retire` is `ok` or `error:<message>` from the explicit target call, and
# `pendingBeforeRetire` and `pendingAfterRetire` are the counts read on that thread before and after it. The
# sibling record is the distinct timer armed on worker 1: `fireAfterTargetRetire` and
# `onCancelAfterTargetRetire` are its own callback counts in that same pre-cleanup snapshot,
# `pendingAfterTargetRetire` is that snapshot's count, and `cleanup`, `onCancelAfterCleanup` and
# `pendingAfterCleanup` are its own cleanup's outcome and readings. The control must have fired exactly once
# with its marker moving 1 -> 0; the target must not fire, must run its continuation exactly once, must raise
# that continuation's sentinel out of the explicit call, and must leave exactly the sibling's marker pending;
# the sibling must not fire or retire before its own cleanup, and that cleanup must run its continuation
# exactly once and leave no carrier marker. Every operand is read from its own field, so a record that
# repeats, omits or reorders one is rejected.
sc33_ok() {
  local craw traw sraw crec trec srec
  local cf ca cp
  local tf tc tr tb ta
  local sw sf sc sp cl cs cp2
  [ "$#" -eq 3 ] || return 1
  craw="$1"
  traw="$2"
  sraw="$3"
  case "$craw" in sc33Control\|*) : ;; *) return 1 ;; esac
  case "$traw" in sc33Target\|*) : ;; *) return 1 ;; esac
  case "$sraw" in sc33Sibling\|*) : ;; *) return 1 ;; esac
  crec="${craw#sc33Control|}"
  trec="${traw#sc33Target|}"
  srec="${sraw#sc33Sibling|}"
  record_is "$crec" fire pendingArmed pendingAfter || return 1
  record_is "$trec" fire onCancel retire pendingBeforeRetire pendingAfterRetire || return 1
  record_is "$srec" worker fireAfterTargetRetire onCancelAfterTargetRetire pendingAfterTargetRetire \
    cleanup onCancelAfterCleanup pendingAfterCleanup || return 1
  cf="$(field fire "$crec")" || return 1
  ca="$(field pendingArmed "$crec")" || return 1
  cp="$(field pendingAfter "$crec")" || return 1
  tf="$(field fire "$trec")" || return 1
  tc="$(field onCancel "$trec")" || return 1
  tr="$(field retire "$trec")" || return 1
  tb="$(field pendingBeforeRetire "$trec")" || return 1
  ta="$(field pendingAfterRetire "$trec")" || return 1
  sw="$(field worker "$srec")" || return 1
  sf="$(field fireAfterTargetRetire "$srec")" || return 1
  sc="$(field onCancelAfterTargetRetire "$srec")" || return 1
  sp="$(field pendingAfterTargetRetire "$srec")" || return 1
  cl="$(field cleanup "$srec")" || return 1
  cs="$(field onCancelAfterCleanup "$srec")" || return 1
  cp2="$(field pendingAfterCleanup "$srec")" || return 1
  is_nat "$cf" && is_nat "$ca" && is_nat "$cp" || return 1
  is_nat "$tf" && is_nat "$tc" && is_nat "$tb" && is_nat "$ta" || return 1
  is_nat "$sw" && is_nat "$sf" && is_nat "$sc" && is_nat "$sp" || return 1
  is_nat "$cs" && is_nat "$cp2" || return 1
  # The control observes one real local fire and its marker's arm-and-retire transition.
  [ "$cf" -eq 1 ] || return 1
  [ "$ca" -eq 1 ] || return 1
  [ "$cp" -eq 0 ] || return 1
  # The target never fires and the explicit call runs its continuation once, synchronously.
  [ "$tf" -eq 0 ] || return 1
  [ "$tc" -eq 1 ] || return 1
  [ "$tr" = "error:SC33_SENTINEL_TARGET" ] || return 1
  # Two carrier markers are live before that retirement; only the sibling's remains after it.
  [ "$tb" -eq 2 ] || return 1
  [ "$ta" -eq 1 ] || return 1
  # The sibling is the worker-1 timer, and the target retirement touched neither of its callbacks.
  [ "$sw" -eq 1 ] || return 1
  [ "$sf" -eq 0 ] || return 1
  [ "$sc" -eq 0 ] || return 1
  [ "$sp" -eq 1 ] || return 1
  # Its own cleanup then retires it exactly once, normally, and removes the last carrier marker.
  [ "$cl" = "ok" ] || return 1
  [ "$cs" -eq 1 ] || return 1
  [ "$cp2" -eq 0 ] || return 1
  return 0
}

# sc35_row_ok <row> — the SC35 Then's structural detector over one generic carrier-loop observation.
#
# <row> is the `reprStr` of a returned `Carriers.loopObservations` entry, with its line breaks folded to
# spaces. The detector parses the representation into records, lists, constructors and scalar atoms rather
# than matching tokens: it requires the top-level record's `workerIndex` to be 0, and exactly one
# signal-waiter record — a record carrying `signum`, `disposition` and `resolutionCount` — binding `signum`
# 15, a disposition whose terminal name is `refused`, and `resolutionCount` 1. The returned row already
# carries that refused waiter record on base, and the detector checks the required record shape; the
# contract must preserve it. A malformed representation also exits 1 with its diagnosis on stdout.
sc35_row_ok() {
  python3 - "$1" <<'PY'
import sys

text = sys.argv[1]

class ParseError(Exception):
    pass

def tokenize(s):
    toks = []
    i, n = 0, len(s)
    while i < n:
        c = s[i]
        if c.isspace():
            i += 1
            continue
        if s.startswith(':=', i):
            toks.append(('op', ':='))
            i += 2
            continue
        if c in '{}[](),:':
            toks.append((c, c))
            i += 1
            continue
        if c == '"':
            j = i + 1
            while j < n:
                if s[j] == '\\':
                    j += 2
                    continue
                if s[j] == '"':
                    break
                j += 1
            if j >= n:
                raise ParseError('unterminated string')
            toks.append(('str', s[i:j + 1]))
            i = j + 1
            continue
        if c.isdigit() or (c == '-' and i + 1 < n and s[i + 1].isdigit()):
            j = i + 1
            while j < n and (s[j].isdigit() or s[j] == '_'):
                j += 1
            toks.append(('num', int(s[i:j].replace('_', ''))))
            i = j
            continue
        j = i
        while j < n and (s[j].isalnum() or s[j] in "_.'!?" or ord(s[j]) > 127):
            j += 1
        if j == i:
            raise ParseError('unexpected character %r' % c)
        toks.append(('id', s[i:j]))
        i = j
    toks.append(('eof', ''))
    return toks

def parse(toks):
    i = 0

    def expect(kind):
        nonlocal i
        if toks[i][0] != kind:
            raise ParseError('expected %s, saw %r' % (kind, toks[i][1]))
        tok = toks[i]
        i += 1
        return tok

    def value():
        nonlocal i
        kind, tok = toks[i]
        if kind == '{':
            i += 1
            out = {}
            while toks[i][0] != '}':
                key = expect('id')[1]
                expect('op')
                out[key] = value()
                if toks[i][0] == ',':
                    i += 1
                else:
                    break
            expect('}')
            return out
        if kind == '[':
            i += 1
            out = []
            while toks[i][0] != ']':
                out.append(value())
                if toks[i][0] == ',':
                    i += 1
                else:
                    break
            expect(']')
            return out
        if kind == '(':
            i += 1
            out = []
            if toks[i][0] != ')':
                while True:
                    out.append(value())
                    if toks[i][0] == ',':
                        i += 1
                    else:
                        break
            expect(')')
            return out
        if kind == 'id':
            i += 1
            if tok == 'some':
                return ('some', value())
            if tok == 'none':
                return None
            if tok == 'true':
                return True
            if tok == 'false':
                return False
            return ('id', tok)
        if kind == 'num':
            i += 1
            return tok
        if kind == 'str':
            i += 1
            return ('str', tok)
        raise ParseError('unexpected token %r' % (tok,))

    out = value()
    if toks[i][0] != 'eof':
        raise ParseError('trailing input after the record')
    return out

def records(v):
    if isinstance(v, dict):
        yield v
        for x in v.values():
            yield from records(x)
    elif isinstance(v, (list, tuple)):
        for x in v:
            yield from records(x)

def scalar(v):
    while isinstance(v, tuple) and len(v) == 2 and v[0] == 'some':
        v = v[1]
    if isinstance(v, tuple) and len(v) == 2 and v[0] == 'id':
        return v[1]
    if isinstance(v, tuple) and len(v) == 2 and v[0] == 'str':
        return v[1].strip('"')
    return v

def terminal(v):
    v = scalar(v)
    if isinstance(v, str):
        return v.rsplit('.', 1)[-1]
    return None

try:
    row = parse(tokenize(text))
except ParseError as err:
    print('malformed observation representation: %s' % err)
    sys.exit(1)
if not isinstance(row, dict):
    print('the observation representation is not a record')
    sys.exit(1)
if scalar(row.get('workerIndex')) != 0:
    print('workerIndex is %r, not 0' % (scalar(row.get('workerIndex')),))
    sys.exit(1)
waiters = [r for r in records(row)
           if any(k in r for k in ('signum', 'disposition', 'resolutionCount'))]
if not waiters:
    print('missing signal-waiter record: the row carries no signum/disposition/resolutionCount fields')
    sys.exit(1)
if len(waiters) != 1:
    print('expected one signal-waiter record, saw %d' % len(waiters))
    sys.exit(1)
waiter = waiters[0]
missing = [k for k in ('signum', 'disposition', 'resolutionCount') if k not in waiter]
if missing:
    print('signal-waiter record is missing %s' % ', '.join(missing))
    sys.exit(1)
if scalar(waiter['signum']) != 15:
    print('signum is %r, not 15' % (scalar(waiter['signum']),))
    sys.exit(1)
if terminal(waiter['disposition']) != 'refused':
    print('disposition is %r, whose terminal name is not refused' % (scalar(waiter['disposition']),))
    sys.exit(1)
if scalar(waiter['resolutionCount']) != 1:
    print('resolutionCount is %r, not 1' % (scalar(waiter['resolutionCount']),))
    sys.exit(1)
sys.exit(0)
PY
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

/-- How an awaited signal result prints. The untyped source resolves `Int` as `legacy:<signum>`;
the typed source resolves `Except IO.Error Int` as `ok:<signum>` or `error:<message>`. -/
private class SignalResultText (α : Type) where
  signalText : α → String

private instance : SignalResultText Int where
  signalText n := s!"legacy:{n}"

private instance : SignalResultText (Except IO.Error Int) where
  signalText
    | .ok n => s!"ok:{n}"
    | .error e => s!"error:{toString e}"

private def someSignalText : Option String → String
  | some s => s
  | none   => "none/pending"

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

LEAN
  if [ "${LEANIN_SC28_LEGACY_POLL_PROGRESS:-0}" = "1" ]; then
    cat >>"$1" <<'LEAN'
/-- The completion count for this worker before the signal watch is submitted, read from the legacy
default pump's read-only poll-progress counter. The default path reads the worker's own carrier row
instead. -/
private def sc28PollProgress (_c : Runtime.Carriers 256) (_worker : Nat) : IO Nat :=
  Runtime.Io.defaultPollProgress

/-- Wait, by reading the default pump's read-only poll-progress counter alone, until it reports
`advances` completed polls above `before`. The read loop has no delay and no bound of its own: the
pump is the only thing that moves the count, the `before` reading is taken after the readiness
successor recorded the submission thread, and the invocation's watchdog reports a hang as a setup
error. Two completed advances are required: a poll that began before the watch was submitted can
complete first, and the second advance then completes a poll that began after the submission and
applied it. -/
private def awaitPollAdvances (_c : Runtime.Carriers 256) (_worker : Nat) (before advances : Nat) :
    IO Unit := do
  let target := before + advances
  let mut seen := before
  while seen < target do
    seen ← Runtime.Io.defaultPollProgress
LEAN
  else
    cat >>"$1" <<'LEAN'
/-- The completion count for this worker before the signal watch is submitted, read from the worker's
own carrier row. -/
private def sc28PollProgress (c : Runtime.Carriers 256) (worker : Nat) : IO Nat := do
  let rows ← c.loopObservations
  pollCountOf rows worker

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
LEAN
  fi
  cat >>"$1" <<'LEAN'

/-- Wait, by the result event, for the awaited signal value. The cell is written before the event is
signalled. -/
private def awaitSignalResult (ev : Event) (cell : Std.Mutex (Option String)) : IO String := do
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
  let res0 ← Std.Mutex.new (none : Option String)
  let reg1 ← Std.Mutex.new (none : Option Nat)
  let res1 ← Std.Mutex.new (none : Option String)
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
      (registration : Event) (result : Std.Mutex (Option String)) (resolved : Event) :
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
      (result.atomically do set (some (SignalResultText.signalText value)) : IO Unit)
    let _ ← LeanIn.Task.Async.ofIO (Event.signal resolved)
    pure ()

  -- Place each task in its own worker's LIFO slot before the carriers exist. The slot is owner-local and is
  -- never stolen, so the worker takes this task on its first take; a submit after a worker parks owes no wake
  -- and could leave the waiter parked.
  let queueOn (worker : Nat) (gate : Option Std.BaseMutex)
      (registered : Std.Mutex (Option Nat)) (registration : Event)
      (result : Std.Mutex (Option String)) (resolved : Event) : IO Unit := do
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
      (registration : Event) (result : Std.Mutex (Option String)) (resolved : Event)
      (marker : Nat) : IO Unit := do
    let _ ← awaitRegistration registration registered
    let before ← sc28PollProgress c worker
    awaitPollAdvances c worker before 2
    writeMarker marker
    let _ ← awaitSignalResult resolved result

  let emit (rows : List Runtime.CarrierLoopObservation) (worker : Nat)
      (registered : Std.Mutex (Option Nat)) (result : Std.Mutex (Option String)) : IO Unit := do
    match rowFor rows worker with
    | none => IO.println s!"carrierLoopMissing|worker={worker}"
    | some row =>
        let tid ← registered.atomically do pure (← get)
        let sig ← result.atomically do pure (← get)
        IO.println s!"carrierLoop|taskWorker={worker}|worker={row.workerIndex}|registerTid={someNatText tid}|owner={ownerText row.ownerTid}|handle={row.nativeHandle}|polls={row.pollCount}|signal={someSignalText sig}"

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

# --- the SC31 caller: one harness-clock timer per carrier, the public parallel entry, and a local task
# that leaves the caller's own thread free to advance the clock ————————————————————————————————————

driver_source_sc31() {
  cat >"$1" <<'LEAN'
module

import LeanIn

open LeanIn

/-- How an owner thread is printed: `some:<tid>` or `none`. -/
private def ownerText : Option Nat → String
  | some tid => "some:" ++ toString tid
  | none     => "none"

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

/-- One timer's fire cell: how many times its callback has run and, from the first run only, the thread and
virtual reading it observed. The count is the one-shot cardinality the contract asserts; the first reading is
kept rather than overwritten, so a later invocation is counted without replacing the pair the ownership and
deadline clauses bind. The tuple is `(count, firstTid, firstInstant)`, `(0, 0, 0)` before the first fire. -/
private structure FireCell where
  state : Std.Mutex (Nat × Nat × Nat)
  cv    : Std.Condvar

private def FireCell.new : IO FireCell := do
  return { state := ← Std.Mutex.new (0, 0, 0), cv := ← Std.Condvar.new }

/-- Count one callback under the cell's lock. The first invocation keeps its thread and reading and wakes the
timer's waiter; a later invocation only raises the count. Returns the count before this call, so `0` marks the
first invocation. -/
private def FireCell.record (c : FireCell) (tid instant : Nat) : IO Nat := do
  c.state.atomically do
    let (prior, firstTid, firstInstant) ← get
    if prior == 0 then
      set (1, tid, instant)
      c.cv.notifyAll
    else
      set (prior + 1, firstTid, firstInstant)
    return prior

/-- Block until at least one callback has been counted: the waiter re-checks the count under the cell's own
lock, so a first fire that already ran is not missed. -/
private def FireCell.waitFirst (c : FireCell) : IO Unit := do
  c.state.atomicallyOnce c.cv (pred := do
    let (count, _, _) ← get
    return decide (count ≥ 1)) (k := pure ())

/-- The count and the first callback's thread and reading, under the cell's lock. -/
private def FireCell.read (c : FireCell) : IO (Nat × Nat × Nat) :=
  c.state.atomically do return (← get)

public def main (_args : List String) : IO UInt32 := do
  IO.println "per-carrier loop contract driver"
  let e ← Sched.Executor.new LeanIn.Task.Item 256 2
  -- One harness clock and one clock value shared by both timers: both arms read the same virtual clock and
  -- each is a one-shot public `Clock.schedule`.
  let hc ← Runtime.HarnessClock.new
  let clock := Runtime.HarnessClock.clock hc
  let armEv0 ← Event.new
  let armEv1 ← Event.new
  -- Each timer owns a fire cell: it counts that callback's invocations and keeps the first invocation's
  -- thread and reading, so exactly-once is read from the timer's own record rather than from the number of
  -- output rows.
  let fireCell0 ← FireCell.new
  let fireCell1 ← FireCell.new
  -- One handle per timer: that timer's first fire resolves its own handle, and the program awaits both, so it
  -- cannot return before each timer has fired.
  let timerDone0Cell ← (LeanIn.Task.Join.new : IO (LeanIn.Task.Join Unit))
  let timerDone0Cancel ← LeanIn.Task.Cancel.new
  let timerDone0 : LeanIn.Task.Task Unit := ⟨timerDone0Cell, timerDone0Cancel⟩
  let timerDone1Cell ← (LeanIn.Task.Join.new : IO (LeanIn.Task.Join Unit))
  let timerDone1Cancel ← LeanIn.Task.Cancel.new
  let timerDone1 : LeanIn.Task.Task Unit := ⟨timerDone1Cell, timerDone1Cancel⟩
  -- An arm task per worker: it arms one one-shot timer on the clock this thread shares and signals its own
  -- arm event after the arm returns. The fire callback counts its own invocation under its timer's lock and,
  -- on the first invocation only, keeps that thread and virtual reading, wakes that timer's fired waiter, and
  -- resolves that timer's handle. A later invocation raises the count and changes nothing else, so a
  -- duplicate is visible to the contract as `fireCount` rather than becoming a second resolution of a handle.
  let armTask (delay : Std.Time.Millisecond.Offset) (fireCell : FireCell) (armed : Event)
      (doneCell : LeanIn.Task.Join Unit) : LeanIn.Task.Async Unit := do
    let cancel ← LeanIn.Task.Async.ofIO LeanIn.Task.Cancel.new
    let _ ← LeanIn.Task.Async.ofIO
      (clock.schedule delay cancel (do
        let tid ← IO.getTID
        let instant ← Runtime.HarnessClock.now hc
        let seen ← FireCell.record fireCell tid.toNat instant
        if seen == 0 then
          LeanIn.Task.Join.resolve doneCell (Runtime.sharedPush e) ()))
    let _ ← LeanIn.Task.Async.ofIO (Event.signal armed)
    pure ()
  -- Place each arm task in its own worker's LIFO slot before the carriers start. The slot is owner-local
  -- and never stolen, so each worker arms its timer on its own carrier thread.
  let queueTimer (worker : Nat) (delay : Std.Time.Millisecond.Offset)
      (fireCell : FireCell) (armed : Event) (doneCell : LeanIn.Task.Join Unit) : IO Unit := do
    let cancel ← LeanIn.Task.Cancel.new
    let item := LeanIn.Task.Item.ofIndexed (some cancel)
      (Runtime.fired cancel e (armTask delay fireCell armed doneCell) (fun _ _ => pure ()))
    e.spawnInto worker item
  queueTimer 0 (1 : Std.Time.Millisecond.Offset) fireCell0 armEv0 timerDone0Cell
  queueTimer 1 (2 : Std.Time.Millisecond.Offset) fireCell1 armEv1 timerDone1Cell
  -- The program awaits both timer handles and returns a sentinel: no carrier stays blocked while the caller
  -- advances the clock, and the value is a completion guard, not an outcome.
  let program : LeanIn.Task.Async Nat := do
    let _ ← LeanIn.Task.Async.await timerDone0
    let _ ← LeanIn.Task.Async.await timerDone1
    pure 424242
  -- The public entry runs on its own dedicated local task, so the caller's own thread is free to wait for
  -- the arms and then advance the shared harness clock: once to the 1 ms deadline, wait for worker 0's timer
  -- to fire once, once more to the 2 ms deadline, wait for worker 1's timer to fire once.
  let root ← IO.asTask (Runtime.runCarriersWait e 2 program) _root_.Task.Priority.dedicated
  Event.wait armEv0
  Event.wait armEv1
  let _ ← Runtime.HarnessClock.advance hc
  FireCell.waitFirst fireCell0
  let _ ← Runtime.HarnessClock.advance hc
  FireCell.waitFirst fireCell1
  match ← IO.wait root with
  | .error err => throw err
  | .ok (c, sentinel) =>
      IO.println s!"carrierRunSentinel={sentinel}"
      -- The public call has stopped and joined the carriers; the observation rows it returns and each timer's
      -- fire cell are read here, and each timer record is paired with the returned row for the worker its
      -- timer was armed on. No callback of a stopped loop can run after this read, so the count is total.
      let rows ← c.loopObservations
      let obsFor (worker : Nat) : Option Runtime.CarrierLoopObservation :=
        rows.find? (fun row => row.workerIndex == worker)
      let fireFor (worker : Nat) : IO (Nat × Nat × Nat) :=
        match worker with
        | 0 => FireCell.read fireCell0
        | 1 => FireCell.read fireCell1
        | _ => return (0, 0, 0)
      let emit (worker : Nat) : IO Unit := do
        let (count, tid, instant) ← fireFor worker
        match obsFor worker with
        | some row =>
            if count == 0 then
              IO.println s!"carrierTimerMissing|fireWorker={worker}"
            else
              IO.println s!"carrierTimer|fireWorker={worker}|worker={row.workerIndex}|fireCount={count}|fireTid={tid}|owner={ownerText row.ownerTid}|fireInstant={instant}"
        | none => IO.println s!"carrierTimerMissing|fireWorker={worker}"
      emit 0
      emit 1
      return 0
LEAN
}

# --- the SC32 caller: two never-due harness timers on one carrier, retired by the public teardown ————————

driver_source_sc32() {
  cat >"$1" <<'LEAN'
module

import LeanIn

open LeanIn

/-- One retirement continuation's log entry: the unique id it appended, the distinct sentinel it raises in
the target mode, and the sequence number the append wrote under the log's own lock. -/
private structure Call where
  id       : String
  sentinel : String
  seq      : Nat

/-- Append one continuation's entry under the log's lock and return its sequence number. The log is read
only after the public call has stopped and joined the carrier, so the order it holds is complete. -/
private def CallLog.push (log : Std.Mutex (List Call)) (id sentinel : String) : IO Nat := do
  log.atomically do
    let seen ← get
    let n := seen.length + 1
    set (seen ++ [{ id := id, sentinel := sentinel, seq := n }])
    return n

private def CallLog.read (log : Std.Mutex (List Call)) : IO (List Call) :=
  log.atomically do return (← get)

public def main (args : List String) : IO UInt32 := do
  let mode := args.headD "control"
  let target := mode == "target"
  IO.println "per-carrier loop contract driver"
  let e ← Sched.Executor.new LeanIn.Task.Item 256 2
  -- One static harness clock: two future deadlines are armed through the public `Clock.scheduleCancel` and
  -- the clock is never advanced, so the carrier's teardown retires the timers rather than firing them.
  let hc ← Runtime.HarnessClock.new
  let clock := Runtime.HarnessClock.clock hc
  let log ← Std.Mutex.new ([] : List Call)
  -- One retirement continuation per timer. It appends its own id and sentinel; in the target mode it then
  -- raises that sentinel. The control mode's continuation returns normally.
  let continuation (id sentinel : String) : IO Unit := do
    let _ ← CallLog.push log id sentinel
    if target then
      throw (IO.userError sentinel)
  -- The program runs on the single carrier, so both arms take that carrier's own harness route. It returns
  -- a sentinel; the public entry stops and joins the carrier, whose teardown runs the continuations.
  let program : LeanIn.Task.Async Nat := do
    let cancel0 ← LeanIn.Task.Async.ofIO LeanIn.Task.Cancel.new
    let _ ← LeanIn.Task.Async.ofIO
      (clock.scheduleCancel (1000 : Std.Time.Millisecond.Offset) cancel0
        (pure () : IO Unit) (continuation "alpha" "SC32_SENTINEL_ALPHA"))
    let cancel1 ← LeanIn.Task.Async.ofIO LeanIn.Task.Cancel.new
    let _ ← LeanIn.Task.Async.ofIO
      (clock.scheduleCancel (2000 : Std.Time.Millisecond.Offset) cancel1
        (pure () : IO Unit) (continuation "beta" "SC32_SENTINEL_BETA"))
    pure 424242
  -- The observed act: one public `runCarriers` call with one carrier. The control mode's call returns after
  -- the program and the teardown; the target mode's raises the surfaced teardown error.
  let outcome : Except IO.Error (Runtime.Carriers 256 × Nat) ←
    try
      let result ← Runtime.runCarriers e 1 program
      pure (Except.ok result : Except IO.Error (Runtime.Carriers 256 × Nat))
    catch err =>
      pure (Except.error err)
  let calls ← CallLog.read log
  for c in calls do
    IO.println s!"sc32Call|id={c.id}|sentinel={c.sentinel}|seq={c.seq}"
  match outcome with
  | .ok (_, sentinel) =>
      if target then
        IO.println "sc32TargetNoError=1"
      else
        IO.println s!"sc32ControlResult|sentinel={sentinel}"
      return 0
  | .error err =>
      if target then
        IO.println s!"sc32Error|error={toString err}"
      else
        IO.println s!"sc32ControlError|error={toString err}"
      return 0
LEAN
}

# --- the SC33 caller: a local positive fire control, then one target armed on worker 0 and retired from
# worker 1 ——————————————————————————————————————————————————————————————————————————————————————

driver_source_sc33() {
  cat >"$1" <<'LEAN'
module

import LeanIn

open LeanIn

/-- A one-shot event: a flag under a lock and a condition variable to park on. A signal sets the flag
and wakes every waiter under the same lock the waiter re-checks it under, so a signal is never lost and
a wait costs no poll and no delay. -/
private structure Event where
  state : Std.Mutex Bool
  cv    : Std.Condvar

private def Event.new : IO Event := do
  return { state := ← Std.Mutex.new false, cv := ← Std.Condvar.new }

private def Event.signal (ev : Event) : IO Unit := do
  ev.state.atomically do
    set true
    ev.cv.notifyAll

private def Event.wait (ev : Event) : IO Unit := do
  ev.state.atomicallyOnce ev.cv (pred := do return (← get)) (k := pure ())

/-- Count one callback under its cell's own lock. -/
private def bump (cell : Std.Mutex Nat) : IO Unit := do
  cell.atomically do modify (fun n => n + 1)

/-- The count a callback cell holds. -/
private def countOf (cell : Std.Mutex Nat) : IO Nat :=
  cell.atomically do return (← get)

/-- What the invoking thread observed around the explicit target retirement call: the target's two callback
counts, the call's own outcome, and the harness marker counts read before and after it. -/
private structure TargetResult where
  fireCount           : Nat
  cancelCount         : Nat
  retire              : String
  pendingBeforeRetire : Nat
  pendingAfterRetire  : Nat

/-- What the invoking thread observed of the distinct sibling timer: the worker that armed it, its own
callback counts and the marker count in the same pre-cleanup snapshot the target record uses, and the outcome
and callback/marker readings of its own explicit cleanup. -/
private structure SiblingResult where
  worker                    : Nat
  fireAfterTargetRetire     : Nat
  onCancelAfterTargetRetire : Nat
  pendingAfterTargetRetire  : Nat
  cleanup                   : String
  onCancelAfterCleanup      : Nat
  pendingAfterCleanup       : Nat

public def main (_args : List String) : IO UInt32 := do
  IO.println "per-carrier loop contract driver"
  let e ← Sched.Executor.new LeanIn.Task.Item 256 2
  -- One static harness clock, shared by the control, the target and the sibling. It is never advanced for a
  -- carrier timer.
  let hc ← Runtime.HarnessClock.new
  let clock := Runtime.HarnessClock.clock hc
  -- The positive control runs on the caller's own thread before any carrier exists: a local `Clock.schedule`
  -- timer fires once when the single `HarnessClock.advance` moves the instant to its deadline.
  let controlFires ← Std.Mutex.new (0 : Nat)
  let controlCancel ← LeanIn.Task.Cancel.new
  clock.schedule (1 : Std.Time.Millisecond.Offset) controlCancel (bump controlFires)
  let controlArmed ← Runtime.HarnessClock.pending hc
  let _ ← Runtime.HarnessClock.advance hc
  let controlAfter ← Runtime.HarnessClock.pending hc
  let controlFired ← countOf controlFires
  IO.println s!"sc33Control|fire={controlFired}|pendingArmed={controlArmed}|pendingAfter={controlAfter}"
  -- The target's and the sibling's shared state, created before the carriers exist. Worker 0's arm task writes
  -- the target retirement call. Worker 1's invoke task arms the sibling, calls the target retirement
  -- synchronously, snapshots both timers, publishes the target record, then calls the sibling's own retirement
  -- and publishes the sibling record. All of it happens before shutdown can touch the cells.
  let targetCancel ← LeanIn.Task.Cancel.new
  let targetFires ← Std.Mutex.new (0 : Nat)
  let targetCancels ← Std.Mutex.new (0 : Nat)
  let siblingCancel ← LeanIn.Task.Cancel.new
  let siblingFires ← Std.Mutex.new (0 : Nat)
  let siblingCancels ← Std.Mutex.new (0 : Nat)
  let closureCell ← Std.Mutex.new (none : Option (IO Unit))
  let resultCell ← Std.Mutex.new (none : Option TargetResult)
  let siblingResultCell ← Std.Mutex.new (none : Option SiblingResult)
  let armedEv ← Event.new
  let doneCell ← (LeanIn.Task.Join.new : IO (LeanIn.Task.Join Unit))
  let doneCancel ← LeanIn.Task.Cancel.new
  let done : LeanIn.Task.Task Unit := ⟨doneCell, doneCancel⟩
  -- The target's fire is inert once the clock stops moving, and its retirement counts its own invocation
  -- before raising the sentinel the explicit call must surface.
  let fireTarget : IO Unit := bump targetFires
  let onCancelTarget : IO Unit := do
    bump targetCancels
    throw (IO.userError "SC33_SENTINEL_TARGET")
  -- Worker 0's task: arm exactly one future target through the public `Clock.scheduleCancel` on this same
  -- clock. It is the first timer on worker 0's loop. Publish the returned retirement call and signal the
  -- invoke task.
  let armTask : LeanIn.Task.Async Unit := do
    let retire ← LeanIn.Task.Async.ofIO
      (clock.scheduleCancel (1000 : Std.Time.Millisecond.Offset) targetCancel fireTarget onCancelTarget)
    let _ ← LeanIn.Task.Async.ofIO
      (closureCell.atomically do set (some retire : Option (IO Unit)))
    let _ ← LeanIn.Task.Async.ofIO (Event.signal armedEv)
    pure ()
  -- Worker 1's task: wait for the target publication, then arm the sibling as the first timer on this loop,
  -- read the before-retirement marker count, set the target token, and call the published target retirement
  -- on this thread. Snapshot the target outcome and both timers' own callback counts and marker counts, publish
  -- the target record, and only then invoke the sibling's own returned retirement and publish its record, all
  -- before resolving the program's handle.
  let invokeTask : LeanIn.Task.Async Unit := do
    let _ ← LeanIn.Task.Async.ofIO (Event.wait armedEv)
    let targetRetire ← LeanIn.Task.Async.ofIO do
      match ← closureCell.atomically do pure (← get) with
      | some call => pure call
      | none => throw (IO.userError "SC33: the arm task published no retirement call")
    let siblingRetire ← LeanIn.Task.Async.ofIO
      (clock.scheduleCancel (2000 : Std.Time.Millisecond.Offset) siblingCancel
        (bump siblingFires) (bump siblingCancels))
    let pendingBeforeRetire ← LeanIn.Task.Async.ofIO (Runtime.HarnessClock.pending hc)
    let _ ← LeanIn.Task.Async.ofIO (LeanIn.Task.Cancel.set targetCancel : IO Unit)
    let outcome : String ← LeanIn.Task.Async.ofIO do
      try
        targetRetire
        return "ok"
      catch err =>
        return s!"error:{toString err}"
    let fireCount ← LeanIn.Task.Async.ofIO (countOf targetFires)
    let cancelCount ← LeanIn.Task.Async.ofIO (countOf targetCancels)
    let pendingAfterRetire ← LeanIn.Task.Async.ofIO (Runtime.HarnessClock.pending hc)
    let siblingFire ← LeanIn.Task.Async.ofIO (countOf siblingFires)
    let siblingCancelBefore ← LeanIn.Task.Async.ofIO (countOf siblingCancels)
    let siblingPendingBefore ← LeanIn.Task.Async.ofIO (Runtime.HarnessClock.pending hc)
    let _ ← LeanIn.Task.Async.ofIO
      (resultCell.atomically do
        set (some ({ fireCount := fireCount, cancelCount := cancelCount, retire := outcome,
                     pendingBeforeRetire := pendingBeforeRetire,
                     pendingAfterRetire := pendingAfterRetire } : TargetResult)
              : Option TargetResult))
    let cleanup : String ← LeanIn.Task.Async.ofIO do
      try
        siblingRetire
        return "ok"
      catch err =>
        return s!"error:{toString err}"
    let siblingCancelAfter ← LeanIn.Task.Async.ofIO (countOf siblingCancels)
    let pendingAfterCleanup ← LeanIn.Task.Async.ofIO (Runtime.HarnessClock.pending hc)
    let _ ← LeanIn.Task.Async.ofIO
      (siblingResultCell.atomically do
        set (some ({ worker := 1, fireAfterTargetRetire := siblingFire,
                     onCancelAfterTargetRetire := siblingCancelBefore,
                     pendingAfterTargetRetire := siblingPendingBefore,
                     cleanup := cleanup, onCancelAfterCleanup := siblingCancelAfter,
                     pendingAfterCleanup := pendingAfterCleanup } : SiblingResult)
              : Option SiblingResult))
    let _ ← LeanIn.Task.Async.ofIO
      (LeanIn.Task.Join.resolve doneCell (Runtime.sharedPush e) ())
    pure ()
  -- The program only awaits the invoke task's handle: it never blocks the carrier that owns the target's
  -- loop, and the handle is resolved from snapshots taken before the entry stops the carriers.
  let program : LeanIn.Task.Async Nat := do
    let _ ← LeanIn.Task.Async.await done
    pure 424242
  -- Place one task in each worker's LIFO slot before the carriers exist. The slot is owner-local and is never
  -- stolen, so worker 0 arms the target and worker 1 arms the sibling and invokes the target.
  let queueOn (worker : Nat) (body : LeanIn.Task.Async Unit) : IO Unit := do
    let cancel ← LeanIn.Task.Cancel.new
    let item := LeanIn.Task.Item.ofIndexed (some cancel)
      (Runtime.fired cancel e body (fun _ _ => pure ()))
    e.spawnInto worker item
  queueOn 0 armTask
  queueOn 1 invokeTask
  let outcome : Except IO.Error (Runtime.Carriers 256 × Nat) ←
    try
      let result ← Runtime.runCarriers e 2 program
      pure (Except.ok result : Except IO.Error (Runtime.Carriers 256 × Nat))
    catch err =>
      pure (Except.error err)
  -- Both records are read from the snapshots the invoking thread wrote before the handle resolved, so a
  -- retirement that missed a timer cannot be added to these counts by teardown.
  match ← resultCell.atomically do pure (← get) with
  | some result =>
      IO.println s!"sc33Target|fire={result.fireCount}|onCancel={result.cancelCount}|retire={result.retire}|pendingBeforeRetire={result.pendingBeforeRetire}|pendingAfterRetire={result.pendingAfterRetire}"
  | none => IO.println "sc33TargetMissing=1"
  match ← siblingResultCell.atomically do pure (← get) with
  | some result =>
      IO.println s!"sc33Sibling|worker={result.worker}|fireAfterTargetRetire={result.fireAfterTargetRetire}|onCancelAfterTargetRetire={result.onCancelAfterTargetRetire}|pendingAfterTargetRetire={result.pendingAfterTargetRetire}|cleanup={result.cleanup}|onCancelAfterCleanup={result.onCancelAfterCleanup}|pendingAfterCleanup={result.pendingAfterCleanup}"
  | none => IO.println "sc33SiblingMissing=1"
  -- The entry's own error is reported for the run log; the records above are the snapshots the Then reads.
  match outcome with
  | .ok _ => pure ()
  | .error err => IO.println s!"sc33EntryError={toString err}"
  return 0
LEAN
}

# --- the SC35 caller: one public signal waiter parked on worker 0, refused once by the public teardown —————

driver_source_sc35() {
  cat >"$1" <<'LEAN'
module

import LeanIn

open LeanIn

/-- A one-shot event: a flag under a lock and a condition variable to park on. A signal sets the flag and
wakes every waiter under the same lock the waiter re-checks it under, so a signal is never lost and a wait
costs no poll and no delay. -/
private structure Event where
  state : Std.Mutex Bool
  cv    : Std.Condvar

private def Event.new : IO Event := do
  return { state := ← Std.Mutex.new false, cv := ← Std.Condvar.new }

private def Event.signal (ev : Event) : IO Unit := do
  ev.state.atomically do
    set true
    ev.cv.notifyAll

private def Event.wait (ev : Event) : IO Unit := do
  ev.state.atomicallyOnce ev.cv (pred := do return (← get)) (k := pure ())

/-- Count one normal continuation under its own cell's lock. -/
private def bump (cell : Std.Mutex Nat) : IO Unit := do
  cell.atomically do modify (fun n => n + 1)

/-- The count a continuation cell holds. -/
private def countOf (cell : Std.Mutex Nat) : IO Nat :=
  cell.atomically do return (← get)

/-- How an awaited signal result prints. The untyped source resolves `Int` as `legacy:<signum>`;
the typed source resolves `Except IO.Error Int` as `ok:<signum>` or `error:<message>`. -/
private class SignalResultText (α : Type) where
  signalText : α → String

private instance : SignalResultText Int where
  signalText n := s!"legacy:{n}"

private instance : SignalResultText (Except IO.Error Int) where
  signalText
    | .ok n => s!"ok:{n}"
    | .error e => s!"error:{toString e}"

private def someSignalText : Option String → String
  | some s => s
  | none   => "none/pending"

/-- Wait, by the registration event, for a readiness successor to record the thread the watch was submitted
from. The event is signalled after the cell is written, so the read cannot see a missing value. -/
private def awaitRegistration (ev : Event) (cell : Std.Mutex (Option Nat)) : IO Nat := do
  Event.wait ev
  match ← cell.atomically do pure (← get) with
  | some tid => return tid
  | none =>
      throw (IO.userError "per-carrier loop: the registration event fired without a thread id")

public def main (args : List String) : IO UInt32 := do
  let dir := args.headD "."
  IO.println "per-carrier loop contract driver"
  let hooks ← Runtime.Hooks.new
  let e ← Sched.Executor.new LeanIn.Task.Item 256 1
  let reg1 ← Std.Mutex.new (none : Option Nat)
  let reg2 ← Std.Mutex.new (none : Option Nat)
  let regEv1 ← Event.new
  let regEv2 ← Event.new
  let completions ← Std.Mutex.new (0 : Nat)
  let result2 ← Std.Mutex.new (none : Option String)

  -- Queue a readiness successor in worker 0's LIFO slot. The slot is owner-local and is never stolen, so
  -- the same worker takes this successor only after `awaitSignal` has submitted the watch and suspended.
  let queueSuccessor (registered : Std.Mutex (Option Nat)) (registration : Event) :
      LeanIn.Task.Async Unit := do
    let cancel ← LeanIn.Task.Async.ofIO LeanIn.Task.Cancel.new
    let readiness : LeanIn.Task.Async Unit := do
      let tid ← LeanIn.Task.Async.ofIO IO.getTID
      let _ ← LeanIn.Task.Async.ofIO
        (registered.atomically do set (some tid.toNat) : IO Unit)
      let _ ← LeanIn.Task.Async.ofIO (Event.signal registration)
      pure ()
    let _ ← LeanIn.Task.Async.ofIO <|
      e.spawnInto 0
        (LeanIn.Task.Item.ofIndexed (some cancel)
          (Runtime.fired cancel e readiness (fun _ _ => pure ())))
    pure ()

  -- One task on worker 0: arm a SIGTERM wait, record the normal continuation once it resolves, then arm a
  -- second SIGTERM wait that receives no signal and stays parked until the caller tears the carrier down.
  let body : LeanIn.Task.Async Unit := do
    let _ ← queueSuccessor reg1 regEv1
    let _ ← Runtime.awaitSignal hooks .sigterm false
    let _ ← LeanIn.Task.Async.ofIO (bump completions)
    let _ ← queueSuccessor reg2 regEv2
    let value2 ← Runtime.awaitSignal hooks .sigterm false
    let _ ← LeanIn.Task.Async.ofIO
      (result2.atomically do set (some (SignalResultText.signalText value2)) : IO Unit)
    pure ()

  let cancel ← LeanIn.Task.Cancel.new
  let item := LeanIn.Task.Item.ofIndexed (some cancel)
    (Runtime.fired cancel e body (fun _ _ => pure ()))
  e.spawnInto 0 item

  let c ← Runtime.startCarriers e 1
  -- Wait for the first watch to be submitted and parked, then publish the marker the fixture answers with
  -- exactly one SIGTERM. That signal must resolve the first wait and let the same task reach the second.
  let _ ← awaitRegistration regEv1 reg1
  IO.FS.writeFile (dir ++ "/ready-0") (toString (← IO.Process.getPID) ++ "\n")
  -- The second readiness event proves the second watch was submitted and its waiter parked. No second
  -- signal is sent; the caller now tears the carriers down through the public stop/wake/join boundary.
  let _ ← awaitRegistration regEv2 reg2
  c.stop
  LeanIn.Runtime.Io.wakeCarrierLoops
  c.join
  let completed ← countOf completions
  IO.println s!"sc35Control|completions={completed}"
  -- The carrier's teardown resolves the parked waiter and enqueues its continuation. Drain the stopped
  -- executor through its public driver step so that continuation records the normalized public result
  -- before the row is read.
  let mut more := true
  while more do
    match ← e.work with
    | some it => it.fire
    | none => do
        more := false
        pure ()
  let signal2 ← result2.atomically do pure (← get)
  IO.println s!"sc35Result|signal={someSignalText signal2}"
  let rows ← c.loopObservations
  for row in rows do
    IO.println s!"sc35Row|{((reprStr row).replace "\n" " ")}"
  return 0
LEAN
}

# driver_source <path> — emit the caller source for this scenario.
driver_source() {
  case "$scenario" in
  SC28) driver_source_sc28 "$1" ;;
  SC29) driver_source_sc29 "$1" ;;
  SC30) driver_source_sc30 "$1" ;;
  SC31) driver_source_sc31 "$1" ;;
  SC32) driver_source_sc32 "$1" ;;
  SC33) driver_source_sc33 "$1" ;;
  SC35) driver_source_sc35 "$1" ;;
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
row_ok0="carrierLoop|taskWorker=0|worker=0|registerTid=101|owner=some:101|handle=9001|polls=4|signal=ok:15"
row_ok1="carrierLoop|taskWorker=1|worker=1|registerTid=202|owner=some:202|handle=9002|polls=5|signal=ok:15"
rows_ok "$row_ok0" "$row_ok1" ||
  setup_error "SC28: the row detector rejected a well-formed pair" \
    "row A: [$row_ok0]" "row B: [$row_ok1]"
rows_ok "$row_ok1" "$row_ok0" ||
  setup_error "SC28: the row detector rejected the well-formed pair in the other order"
! rows_ok "carrierLoop|taskWorker=0|worker=0|registerTid=101|owner=some:999|handle=9001|polls=4|signal=ok:15" "$row_ok1" ||
  setup_error "SC28: the row detector accepted an owner that is not the registration thread"
! rows_ok "$row_ok0" "carrierLoop|taskWorker=1|worker=1|registerTid=202|owner=some:202|handle=9001|polls=5|signal=ok:15" ||
  setup_error "SC28: the row detector accepted one native handle for both carriers"
! rows_ok "carrierLoop|taskWorker=0|worker=0|registerTid=101|owner=some:101|handle=9001|polls=0|signal=ok:15" "$row_ok1" ||
  setup_error "SC28: the row detector accepted a poll count of zero"
! rows_ok "$row_ok0" "carrierLoop|taskWorker=1|worker=1|registerTid=202|owner=some:202|handle=9002|polls=5|signal=none" ||
  setup_error "SC28: the row detector accepted an unresolved result"
! rows_ok "carrierLoop|taskWorker=1|worker=0|registerTid=101|owner=some:101|handle=9001|polls=4|signal=ok:15" "$row_ok1" ||
  setup_error "SC28: the row detector accepted a row that does not belong to its queued worker"
! rows_ok "$row_ok0" ||
  setup_error "SC28: the row detector accepted a single row"
printf 'SC28 control: rejected an owner mismatch, one shared handle, a zero poll count, an unresolved result, and a mislabelled worker\n'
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
elif [ "$scenario" = "SC30" ]; then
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
elif [ "$scenario" = "SC31" ]; then
# The timer-row detector is exercised on a well-formed pair built from the record syntax alone and on
# near misses it must reject. A control that does not hold is a fixture defect, reported as a setup error
# separately from the scenario's Then.
timer_ok0="carrierTimer|fireWorker=0|worker=0|fireCount=1|fireTid=101|owner=some:101|fireInstant=1000000"
timer_ok1="carrierTimer|fireWorker=1|worker=1|fireCount=1|fireTid=202|owner=some:202|fireInstant=2000000"
timer_rows_ok "$timer_ok0" "$timer_ok1" ||
  setup_error "SC31: the timer-row detector rejected a well-formed pair" \
    "row A: [$timer_ok0]" "row B: [$timer_ok1]"
timer_rows_ok "$timer_ok1" "$timer_ok0" ||
  setup_error "SC31: the timer-row detector rejected the well-formed pair in the other order"
! timer_rows_ok "carrierTimer|fireWorker=0|worker=0|fireCount=1|fireTid=101|owner=some:999|fireInstant=1000000" "$timer_ok1" ||
  setup_error "SC31: the timer-row detector accepted a firing thread that is not the row's owner"
! timer_rows_ok "carrierTimer|fireWorker=0|worker=1|fireCount=1|fireTid=101|owner=some:101|fireInstant=1000000" "$timer_ok1" ||
  setup_error "SC31: the timer-row detector accepted a row whose worker is not its timer's worker"
! timer_rows_ok "carrierTimer|fireWorker=0|worker=0|fireCount=1|fireTid=101|owner=some:101|fireInstant=2000000" "$timer_ok1" ||
  setup_error "SC31: the timer-row detector accepted a wrong deadline for worker 0"
! timer_rows_ok "carrierTimer|fireWorker=0|worker=0|fireCount=0|fireTid=101|owner=some:101|fireInstant=1000000" "$timer_ok1" ||
  setup_error "SC31: the timer-row detector accepted a zero fire count for worker 0"
! timer_rows_ok "$timer_ok0" "carrierTimer|fireWorker=1|worker=1|fireCount=2|fireTid=202|owner=some:202|fireInstant=2000000" ||
  setup_error "SC31: the timer-row detector accepted a repeated fire count for worker 1"
! timer_rows_ok "$timer_ok0" ||
  setup_error "SC31: the timer-row detector accepted a single row"
printf 'SC31 control: rejected a firing thread that is not the row owner, a row whose worker is not its timer worker, a wrong deadline, a zero fire count, a repeated fire count, and a single row\n'
elif [ "$scenario" = "SC32" ]; then
# The callback-log detector is exercised on a well-formed pair in both logged orders and on near misses it
# must reject; the target detector accepts a two-sentinel error whose first failure is the first logged
# callback's, and rejects a reversed or truncated error. A control that does not hold is a fixture defect,
# reported as a setup error separately from the scenario's Then.
sc32_ok0="sc32Call|id=alpha|sentinel=SC32_SENTINEL_ALPHA|seq=1"
sc32_ok1="sc32Call|id=beta|sentinel=SC32_SENTINEL_BETA|seq=2"
sc32_rev0="sc32Call|id=beta|sentinel=SC32_SENTINEL_BETA|seq=1"
sc32_rev1="sc32Call|id=alpha|sentinel=SC32_SENTINEL_ALPHA|seq=2"
sc32_calls_ok "$sc32_ok0" "$sc32_ok1" ||
  setup_error "SC32: the call-log detector rejected a well-formed pair"
sc32_calls_ok "$sc32_rev0" "$sc32_rev1" ||
  setup_error "SC32: the call-log detector rejected a well-formed pair in the other order"
! sc32_calls_ok "sc32Call|id=alpha|sentinel=SC32_SENTINEL_ALPHA|seq=1" "sc32Call|id=alpha|sentinel=SC32_SENTINEL_BETA|seq=2" ||
  setup_error "SC32: the call-log detector accepted one callback id twice"
! sc32_calls_ok "sc32Call|id=alpha|sentinel=SC32_SENTINEL_ALPHA|seq=1" "sc32Call|id=beta|sentinel=SC32_SENTINEL_ALPHA|seq=2" ||
  setup_error "SC32: the call-log detector accepted one sentinel for both callbacks"
! sc32_calls_ok "sc32Call|id=alpha|sentinel=SC32_SENTINEL_ALPHA|seq=2" "sc32Call|id=beta|sentinel=SC32_SENTINEL_BETA|seq=1" ||
  setup_error "SC32: the call-log detector accepted a reversed sequence"
! sc32_calls_ok "sc32Call|id=alpha|sentinel=SC32_SENTINEL_ALPHA" "$sc32_ok1" ||
  setup_error "SC32: the call-log detector accepted a record with a missing field"
! sc32_calls_ok "sc32Call|id=alpha|sentinel=SC32_SENTINEL_ALPHA|seq=1|extra=0" "$sc32_ok1" ||
  setup_error "SC32: the call-log detector accepted a record with an extra field"
! sc32_calls_ok "$sc32_ok0" ||
  setup_error "SC32: the call-log detector accepted a single record"
sc32_err_ok="Io.CarrierLoop.abortAll: teardown: SC32_SENTINEL_ALPHA; later teardown steps also failed: SC32_SENTINEL_BETA"
sc32_error_ok "$sc32_ok0" "$sc32_ok1" "$sc32_err_ok" ||
  setup_error "SC32: the error detector rejected an error whose first failure is the first logged callback"
! sc32_error_ok "$sc32_ok0" "$sc32_ok1" "Io.CarrierLoop.abortAll: teardown: SC32_SENTINEL_BETA; later teardown steps also failed: SC32_SENTINEL_ALPHA" ||
  setup_error "SC32: the error detector accepted an error that names the later callback first"
! sc32_error_ok "$sc32_ok0" "$sc32_ok1" "Io.CarrierLoop.abortAll: teardown: SC32_SENTINEL_ALPHA" ||
  setup_error "SC32: the error detector accepted an error that dropped the later callback's failure"
! sc32_error_ok "$sc32_ok0" "$sc32_ok1" "Io.CarrierLoop.abortAll: teardown: SC32_SENTINEL_BETA" ||
  setup_error "SC32: the error detector accepted an error that dropped the first callback's failure"
printf 'SC32 control: rejected a repeated callback id, one sentinel for both callbacks, a reversed sequence, a missing or extra field, and a single record; the error detector rejected a reversed order and either sentinel alone\n'
elif [ "$scenario" = "SC33" ]; then
sc33_control_ok="sc33Control|fire=1|pendingArmed=1|pendingAfter=0"
sc33_target_ok_rec="sc33Target|fire=0|onCancel=1|retire=error:SC33_SENTINEL_TARGET|pendingBeforeRetire=2|pendingAfterRetire=1"
sc33_sibling_ok_rec="sc33Sibling|worker=1|fireAfterTargetRetire=0|onCancelAfterTargetRetire=0|pendingAfterTargetRetire=1|cleanup=ok|onCancelAfterCleanup=1|pendingAfterCleanup=0"
sc33_ok "$sc33_control_ok" "$sc33_target_ok_rec" "$sc33_sibling_ok_rec" ||
  setup_error "SC33: the record detector rejected a well-formed control/target/sibling triple" \
    "control: [$sc33_control_ok]" "target: [$sc33_target_ok_rec]" "sibling: [$sc33_sibling_ok_rec]"
! sc33_ok "sc33Control|fire=0|pendingArmed=1|pendingAfter=0" "$sc33_target_ok_rec" "$sc33_sibling_ok_rec" ||
  setup_error "SC33: the record detector accepted a control that never fired"
! sc33_ok "sc33Control|fire=1|pendingArmed=0|pendingAfter=0" "$sc33_target_ok_rec" "$sc33_sibling_ok_rec" ||
  setup_error "SC33: the record detector accepted a control marker that was not present while armed"
! sc33_ok "sc33Control|fire=1|pendingArmed=1|pendingAfter=1" "$sc33_target_ok_rec" "$sc33_sibling_ok_rec" ||
  setup_error "SC33: the record detector accepted a control marker that survived the advance"
! sc33_ok "$sc33_control_ok" "sc33Target|fire=1|onCancel=1|retire=error:SC33_SENTINEL_TARGET|pendingBeforeRetire=2|pendingAfterRetire=1" "$sc33_sibling_ok_rec" ||
  setup_error "SC33: the record detector accepted a target that fired without an advance"
! sc33_ok "$sc33_control_ok" "sc33Target|fire=0|onCancel=0|retire=error:SC33_SENTINEL_TARGET|pendingBeforeRetire=2|pendingAfterRetire=1" "$sc33_sibling_ok_rec" ||
  setup_error "SC33: the record detector accepted a target retirement that ran no continuation"
! sc33_ok "$sc33_control_ok" "sc33Target|fire=0|onCancel=2|retire=error:SC33_SENTINEL_TARGET|pendingBeforeRetire=2|pendingAfterRetire=1" "$sc33_sibling_ok_rec" ||
  setup_error "SC33: the record detector accepted a target retirement that ran twice"
! sc33_ok "$sc33_control_ok" "sc33Target|fire=0|onCancel=1|retire=ok|pendingBeforeRetire=2|pendingAfterRetire=1" "$sc33_sibling_ok_rec" ||
  setup_error "SC33: the record detector accepted an explicit target retirement that returned normally"
! sc33_ok "$sc33_control_ok" "sc33Target|fire=0|onCancel=1|retire=error:SC33_OTHER|pendingBeforeRetire=2|pendingAfterRetire=1" "$sc33_sibling_ok_rec" ||
  setup_error "SC33: the record detector accepted a target retirement error that is not the continuation's sentinel"
! sc33_ok "$sc33_control_ok" "sc33Target|fire=0|onCancel=1|retire=error:SC33_SENTINEL_TARGET|pendingBeforeRetire=1|pendingAfterRetire=1" "$sc33_sibling_ok_rec" ||
  setup_error "SC33: the record detector accepted fewer than two carrier markers before the target retirement"
! sc33_ok "$sc33_control_ok" "sc33Target|fire=0|onCancel=1|retire=error:SC33_SENTINEL_TARGET|pendingBeforeRetire=3|pendingAfterRetire=1" "$sc33_sibling_ok_rec" ||
  setup_error "SC33: the record detector accepted more than the two expected carrier markers"
! sc33_ok "$sc33_control_ok" "sc33Target|fire=0|onCancel=1|retire=error:SC33_SENTINEL_TARGET|pendingBeforeRetire=2|pendingAfterRetire=0" "$sc33_sibling_ok_rec" ||
  setup_error "SC33: the record detector accepted a target retirement that left no sibling marker"
! sc33_ok "$sc33_control_ok" "sc33Target|fire=0|onCancel=1|retire=error:SC33_SENTINEL_TARGET|pendingBeforeRetire=2|pendingAfterRetire=2" "$sc33_sibling_ok_rec" ||
  setup_error "SC33: the record detector accepted a target retirement that left two carrier markers"
! sc33_ok "$sc33_control_ok" "$sc33_target_ok_rec" "sc33Sibling|worker=0|fireAfterTargetRetire=0|onCancelAfterTargetRetire=0|pendingAfterTargetRetire=1|cleanup=ok|onCancelAfterCleanup=1|pendingAfterCleanup=0" ||
  setup_error "SC33: the record detector accepted a sibling reported on worker 0"
! sc33_ok "$sc33_control_ok" "$sc33_target_ok_rec" "sc33Sibling|worker=1|fireAfterTargetRetire=1|onCancelAfterTargetRetire=0|pendingAfterTargetRetire=1|cleanup=ok|onCancelAfterCleanup=1|pendingAfterCleanup=0" ||
  setup_error "SC33: the record detector accepted a sibling that fired before its own cleanup"
! sc33_ok "$sc33_control_ok" "$sc33_target_ok_rec" "sc33Sibling|worker=1|fireAfterTargetRetire=0|onCancelAfterTargetRetire=1|pendingAfterTargetRetire=1|cleanup=ok|onCancelAfterCleanup=1|pendingAfterCleanup=0" ||
  setup_error "SC33: the record detector accepted a target retirement that ran the sibling's continuation"
! sc33_ok "$sc33_control_ok" "$sc33_target_ok_rec" "sc33Sibling|worker=1|fireAfterTargetRetire=0|onCancelAfterTargetRetire=0|pendingAfterTargetRetire=0|cleanup=ok|onCancelAfterCleanup=1|pendingAfterCleanup=0" ||
  setup_error "SC33: the record detector accepted a sibling marker absent after the target retirement"
! sc33_ok "$sc33_control_ok" "$sc33_target_ok_rec" "sc33Sibling|worker=1|fireAfterTargetRetire=0|onCancelAfterTargetRetire=0|pendingAfterTargetRetire=2|cleanup=ok|onCancelAfterCleanup=1|pendingAfterCleanup=0" ||
  setup_error "SC33: the record detector accepted two markers where one sibling remains"
! sc33_ok "$sc33_control_ok" "$sc33_target_ok_rec" "sc33Sibling|worker=1|fireAfterTargetRetire=0|onCancelAfterTargetRetire=0|pendingAfterTargetRetire=1|cleanup=error:SC33_SIBLING|onCancelAfterCleanup=1|pendingAfterCleanup=0" ||
  setup_error "SC33: the record detector accepted a sibling cleanup that returned an error"
! sc33_ok "$sc33_control_ok" "$sc33_target_ok_rec" "sc33Sibling|worker=1|fireAfterTargetRetire=0|onCancelAfterTargetRetire=0|pendingAfterTargetRetire=1|cleanup=ok|onCancelAfterCleanup=0|pendingAfterCleanup=0" ||
  setup_error "SC33: the record detector accepted a sibling cleanup that ran no continuation"
! sc33_ok "$sc33_control_ok" "$sc33_target_ok_rec" "sc33Sibling|worker=1|fireAfterTargetRetire=0|onCancelAfterTargetRetire=0|pendingAfterTargetRetire=1|cleanup=ok|onCancelAfterCleanup=2|pendingAfterCleanup=0" ||
  setup_error "SC33: the record detector accepted a sibling cleanup that ran twice"
! sc33_ok "$sc33_control_ok" "$sc33_target_ok_rec" "sc33Sibling|worker=1|fireAfterTargetRetire=0|onCancelAfterTargetRetire=0|pendingAfterTargetRetire=1|cleanup=ok|onCancelAfterCleanup=1|pendingAfterCleanup=1" ||
  setup_error "SC33: the record detector accepted a sibling marker that survived its cleanup"
! sc33_ok "sc33Control|fire=1|pendingArmed=1" "$sc33_target_ok_rec" "$sc33_sibling_ok_rec" ||
  setup_error "SC33: the record detector accepted a control record with a missing field"
! sc33_ok "$sc33_control_ok" "sc33Target|fire=0|onCancel=1|retire=error:SC33_SENTINEL_TARGET|pendingBeforeRetire=2|pendingAfterRetire=1|extra=0" "$sc33_sibling_ok_rec" ||
  setup_error "SC33: the record detector accepted a target record with an extra field"
! sc33_ok "$sc33_control_ok" "$sc33_target_ok_rec" "sc33Sibling|worker=1|fireAfterTargetRetire=0|onCancelAfterTargetRetire=0|pendingAfterTargetRetire=1|cleanup=ok|onCancelAfterCleanup=1|pendingAfterCleanup=0|extra=0" ||
  setup_error "SC33: the record detector accepted a sibling record with an extra field"
! sc33_ok "$sc33_control_ok" "$sc33_target_ok_rec" ||
  setup_error "SC33: the record detector accepted an invocation with no sibling record"
! sc33_ok "$sc33_control_ok" ||
  setup_error "SC33: the record detector accepted a single record"
printf 'SC33 control: rejected a control that never fired, a control marker absent while armed or surviving the advance, a target that fired, a target retirement that ran zero or two continuations, a target retirement that returned normally or raised another error, a before-retirement marker count other than two, an after-retirement marker count other than one, and a sibling record; it rejected a sibling reported on worker 0, a sibling that fired or retired before its own cleanup, a sibling marker absent or doubled after the target retirement, an erroring, zero-run or double-run sibling cleanup, a sibling marker surviving cleanup, a missing or extra field, and an invocation with one or two records\n'
elif [ "$scenario" = "SC35" ]; then
# The structural row parser is exercised on a well-formed generic observation and on near misses it must
# reject. The pre-fix shape with no signal-waiter record is one of the rejected shapes, so the parser must
# report it as missing data rather than accept a default. A control that does not hold is a fixture defect.
sc35_ok_row='{ workerIndex := 0, ownerTid := some 101, nativeHandle := 9001, pollCount := 4, signalWaiter := some { signum := 15, disposition := SignalWaitDisposition.refused, resolutionCount := 1 } }'
sc35_row_ok "$sc35_ok_row" ||
  setup_error "SC35: the row parser rejected a well-formed observation" \
    "row: [$sc35_ok_row]"
! sc35_row_ok '{ workerIndex := 0, ownerTid := some 101, nativeHandle := 9001, pollCount := 4 }' ||
  setup_error "SC35: the row parser accepted the pre-fix shape with no signal-waiter record"
! sc35_row_ok '{ workerIndex := 1, ownerTid := some 101, nativeHandle := 9001, pollCount := 4, signalWaiter := some { signum := 15, disposition := SignalWaitDisposition.refused, resolutionCount := 1 } }' ||
  setup_error "SC35: the row parser accepted worker index 1"
! sc35_row_ok '{ workerIndex := 0, ownerTid := some 101, nativeHandle := 9001, pollCount := 4, signalWaiter := some { signum := 2, disposition := SignalWaitDisposition.refused, resolutionCount := 1 } }' ||
  setup_error "SC35: the row parser accepted a signum other than 15"
! sc35_row_ok '{ workerIndex := 0, ownerTid := some 101, nativeHandle := 9001, pollCount := 4, signalWaiter := some { signum := 15, disposition := SignalWaitDisposition.resolved, resolutionCount := 1 } }' ||
  setup_error "SC35: the row parser accepted a disposition that is not refused"
! sc35_row_ok '{ workerIndex := 0, ownerTid := some 101, nativeHandle := 9001, pollCount := 4, signalWaiter := some { signum := 15, disposition := SignalWaitDisposition.refused, resolutionCount := 0 } }' ||
  setup_error "SC35: the row parser accepted resolutionCount 0"
! sc35_row_ok '{ workerIndex := 0, ownerTid := some 101, nativeHandle := 9001, pollCount := 4, signalWaiter := some { signum := 15, disposition := SignalWaitDisposition.refused, resolutionCount := 2 } }' ||
  setup_error "SC35: the row parser accepted resolutionCount 2"
! sc35_row_ok '{ workerIndex := 0, ownerTid := some 101, nativeHandle := 9001, pollCount := 4, signalWaiter := some { signum := 15, disposition := SignalWaitDisposition.refused } }' ||
  setup_error "SC35: the row parser accepted a waiter record missing resolutionCount"
! sc35_row_ok '{ workerIndex := 0, signalWaiter := some { signum := 15, disposition := SignalWaitDisposition.refused, resolutionCount := 1 }, other := some { signum := 15, disposition := SignalWaitDisposition.refused, resolutionCount := 1 } }' ||
  setup_error "SC35: the row parser accepted two signal-waiter records"
! sc35_row_ok '{ workerIndex := 0, signum := 15, signalWaiter := some { disposition := SignalWaitDisposition.refused, resolutionCount := 1 } }' ||
  setup_error "SC35: the row parser accepted signum and disposition split across two records"
printf 'SC35 control: the row parser accepted one refused signum-15 resolutionCount-1 record and rejected the pre-fix shape, worker index 1, another signum, a non-refused disposition, counts 0 and 2, a missing field, two waiter records, and fields split across records\n'
else
sc34_record_re='^  (GET|POST) (/[^ ]+) -> 200, on carrier ([0-9]+), pump (none|[0-9]+)$'
sc34_row_re='^loopObservation[|]worker=[0-9]+[|]owner=(none|some:[0-9]+)[|]handle=[0-9]+[|]polls=[0-9]+$'
# sc34_ok <record> <row> — the SC34 Then, as one detector: the record names GET /sc34, its pump field is a
# numeric thread rather than `none`, the handler and pump fields are the same number, and the returned row's
# owner is exactly `some:<pump>`.
sc34_ok() {
  [ "$#" -eq 2 ] || return 1
  local rec="$1" row="$2" method target handler pump
  [[ $rec =~ $sc34_record_re ]] || return 1
  method="${BASH_REMATCH[1]}"
  target="${BASH_REMATCH[2]}"
  handler="${BASH_REMATCH[3]}"
  pump="${BASH_REMATCH[4]}"
  [ "$method" = "GET" ] || return 1
  [ "$target" = "/sc34" ] || return 1
  [ "$pump" != "none" ] || return 1
  [ "$handler" = "$pump" ] || return 1
  [[ $row =~ $sc34_row_re ]] || return 1
  [ "${BASH_REMATCH[1]}" = "some:$pump" ]
}
sc34_ok_record='  GET /sc34 -> 200, on carrier 101, pump 101'
sc34_ok_row='loopObservation|worker=0|owner=some:101|handle=9001|polls=4'
sc34_ok "$sc34_ok_record" "$sc34_ok_row" ||
  setup_error "SC34: the record detector rejected a well-formed pair" \
    "record: [$sc34_ok_record]" "row: [$sc34_ok_row]"
! sc34_ok '  GET /sc34 -> 200, on carrier 101, pump none' "$sc34_ok_row" ||
  setup_error "SC34: the record detector accepted a none pump thread"
! sc34_ok '  GET /sc34 -> 200, on carrier 101, pump 202' "$sc34_ok_row" ||
  setup_error "SC34: the record detector accepted different handler and pump threads"
! sc34_ok "$sc34_ok_record" 'loopObservation|worker=0|owner=some:202|handle=9001|polls=4' ||
  setup_error "SC34: the record detector accepted a returned row whose owner is not the pump thread"
! sc34_ok "$sc34_ok_record" 'loopObservation|worker=0|owner=none|handle=9001|polls=4' ||
  setup_error "SC34: the record detector accepted a returned row with no owner"
! sc34_ok "$sc34_ok_record" 'loopObservation|worker=0|owner=some:101|handle=9001|polls=4|extra=0' ||
  setup_error "SC34: the record detector accepted a returned row with trailing text"
! sc34_ok '  POST /sc34 -> 200, on carrier 101, pump 101' "$sc34_ok_row" ||
  setup_error "SC34: the record detector accepted a record that is not the GET request"
! sc34_ok '  GET /other -> 200, on carrier 101, pump 101' "$sc34_ok_row" ||
  setup_error "SC34: the record detector accepted a record for another target"
! sc34_ok '  GET /sc34 -> 200, on carrier 101' "$sc34_ok_row" ||
  setup_error "SC34: the record detector accepted a record with a missing pump field"
! sc34_ok '  GET /sc34 -> 200, on carrier 101, pump 101 trailing' "$sc34_ok_row" ||
  setup_error "SC34: the record detector accepted a record with trailing text"
printf 'SC34 control: rejected a none pump thread, different handler and pump threads, an owner that is not the pump, a none owner, a row with trailing text, a non-GET method, another target, a missing pump field, and a record with trailing text\n'
fi

if [ "$scenario" != "SC34" ]; then
  build_driver
fi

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
elif [ "$scenario" = "SC30" ]; then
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

# Release the caller's gate after the thread probes; it can then finish and run its cleanup path.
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
elif [ "$scenario" = "SC31" ]; then
outfile="$tmp/driver.out"
bounded "$driver" >"$outfile" 2>&1
status=$?
out="$(cat "$outfile")"

if [ "$status" -eq 124 ]; then
  setup_error "$scenario: the invocation did not finish within ${watchdog_seconds}s — a bounded wait, not a check result" \
    "invocation: $driver" \
    "no timer row was read, so nothing is asserted either way"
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

# The sentinel is the program's completion guard, not an outcome of the scenario: the entry cannot return
# it without both timer completions having been awaited.
if ! printf '%s\n' "$out" | grep -qx 'carrierRunSentinel=424242'; then
  setup_error "$scenario: the program did not return its sentinel" \
    "invocation: $driver" \
    "stdout: $(printf '%s' "$out" | head -c 300)"
fi

total="$(printf '%s\n' "$out" | grep -c '^carrierTimer|' || true)"
[ "$total" -eq 2 ] ||
  fail "$then_text" \
    "expected exactly one carrierTimer record for each of workers 0 and 1, saw $total" \
    "a missing record means no callback ran for the timer armed on that worker, or its observation row was absent"

mapfile -t rows < <(printf '%s\n' "$out" | grep '^carrierTimer|' || true)
if ! timer_rows_ok "${rows[@]}"; then
  fail "$then_text" \
    "each timer record must be the returned observation row for the worker its timer was armed on; that row's owner must be some:<the thread the first fire recorded>; each record's fireCount must be 1, that timer's own callback invocation count read after the carriers were joined; and the records for workers 0 and 1 must carry 1000000 and 2000000" \
    "records:" "${rows[@]}"
fi

printf '%s\n' "$out" | grep '^carrierTimer|'
printf '%s\n' "$then_text"
elif [ "$scenario" = "SC32" ]; then
# The no-throw control run and the target run use the same compiled caller, the same public
# `Runtime.runCarriers e 1` route, and the same callback-log detector; only the retirement continuation's
# throw differs. The control run's only role is to show the detector observes both retirements on that
# route, and a control that does not hold is a fixture defect, reported as a setup error.
bounded "$driver" control >"$tmp/control.out" 2>&1
status=$?
out="$(cat "$tmp/control.out")"
if [ "$status" -eq 124 ]; then
  setup_error "$scenario: the no-throw control run did not finish within ${watchdog_seconds}s — a bounded wait, not a check result" \
    "invocation: $driver control"
fi
if [ "$status" -ne 0 ]; then
  setup_error "$scenario: the no-throw control run exited $status" \
    "invocation: $driver control" \
    "output tail: $(printf '%s\n' "$out" | tail -n 10 | tr '\n' ' ')"
fi
case "$out" in
*"per-carrier loop contract driver"*) : ;;
*)
  setup_error "$scenario: the no-throw control run did not print its baseline header" \
    "invocation: $driver control"
  ;;
esac
if ! printf '%s\n' "$out" | grep -qx 'sc32ControlResult|sentinel=424242'; then
  setup_error "$scenario: the no-throw control run did not return the entry's sentinel" \
    "invocation: $driver control" \
    "stdout: $(printf '%s' "$out" | head -c 300)"
fi
control_total="$(printf '%s\n' "$out" | grep -c '^sc32Call|' || true)"
[ "$control_total" -eq 2 ] ||
  setup_error "$scenario: the no-throw control did not observe both retirement callbacks" \
    "invocation: $driver control" \
    "saw $control_total callback records"
mapfile -t control_calls < <(printf '%s\n' "$out" | grep '^sc32Call|' || true)
sc32_calls_ok "${control_calls[0]}" "${control_calls[1]}" ||
  setup_error "$scenario: the no-throw control's callback log is not two once-only callbacks in order" \
    "records:" "${control_calls[@]}"
printf 'SC32 control: the no-throw route observed both retirement callbacks exactly once, in logged order\n'

# The target run adds the throw to each retirement continuation; the entry must surface both failures
# through the public `Runtime.runCarriers` error, with the first logged callback primary.
bounded "$driver" target >"$tmp/target.out" 2>&1
status=$?
out="$(cat "$tmp/target.out")"
if [ "$status" -eq 124 ]; then
  setup_error "$scenario: the target invocation did not finish within ${watchdog_seconds}s — a bounded wait, not a check result" \
    "invocation: $driver target"
fi
if [ "$status" -ne 0 ]; then
  setup_error "$scenario: the target invocation exited $status" \
    "invocation: $driver target" \
    "output tail: $(printf '%s\n' "$out" | tail -n 10 | tr '\n' ' ')"
fi
case "$out" in
*"per-carrier loop contract driver"*) : ;;
*)
  setup_error "$scenario: the target invocation did not print its baseline header" \
    "invocation: $driver target"
  ;;
esac

total="$(printf '%s\n' "$out" | grep -c '^sc32Call|' || true)"
[ "$total" -eq 2 ] ||
  fail "$then_text" \
    "expected exactly two retirement callbacks, one for each never-due timer, saw $total" \
    "a teardown that stops at the first throwing callback leaves the later timer unretired" \
    "records:" "$(printf '%s\n' "$out" | grep '^sc32Call|' || true)"

mapfile -t calls < <(printf '%s\n' "$out" | grep '^sc32Call|' || true)
sc32_calls_ok "${calls[0]}" "${calls[1]}" ||
  fail "$then_text" \
    "the two retirement callbacks must be logged once each in order, with distinct ids and sentinels" \
    "records:" "${calls[@]}"

error_total="$(printf '%s\n' "$out" | grep -c '^sc32Error|' || true)"
[ "$error_total" -eq 1 ] ||
  fail "$then_text" \
    "expected exactly one surfaced Runtime.runCarriers error, saw $error_total" \
    "without a surfaced error the teardown's failures were not reported at the public boundary"
error_line="$(printf '%s\n' "$out" | grep '^sc32Error|' || true)"
error_body="${error_line#sc32Error|}"
record_is "$error_body" error ||
  fail "$then_text" \
    "the surfaced error record is not shaped as a single error field" \
    "record: [$error_line]"
err_text="$(field error "$error_body")" ||
  fail "$then_text" \
    "the surfaced error record has no error value" \
    "record: [$error_line]"
if ! sc32_error_ok "${calls[0]}" "${calls[1]}" "$err_text"; then
  fail "$then_text" \
    "the surfaced error must name both callbacks' sentinels, with the first logged callback's sentinel as the primary failure and the later one retained after it" \
    "records:" "${calls[@]}" \
    "error: [$err_text]"
fi

printf '%s\n' "$out" | grep '^sc32Call|'
printf '%s\n' "$error_line"
printf '%s\n' "$then_text"
elif [ "$scenario" = "SC33" ]; then
outfile="$tmp/driver.out"
bounded "$driver" >"$outfile" 2>&1
status=$?
out="$(cat "$outfile")"

if [ "$status" -eq 124 ]; then
  setup_error "$scenario: the invocation did not finish within ${watchdog_seconds}s — a bounded wait, not a check result" \
    "invocation: $driver" \
    "the control, target or sibling record was not produced, so nothing is asserted either way"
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

control_total="$(printf '%s\n' "$out" | grep -c '^sc33Control|' || true)"
[ "$control_total" -eq 1 ] ||
  fail "$then_text" \
    "expected exactly one local control record, saw $control_total" \
    "the control is the affirmative reading of the same clock and detector" \
    "records: $(printf '%s\n' "$out" | grep '^sc33Control|' || true)"

target_total="$(printf '%s\n' "$out" | grep -c '^sc33Target|' || true)"
[ "$target_total" -eq 1 ] ||
  fail "$then_text" \
    "expected exactly one target record, saw $target_total" \
    "a missing target record means the arm or invoke task produced no observed retirement" \
    "records: $(printf '%s\n' "$out" | grep '^sc33Target|' || true)"

sibling_total="$(printf '%s\n' "$out" | grep -c '^sc33Sibling|' || true)"
[ "$sibling_total" -eq 1 ] ||
  fail "$then_text" \
    "expected exactly one sibling record, saw $sibling_total" \
    "a missing sibling record means the sibling arm or its own cleanup produced no observed retirement" \
    "records: $(printf '%s\n' "$out" | grep '^sc33Sibling|' || true)"

control_line="$(printf '%s\n' "$out" | grep '^sc33Control|' || true)"
target_line="$(printf '%s\n' "$out" | grep '^sc33Target|' || true)"
sibling_line="$(printf '%s\n' "$out" | grep '^sc33Sibling|' || true)"
if ! sc33_ok "$control_line" "$target_line" "$sibling_line"; then
  fail "$then_text" \
    "the control must fire exactly once with its marker 1 while armed and 0 after the advance; the target must fire 0 times, run its retirement continuation exactly once, and return that continuation's SC33_SENTINEL_TARGET failure out of the explicit retirement call, with two carrier markers live before it and only the sibling's left after it; the sibling's own fire and retirement counts must both still be 0 in that snapshot, and its own cleanup must return normally, run its continuation exactly once, and leave no carrier marker" \
    "control: [$control_line]" \
    "target: [$target_line]" \
    "sibling: [$sibling_line]" \
    "derived: controlFire=$(field fire "${control_line#sc33Control|}" 2>/dev/null || printf '<absent>') controlPendingArmed=$(field pendingArmed "${control_line#sc33Control|}" 2>/dev/null || printf '<absent>') controlPendingAfter=$(field pendingAfter "${control_line#sc33Control|}" 2>/dev/null || printf '<absent>')" \
    "         targetFire=$(field fire "${target_line#sc33Target|}" 2>/dev/null || printf '<absent>') targetOnCancel=$(field onCancel "${target_line#sc33Target|}" 2>/dev/null || printf '<absent>') targetRetire=$(field retire "${target_line#sc33Target|}" 2>/dev/null || printf '<absent>') targetPendingBeforeRetire=$(field pendingBeforeRetire "${target_line#sc33Target|}" 2>/dev/null || printf '<absent>') targetPendingAfterRetire=$(field pendingAfterRetire "${target_line#sc33Target|}" 2>/dev/null || printf '<absent>')" \
    "         siblingWorker=$(field worker "${sibling_line#sc33Sibling|}" 2>/dev/null || printf '<absent>') siblingFire=$(field fireAfterTargetRetire "${sibling_line#sc33Sibling|}" 2>/dev/null || printf '<absent>') siblingOnCancel=$(field onCancelAfterTargetRetire "${sibling_line#sc33Sibling|}" 2>/dev/null || printf '<absent>') siblingPendingAfterTargetRetire=$(field pendingAfterTargetRetire "${sibling_line#sc33Sibling|}" 2>/dev/null || printf '<absent>') siblingCleanup=$(field cleanup "${sibling_line#sc33Sibling|}" 2>/dev/null || printf '<absent>') siblingOnCancelAfterCleanup=$(field onCancelAfterCleanup "${sibling_line#sc33Sibling|}" 2>/dev/null || printf '<absent>') siblingPendingAfterCleanup=$(field pendingAfterCleanup "${sibling_line#sc33Sibling|}" 2>/dev/null || printf '<absent>')"
fi

printf '%s\n' "$control_line"
printf '%s\n' "$target_line"
printf '%s\n' "$sibling_line"
printf '%s\n' "$then_text"
elif [ "$scenario" = "SC34" ]; then
server_log="$tmp/sc34-server.log"
resp_file="$tmp/sc34-response"
body_file="$tmp/sc34-body"
expected_body="$tmp/sc34-expected-body"
: >"$server_log"
printf '%s' $'hello from leanin\nmethod=GET path=/sc34 version=HTTP/1.1\n' >"$expected_body"
expected_length="$(wc -c <"$expected_body")"

bounded_build lake build server >"$tmp/sc34-build.log" 2>&1 ||
  setup_error "SC34: the server executable did not build" "$(tail -n 20 "$tmp/sc34-build.log")"
[ -x ./.lake/build/bin/server ] ||
  setup_error "SC34: the server executable is absent" "./.lake/build/bin/server"

# `stdbuf -oL` line-buffers the announcement while the process is still running; without it the
# server's stdout is flushed only at exit and the announced port cannot be read.
bounded stdbuf -oL -eL ./.lake/build/bin/server 0 workers=1 count=1 test-clock \
  >"$server_log" 2>&1 &
run_pid=$!

port=""
for attempt in $(seq 1 600); do
  port="$(sed -n 's/^leanin server listening on 127\.0\.0\.1:\([0-9][0-9]*\)$/\1/p' "$server_log" | head -1)"
  [ -n "$port" ] && break
  if ! kill -0 "$run_pid" 2>/dev/null; then break; fi
  sleep 0.02
done
[ -n "$port" ] ||
  setup_error "SC34: the server did not announce its loopback port" \
    "invocation: ./.lake/build/bin/server 0 workers=1 count=1 test-clock" \
    "server output: $(tail -n 10 "$server_log" | tr '\n' ' ')"

fd=""
for attempt in $(seq 1 200); do
  if exec {fd}<>/dev/tcp/127.0.0.1/"$port"; then break; fi
  fd=""
  sleep 0.05
done
[ -n "$fd" ] ||
  setup_error "SC34: the announced loopback port did not accept a connection" "port: $port"

printf 'GET /sc34 HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n' >&"$fd"
timeout 30 cat <&"$fd" >"$resp_file"
read_rc=$?
exec {fd}>&- || true
[ "$read_rc" -eq 0 ] ||
  setup_error "SC34: reading the response failed or was bounded (exit $read_rc)" "port: $port"

wait "$run_pid"
srv_rc=$?
run_pid=""
if [ "$srv_rc" -eq 124 ]; then
  setup_error "SC34: the server did not exit within ${watchdog_seconds}s — a bounded wait, not a check result" \
    "server output: $server_log"
fi
[ "$srv_rc" -eq 0 ] ||
  setup_error "SC34: the server exited $srv_rc" \
    "server output: $(tail -n 10 "$server_log" | tr '\n' ' ')"

# The reply's payload, bound to the one request. The header/body split is the first CRLFCRLF;
# `Content-Length` must delimit exactly the bytes received after it.
split_at="$(python3 -c '
import sys
data = open(sys.argv[1], "rb").read()
i = data.find(b"\r\n\r\n")
print(i if i >= 0 else "")
' "$resp_file")"
[ -n "$split_at" ] ||
  setup_error "SC34: the response has no header terminator" \
    "response began: $(head -c 120 "$resp_file" | tr '\r\n' ' ')"
head_text="$(head -c "$split_at" "$resp_file" | tr -d '\r')"
tail -c +$((split_at + 5)) "$resp_file" >"$body_file"
status_line="${head_text%%$'\n'*}"
content_length="$(printf '%s\n' "$head_text" | sed -n 's/^[Cc]ontent-[Ll]ength: *\([0-9][0-9]*\)$/\1/p' | head -1)"
body_length="$(wc -c <"$body_file")"

[ "$status_line" = "HTTP/1.1 200 OK" ] ||
  fail "$then_text" \
    "the reply status line is not HTTP/1.1 200 OK" \
    "status line: [$status_line]"
[ -n "$content_length" ] ||
  fail "$then_text" \
    "the reply declares no Content-Length" \
    "header: [$head_text]"
[ "$content_length" -eq "$expected_length" ] && [ "$content_length" -eq "$body_length" ] ||
  fail "$then_text" \
    "the declared Content-Length does not delimit the received body" \
    "Content-Length: [${content_length:-absent}] expected: $expected_length received body bytes: $body_length"
cmp -s "$body_file" "$expected_body" ||
  fail "$then_text" \
    "the reply body is not the payload for the request" \
    "expected: [$(cat "$expected_body")]" \
    "received: [$(cat "$body_file")]"

placement_total="$(grep -c -- '-> 200, on carrier ' "$server_log" || true)"
[ "$placement_total" -eq 1 ] ||
  setup_error "SC34: expected exactly one placement record, found $placement_total" \
    "server output: $server_log"
record_line="$(grep -- '-> 200, on carrier ' "$server_log" | head -1)"
if [[ ! $record_line =~ $sc34_record_re ]]; then
  setup_error "SC34: the placement record is malformed" \
    "line: $record_line" "server output: $server_log"
fi
rec_method="${BASH_REMATCH[1]}"
rec_target="${BASH_REMATCH[2]}"
rec_handler="${BASH_REMATCH[3]}"
rec_pump="${BASH_REMATCH[4]}"

loop_total="$(grep -c -- '^loopObservation|' "$server_log" || true)"
[ "$loop_total" -eq 1 ] ||
  setup_error "SC34: expected exactly one carrier-loop observation, found $loop_total" \
    "server output: $server_log"
loop_line="$(grep -- '^loopObservation|' "$server_log" | head -1)"
if [[ ! $loop_line =~ $sc34_row_re ]]; then
  setup_error "SC34: the carrier-loop observation is malformed" \
    "line: $loop_line" "server output: $server_log"
fi
rec_owner="${BASH_REMATCH[1]}"

if ! sc34_ok "$record_line" "$loop_line"; then
  fail "$then_text" \
    "the placement record does not bind GET /sc34 to one numeric thread shared by the handler and the pump and to that same number as the returned carrier-loop row's owner" \
    "record: [$record_line]" \
    "observation: [$loop_line]" \
    "parsed: method=[$rec_method] target=[$rec_target] handler=[$rec_handler] pump=[$rec_pump] owner=[$rec_owner]"
fi

printf '%s\n' "$record_line"
printf '%s\n' "$loop_line"
printf 'SC34 reply: %s, %s bytes\n' "$status_line" "$body_length"
printf '%s\n' "$then_text"
elif [ "$scenario" = "SC35" ]; then
outfile="$tmp/driver.out"
mkfifo "$tmp/ready-0" ||
  setup_error "cannot create the ready-marker event pipe in $tmp"
bounded "$driver" "$tmp" >"$outfile" 2>&1 &
run_pid=$!

# The caller publishes its pid only after the first watch is submitted and its waiter parked; the fixture
# answers that one marker with exactly one SIGTERM and never sends a second signal.
if ! wait_marker "$tmp/ready-0" "$tmp/pid-0" "$run_pid"; then
  wait "$run_pid" 2>/dev/null || true
  run_pid=""
  setup_error "the caller did not publish its first registration marker" \
    "invocation: $driver $tmp" \
    "output: $(tail -n 20 "$outfile" | tr '\n' ' ')"
fi
pid0="$(cat "$tmp/pid-0")"
kill -TERM "$pid0" 2>/dev/null || true

wait "$run_pid"
status=$?
run_pid=""
out="$(cat "$outfile")"

if [ "$status" -eq 124 ]; then
  setup_error "$scenario: the invocation did not finish within ${watchdog_seconds}s — a bounded wait, not a check result" \
    "invocation: $driver $tmp" \
    "no observation row was read, so nothing is asserted either way"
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

# The same-run normal SIGTERM continuation is the positive control. It must have completed exactly once
# before the parked waiter's record is evaluated; a control that does not hold is a fixture defect.
control_total="$(printf '%s\n' "$out" | grep -c '^sc35Control|' || true)"
[ "$control_total" -eq 1 ] ||
  setup_error "$scenario: expected exactly one normal-continuation control record, saw $control_total" \
    "records: $(printf '%s\n' "$out" | grep '^sc35Control|' || true)"
control_line="$(printf '%s\n' "$out" | grep '^sc35Control|' || true)"
control_body="${control_line#sc35Control|}"
record_is "$control_body" completions ||
  setup_error "$scenario: the control record is not shaped as a single completions field" \
    "record: [$control_line]"
completed="$(field completions "$control_body")" ||
  setup_error "$scenario: the control record has no completions value" "record: [$control_line]"
is_nat "$completed" && [ "$completed" -eq 1 ] ||
  setup_error "$scenario: the normal SIGTERM continuation completed ${completed:-<absent>} times, not once" \
    "record: [$control_line]" \
    "the positive control did not hold, so the parked-waiter record was not evaluated"

# The public teardown waiter result is the same caller's second `Runtime.awaitSignal` task. The
# untyped source normalizes the bare zero as `legacy:0`, which is the expected own-Then red.
result_total="$(printf '%s\n' "$out" | grep -c '^sc35Result|' || true)"
[ "$result_total" -eq 1 ] ||
  fail "$then_text" \
    "expected exactly one public teardown waiter result, saw $result_total" \
    "a missing result means the parked waiter produced no public task value"
result_line="$(printf '%s\n' "$out" | grep '^sc35Result|' | head -1)"
result_body="${result_line#sc35Result|}"
record_is "$result_body" signal ||
  fail "$then_text" \
    "the public teardown result is not shaped as a single signal field" \
    "record: [$result_line]"
result_signal="$(field signal "$result_body")" ||
  fail "$then_text" \
    "the public teardown result has no signal value" \
    "record: [$result_line]"
[ "$result_signal" = "ok:0" ] ||
  fail "$then_text" \
    "the public teardown waiter result was [$result_signal], not the typed ok:0" \
    "record: [$result_line]"

total="$(printf '%s\n' "$out" | grep -c '^sc35Row|' || true)"
[ "$total" -eq 1 ] ||
  fail "$then_text" \
    "expected exactly one generic worker-0 observation row, saw $total" \
    "a missing row means the one-carrier run reported no observation; an extra row means it reported more than one loop"

row_line="$(printf '%s\n' "$out" | grep '^sc35Row|' | head -1)"
row_repr="${row_line#sc35Row|}"
if ! row_detail="$(sc35_row_ok "$row_repr")"; then
  fail "$then_text" \
    "the worker-0 observation must carry one signal-waiter record binding signum 15 to a refused disposition and resolutionCount 1; the returned observation already contains that refused waiter record on base, the parser checks the required record shape, and the contract must preserve it" \
    "row: [$row_repr]" \
    "parser: ${row_detail:-<no diagnosis>}"
fi

printf '%s\n' "$control_line"
printf '%s\n' "$result_line"
printf '%s\n' "$row_line"
printf '%s\n' "$then_text"
fi
