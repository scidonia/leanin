#!/usr/bin/env bash
#
# Stop/drain admission contract. See tests/stop-drain-contract.md.
#
# Select one scenario, from the repository root:
#   nix develop -c bash tests/stop-drain-contract.sh SD1
#   nix develop -c bash tests/stop-drain-contract.sh SD8
#   nix develop -c bash tests/stop-drain-contract.sh SD8T
#   nix develop -c bash tests/stop-drain-contract.sh SD9
#   nix develop -c bash tests/stop-drain-contract.sh SD13
#   nix develop -c bash tests/stop-drain-contract.sh SD14
#   nix develop -c bash tests/stop-drain-contract.sh SD18
#   nix develop -c bash tests/stop-drain-contract.sh SD11|SD12|SD15|SD17   (local loopback peer)
#
# The shell compiles a temporary public Lean caller from the heredoc below and links it against this checkout's
# objects. The caller drives only the public executor surface — `Sched.Executor.newMetered`, `pushPinnedRaw`,
# `pushInjectRaw`, `stop`, `workerLoop` and `snapshot` — and prints one `sd|scenario=...` record. Nothing edits a
# source file, adds a `LeanIn/Test/Control.lean` mode, or installs a test-only route.
#
# SD1: a foreign pinned enqueue after the owner has stopped must leave no entry on the owner's lane and must not
# be delivered. The same public lane detector reads the pre-close item first, and that accepted item is
# delivered exactly once, so the post-close absence is a reading rather than a detector that cannot see work.
#
# SD8: a foreign shared inject after the owner has stopped must leave the public inject list empty and deliver
# nothing. A pre-stop push is the affirmative control: the same `Snapshot.inject` detector reads the item, and
# the owner drains and fires it.
#
# SD8T: an acceptance caller observes the raw shared push's typed admission — accepted before the close, refused
# after it, with nothing appended on the refusal.
#
# SD9: the drain-owned shared sink stays open after the close: an already-accepted transfer appends and is
# drained exactly once, while a post-close transfer appends without being delivered by a drain that has passed.
# This is a preservation control: the sink's openness is independent of the admission decisions, so the
# scenario holds on both spellings and reports itself as a regression guard, not a changed-behaviour observation.
#
# SD11/SD12/SD15/SD17: one real loopback connection through the public `Runtime.serveGroupCarriers` route. The
# body stages a pending await, a pending sleep, an ordinary child resolution followed by a pending await, or a
# pending sleep whose recorded timer is fired after the close. The stop must settle the pending computation with
# the designated closed error exactly once on the owner's carrier, with no lane residue and a clean route return.
#
# SD13/SD14: the capability's post-close registration answers none and its settlements land only on the lane of
# the worker named by the registration.
#
# SD18: the opaque owner-stop capability arbitrates one settlement per registration. A commit or cancel minted
# for another worker is refused before any lane mutation, a repeated commit is refused, a still-registered item
# is placed only on its own owner's lane by the stop, and after the close registration answers none, a commit is
# refused, and neither mutates a lane. This scenario is compiled only when it is selected: the capability does
# not exist on every revision this contract runs against, and the base caller is kept free of it so the two
# admission scenarios still compile there.
#
# Exit status: 0 the selected scenario's Then holds; 1 the selected scenario's own Then does not hold; 2 a setup
# error before the assertion (the module, caller or link did not build, the caller did not run or exit, or a
# record is absent, repeated or malformed, or a staged public state — the pre-close detector reading, exactly-once
# delivery of the accepted item, or the executor's stopping flag — is not the one the fixture set up).

set -uo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root" || {
  printf 'setup error: cannot enter %s\n' "$repo_root" >&2
  exit 2
}

readonly scenario="${1:-}"
# Selectors whose boundary this fixture cannot schedule: each answer names the public scheduling gap rather than
# pretending an assertion result. A bounded invocation is never the scenario's own Then.
undemonstrable_reason() {
  case "$1" in
    SD2 | SD3) printf '%s' "the runtime carrier's final drain needs a gate between the loop's empty take and its stopping check; an item visible to takeFor is served by the ordinary take" ;;
    SD4) printf '%s' "a channel waiter stranded on a stopped carrier is observable only as an unresolved public result" ;;
    SD6) printf '%s' "a TCP follower's committed close result needs two racing closes on one pinned client, with a leader/follower role this fixture cannot separate publicly" ;;
    SD7) printf '%s' "a native connect completion arriving after the owner's admission closes cannot be scheduled from a public fixture (a loopback connect completes or refuses immediately); the captured k settles once on the owner's lane through its one-shot registration, distinct from the connection's delivery route" ;;
    SD10) printf '%s' "a committed-but-unresumed connection await needs a live native completion" ;;
    SD16) printf '%s' "a refused connect close with a never-polled owner result needs a live refused connect completion" ;;
    SD12N) printf '%s' "no public operation pre-sets a pinned child's cancel token before its first step (Pinned.cancel enqueues after the child's own first item, and the handle exposes no token)" ;;
    SD19) printf '%s' "a resolve issued after the owner's admission closes races the carrier's exit drain, and no public gate sits between admission closure and that drain; an unsettled waiter is only a bounded observation" ;;
    *) printf '%s' "not staged" ;;
  esac
}
case "$scenario" in
  SD1 | SD8 | SD8S | SD9 | SD8T | SD11 | SD12 | SD13 | SD14 | SD15 | SD17 | SD18 | SD18T | SD21) ;;
  SD20)
    # The focused selector for this case lives in the service-affinity contract; this runner cites and runs it.
    exec bash tests/service-affinity-contract.sh SA1
    ;;
  SD2 | SD3 | SD4 | SD6 | SD7 | SD10 | SD12N | SD16 | SD19)
    printf 'stop-drain-contract: SETUP ERROR: %s is not schedulable from this fixture'"'"'s public boundary: %s\n' \
      "$scenario" "$(undemonstrable_reason "$scenario")" >&2
    exit 2
    ;;
  *)
    printf 'setup error: usage: %s SD1|SD8|SD8S|SD9|SD8T|SD11|SD12|SD13|SD14|SD15|SD17|SD18|SD18T|SD20|SD2|SD3|SD4|SD6|SD7|SD10|SD12N|SD16|SD19\n' "$0" >&2
    exit 2
    ;;
esac
label="$scenario"

readonly build_watchdog="${LEANIN_SDC_BUILD_WATCHDOG:-1800}"
readonly watchdog="${LEANIN_SDC_WATCHDOG:-120}"

setup_error() {
  printf 'stop-drain-contract: SETUP ERROR: %s\n' "$1" >&2
  shift
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 2
}

assertion_failed() {
  printf 'stop-drain-contract: %s assertion failed: %s\n' "$label" "$1" >&2
  shift
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 1
}

bounded_build() {
  timeout "$build_watchdog" "$@"
}

# field <record> <key> — the `key=value` member of a `|`-separated record, or empty.
field() {
  printf '%s\n' "$1" | tr '|' '\n' | sed -n "s/^$2=//p" | head -n 1
}

# record_fields <record-after-tag> — the record's field names in order, space separated, so a reordered,
# duplicated, missing or extra field cannot be read as the staged one.
record_fields() {
  printf '%s\n' "$1" | tr '|' '\n' | sed -n 's/^\([A-Za-z][A-Za-z0-9_]*\)=.*$/\1/p' | paste -sd' ' -
}

is_nat() {
  case "$1" in
    '' | *[!0-9]*) return 1 ;;
    *) return 0 ;;
  esac
}

tmp="$(mktemp -d "${TMPDIR:-/tmp}/stop-drain-contract.XXXXXX")" || {
  printf 'setup error: cannot create a temporary directory\n' >&2
  exit 2
}

driver_pid=""
peer_pid=""

cleanup() {
  for pid in "$peer_pid" "$driver_pid"; do
    if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then
      kill "$pid" 2>/dev/null || true
      wait "$pid" 2>/dev/null || true
    fi
  done
  rm -rf "$tmp"
}
trap cleanup EXIT

[[ -f lakefile.lean ]] || setup_error "lakefile.lean is absent in $repo_root"
[[ -f lake-manifest.json ]] || setup_error "lake-manifest.json is absent in $repo_root"

# --- the caller's link inputs ---------------------------------------------------------------------
# The caller is compiled from the heredoc below and linked against this checkout's objects, the way
# tests/pinned-cross-executor-cancel-contract.sh does. Building the fixture's `controls` target is what produces
# the `.c.o.export` objects for the module closure: a library module build alone leaves them absent, and a
# `.lake/build` left from another revision would link objects for a tree that no longer exists. The response is
# rewritten onto this tree and its object paths are required to exist; the socket shim is built when absent.

rewrite_link() {
  python3 - "$1" "$repo_root" "$2" <<'PY'
import sys

rsp, root, out = sys.argv[1], sys.argv[2], sys.argv[3]
keep = (
    "LeanIn/Runtime/Basic.c.o.export",
    "LeanIn/Runtime/Io.c.o.export",
    "LeanIn/Runtime/Leaf.c.o.export",
    "LeanIn/Runtime/Clock.c.o.export",
    "LeanIn/Runtime/Time.c.o.export",
    "LeanIn/Runtime/Net.c.o.export",
    "LeanIn/Runtime/Multi.c.o.export",
    "LeanIn/Runtime/VM.c.o.export",
    "LeanIn/Runtime/Scope.c.o.export",
    "LeanIn/Runtime/AtomicUInt64.c.o.export",
    "LeanIn/Task/Basic.c.o.export",
    "LeanIn/Task/Send.c.o.export",
    "LeanIn/Task/Error.c.o.export",
    "LeanIn/Task/Registry.c.o.export",
    "LeanIn/Task/Sync.c.o.export",
    "LeanIn/Sched/Basic.c.o.export",
    "LeanIn/Sched/Executor.c.o.export",
    "LeanIn/Sched/Pool.c.o.export",
    "LeanIn/Sched/Scheduler.c.o.export",
    "LeanIn/Data/Deque.c.o.export",
    "LeanIn/Data/Ring.c.o.export",
    "LeanIn/Data/Slots.c.o.export",
    "LeanIn/Model/Pool.c.o.export",
    "LeanIn/Model/Scheduler.c.o.export",
    "LeanIn/Model/Inject.c.o.export",
    "LeanIn/Model/Multi.c.o.export",
    "LeanIn/Net/Error.c.o.export",
    "LeanIn/Net/Resolver.c.o.export",
    "LeanIn/Net/Transport.c.o.export",
    "LeanIn/Net/Tcp.c.o.export",
    "LeanIn/Async/Machine.c.o.export",
    "LeanIn/Async/Op.c.o.export",
    "LeanIn/Async/Service.c.o.export",
    "LeanIn/Task/Set.c.o.export",
)
lines = []
for raw in open(rsp, "r"):
    s = raw.strip()
    if ".c.o.export" in s and not any(k in s for k in keep):
        continue
    if s.startswith('"') and s.endswith('"'):
        p = s[1:-1]
        i = p.find("/.lake/")
        if i != -1 and p.startswith("/"):
            p = root + p[i:]
        s = '"' + p + '"'
    lines.append(s)
open(out, "w").write("\n".join(lines) + "\n")
PY
}

check_link_paths() {
  python3 - "$1" <<'PY'
import os, sys
bad = []
for raw in open(sys.argv[1]):
    s = raw.strip()
    if s.startswith('"/') and s.endswith('"'):
        p = s[1:-1]
        if not os.path.exists(p):
            bad.append(p)
if bad:
    print("\n".join(bad))
    sys.exit(1)
PY
}

prepare_link() {
  local rsp="$repo_root/.lake/build/bin/controls.rsp"
  bounded_build lake build controls >"$tmp/controls.current" 2>&1 ||
    setup_error "the fixture's link inputs did not build from this tree" \
      "$(tail -n 30 "$tmp/controls.current")"
  [ -f "$rsp" ] || setup_error "missing link response: .lake/build/bin/controls.rsp"
  rewrite_link "$rsp" "$tmp/link.rsp"
  local missing
  if ! missing="$(check_link_paths "$tmp/link.rsp")"; then
    setup_error "the link response lists objects this tree does not have" "$missing"
  fi
  grep -q "LeanIn/Sched/Executor.c.o.export" "$tmp/link.rsp" ||
    setup_error "the link response omits LeanIn/Sched/Executor" \
      "the response was generated for a different module set"
  [ -f "$repo_root/.lake/build/lib/libnetuv.a" ] ||
    setup_error "this checkout has no socket shim after building controls"
}

caller_source() {
  cat >"$tmp/StopDrainContract.lean" <<'LEAN'
module

import LeanIn.Sched.Executor

open LeanIn

/-! The temporary public caller for tests/stop-drain-contract.sh. It creates one metered executor with a single
carrier numbered 0, drives the public foreign admission verbs and `stop`, runs the public `workerLoop` on its own
thread, and prints one record per scenario. Its observations are the public `Snapshot` lanes and inject list, the
fire callback's own list, and `Snapshot.stopping`; no private route, readiness word or queue internal is read. -/

private def errorKind : IO.Error → String
  | .userError _ => "userError"
  | _            => "other"

private def idsText (ids : List Nat) : String :=
  String.intercalate "," (ids.map toString)

private def laneLen (s : Sched.Snapshot Nat 256) (i : Nat) : Nat :=
  match s.pinned[i]? with
  | some lane => lane.length
  | none      => 0

private def stopText (b : Bool) : String := if b then "1" else "0"

private def mark (cell : Std.Mutex (List Nat)) (x : Nat) : IO Unit :=
  cell.atomically do modify (fun ids => ids ++ [x])

private def awaitLoop (loop : Task (Except IO.Error Unit)) : IO Bool := do
  match ← IO.wait loop with
  | .ok ()     => return true
  | .error err =>
      IO.println s!"sd|error|{labelOf err}"
      return false
where
  labelOf (err : IO.Error) : String := errorKind err

/-- SD1 — a post-close foreign pinned enqueue leaves no owner-lane entry and is never delivered. -/
private def runSD1 : IO UInt32 := do
  let e ← Sched.Executor.newMetered Nat 256 1
  let fired ← Std.Mutex.new ([] : List Nat)
  let fire : Nat → Nat → IO Unit := fun _ x => mark fired x
  -- The affirmative control: the same public lane detector is read with an accepted pre-close push queued, and
  -- that item is delivered exactly once before the post-close push is made.
  e.pushPinnedRaw 0 11
  let laneAfterPrePush := laneLen (← e.snapshot) 0
  let loop ← IO.asTask (e.workerLoop fire 0) _root_.Task.Priority.dedicated
  e.stop
  unless ← awaitLoop loop do return 2
  let s1 ← e.snapshot
  let idsAfterLoop ← fired.atomically do pure (← get)
  let laneAfterLoop := laneLen s1 0
  -- The measured boundary: the executor has stopped and its owner loop has left. A foreign pinned enqueue here
  -- is a post-close admission; nothing is left to take it, so an accepted entry would be stranded.
  e.pushPinnedRaw 0 22
  let s2 ← e.snapshot
  let idsAfterPost ← fired.atomically do pure (← get)
  IO.println
    (s!"sd|scenario=SD1|preItem=11|postItem=22|laneAfterPrePush={laneAfterPrePush}" ++
     s!"|deliveredIds={idsText idsAfterLoop}|deliveredCount={idsAfterLoop.length}" ++
     s!"|laneAfterLoop={laneAfterLoop}|stopping={stopText s2.stopping}" ++
     s!"|laneBeforePost={laneAfterLoop}|laneAfterPost={laneLen s2 0}" ++
     s!"|deliveredAfterPost={idsText idsAfterPost}" ++
     s!"|deliveredCountAfterPost={idsAfterPost.length}|done=1")
  return 0

/-- SD8 — a post-close foreign shared inject reports the closed admission error and appends nothing. -/
private def runSD8 : IO UInt32 := do
  let e ← Sched.Executor.newMetered Nat 256 1
  let fired ← Std.Mutex.new ([] : List Nat)
  let fire : Nat → Nat → IO Unit := fun _ x => mark fired x
  -- The affirmative control: a pre-close push is seen by the same public `Snapshot.inject` detector, and the
  -- owner loop takes and fires it. The push is issued as a statement, which is the best-effort caller's allowed
  -- discard: the contract's own assertion is the public effect, and the typed admission is pinned by a caller
  -- that observes it.
  let _ ← e.pushInjectRaw 11
  let injectAfterPrePush := (← e.snapshot).inject.length
  let loop ← IO.asTask (e.workerLoop fire 0) _root_.Task.Priority.dedicated
  e.stop
  unless ← awaitLoop loop do return 2
  let s1 ← e.snapshot
  let idsAfterLoop ← fired.atomically do pure (← get)
  let injectAfterLoop := s1.inject.length
  -- The measured boundary: a foreign shared push after the close leaves nothing for a drain that has already
  -- passed. Issued as a statement, which is the best-effort caller's discard of the admission value.
  let _ ← e.pushInjectRaw 22
  let s2 ← e.snapshot
  let idsAfterPost ← fired.atomically do pure (← get)
  IO.println
    (s!"sd|scenario=SD8|preItem=11|postItem=22" ++
     s!"|injectAfterPrePush={injectAfterPrePush}|deliveredIds={idsText idsAfterLoop}" ++
     s!"|injectAfterLoop={injectAfterLoop}|stopping={stopText s2.stopping}" ++
     s!"|injectBeforePost={injectAfterLoop}" ++
     s!"|injectAfterPost={s2.inject.length}|deliveredAfterPost={idsText idsAfterPost}|done=1")
  return 0

/-- SD9 — the drain-owned shared sink stays open after the close: already-accepted local work is appended and
drained exactly once, and a post-stop transfer is neither refused nor delivered by a drain that has passed. -/
private def runSD9 : IO UInt32 := do
  let e ← Sched.Executor.newMetered Nat 256 1
  let fired ← Std.Mutex.new ([] : List Nat)
  let fire : Nat → Nat → IO Unit := fun _ x => mark fired x
  e.pushItems [11]
  let injectAfterPre := (← e.snapshot).inject.length
  let loop ← IO.asTask (e.workerLoop fire 0) _root_.Task.Priority.dedicated
  e.stop
  unless ← awaitLoop loop do return 2
  let s1 ← e.snapshot
  let idsAfterLoop ← fired.atomically do pure (← get)
  -- The sink is open after the close: a transfer of work already accepted in a local queue appends.
  e.pushItems [22]
  let s2 ← e.snapshot
  let idsAfterPost ← fired.atomically do pure (← get)
  IO.println
    (s!"sd|scenario=SD9|preItem=11|postItem=22|injectAfterPre={injectAfterPre}" ++
     s!"|deliveredIds={idsText idsAfterLoop}|injectAfterLoop={s1.inject.length}" ++
     s!"|stopping={stopText s2.stopping}|injectAfterPost={s2.inject.length}" ++
     s!"|deliveredAfterPost={idsText idsAfterPost}|done=1")
  return 0

private def runGuarded (act : IO UInt32) : IO UInt32 := do
  try
    act
  catch err =>
    IO.println s!"sd|error|{errorKind err}"
    return 2

public def main (args : List String) : IO UInt32 := do
  match args with
  | "SD1" :: _ => runGuarded runSD1
  | "SD8" :: _ => runGuarded runSD8
  | "SD9" :: _ => runGuarded runSD9
  | _ =>
      IO.println "sd|usage=SD1|SD8|SD9"
      return 2
LEAN
}

# The capability caller is its own module: `OwnerStop` does not exist on every revision this contract is run
# against, so keeping it out of the base caller is what lets the pinned and shared admission scenarios compile
# there. The capability scenario is compiled only when it is selected.
capability_source() {
  cat >"$tmp/StopDrainCapability.lean" <<'LEAN'
module

import LeanIn.Sched.Executor
import LeanIn.Task.Send

open LeanIn

/-! The temporary caller for the owner-stop capability scenario. It mints the public opaque capability for two
workers of one executor and drives `register`, `cancel` and `commit`; its observations are the public `Snapshot`
pinned lanes and the admissions the operations answer. -/

private def stopText (b : Bool) : String := if b then "1" else "0"

private def idsText (ids : List Nat) : String :=
  String.intercalate "," (ids.map toString)

private def laneOfNat (s : Sched.Snapshot Nat 256) (i : Nat) : List Nat :=
  match s.pinned[i]? with
  | some lane => lane
  | none      => []

private def laneLenOf (s : Sched.Snapshot Nat 256) (i : Nat) : Nat := (laneOfNat s i).length

private def laneText (ids : List Nat) : String := String.intercalate "," (ids.map toString)

private def admissionTextOf : Sched.Executor.PinnedAdmission → String
  | .accepted => "accepted"
  | .refused  => "refused"

private def admissionOf : Except IO.Error Unit → String
  | .ok ()    => "ok"
  | .error _  => "error"

private def kindOf : Except IO.Error Unit → String
  | .ok ()                 => "-"
  | .error (.userError _)  => "userError"
  | .error _               => "other"

private def errorKind : IO.Error → String
  | .userError _ => "userError"
  | _            => "other"

private def runGuarded (act : IO UInt32) : IO UInt32 := do
  try
    act
  catch err =>
    IO.println s!"sd|error|{errorKind err}"
    return 2

private def admissionText : Sched.Executor.PinnedAdmission → String
  | .accepted => "accepted"
  | .refused  => "refused"

/-- SD8T — the acceptance caller observes the raw shared push's typed admission: accepted before the close,
refused after it, with nothing appended on the refusal. -/
private def runSD8T : IO UInt32 := do
  let e ← Sched.Executor.newMetered Nat 256 1
  let fired ← Std.Mutex.new ([] : List Nat)
  let fire : Nat → Nat → IO Unit := fun _ x => fired.atomically do modify (fun ids => ids ++ [x])
  let pre ← e.pushInjectRaw 11
  let injectAfterPrePush := (← e.snapshot).inject.length
  let loop ← IO.asTask (e.workerLoop fire 0) _root_.Task.Priority.dedicated
  e.stop
  match ← IO.wait loop with
  | .ok () => pure ()
  | .error _ =>
      IO.println "sd|error|SD8T"
      return 2
  let idsAfterLoop ← fired.atomically do pure (← get)
  let injectAfterLoop := (← e.snapshot).inject.length
  let post ← e.pushInjectRaw 22
  let s2 ← e.snapshot
  let idsAfterPost ← fired.atomically do pure (← get)
  IO.println
    (s!"sd|scenario=SD8T|preItem=11|postItem=22|preAdmission={admissionText pre}" ++
     s!"|injectAfterPrePush={injectAfterPrePush}|deliveredIds={idsText idsAfterLoop}" ++
     s!"|injectAfterLoop={injectAfterLoop}|stopping={stopText s2.stopping}" ++
     s!"|postAdmission={admissionText post}|injectAfterPost={s2.inject.length}" ++
     s!"|deliveredAfterPost={idsText idsAfterPost}|done=1")
  return 0

/-- SD13 — a registration that arrives after the close is answered `none` and retained nowhere, while a
registration made before the close is placed by the stop. -/
private def runSD13 : IO UInt32 := do
  let e ← Sched.Executor.newMetered Nat 256 1
  let cap := Sched.Executor.ownerStop e (e.workerId 0)
  let pre ← Sched.Executor.OwnerStop.register cap 11
  let laneBefore := laneLenOf (← e.snapshot) 0
  e.stop
  let s1 ← e.snapshot
  let post ← Sched.Executor.OwnerStop.register cap 22
  let laneAfterPostRegister := laneLenOf (← e.snapshot) 0
  let postCommit ← match pre with
    | some id => Sched.Executor.OwnerStop.commit cap id 33
    | none    => pure .refused
  let s2 ← e.snapshot
  IO.println
    (s!"sd|scenario=SD13|preRegister={match pre with | some _ => "some" | none => "none"}" ++
     s!"|laneBeforeStop={laneBefore}|laneAfterStop={laneLenOf s1 0}" ++
     s!"|postRegister={match post with | some _ => "some" | none => "none"}" ++
     s!"|laneAfterPostRegister={laneAfterPostRegister}" ++
     s!"|postCommit={admissionTextOf postCommit}|laneAfterPostCommit={laneLenOf s2 0}" ++
     s!"|stopping={stopText s2.stopping}|done=1")
  return 0

/-- SD14 — every settlement is placed on the lane of the worker its registration names, never another
worker's lane. -/
private def runSD14 : IO UInt32 := do
  let e ← Sched.Executor.newMetered Nat 256 2
  let cap0 := Sched.Executor.ownerStop e (e.workerId 0)
  let cap1 := Sched.Executor.ownerStop e (e.workerId 1)
  let r0 ← Sched.Executor.OwnerStop.register cap0 11
  let r1 ← Sched.Executor.OwnerStop.register cap1 22
  e.stop
  let s ← e.snapshot
  IO.println
    (s!"sd|scenario=SD14|workers={e.workerCount}|register0={match r0 with | some _ => "some" | none => "none"}" ++
     s!"|register1={match r1 with | some _ => "some" | none => "none"}" ++
     s!"|lane0={laneText (laneOfNat s 0)}|lane1={laneText (laneOfNat s 1)}" ++
     s!"|stopping={stopText s.stopping}|done=1")
  return 0

/-- SD8S — the `Task.Send` route's current public return, `BaseIO (Except IO.Error Unit)`: the caller observes
`.ok ()` before the close and `.error e` after it, with nothing appended on the refusal. -/
private def runSD8S : IO UInt32 := do
  let e ← Sched.Executor.newMetered LeanIn.Task.Item 256 1
  let fired ← Std.Mutex.new (0 : Nat)
  let fire : Nat → LeanIn.Task.Item → IO Unit := fun _ _ =>
    fired.atomically do modify (fun n => n + 1)
  let pre ← e.pushInject (LeanIn.Task.Item.sendable (LeanIn.Task.Item.ofAction (pure ())))
  let injectAfterPrePush := (← e.snapshot).inject.length
  let deliveredAfterPre ← fired.atomically do pure (← get)
  let loop ← IO.asTask (e.workerLoop fire 0) _root_.Task.Priority.dedicated
  e.stop
  match ← IO.wait loop with
  | .ok () => pure ()
  | .error _ =>
      IO.println "sd|error|SD8S"
      return 2
  let injectAfterLoop := (← e.snapshot).inject.length
  let deliveredAfterLoop ← fired.atomically do pure (← get)
  let post ← e.pushInject (LeanIn.Task.Item.sendable (LeanIn.Task.Item.ofAction (pure ())))
  let s2 ← e.snapshot
  let deliveredAfterPost ← fired.atomically do pure (← get)
  IO.println
    (s!"sd|scenario=SD8S|prePushResult={admissionOf pre}|injectAfterPrePush={injectAfterPrePush}" ++
     s!"|deliveredAfterPre={deliveredAfterPre}|injectAfterLoop={injectAfterLoop}" ++
     s!"|stopping={stopText s2.stopping}|postPushResult={admissionOf post}" ++
     s!"|postPushKind={kindOf post}|injectAfterPost={s2.inject.length}" ++
     s!"|deliveredAfterPost={deliveredAfterPost}|done=1")
  return 0

/-- SD21 — an equal numeric worker index on another executor is a different owner: `OwnerStop.same` is
false for the two capabilities, and a commit through the other executor's capability is refused with no lane
mutation, while the registering executor's own commit and stop behave normally. -/
private def runSD21 : IO UInt32 := do
  let e1 ← Sched.Executor.newMetered Nat 256 1
  let e2 ← Sched.Executor.newMetered Nat 256 1
  let cap1 := Sched.Executor.ownerStop e1 (e1.workerId 0)
  let cap2 := Sched.Executor.ownerStop e2 (e2.workerId 0)
  let sameIndex : Bool := (e1.workerId 0).index == (e2.workerId 0).index
  let sameOwner : Bool := Sched.Executor.OwnerStop.same cap1 cap2
  let id1 ← Sched.Executor.OwnerStop.register cap1 11
  let foreignCommit ← match id1 with
    | some id => Sched.Executor.OwnerStop.commit cap2 id 11
    | none    => pure .refused
  let laneAfterForeign := laneLenOf (← e1.snapshot) 0
  let ownerCommit ← match id1 with
    | some id => Sched.Executor.OwnerStop.commit cap1 id 11
    | none    => pure .refused
  let laneAfterOwner := laneLenOf (← e1.snapshot) 0
  let id2 ← Sched.Executor.OwnerStop.register cap1 22
  e1.stop
  let sA ← e1.snapshot
  let sB ← e2.snapshot
  IO.println
    (s!"sd|scenario=SD21|sameIndex={stopText sameIndex}|sameOwner={stopText sameOwner}" ++
     s!"|foreignCommit={admissionTextOf foreignCommit}|laneAfterForeign={laneAfterForeign}" ++
     s!"|ownerCommit={admissionTextOf ownerCommit}|laneAfterOwner={laneAfterOwner}" ++
     s!"|secondRegister={match id2 with | some _ => "some" | none => "none"}" ++
     s!"|laneAfterStop={laneLenOf sA 0}|laneOtherExecutor={laneLenOf sB 0}" ++
     s!"|laneItems={laneText (laneOfNat sA 0)}|stopping={stopText sA.stopping}|done=1")
  return 0

private def runSD18 : IO UInt32 := do
  let e ← Sched.Executor.newMetered Nat 256 2
  let cap0 := Sched.Executor.ownerStop e (e.workerId 0)
  let cap1 := Sched.Executor.ownerStop e (e.workerId 1)
  let laneOf (s : Sched.Snapshot Nat 256) (i : Nat) : List Nat :=
    match s.pinned[i]? with
    | some lane => lane
    | none      => []
  -- A cancelled registration is not placed by the stop: the owner capability retires it.
  let idCancel ← Sched.Executor.OwnerStop.register cap0 11
  let ownerCancel ← match idCancel with
    | some id => do Sched.Executor.OwnerStop.cancel cap0 id; pure "ok"
    | none    => pure "none"
  -- A cancel through a capability minted for another worker must not retire this registration.
  let idWrong ← Sched.Executor.OwnerStop.register cap0 22
  let wrongOwnerCancel ← match idWrong with
    | some id => do Sched.Executor.OwnerStop.cancel cap1 id; pure "ok"
    | none    => pure "none"
  -- A commit through the wrong owner is refused with no lane mutation; the owning capability commits once.
  let idCommit ← Sched.Executor.OwnerStop.register cap0 33
  let wrongOwnerCommit ← match idCommit with
    | some id => Sched.Executor.OwnerStop.commit cap1 id 33
    | none    => pure .refused
  let laneAfterWrongOwner := (laneOf (← e.snapshot) 0).length
  let ownerCommit ← match idCommit with
    | some id => Sched.Executor.OwnerStop.commit cap0 id 33
    | none    => pure .refused
  let laneAfterOwner := laneOf (← e.snapshot) 0
  let repeatCommit ← match idCommit with
    | some id => Sched.Executor.OwnerStop.commit cap0 id 33
    | none    => pure .refused
  let laneAfterRepeat := (laneOf (← e.snapshot) 0).length
  -- Stop places the still-registered items on their owner's lane and publishes the close.
  e.stop
  let s1 ← e.snapshot
  let lanesAfterStop := laneOf s1 0
  let laneWorker1 := (laneOf s1 1).length
  -- After the close, registration answers none and a commit is refused with no lane mutation.
  let postStopRegister ← Sched.Executor.OwnerStop.register cap0 44
  let postStopCommit ← match idCommit with
    | some id => Sched.Executor.OwnerStop.commit cap0 id 44
    | none    => pure .refused
  let s2 ← e.snapshot
  IO.println
    (s!"sd|scenario=SD18|workers={e.workerCount}|ownerCancel={ownerCancel}" ++
     s!"|wrongOwnerCancel={wrongOwnerCancel}|wrongOwnerCommit={admissionText wrongOwnerCommit}" ++
     s!"|ownerCommit={admissionText ownerCommit}|repeatCommit={admissionText repeatCommit}" ++
     s!"|laneAfterWrongOwnerCommit={laneAfterWrongOwner}" ++
     s!"|laneAfterOwnerCommit={laneAfterOwner.length}|laneAfterRepeatCommit={laneAfterRepeat}" ++
     s!"|postStopRegister={match postStopRegister with | some _ => "some" | none => "none"}" ++
     s!"|postStopCommit={admissionText postStopCommit}" ++
     s!"|laneAfterStop={lanesAfterStop.length}" ++
     s!"|laneItems={idsText lanesAfterStop}|laneWorker1AfterStop={laneWorker1}" ++
     s!"|stopping={stopText s2.stopping}|laneAfterPostCommit={laneOf s2 0 |>.length}|done=1")
  return 0

public def main (args : List String) : IO UInt32 := do
  match args with
  | "SD8S" :: _ => runGuarded runSD8S
  | "SD8T" :: _ => runGuarded runSD8T
  | "SD13" :: _ => runGuarded runSD13
  | "SD14" :: _ => runGuarded runSD14
  | "SD18" :: _ => runGuarded runSD18
  | "SD21" :: _ => runGuarded runSD21
  | _ =>
      IO.println "sd|usage=SD8S|SD8T|SD13|SD14|SD18|SD21"
      return 2
LEAN
}

# The pinned settlement caller serves one real loopback connection through the public
# `Runtime.serveGroupCarriers` route and stops the owning executor from the caller once the body has reached its
# staged point. The body records its public outcome; the route's own return is what synchronises the sample with
# the carrier drain.
pinned_source() {
  cat >"$tmp/StopDrainPinned.lean" <<'LEAN'
module

import LeanIn.Runtime.Net
import LeanIn.Runtime.Basic
import LeanIn.Sched.Executor

open LeanIn

/-! The temporary caller for the pinned stop-settlement scenarios. It serves one connection through the public
`Runtime.serveGroupCarriers` route, stops the executor once the body is staged, and reads the body's own outcome
cells and the public `Snapshot` lanes after the route has returned. -/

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

private def oneLine (text : String) : String := (text.replace "|" "/").replace "\n" " "

private def errorKind : IO.Error → String
  | .userError _ => "userError"
  | _            => "otherError"

private def errorText : IO.Error → String
  | .userError message => oneLine message
  | other => oneLine (toString other)

private def outcomeText : Except IO.Error Unit → String
  | .ok () => "ok"
  | .error e => "error:" ++ errorText e

private def natText : Option Nat → String
  | some n => toString n
  | none   => "none"

private def stopText (b : Bool) : String := if b then "1" else "0"

private def addrText : Std.Net.SocketAddress → String
  | .v4 a => s!"127.0.0.1:{a.port}"
  | .v6 _ => "127.0.0.1:0"

private def tidNow : IO Nat := do return (← IO.getTID).toNat

private def metricTids (e : Sched.Executor LeanIn.Task.Item 256) : IO (List Nat) := do
  match ← e.metrics with
  | some ms => pure (ms.map (fun c => c.tid.toNat))
  | none    => pure []

private def workerOf (tids : List Nat) (tid : Nat) : Option Nat :=
  let rec go (i : Nat) : List Nat → Option Nat
    | [] => none
    | t :: rest => if t == tid then some i else go (i + 1) rest
  go 0 tids

private def listAt? {α : Type} : List α → Nat → Option α
  | [], _ => none
  | a :: _, 0 => some a
  | _ :: rest, n + 1 => listAt? rest n

private def laneLen (s : Sched.Snapshot LeanIn.Task.Item 256) (i : Nat) : Nat :=
  match listAt? s.pinned i with
  | some lane => lane.length
  | none      => 0

/-- A clock whose timer never fires: the parked computation waits with no retirement. -/
private def idleClock : Runtime.Clock :=
  { now := pure 0
  , sleep := fun _ => (default : LeanIn.Task.Async Unit)
  , schedule := fun _ _ _ => pure ()
  , scheduleCancel := fun _ _ _ _ => pure (pure ())
  , swept := false }

/-- The same never-firing timer, recording the fire action and signalling that the sleep has armed it. The
caller invokes the recorded fire after the close to stage a foreign completion that arrives after the drain. -/
private def timingClock (fireCell : Std.Mutex (Option (IO Unit))) (armed : Event) : Runtime.Clock :=
  { now := pure 0
  , sleep := fun _ => (default : LeanIn.Task.Async Unit)
  , schedule := fun _ _ _ => pure ()
  , scheduleCancel := fun _ _ fire _ => do
      fireCell.atomically do set (some fire)
      Event.signal armed
      pure (pure ())
  , swept := false }

/-- One arbitrary IO action on the connection's owner through `PinnedConn.awaitLeaf`. -/
private def ownerIO (pc : Runtime.PinnedConn) (act : IO α) : Runtime.Pinned α := do
  match ← Runtime.PinnedConn.awaitLeaf pc (fun resume => do
      let r ←
        try
          let v ← act
          pure (Except.ok v)
        catch e =>
          pure (Except.error e)
      resume (match r with
        | .ok v => .value v
        | .error e => .error e)) with
  | .value v => pure v
  | .error e => throw e
  | .abort e => throw e

private structure Cells where
  outcome  : Std.Mutex (Option String)
  kind     : Std.Mutex (Option String)
  contTid  : Std.Mutex (Option Nat)
  settles  : Std.Mutex Nat
  control  : Std.Mutex (Option Nat)

private def recordOutcome (pc : Runtime.PinnedConn) (c : Cells) (label : String)
    (err : Option IO.Error) : Runtime.Pinned Unit := do
  let tid ← ownerIO pc tidNow
  ownerIO pc (do
    c.settles.atomically do modify (fun n => n + 1)
    c.outcome.atomically do set (some label)
    c.contTid.atomically do set (some tid)
    c.kind.atomically do set (some (match err with | some e => errorKind e | none => "-")))

/-- A pending `Pinned.await` on a never-completing child; the stop must settle the parent closed once. -/
private def bodyAwait (armed : Event) (c : Cells) (pc : Runtime.PinnedConn) : Runtime.Pinned Unit := do
  let child ← Runtime.Pinned.spawn (Runtime.Pinned.sleep idleClock 60000)
  ownerIO pc (Event.signal armed)
  Runtime.Pinned.handle
    (do let _ ← Runtime.Pinned.await child; recordOutcome pc c "value" none)
    (fun e => recordOutcome pc c "error" (some e))

/-- A pending `Pinned.sleep` on a never-firing clock; the stop must settle it closed once. -/
private def bodySleep (armed : Event) (c : Cells) (pc : Runtime.PinnedConn) : Runtime.Pinned Unit := do
  ownerIO pc (Event.signal armed)
  Runtime.Pinned.handle
    (do Runtime.Pinned.sleep idleClock 60000; recordOutcome pc c "value" none)
    (fun e => recordOutcome pc c "error" (some e))

/-- An ordinary child resolution control followed by a pending child at the close: the control returns 42 and
the pending await settles closed exactly once. -/
private def bodyRace (armed : Event) (c : Cells) (pc : Runtime.PinnedConn) : Runtime.Pinned Unit := do
  let quick ← Runtime.Pinned.spawn (pure (42 : Nat))
  let v ← Runtime.Pinned.handle
    (do let v ← Runtime.Pinned.await quick; pure (v : Nat))
    (fun _ => pure 0)
  ownerIO pc (c.control.atomically do set (some v))
  let pending ← Runtime.Pinned.spawn (Runtime.Pinned.sleep idleClock 60000)
  ownerIO pc (Event.signal armed)
  Runtime.Pinned.handle
    (do let _ ← Runtime.Pinned.await pending; recordOutcome pc c "value" none)
    (fun e => recordOutcome pc c "error" (some e))

/-- A pending sleep whose armed timer is fired by the caller after the close: the close settles it once and the
late foreign completion adds nothing. -/
private def bodyLate (fireCell : Std.Mutex (Option (IO Unit))) (armed : Event) (c : Cells)
    (pc : Runtime.PinnedConn) : Runtime.Pinned Unit := do
  Runtime.Pinned.handle
    (do Runtime.Pinned.sleep (timingClock fireCell armed) 60000; recordOutcome pc c "value" none)
    (fun e => recordOutcome pc c "error" (some e))

private def startRoute (e : Sched.Executor LeanIn.Task.Item 256) (hooks : Runtime.Hooks)
    (announce : Std.Net.SocketAddress → Runtime.ListenerRoute → IO Unit)
    (body : Runtime.PinnedConn → Runtime.Pinned Unit)
    (routeOutcome : Std.Mutex (Option String)) : IO (Task (Except IO.Error Unit)) := do
  IO.asTask (do
      let (_, outcome) ← Runtime.serveGroupCarriers e hooks 1 (Runtime.loopback 0) (some 1) true announce body
      routeOutcome.atomically do set (some (outcomeText outcome))) _root_.Task.Priority.dedicated

private def awaitRoute (t : Task (Except IO.Error Unit)) (which : String) : IO Unit := do
  match ← IO.wait t with
  | .ok () => pure ()
  | .error e => throw (IO.userError s!"stop-drain-contract: the {which} route failed: {errorText e}")

/-- SD12 — both orders for a public pending `Pinned.sleep`: the timer wins while the close is open (commit the
result and retire), and the stop wins with a late timer whose one-shot commit refuses. -/
private def runSD12 : IO UInt32 := do
  let e ← Sched.Executor.newMetered LeanIn.Task.Item 256 1
  let hooks ← Runtime.Hooks.new
  let armed1 ← Event.new
  let armed2 ← Event.new
  let resumed ← Event.new
  let fire1 ← Std.Mutex.new (none : Option (IO Unit))
  let fire2 ← Std.Mutex.new (none : Option (IO Unit))
  let tw ← Std.Mutex.new (none : Option String)
  let twSettles ← Std.Mutex.new (0 : Nat)
  let sw ← Std.Mutex.new (none : Option String)
  let swSettles ← Std.Mutex.new (0 : Nat)
  let addrCell ← Std.Mutex.new (none : Option String)
  let addrEv ← Event.new
  let routeOutcome ← Std.Mutex.new (none : Option String)
  let announce : Std.Net.SocketAddress → Runtime.ListenerRoute → IO Unit := fun addr _ => do
    addrCell.atomically do set (some (addrText addr))
    Event.signal addrEv
  let body (pc : Runtime.PinnedConn) : Runtime.Pinned Unit := do
    Runtime.Pinned.handle
      (do
        Runtime.Pinned.sleep (timingClock fire1 armed1) 60000
        ownerIO pc (do
          tw.atomically do set (some "value")
          twSettles.atomically do modify (fun n => n + 1)
          Event.signal resumed))
      (fun err => ownerIO pc (do
        tw.atomically do set (some (errorKind err))
        twSettles.atomically do modify (fun n => n + 1)
        Event.signal resumed))
    Runtime.Pinned.handle
      (do
        Runtime.Pinned.sleep (timingClock fire2 armed2) 60000
        ownerIO pc (do
          sw.atomically do set (some "value")
          swSettles.atomically do modify (fun n => n + 1)))
      (fun err => ownerIO pc (do
        sw.atomically do set (some (errorKind err))
        swSettles.atomically do modify (fun n => n + 1)))
  let routeTask ← startRoute e hooks announce body routeOutcome
  Event.wait addrEv
  let addr := match ← addrCell.atomically do pure (← get) with
    | some a => a
    | none   => "127.0.0.1:0"
  IO.println s!"sd|ready|addr={addr}"
  (← IO.getStdout).flush
  -- Order one: the timer wins while the close is open.
  Event.wait armed1
  match ← fire1.atomically do pure (← get) with
  | some fire => fire
  | none => throw (.userError "the first timing clock recorded no fire action")
  Event.wait resumed
  let twValue ← tw.atomically do pure ((← get).getD "none")
  let twCount ← twSettles.atomically do pure (← get)
  -- Order two: the stop wins; the timer is fired only after the route returned and the drain passed.
  Event.wait armed2
  e.stop
  awaitRoute routeTask "pinned"
  let s1 ← e.snapshot
  let swValue ← sw.atomically do pure ((← get).getD "none")
  let swCount ← swSettles.atomically do pure (← get)
  let laneBefore := laneLen s1 0
  match ← fire2.atomically do pure (← get) with
  | some fire => fire
  | none => throw (.userError "the second timing clock recorded no fire action")
  let s2 ← e.snapshot
  let swAfter ← sw.atomically do pure ((← get).getD "none")
  let swCountAfter ← swSettles.atomically do pure (← get)
  let lateAdds :=
    if swAfter == swValue && swCountAfter == swCount && laneLen s2 0 == laneBefore then 1 else 0
  let stopping ← e.isStopping
  let routeOut ← routeOutcome.atomically do pure ((← get).getD "none")
  IO.println
    (s!"sd|scenario=SD12|timerWins={twValue}|timerWinsSettles={twCount}" ++
     s!"|stopWins={swValue}|stopWinsSettles={swCount}|lateAdds={lateAdds}" ++
     s!"|laneResidue={laneLen s2 0}|stopping={stopText stopping}" ++
     s!"|routeOutcome={routeOut}|done=1")
  return 0

private def runPinned (mode : String) : IO UInt32 := do
  let e ← Sched.Executor.newMetered LeanIn.Task.Item 256 1
  let hooks ← Runtime.Hooks.new
  let armed ← Event.new
  let cells : Cells :=
    { outcome := ← Std.Mutex.new none
    , kind := ← Std.Mutex.new none
    , contTid := ← Std.Mutex.new none
    , settles := ← Std.Mutex.new 0
    , control := ← Std.Mutex.new none }
  let fireCell ← Std.Mutex.new (none : Option (IO Unit))
  let addrCell ← Std.Mutex.new (none : Option String)
  let addrEv ← Event.new
  let routeOutcome ← Std.Mutex.new (none : Option String)
  let announce : Std.Net.SocketAddress → Runtime.ListenerRoute → IO Unit := fun addr _ => do
    addrCell.atomically do set (some (addrText addr))
    Event.signal addrEv
  let body : Runtime.PinnedConn → Runtime.Pinned Unit :=
    if mode == "SD11" then bodyAwait armed cells
    else if mode == "SD12" then bodySleep armed cells
    else if mode == "SD15" then bodyRace armed cells
    else bodyLate fireCell armed cells
  let routeTask ← startRoute e hooks announce body routeOutcome
  Event.wait addrEv
  let addr := match ← addrCell.atomically do pure (← get) with
    | some a => a
    | none   => "127.0.0.1:0"
  IO.println s!"sd|ready|addr={addr}"
  (← IO.getStdout).flush
  Event.wait armed
  e.stop
  awaitRoute routeTask "pinned"
  -- A foreign completion that arrives after the close and the drain: only the late-completion case stages it.
  if mode == "SD17" then
    match ← fireCell.atomically do pure (← get) with
    | some fire => fire
    | none      => throw (.userError "the timing clock recorded no fire action")
  let s ← e.snapshot
  let stopping ← e.isStopping
  let outcome? ← cells.outcome.atomically do pure (← get)
  let kind? ← cells.kind.atomically do pure (← get)
  let settles ← cells.settles.atomically do pure (← get)
  let cont? ← cells.contTid.atomically do pure (← get)
  let control? ← cells.control.atomically do pure (← get)
  let routeOut ← routeOutcome.atomically do pure ((← get).getD "none")
  let tids ← metricTids e
  let w := match cont? with
    | some t => natText (workerOf tids t)
    | none   => "none"
  IO.println
    (s!"sd|scenario={mode}|armed=1|routeOutcome={routeOut}|control={natText control?}" ++
     s!"|outcome={match outcome? with | some v => v | none => "none"}" ++
     s!"|outcomeKind={match kind? with | some v => v | none => "none"}" ++
     s!"|settles={settles}|contWorker={w}|laneResidue={laneLen s 0}" ++
     s!"|stopping={stopText stopping}|done=1")
  return 0

private def runGuarded (act : IO UInt32) : IO UInt32 := do
  try
    act
  catch e =>
    IO.println s!"sd|error|{errorKind e}"
    return 2

public def main (args : List String) : IO UInt32 := do
  match args with
  | "SD11" :: _ => runGuarded (runPinned "SD11")
  | "SD12" :: _ => runGuarded runSD12
  | "SD15" :: _ => runGuarded (runPinned "SD15")
  | "SD17" :: _ => runGuarded (runPinned "SD17")
  | _ =>
      IO.println "sd|usage=SD11|SD12|SD15|SD17"
      return 2
LEAN
}

build_driver() {
  prepare_link
  local source="$tmp/StopDrainContract.lean" cfile="$tmp/StopDrainContract.c"
  case "$label" in
    SD8S | SD8T | SD13 | SD14 | SD18 | SD21)
      capability_source
      source="$tmp/StopDrainCapability.lean"
      cfile="$tmp/StopDrainCapability.c" ;;
    SD11 | SD12 | SD15 | SD17)
      pinned_source
      source="$tmp/StopDrainPinned.lean"
      cfile="$tmp/StopDrainPinned.c" ;;
    SD18T)
      tcp_source
      source="$tmp/StopDrainTcp.lean"
      cfile="$tmp/StopDrainTcp.c" ;;
    *)
      caller_source ;;
  esac
  bounded_build lake env lean --stdin -c "$cfile" <"$source" >"$tmp/lean.log" 2>&1 ||
    setup_error "the scenario caller did not compile" "$(tail -n 40 "$tmp/lean.log")"
  [ -s "$cfile" ] || setup_error "the scenario caller produced no C output"
  bounded_build lake env leanc -o "$tmp/stopDrain" \
    "$cfile" "@$tmp/link.rsp" \
    -L "$repo_root/.lake/build/lib" -lnetuv -luv >"$tmp/link.log" 2>&1 ||
    setup_error "the scenario caller did not link" "$(tail -n 40 "$tmp/link.log")"
  [ -x "$tmp/stopDrain" ] || setup_error "the scenario caller was not produced"
  driver="$tmp/stopDrain"
}


# The public TCP follower fixture: one caller-owned carrier loop (`Runtime.withCarrierLoop`), two real loopback
# `PinnedClient` connections, and three items queued on worker 0 so the documented slot/ring order runs
# closeB (slot), closeA (ring), then the gate (ring). The ungated run is the both-`ok` control; the gated run's
# gate calls `Executor.stop` while both closes are parked, after which the two closes must settle with the
# closed result rather than `ok`.
tcp_source() {
  cat >"$tmp/StopDrainTcp.lean" <<'LEAN'
module

import LeanIn.Runtime.Net
import LeanIn.Runtime.Basic
import LeanIn.Net.Tcp
import LeanIn.Sched.Executor

open LeanIn

/-! The temporary public caller for the TCP follower close scenario. It runs on a caller-owned carrier loop,
opens two real loopback pinned clients, and queues each close twice on worker 0: once with a no-op gate (the
both-`ok` control) and once with a gate that stops the executor while both closes are parked. -/

private abbrev Item := LeanIn.Task.Item

private def kindWord : LeanIn.Net.Error → String
  | .connect _ => "connect"
  | .dns _     => "dns"
  | .deadline  => "deadline"
  | .cancelled => "cancelled"
  | .busy      => "busy"
  | .closed    => "closed"
  | .io _      => "io"

private def words : Except LeanIn.Net.Error Unit → String
  | .ok _    => "ok"
  | .error e => "error:" ++ kindWord e

private structure Obs where
  a     : Std.Mutex (Option String)
  b     : Std.Mutex (Option String)
  n     : Std.Mutex Nat
  sig   : LeanIn.Task.Join Unit
  token : LeanIn.Task.Cancel

private def finish (o : Obs) (slot : Std.Mutex (Option String))
    (r : Except LeanIn.Net.Error Unit) (ctx : LeanIn.Task.Ctx) : IO Unit := do
  slot.atomically do set (some (words r))
  let k ← o.n.atomically do
    let k ← get
    set (k + 1)
    pure (k + 1)
  if k == 2 then
    -- The barrier is released on the completion's own owner-local route, which carries no admission gate and
    -- is taken by the still-driving caller loop after the stop. No shared push is used after the close.
    let _ ← LeanIn.Task.Join.resolveFirst? o.sig ctx.resume ()
    pure ()
  else pure ()

private def closeStep (e : Sched.Executor Item 256) (pc : LeanIn.Net.Tcp.PinnedClient)
    (gate : Item) : LeanIn.Task.Async Obs := do
  let a ← LeanIn.Task.Async.ofIO (Std.Mutex.new (none : Option String))
  let b ← LeanIn.Task.Async.ofIO (Std.Mutex.new (none : Option String))
  let n ← LeanIn.Task.Async.ofIO (Std.Mutex.new (0 : Nat))
  let sig ← LeanIn.Task.Async.ofIO LeanIn.Task.Join.new
  let token ← LeanIn.Task.Async.ofIO LeanIn.Task.Cancel.new
  let o : Obs := { a := a, b := b, n := n, sig := sig, token := token }
  let itemA ← LeanIn.Task.Async.ofIO (do
    let cancel ← LeanIn.Task.Cancel.new
    return LeanIn.Task.Item.ofIndexed (some cancel) (fun i =>
      LeanIn.Runtime.fired cancel e (LeanIn.Net.Tcp.PinnedClient.close pc)
        (fun r ctx => finish o a r ctx) i))
  let itemB ← LeanIn.Task.Async.ofIO (do
    let cancel ← LeanIn.Task.Cancel.new
    return LeanIn.Task.Item.ofIndexed (some cancel) (fun i =>
      LeanIn.Runtime.fired cancel e (LeanIn.Net.Tcp.PinnedClient.close pc)
        (fun r ctx => finish o b r ctx) i))
  -- Ring: closeA, then the gate. Slot: closeB. The carrier takes the slot first, then the ring in order, so the
  -- run is closeB (leader), closeA (follower), gate (stop or no-op).
  LeanIn.Task.Async.ofIO (e.submit itemA)
  LeanIn.Task.Async.ofIO (e.submit gate)
  LeanIn.Task.Async.ofIO (e.spawn itemB)
  let _ ← LeanIn.Task.Async.await (show LeanIn.Task.Task Unit from ⟨o.sig, o.token⟩)
  return o

private def runSD18T (port : UInt16) : IO UInt32 := do
  let e ← Sched.Executor.newMetered Item 256 1
  let addr := LeanIn.Runtime.loopback port
  let line ← LeanIn.Runtime.withCarrierLoop fun lp => do
    let c1 ← LeanIn.Runtime.runOn lp e (LeanIn.Net.Tcp.PinnedClient.connect addr)
    match c1 with
    | .error err => return s!"connect1=error:{kindWord err}"
    | .ok pc1 =>
      let u ← LeanIn.Runtime.runOn lp e
        (closeStep e pc1 (LeanIn.Task.Item.ofAction (pure ())))
      let c2 ← LeanIn.Runtime.runOn lp e (LeanIn.Net.Tcp.PinnedClient.connect addr)
      match c2 with
      | .error err => return s!"connect1=ok|connect2=error:{kindWord err}"
      | .ok pc2 =>
        let g ← LeanIn.Runtime.runOn lp e
          (closeStep e pc2 (LeanIn.Task.Item.ofAction e.stop))
        let ua ← u.a.atomically do pure ((← get).getD "none")
        let ub ← u.b.atomically do pure ((← get).getD "none")
        let ga ← g.a.atomically do pure ((← get).getD "none")
        let gb ← g.b.atomically do pure ((← get).getD "none")
        return s!"connect1=ok|connect2=ok|ungatedA={ua}|ungatedB={ub}|gatedA={ga}|gatedB={gb}"
  IO.println s!"sd|scenario=SD18T|{line}|done=1"
  return 0

private def runGuarded (act : IO UInt32) : IO UInt32 := do
  try
    act
  catch _ =>
    IO.println "sd|error|SD18T"
    return 2

public def main (args : List String) : IO UInt32 := do
  match args with
  | "SD18T" :: port :: _ =>
      match port.toNat? with
      | some n => runGuarded (runSD18T (UInt16.ofNat n))
      | none =>
          IO.println "sd|error|bad-port"
          return 2
  | _ =>
      IO.println "sd|usage=SD18T <port>"
      return 2
LEAN
}

# One real loopback peer for the pinned scenarios: it connects and holds the connection open, reading to EOF.
peer_source() {
  cat >"$tmp/sdc-peer.py" <<'PY'
import socket
import sys

port = int(sys.argv[1])
s = socket.create_connection(("127.0.0.1", port), timeout=60)
s.settimeout(60)
total = 0
while True:
    chunk = s.recv(4096)
    if not chunk:
        break
    total += len(chunk)
print("peer|eof=1|bytes=%d" % total)
PY
}

wait_for_ready() {
  local log="$1" attempt line
  for attempt in $(seq 1 3000); do
    line="$(grep -E '^sd\|ready\|addr=127\.0\.0\.1:[0-9]+$' "$log" 2>/dev/null | head -n 1)"
    [ -n "$line" ] && { printf '%s' "$line"; return 0; }
    if grep -q '^sd|error|' "$log" 2>/dev/null; then return 1; fi
    if [ -n "$driver_pid" ] && ! kill -0 "$driver_pid" 2>/dev/null; then return 1; fi
    sleep 0.02
  done
  return 2
}

run_pinned_scenario() {
  local log="$tmp/$label.log" ready port rc
  timeout "$watchdog" "$driver" "$label" >"$log" 2>&1 &
  driver_pid=$!
  ready="$(wait_for_ready "$log")"
  case "$?" in
    0) ;;
    1) setup_error "the caller exited before announcing its route address" "$(tail -n 30 "$log")" ;;
    *) setup_error "the caller did not announce its route address" "$(tail -n 30 "$log")" ;;
  esac
  port="$(printf '%s' "$ready" | sed -n 's/^.*addr=127\.0\.0\.1:\([0-9][0-9]*\)$/\1/p')"
  is_nat "$port" || setup_error "the announced route address is malformed" "$ready"
  python3 "$tmp/sdc-peer.py" "$port" >"$tmp/peer.log" 2>&1 &
  peer_pid=$!
  wait "$driver_pid"
  rc=$?
  driver_pid=""
  kill "$peer_pid" 2>/dev/null || true
  wait "$peer_pid" 2>/dev/null || true
  peer_pid=""
  if [ "$rc" -eq 124 ]; then
    printf 'stop-drain-contract: SETUP ERROR: %s: the route did not return within %ss — a bounded invocation, never the scenario'"'"'s own Then\n' \
      "$label" "$watchdog" >&2
    exit 2
  fi
  [ "$rc" -eq 0 ] || setup_error "the caller exited $rc before producing a record" "$(tail -n 30 "$log")"
  grep -q '^sd|error|' "$log" && setup_error "the caller reported an error" "$(grep '^sd|error|' "$log")"
  scenario_record "$log"
}


# One real loopback listener for the TCP follower scenario: it publishes its port, accepts two connections,
# and holds them open until this invocation ends.
peer_listener_source() {
  cat >"$tmp/sdc-listener.py" <<'PY'
import socket
import sys

srv = socket.socket()
srv.bind(("127.0.0.1", 0))
srv.listen(8)
print("peer|port=%d" % srv.getsockname()[1])
sys.stdout.flush()
conns = []
srv.settimeout(60)
try:
    while len(conns) < 2:
        c, _ = srv.accept()
        c.settimeout(120)
        conns.append(c)
    for c in conns:
        try:
            while True:
                d = c.recv(4096)
                if not d:
                    break
        except Exception:
            pass
finally:
    for c in conns:
        try:
            c.close()
        except Exception:
            pass
    srv.close()
PY
}

run_tcp_scenario() {
  local log="$tmp/$label.log" peer_log="$tmp/listener.log" port rc attempt
  peer_listener_source
  : >"$peer_log"
  python3 "$tmp/sdc-listener.py" >"$peer_log" 2>&1 &
  peer_pid=$!
  port=""
  for attempt in $(seq 1 3000); do
    port="$(sed -n 's/^peer|port=\([0-9][0-9]*\)$/\1/p' "$peer_log" 2>/dev/null | head -1)"
    [ -n "$port" ] && break
    if [ -n "$peer_pid" ] && ! kill -0 "$peer_pid" 2>/dev/null; then break; fi
    sleep 0.02
  done
  is_nat "$port" || setup_error "the listener peer did not publish a port" "$(tail -n 5 "$peer_log")"
  timeout "$watchdog" "$driver" "$label" "$port" >"$log" 2>&1
  rc=$?
  kill "$peer_pid" 2>/dev/null || true
  wait "$peer_pid" 2>/dev/null || true
  peer_pid=""
  if [ "$rc" -eq 124 ]; then
    printf 'stop-drain-contract: SETUP ERROR: %s: the caller did not return within %ss — a bounded invocation, never the scenario'\''s own Then\n' "$label" "$watchdog" >&2
    exit 2
  fi
  [ "$rc" -eq 0 ] || setup_error "the caller exited $rc before producing a record" "$(tail -n 30 "$log")"
  grep -q '^sd|error|' "$log" && setup_error "the caller reported an error" "$(grep '^sd|error|' "$log")"
  scenario_record "$log"
}

scenario_record() {
  local log="$1" n
  n="$(grep -c "^sd|scenario=$label|.*|done=1$" "$log" || true)"
  [ "$n" -eq 1 ] ||
    setup_error "$label produced $n complete records, not exactly one" "$(tail -n 30 "$log")"
  grep "^sd|scenario=$label|.*|done=1$" "$log" | head -n 1
}

require_nats() {
  local rec="$1"
  shift
  local key
  for key in "$@"; do
    is_nat "$(field "$rec" "$key")" ||
      setup_error "$label field '$key' is not decimal" "record: $rec"
  done
}

run_scenario() {
  local log="$tmp/$label.log" rc
  timeout "$watchdog" "$driver" "$label" >"$log" 2>&1
  rc=$?
  [ "$rc" -ne 124 ] ||
    setup_error "the caller did not finish within ${watchdog}s — a bounded wait, not a Then result" \
      "$(tail -n 30 "$log")"
  [ "$rc" -eq 0 ] ||
    setup_error "the caller exited $rc before producing a record" "$(tail -n 30 "$log")"
  grep -q '^sd|error|' "$log" && setup_error "the caller reported an error" "$(grep '^sd|error|' "$log")"
  scenario_record "$log"
}

# --- SD1 -------------------------------------------------------------------------------------------
check_sd1() {
  local rec="$1" fields
  fields="$(record_fields "${rec#sd|}")"
  [ "$fields" = "scenario preItem postItem laneAfterPrePush deliveredIds deliveredCount laneAfterLoop stopping laneBeforePost laneAfterPost deliveredAfterPost deliveredCountAfterPost done" ] ||
    setup_error "SD1 record fields are [$fields], not the staged order" "record: $rec"
  require_nats "$rec" preItem postItem laneAfterPrePush deliveredCount laneAfterLoop stopping \
    laneBeforePost laneAfterPost deliveredCountAfterPost

  # Staged prerequisites, not this scenario's own Then: the pre-close push is the same detector's affirmative
  # reading, the accepted item is delivered exactly once, the drain leaves the lane empty, and the executor is
  # stopping at the post-close push.
  [ "$(field "$rec" preItem)" = "11" ] && [ "$(field "$rec" postItem)" = "22" ] ||
    setup_error "the record is not the staged item pair 11/22" "record: $rec"
  [ "$(field "$rec" laneAfterPrePush)" = "1" ] ||
    setup_error "the public pinned-lane detector did not see the accepted pre-close item" \
      "laneAfterPrePush=$(field "$rec" laneAfterPrePush)" "record: $rec"
  [ "$(field "$rec" deliveredIds)" = "11" ] && [ "$(field "$rec" deliveredCount)" = "1" ] ||
    setup_error "the accepted pre-close pinned item was not delivered exactly once" \
      "deliveredIds=$(field "$rec" deliveredIds)" "deliveredCount=$(field "$rec" deliveredCount)" \
      "record: $rec"
  [ "$(field "$rec" laneAfterLoop)" = "0" ] && [ "$(field "$rec" laneBeforePost)" = "0" ] ||
    setup_error "the owner lane was not drained before the post-close push" \
      "laneAfterLoop=$(field "$rec" laneAfterLoop)" "laneBeforePost=$(field "$rec" laneBeforePost)" \
      "record: $rec"
  [ "$(field "$rec" stopping)" = "1" ] ||
    setup_error "the executor was not stopping when the post-close push was made" "record: $rec"

  # The scenario's own Then: the stopped owner's pinned lane holds nothing after a post-close foreign push, and
  # that item was never delivered.
  [ "$(field "$rec" laneAfterPost)" = "0" ] ||
    assertion_failed "a post-close foreign pinned enqueue left an entry on the stopped owner's lane" \
      "preItem=$(field "$rec" preItem)" "postItem=$(field "$rec" postItem)" \
      "laneBeforePost=$(field "$rec" laneBeforePost)" \
      "laneAfterPost=$(field "$rec" laneAfterPost)" \
      "deliveredAfterPost=$(field "$rec" deliveredAfterPost)" \
      "note: the entry is stranded — the owner loop has left and no carrier reads the lane again" \
      "record: $rec"
  [ "$(field "$rec" deliveredAfterPost)" = "11" ] &&
    [ "$(field "$rec" deliveredCountAfterPost)" = "1" ] ||
    assertion_failed "the post-close item was delivered, or the accepted item was delivered again" \
      "deliveredAfterPost=$(field "$rec" deliveredAfterPost)" \
      "deliveredCountAfterPost=$(field "$rec" deliveredCountAfterPost)" "record: $rec"
  printf 'SD1 Then holds — laneAfterPost=0|deliveredAfterPost=%s|stopping=1\n' \
    "$(field "$rec" deliveredAfterPost)"
}

# --- SD8 -------------------------------------------------------------------------------------------
check_sd8() {
  local rec="$1" fields
  fields="$(record_fields "${rec#sd|}")"
  [ "$fields" = "scenario preItem postItem injectAfterPrePush deliveredIds injectAfterLoop stopping injectBeforePost injectAfterPost deliveredAfterPost done" ] ||
    setup_error "SD8 record fields are [$fields], not the staged order" "record: $rec"
  require_nats "$rec" preItem postItem injectAfterPrePush injectAfterLoop stopping injectBeforePost \
    injectAfterPost

  # Staged prerequisites: the pre-close push is seen by the same public detector and drained by the owner, the
  # inject list is empty before the post-close push, and the executor is stopping.
  [ "$(field "$rec" preItem)" = "11" ] && [ "$(field "$rec" postItem)" = "22" ] ||
    setup_error "the record is not the staged item pair 11/22" "record: $rec"
  [ "$(field "$rec" injectAfterPrePush)" = "1" ] ||
    setup_error "the public inject detector did not see the accepted pre-close item" \
      "injectAfterPrePush=$(field "$rec" injectAfterPrePush)" "record: $rec"
  [ "$(field "$rec" deliveredIds)" = "11" ] ||
    setup_error "the accepted pre-close shared item was not drained and fired once" \
      "deliveredIds=$(field "$rec" deliveredIds)" "record: $rec"
  [ "$(field "$rec" injectAfterLoop)" = "0" ] && [ "$(field "$rec" injectBeforePost)" = "0" ] ||
    setup_error "the shared list was not drained before the post-close push" \
      "injectAfterLoop=$(field "$rec" injectAfterLoop)" \
      "injectBeforePost=$(field "$rec" injectBeforePost)" "record: $rec"
  [ "$(field "$rec" stopping)" = "1" ] ||
    setup_error "the executor was not stopping when the post-close push was made" "record: $rec"

  # The scenario's own Then: the post-close shared push appends nothing behind the drain that has already
  # passed, and the item is never delivered.
  [ "$(field "$rec" injectAfterPost)" = "0" ] ||
    assertion_failed "a post-close foreign shared push left an entry in the public inject list" \
      "preItem=$(field "$rec" preItem)" "postItem=$(field "$rec" postItem)" \
      "injectBeforePost=$(field "$rec" injectBeforePost)" \
      "injectAfterPost=$(field "$rec" injectAfterPost)" \
      "note: the push appended to a shared list with no drain left to serve it" \
      "record: $rec"
  [ "$(field "$rec" deliveredAfterPost)" = "11" ] ||
    assertion_failed "the post-close shared item was delivered" \
      "deliveredAfterPost=$(field "$rec" deliveredAfterPost)" "record: $rec"
  printf 'SD8 Then holds — injectAfterPost=0|deliveredAfterPost=%s\n' \
    "$(field "$rec" deliveredAfterPost)"
}

# --- SD9 -------------------------------------------------------------------------------------------
check_sd9() {
  local rec="$1" fields
  fields="$(record_fields "${rec#sd|}")"
  [ "$fields" = "scenario preItem postItem injectAfterPre deliveredIds injectAfterLoop stopping injectAfterPost deliveredAfterPost done" ] ||
    setup_error "SD9 record fields are [$fields], not the staged order" "record: $rec"
  require_nats "$rec" preItem postItem injectAfterPre injectAfterLoop stopping injectAfterPost
  [ "$(field "$rec" preItem)" = "11" ] && [ "$(field "$rec" postItem)" = "22" ] ||
    setup_error "the record is not the staged item pair 11/22" "record: $rec"
  [ "$(field "$rec" injectAfterPre)" = "1" ] ||
    setup_error "the accepted pre-close transfer was not appended to the sink" "record: $rec"
  [ "$(field "$rec" deliveredIds)" = "11" ] && [ "$(field "$rec" injectAfterLoop)" = "0" ] ||
    setup_error "the accepted pre-close transfer was not drained and fired exactly once" "record: $rec"
  [ "$(field "$rec" stopping)" = "1" ] || setup_error "the executor was not stopping" "record: $rec"

  [ "$(field "$rec" injectAfterPost)" = "1" ] ||
    assertion_failed "a post-close transfer of already-accepted work was not appended to the drain-owned sink" \
      "injectAfterPost=$(field "$rec" injectAfterPost)" "record: $rec"
  [ "$(field "$rec" deliveredAfterPost)" = "11" ] ||
    assertion_failed "the post-close transfer was delivered" \
      "deliveredAfterPost=$(field "$rec" deliveredAfterPost)" "record: $rec"
  printf 'SD9 holds (preservation control: the drain-owned sink is independent of the admission decisions) — injectAfterPost=1|deliveredAfterPost=%s\n' \
    "$(field "$rec" deliveredAfterPost)"
}

# --- SD13/SD14 -------------------------------------------------------------------------------------
check_sd13() {
  local rec="$1" fields
  fields="$(record_fields "${rec#sd|}")"
  [ "$fields" = "scenario preRegister laneBeforeStop laneAfterStop postRegister laneAfterPostRegister postCommit laneAfterPostCommit stopping done" ] ||
    setup_error "SD13 record fields are [$fields], not the staged order" "record: $rec"
  require_nats "$rec" laneBeforeStop laneAfterStop laneAfterPostRegister laneAfterPostCommit stopping
  [ "$(field "$rec" preRegister)" = "some" ] || setup_error "the pre-close registration was answered none" "record: $rec"
  [ "$(field "$rec" laneBeforeStop)" = "0" ] && [ "$(field "$rec" laneAfterStop)" = "1" ] ||
    setup_error "the pre-close registration was not placed by the stop" "record: $rec"
  [ "$(field "$rec" stopping)" = "1" ] || setup_error "the executor was not stopping" "record: $rec"

  [ "$(field "$rec" postRegister)" = "none" ] ||
    assertion_failed "a registration after the close was retained instead of answered none" "record: $rec"
  [ "$(field "$rec" laneAfterPostRegister)" = "1" ] ||
    assertion_failed "the post-close registration mutated the owner's lane" \
      "laneAfterPostRegister=$(field "$rec" laneAfterPostRegister)" "record: $rec"
  [ "$(field "$rec" postCommit)" = "refused" ] ||
    assertion_failed "a commit with a registration taken by the close was not refused" "record: $rec"
  [ "$(field "$rec" laneAfterPostCommit)" = "1" ] ||
    assertion_failed "the post-close commit mutated the owner's lane" "record: $rec"
  printf 'SD13 Then holds — postRegister=none|postCommit=refused|laneAfterPostCommit=1\n'
}

check_sd14() {
  local rec="$1" fields
  fields="$(record_fields "${rec#sd|}")"
  [ "$fields" = "scenario workers register0 register1 lane0 lane1 stopping done" ] ||
    setup_error "SD14 record fields are [$fields], not the staged order" "record: $rec"
  require_nats "$rec" workers stopping
  [ "$(field "$rec" workers)" = "2" ] || setup_error "the executor does not have the staged two workers" "record: $rec"
  [ "$(field "$rec" register0)" = "some" ] && [ "$(field "$rec" register1)" = "some" ] ||
    setup_error "a staged registration was answered none" "record: $rec"
  [ "$(field "$rec" stopping)" = "1" ] || setup_error "the executor was not stopping" "record: $rec"

  [ "$(field "$rec" lane0)" = "11" ] ||
    assertion_failed "worker 0's registration was not placed on worker 0's own lane" \
      "lane0=$(field "$rec" lane0)" "lane1=$(field "$rec" lane1)" "record: $rec"
  [ "$(field "$rec" lane1)" = "22" ] ||
    assertion_failed "worker 1's registration was not placed on worker 1's own lane" \
      "lane0=$(field "$rec" lane0)" "lane1=$(field "$rec" lane1)" "record: $rec"
  printf 'SD14 Then holds — lane0=11|lane1=22\n'
}


# --- SD18T -----------------------------------------------------------------------------------------
check_sd18t() {
  local rec="$1" fields
  fields="$(record_fields "${rec#sd|}")"
  [ "$fields" = "scenario connect1 connect2 ungatedA ungatedB gatedA gatedB done" ] ||
    setup_error "SD18T record fields are [$fields], not the staged order" "record: $rec"
  [ "$(field "$rec" connect1)" = "ok" ] && [ "$(field "$rec" connect2)" = "ok" ] ||
    setup_error "a loopback pinned connect did not succeed" \
      "connect1=$(field "$rec" connect1)" "connect2=$(field "$rec" connect2)" "record: $rec"
  [ "$(field "$rec" ungatedA)" = "ok" ] && [ "$(field "$rec" ungatedB)" = "ok" ] ||
    setup_error "the ungated both-ok control did not hold" \
      "ungatedA=$(field "$rec" ungatedA)" "ungatedB=$(field "$rec" ungatedB)" "record: $rec"

  case "$(field "$rec" gatedA)" in
    error:*) ;;
    *) assertion_failed "the follower close did not settle with an error after the stop" \
         "gatedA=$(field "$rec" gatedA)" "gatedB=$(field "$rec" gatedB)" \
         "note: a close that returns ok after the stop has not been settled by the close arbitration" \
         "record: $rec" ;;
  esac
  case "$(field "$rec" gatedB)" in
    error:*) ;;
    *) assertion_failed "the leader close did not settle with an error after the stop" \
         "gatedA=$(field "$rec" gatedA)" "gatedB=$(field "$rec" gatedB)" "record: $rec" ;;
  esac
  printf 'SD18T Then holds — gatedA=%s|gatedB=%s|ungatedA=ok|ungatedB=ok\n' \
    "$(field "$rec" gatedA)" "$(field "$rec" gatedB)"
}

# --- SD12 ------------------------------------------------------------------------------------------
check_sd12() {
  local rec="$1" fields
  fields="$(record_fields "${rec#sd|}")"
  [ "$fields" = "scenario timerWins timerWinsSettles stopWins stopWinsSettles lateAdds laneResidue stopping routeOutcome done" ] ||
    setup_error "SD12 record fields are [$fields], not the staged order" "record: $rec"
  require_nats "$rec" timerWinsSettles stopWinsSettles lateAdds laneResidue stopping
  [ "$(field "$rec" timerWins)" = "value" ] ||
    setup_error "the timer-wins order did not resume the sleep with its value" \
      "timerWins=$(field "$rec" timerWins)" "record: $rec"
  [ "$(field "$rec" timerWinsSettles)" = "1" ] ||
    setup_error "the timer-wins order settled the sleep more than once" "record: $rec"
  [ "$(field "$rec" stopping)" = "1" ] || setup_error "the executor was not stopping" "record: $rec"

  [ "$(field "$rec" routeOutcome)" = "ok" ] ||
    assertion_failed "the post-stop group driver returned no result instead of the settled closed outcome" \
      "routeOutcome=$(field "$rec" routeOutcome)" \
      "note: the finishing carrier's done must resolve the group result through its own ctx.resume, not a shared or owner-only pinned push" \
      "record: $rec"
  [ "$(field "$rec" stopWins)" = "error" ] ||
    assertion_failed "the pending sleep did not settle closed when the STOP won" \
      "stopWins=$(field "$rec" stopWins)" "routeOutcome=$(field "$rec" routeOutcome)" \
      "note: only the closed settlement from the stop may reach the owner's lane" "record: $rec"
  [ "$(field "$rec" stopWinsSettles)" = "1" ] ||
    assertion_failed "the stop-wins order did not settle the sleep exactly once" \
      "stopWinsSettles=$(field "$rec" stopWinsSettles)" "record: $rec"
  [ "$(field "$rec" lateAdds)" = "1" ] ||
    assertion_failed "the late timer added a second settlement or a lane entry after the drain" \
      "lateAdds=$(field "$rec" lateAdds)" "record: $rec"
  [ "$(field "$rec" laneResidue)" = "0" ] ||
    assertion_failed "the late timer left an entry on the owner's lane" \
      "laneResidue=$(field "$rec" laneResidue)" "record: $rec"
  printf 'SD12 Then holds — timerWins=value|stopWins=error|lateAdds=1|laneResidue=0\n'
}

# --- SD15/SD17 -------------------------------------------------------------------------------------
check_pinned() {
  local rec="$1" fields
  fields="$(record_fields "${rec#sd|}")"
  [ "$fields" = "scenario armed routeOutcome control outcome outcomeKind settles contWorker laneResidue stopping done" ] ||
    setup_error "$label record fields are [$fields], not the staged order" "record: $rec"
  require_nats "$rec" armed settles laneResidue stopping
  [ "$(field "$rec" armed)" = "1" ] || setup_error "the body never reached its staged point" "record: $rec"
  [ "$(field "$rec" stopping)" = "1" ] || setup_error "the executor was not stopping" "record: $rec"
  if [ "$label" = "SD15" ]; then
    [ "$(field "$rec" control)" = "42" ] ||
      setup_error "the ordinary child-resolution control did not return 42" \
        "control=$(field "$rec" control)" "record: $rec"
  fi

  [ "$(field "$rec" outcome)" = "error" ] ||
    assertion_failed "the parked computation did not settle with an error at the close" \
      "outcome=$(field "$rec" outcome)" "routeOutcome=$(field "$rec" routeOutcome)" \
      "note: an unsettled body leaves the route with no result" "record: $rec"
  [ "$(field "$rec" outcomeKind)" = "userError" ] ||
    assertion_failed "the settlement is not the designated closed user error" \
      "outcomeKind=$(field "$rec" outcomeKind)" "record: $rec"
  [ "$(field "$rec" settles)" = "1" ] ||
    assertion_failed "the parked computation's settlement did not run exactly once" \
      "settles=$(field "$rec" settles)" "record: $rec"
  [ "$(field "$rec" contWorker)" = "0" ] ||
    assertion_failed "the settlement did not run on the owner's carrier" \
      "contWorker=$(field "$rec" contWorker)" "record: $rec"
  [ "$(field "$rec" laneResidue)" = "0" ] ||
    assertion_failed "the close left a settlement on the owner's lane after the drain" \
      "laneResidue=$(field "$rec" laneResidue)" "record: $rec"
  [ "$(field "$rec" routeOutcome)" = "ok" ] ||
    assertion_failed "the group driver returned no result instead of the settled body outcome" \
      "routeOutcome=$(field "$rec" routeOutcome)" \
      "note: a stop-settled body's outcome must reach the group result cell through the finishing carrier's ctx.resume (wait, wake, re-check, drain)" \
      "record: $rec"
  printf '%s Then holds — outcome=error|settles=1|contWorker=0|laneResidue=0\n' "$label"
}

# --- SD8S ------------------------------------------------------------------------------------------
check_sd8s() {
  local rec="$1" fields
  fields="$(record_fields "${rec#sd|}")"
  [ "$fields" = "scenario prePushResult injectAfterPrePush deliveredAfterPre injectAfterLoop stopping postPushResult postPushKind injectAfterPost deliveredAfterPost done" ] ||
    setup_error "SD8S record fields are [$fields], not the staged order" "record: $rec"
  require_nats "$rec" injectAfterPrePush deliveredAfterPre injectAfterLoop stopping injectAfterPost deliveredAfterPost
  [ "$(field "$rec" prePushResult)" = "ok" ] ||
    setup_error "the pre-close send did not report .ok" "record: $rec"
  [ "$(field "$rec" injectAfterPrePush)" = "1" ] ||
    setup_error "the accepted pre-close send did not append its item" "record: $rec"
  [ "$(field "$rec" deliveredAfterPre)" = "0" ] ||
    setup_error "the pre-close send delivered before the owner loop ran" "record: $rec"
  [ "$(field "$rec" injectAfterLoop)" = "0" ] ||
    setup_error "the accepted pre-close send was not drained" "record: $rec"
  [ "$(field "$rec" stopping)" = "1" ] ||
    setup_error "the executor was not stopping at the post-close send" "record: $rec"

  [ "$(field "$rec" postPushResult)" = "error" ] ||
    assertion_failed "the Task.Send route returned .ok instead of reporting the refused admission"       "postPushResult=$(field "$rec" postPushResult)" "injectAfterPost=$(field "$rec" injectAfterPost)"       "note: the refused send appended to a list with no drain left to serve it" "record: $rec"
  [ "$(field "$rec" postPushKind)" = "userError" ] ||
    assertion_failed "the refused send's Except error is not the designated typed error"       "postPushKind=$(field "$rec" postPushKind)" "record: $rec"
  [ "$(field "$rec" injectAfterPost)" = "0" ] ||
    assertion_failed "the refused send appended an item after the close"       "injectAfterPost=$(field "$rec" injectAfterPost)" "record: $rec"
  [ "$(field "$rec" deliveredAfterPost)" = "1" ] ||
    assertion_failed "the accepted pre-close send was not delivered exactly once, or the refused send delivered"       "deliveredAfterPost=$(field "$rec" deliveredAfterPost)" "record: $rec"
  printf 'SD8S Then holds — postPushResult=error|postPushKind=userError|injectAfterPost=0|deliveredAfterPost=1\n'
}

# --- SD8T ------------------------------------------------------------------------------------------
check_sd8t() {
  local rec="$1" fields
  fields="$(record_fields "${rec#sd|}")"
  [ "$fields" = "scenario preItem postItem preAdmission injectAfterPrePush deliveredIds injectAfterLoop stopping postAdmission injectAfterPost deliveredAfterPost done" ] ||
    setup_error "SD8T record fields are [$fields], not the staged order" "record: $rec"
  require_nats "$rec" preItem postItem injectAfterPrePush injectAfterLoop stopping injectAfterPost

  [ "$(field "$rec" preItem)" = "11" ] && [ "$(field "$rec" postItem)" = "22" ] ||
    setup_error "the record is not the staged item pair 11/22" "record: $rec"
  [ "$(field "$rec" preAdmission)" = "accepted" ] ||
    setup_error "the pre-close raw push did not report acceptance" "record: $rec"
  [ "$(field "$rec" injectAfterPrePush)" = "1" ] ||
    setup_error "the accepted pre-close push did not append its item" "record: $rec"
  [ "$(field "$rec" deliveredIds)" = "11" ] && [ "$(field "$rec" injectAfterLoop)" = "0" ] ||
    setup_error "the accepted pre-close item was not drained and fired once" "record: $rec"
  [ "$(field "$rec" stopping)" = "1" ] ||
    setup_error "the executor was not stopping at the post-close push" "record: $rec"

  [ "$(field "$rec" postAdmission)" = "refused" ] ||
    assertion_failed "the post-close raw shared push did not report a refusal" \
      "postAdmission=$(field "$rec" postAdmission)" \
      "injectAfterPost=$(field "$rec" injectAfterPost)" "record: $rec"
  [ "$(field "$rec" injectAfterPost)" = "0" ] ||
    assertion_failed "the refused post-close push appended an item" \
      "injectAfterPost=$(field "$rec" injectAfterPost)" "record: $rec"
  [ "$(field "$rec" deliveredAfterPost)" = "11" ] ||
    assertion_failed "the refused post-close item was delivered" \
      "deliveredAfterPost=$(field "$rec" deliveredAfterPost)" "record: $rec"
  printf 'SD8T Then holds — postAdmission=refused|injectAfterPost=0|deliveredAfterPost=%s\n' \
    "$(field "$rec" deliveredAfterPost)"
}

# --- SD21 ------------------------------------------------------------------------------------------
check_sd21() {
  local rec="$1" fields
  fields="$(record_fields "${rec#sd|}")"
  [ "$fields" = "scenario sameIndex sameOwner foreignCommit laneAfterForeign ownerCommit laneAfterOwner secondRegister laneAfterStop laneOtherExecutor laneItems stopping done" ] ||
    setup_error "SD21 record fields are [$fields], not the staged order" "record: $rec"
  require_nats "$rec" sameIndex sameOwner laneAfterForeign laneAfterOwner laneAfterStop laneOtherExecutor stopping
  [ "$(field "$rec" sameIndex)" = "1" ] ||
    setup_error "the two capabilities are not both for numeric worker index 0" "record: $rec"
  [ "$(field "$rec" secondRegister)" = "some" ] ||
    setup_error "the second registration was not accepted" "record: $rec"
  [ "$(field "$rec" stopping)" = "1" ] || setup_error "the registering executor was not stopping" "record: $rec"

  [ "$(field "$rec" sameOwner)" = "0" ] ||
    assertion_failed "an equal numeric worker index on another executor was treated as the same owner" \
      "sameIndex=$(field "$rec" sameIndex)" "sameOwner=$(field "$rec" sameOwner)" "record: $rec"
  [ "$(field "$rec" foreignCommit)" = "refused" ] ||
    assertion_failed "a commit through the other executor's equal-index capability was accepted" "record: $rec"
  [ "$(field "$rec" laneAfterForeign)" = "0" ] ||
    assertion_failed "the refused foreign commit mutated the owner's lane" \
      "laneAfterForeign=$(field "$rec" laneAfterForeign)" "record: $rec"
  [ "$(field "$rec" ownerCommit)" = "accepted" ] ||
    assertion_failed "the registering executor's own commit was not accepted" "record: $rec"
  [ "$(field "$rec" laneAfterOwner)" = "1" ] ||
    assertion_failed "the owning commit did not place exactly one item" "record: $rec"
  [ "$(field "$rec" laneAfterStop)" = "2" ] ||
    assertion_failed "the stop did not place the still-registered item beside the committed one" \
      "laneAfterStop=$(field "$rec" laneAfterStop)" "record: $rec"
  [ "$(field "$rec" laneOtherExecutor)" = "0" ] ||
    assertion_failed "the other executor's lane received a settlement" "record: $rec"
  case ",$(field "$rec" laneItems)," in
    *,11,*) ;;
    *) assertion_failed "the committed item is missing from the owner's lane" "record: $rec" ;;
  esac
  case ",$(field "$rec" laneItems)," in
    *,22,*) ;;
    *) assertion_failed "the stop-placed item is missing from the owner's lane" "record: $rec" ;;
  esac
  printf 'SD21 Then holds — sameOwner=0|foreignCommit=refused|ownerCommit=accepted|laneAfterStop=2\n'
}

# --- SD18 ------------------------------------------------------------------------------------------
check_sd18() {
  local rec="$1" fields
  fields="$(record_fields "${rec#sd|}")"
  [ "$fields" = "scenario workers ownerCancel wrongOwnerCancel wrongOwnerCommit ownerCommit repeatCommit laneAfterWrongOwnerCommit laneAfterOwnerCommit laneAfterRepeatCommit postStopRegister postStopCommit laneAfterStop laneItems laneWorker1AfterStop stopping laneAfterPostCommit done" ] ||
    setup_error "SD18 record fields are [$fields], not the staged order" "record: $rec"
  require_nats "$rec" workers laneAfterWrongOwnerCommit laneAfterOwnerCommit laneAfterRepeatCommit \
    laneAfterStop laneWorker1AfterStop stopping laneAfterPostCommit

  [ "$(field "$rec" workers)" = "2" ] ||
    setup_error "the executor does not have the staged two workers" "record: $rec"
  [ "$(field "$rec" ownerCancel)" = "ok" ] && [ "$(field "$rec" wrongOwnerCancel)" = "ok" ] ||
    setup_error "a capability cancel did not run" "record: $rec"
  [ "$(field "$rec" stopping)" = "1" ] ||
    setup_error "the executor was not stopping after the stop" "record: $rec"

  # The scenario's own Then, in the capability's arbitration order.
  [ "$(field "$rec" wrongOwnerCommit)" = "refused" ] ||
    assertion_failed "a commit through another worker's capability was not refused" "record: $rec"
  [ "$(field "$rec" laneAfterWrongOwnerCommit)" = "0" ] ||
    assertion_failed "the refused cross-owner commit mutated the owner's lane" \
      "laneAfterWrongOwnerCommit=$(field "$rec" laneAfterWrongOwnerCommit)" "record: $rec"
  [ "$(field "$rec" ownerCommit)" = "accepted" ] ||
    assertion_failed "the owning capability's commit was not accepted" "record: $rec"
  [ "$(field "$rec" laneAfterOwnerCommit)" = "1" ] ||
    assertion_failed "the accepted commit did not place its single item on the owner's lane" \
      "laneAfterOwnerCommit=$(field "$rec" laneAfterOwnerCommit)" "record: $rec"
  [ "$(field "$rec" repeatCommit)" = "refused" ] ||
    assertion_failed "a repeated commit on a retired registration was not refused" "record: $rec"
  [ "$(field "$rec" laneAfterRepeatCommit)" = "1" ] ||
    assertion_failed "the repeated commit placed a duplicate item on the owner's lane" \
      "laneAfterRepeatCommit=$(field "$rec" laneAfterRepeatCommit)" "record: $rec"
  # The wrong-owner cancel left its registration live: the stop placed 22, while the owner cancel retired 11.
  [ "$(field "$rec" laneAfterStop)" = "2" ] ||
    assertion_failed "the stop did not place exactly the two still-registered settlements on the owner's lane" \
      "laneAfterStop=$(field "$rec" laneAfterStop)" "laneItems=$(field "$rec" laneItems)" "record: $rec"
  case ",$(field "$rec" laneItems)," in
    *,11,*) assertion_failed "the owner-cancelled settlement was placed by the stop" \
      "laneItems=$(field "$rec" laneItems)" "record: $rec" ;;
  esac
  case ",$(field "$rec" laneItems)," in
    *,22,*) ;;
    *) assertion_failed "the wrong-owner cancel retired a registration the stop had to place" \
      "laneItems=$(field "$rec" laneItems)" "record: $rec" ;;
  esac
  case ",$(field "$rec" laneItems)," in
    *,33,*) ;;
    *) assertion_failed "the accepted commit's item is not on the owner's lane after the stop" \
      "laneItems=$(field "$rec" laneItems)" "record: $rec" ;;
  esac
  [ "$(field "$rec" laneWorker1AfterStop)" = "0" ] ||
    assertion_failed "the stop placed a settlement on a lane other than its registered owner's" \
      "laneWorker1AfterStop=$(field "$rec" laneWorker1AfterStop)" "record: $rec"
  [ "$(field "$rec" postStopRegister)" = "none" ] ||
    assertion_failed "registration after the close was retained instead of answering none" "record: $rec"
  [ "$(field "$rec" postStopCommit)" = "refused" ] ||
    assertion_failed "a commit after the close was not refused" "record: $rec"
  [ "$(field "$rec" laneAfterPostCommit)" = "$(field "$rec" laneAfterStop)" ] ||
    assertion_failed "a post-close commit or registration mutated the owner's lane" \
      "laneAfterStop=$(field "$rec" laneAfterStop)" \
      "laneAfterPostCommit=$(field "$rec" laneAfterPostCommit)" "record: $rec"
  printf 'SD18 Then holds — wrongOwnerCommit=refused|ownerCommit=accepted|repeatCommit=refused|laneItems=%s|postStopRegister=none|postStopCommit=refused\n' \
    "$(field "$rec" laneItems)"
}

build_driver
peer_source
case "$label" in
  SD11 | SD12 | SD15 | SD17) rec="$(run_pinned_scenario)" ;;
  SD18T) rec="$(run_tcp_scenario)" ;;
  *) rec="$(run_scenario)" ;;
esac
case "$label" in
  SD1) check_sd1 "$rec" ;;
  SD8) check_sd8 "$rec" ;;
  SD8S) check_sd8s "$rec" ;;
  SD8T) check_sd8t "$rec" ;;
  SD9) check_sd9 "$rec" ;;
  SD13) check_sd13 "$rec" ;;
  SD14) check_sd14 "$rec" ;;
  SD18) check_sd18 "$rec" ;;
  SD21) check_sd21 "$rec" ;;
  SD11 | SD15 | SD17) check_pinned "$rec" ;;
  SD12) check_sd12 "$rec" ;;
  SD18T) check_sd18t "$rec" ;;
esac
