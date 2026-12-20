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
#   nix develop -c bash tests/stop-drain-contract.sh SD18T
#   nix develop -c bash tests/stop-drain-contract.sh SD18TN
#   nix develop -c bash tests/stop-drain-contract.sh SD18TO
#   nix develop -c bash tests/stop-drain-contract.sh SD43   (carrier-driven pinned close settlement)
#   nix develop -c bash tests/stop-drain-contract.sh SD4N
#   nix develop -c bash tests/stop-drain-contract.sh SD23
#   nix develop -c bash tests/stop-drain-contract.sh SD24|SD26|SD44   (local loopback client peer)
#   nix develop -c bash tests/stop-drain-contract.sh SD46|SD47   (foreign Runtime.Io.stop raw/direct drain)
#   nix develop -c bash tests/stop-drain-contract.sh SD11|SD12|SD15|SD17|SD45   (local loopback peer)
#   nix develop -c bash tests/stop-drain-contract.sh SD41   (public API boundary; compiles probe modules)
#   nix develop -c bash tests/stop-drain-contract.sh SD42   (public owner-stop provenance; runs the worker-1 carrier)
#
# The shell compiles a temporary public Lean caller from the heredoc below and links it against this checkout's
# objects. The caller drives only public surfaces — `Sched.Executor.newMetered`, `pushPinnedRaw`,
# `pushInjectRaw`, `stop`, `Runtime.startCarriers`/`Carriers.join`, `snapshot`, and for the TCP selectors
# `Runtime.withCarrierLoop`/`runOn`, `PinnedClient.connect`/`close`, `Task.Ctx.at` and the executor's spawn —
# and prints one `sd|scenario=...` record. Nothing edits a source file, adds a `LeanIn/Test/Control.lean` mode,
# or installs a test-only route.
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
# SD18TN: the same loopback `PinnedClient` fixture runs the leader close under a public `Task.Ctx.at` context
# that carries the executor's live token, route table, typed shared admission, owner-wake table and local
# context but no owner-stop capability. A capability-bearing follower close parks on its own registration and
# must receive that leader's exact result exactly once. A second owner-bearing context with neither the
# capability nor the typed admission must return the local `.io` refusal at its call instant, before the leader
# result; that synchronous refusal is the public distinction from a parked follower later receiving the leader
# result. Compiled only when selected, like SD18.
#
# SD43: a real worker-0 carrier runs a loopback PinnedClient connect and queues closeB (slot), closeA and a
# stop-gate (ring) before any is taken, so the gate stops the executor after both closes park. The completion
# cells and the shared settle counter are read after Carriers.join; the program does not await a close barrier.
# The ungated pair is the same-run both-ok control, and a third connection stages a capability-less leader close
# (Task.Ctx.at) beside a capability-bearing follower.
#
# SD44: a serveShared accepted body's awaited Conn.recv stays live through a stop issued from a steward thread;
# the loopback client sends one byte after the stop flag, and the body's own recv outcome, stopping-at-return,
# and the serving call's result are the observables.
#
# SD46: a foreign steward's public Runtime.Io.stop drains a pending direct Io.recvRaw on a serveSingleOwner direct
# view and a pending general ticketed Io.recvRaw submitted from a non-owner thread, settles both callbacks with the
# exact stopped error, closes admission so post-stop reads on both connections are refused with no live
# registration, and leaves a public cleanup close usable. The pre-stop live detectors read 1 on the same
# detectors that read 0 afterwards.
#
# SD47: the same actor and loop shape with two pending general ticketed raw reads whose callbacks throw distinct
# sentinels and one pending direct read whose callback records its stopped error. Foreign stop must attempt both
# raw settlements (despite the first throw) and the direct drain phase, raising the aggregate teardown error with
# the first-thrown sentinel named by rawOrder first; post-stop live readings are 0.
#
# SD45: a served pinned body stops its own executor and then enters a public Pinned.sleep on a never-firing
# clock; under Pinned.handle the computation must settle with the designated closed error exactly once on the
# owner lane and the route must return cleanly.
#
# SD18TO: a client connected on worker 0's lane, then a close step built for worker 1 with only the writable
# `worker` field forged to 0. Where the owner check reads only that writable pair the close is accepted; where
# ownership is the current firing lane it is refused and the same client still closes
# for its owner. Its identity path passes the runtime's identity-only `Runtime.ownerIdentities` helper; no
# settlement capability or public Ctx factory is used for identity. Without that identity the checker answers a
# setup error rather than treating the missing identity as a result.
#
# SD42: the public `OwnerStop.commitOwner` operation decides its own origin from the calling thread's live
# runtime registration. A same-owner control runs from a real worker-`1` `Task.Item` on the sole started carrier:
# it must read `some true`, commit its own registration as `accepted`, and leave the public broadcast counter
# unchanged. From the unregistered caller thread, the ordinary `commit` is the affirmative control for that
# counter (accepted, one broadcast, action consumed, carrier parks again), and a direct `commitOwner` must read
# `none`, return `accepted`, and raise the same public counter exactly once. No context is built and no identity
# is forged; the carrier is started through `Runtime.startCarriersFrom` and the capability through
# `Executor.ownerStop`. Both measured calls are staged only after finite no-sleep public `snapshot.parked` reads
# show the sole carrier parked; an exhausted read bound is setup error `2`, never the scenario's own Then.
#
# SD41: the boundary is a downstream library consumer compiling its own module against the supported public
# imports — `LeanIn`, `LeanIn.Sched.Executor` and `LeanIn.Runtime.Basic` — and never the internal
# `LeanIn.Runtime.Driver`. The three caller-controlled lane/TID helper names are not part of that surface: a
# consumer compiling `withFiringLane`, `workerLoop` or `noteTid` against any of the three must be refused as an
# unknown identifier. The two lane-entry helpers claim a worker's lane on the calling thread; `noteTid` records a
# caller-chosen metric TID/index and does not itself register owner provenance. The runtime still populates its
# own TID metrics (`Carriers.tids` and the per-carrier counter entries). A public no-arg carrier-TID recorder,
# `Executor.recordCarrierTid`, is an authorized exception outside this exact-name probe set. The safe
# `OwnerStop.firesOnRegisteredLane?` is the same-run control: it must resolve, and the signature the compiled
# module reports for it must be exactly `BaseIO (Option Bool)`. Each name is probed in its own module so an
# absence cannot mask a second failure; a probe that fails for a reason other than the named unknown identifier
# is a setup error, never the scenario's own Then.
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
    SD4) printf '%s' "staging a channel waiter already parked before the wake is not observable through this public boundary, so the stop-versus-operation ordering cannot be staged deterministically; no assertion result or timeout is claimed" ;;
    SD4M) printf '%s' "both the mixed send and the mixed receive need the relevant waiters parked before the operation, but their public registration instant is unobservable, so the operation can race the registration and the mixed result is not deterministically schedulable; the no-capability subcase is setup-blocked too, because its fixed outcome is the closed continuation at the operation's step while the contrasted behavior is a parked waiter, and a park is only a missing result here, so the witness would be the watchdog rather than an assertion; a bounded wait would not be an assertion result; and the same-executor cross-worker served-waiter order needs the owner carrier observably parked before the delivering step so that an owner-only commit is distinguished from the foreign wake it must take, which no public gate exposes: a busy carrier serves either commit, and a parked one turns the wrong commit into a watchdog" ;;
    SD4C) printf '%s' "a Channel waiter's stored owner-stop registration and its prune/cancel instant relative to the stop are internal, so cancel-before-stop retirement and its same-run live-hook control cannot be placed deterministically from the public boundary" ;;
    SD18TC) printf '%s' "the leader's token and the firing instant of the committed result item are internal; no public gate sits between the leader's commit and the item firing, so cancelling the leader token before the item fires while the follower token stays live cannot be staged deterministically" ;;
    SD6) printf '%s' "a TCP follower's committed close result needs two racing closes on one pinned client, with a leader/follower role this fixture cannot separate publicly" ;;
    SD7) printf '%s' "a native connect completion arriving after the owner's admission closes cannot be scheduled from a public fixture (a loopback connect completes or refuses immediately); the captured k settles once on the owner's lane through its one-shot registration, distinct from the connection's delivery route" ;;
    SD10) printf '%s' "a committed-but-unresumed connection await needs a live native completion" ;;
    SD16) printf '%s' "a refused connect close with a never-polled owner result needs a live refused connect completion" ;;
    SD12N) printf '%s' "no public operation pre-sets a pinned child's cancel token before its first step (Pinned.cancel enqueues after the child's own first item, and the handle exposes no token)" ;;
    SD25) printf '%s' "the lost-claim order the grace-drain decision names cannot be observed at this public boundary: the deadline's losing Task.cancel runs its after before the child's cell settles, but the public Registry.drain discards the awaited child's outcome and the private drain-owned waiter is not public, so no public gate sits between the losing claim and the child's terminal publication; a run that stays pending is only the watchdog, which is never the scenario's own Then" ;;
    SD19) printf '%s' "a resolve issued after the owner's admission closes races the carrier's exit drain, and no public gate sits between admission closure and that drain; an unsettled waiter is only a bounded observation" ;;
    *) printf '%s' "not staged" ;;
  esac
}
case "$scenario" in
  SD1 | SD8 | SD8S | SD9 | SD8T | SD11 | SD12 | SD13 | SD14 | SD15 | SD17 | SD18 | SD18T | SD18TO | SD21 | SD25E | SD27 | SD28 | SD29 | SD30 | SD31 | SD32 | SD35 | SD36 | SD37 | SD39 | SD40 | SD45) ;;
  SD41) ;;
  SD42) ;;
  SD4N | SD23 | SD24 | SD26 | SD44 | SD46 | SD47)
    # The public channel, stopped-`Handle.spawn` and stopped-`serveShared`/foreign-stop cases run on the base
    # fixture machinery; SD46/SD47 compile their own public caller.
    label="$scenario" ;;
  SD18TN | SD43)
    # The capability-less leader context and carrier-driven close settlement cases run on the TCP fixture.
    label="$scenario" ;;
  SD20)
    # The focused selector for this case lives in the service-affinity contract; this runner cites and runs it.
    exec bash tests/service-affinity-contract.sh SA1
    ;;
  SD2 | SD3 | SD4 | SD4C | SD4M | SD6 | SD7 | SD10 | SD12N | SD16 | SD18TC | SD19 | SD25)
    printf 'stop-drain-contract: SETUP ERROR: %s is not schedulable from this fixture'"'"'s public boundary: %s\n' \
      "$scenario" "$(undemonstrable_reason "$scenario")" >&2
    exit 2
    ;;
  *)
    printf 'setup error: usage: %s SD1|SD8|SD8S|SD9|SD8T|SD11|SD12|SD13|SD14|SD15|SD17|SD18|SD18T|SD18TN|SD18TO|SD20|SD21|SD23|SD24|SD25E|SD26|SD27|SD4N|SD2|SD3|SD4|SD4C|SD4M|SD6|SD7|SD10|SD12N|SD16|SD18TC|SD19|SD25|SD28|SD29|SD30|SD31|SD32|SD35|SD36|SD37|SD39|SD40|SD41|SD42|SD43|SD44|SD45|SD46|SD47\n' "$0" >&2
    exit 2
    ;;
esac
label="$scenario"

out=""
client_record=""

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
    "LeanIn/Runtime/Driver.c.o.export",
    "LeanIn/Runtime/Io.c.o.export",
    "LeanIn/Runtime/Leaf.c.o.export",
    "LeanIn/Runtime/Clock.c.o.export",
    "LeanIn/Runtime/Time.c.o.export",
    "LeanIn/Runtime/Net.c.o.export",
    "LeanIn/Runtime/Multi.c.o.export",
    "LeanIn/Runtime/VM.c.o.export",
    "LeanIn/Runtime/Scope.c.o.export",
    "LeanIn/Runtime/AtomicUInt64.c.o.export",
    "LeanIn/Runtime/LaneHandoff/Core.c.o.export",
    "LeanIn/Runtime/LaneHandoff/Spsc.c.o.export",
    "LeanIn/Runtime/LaneHandoff/Mpsc.c.o.export",
    "LeanIn/Runtime/LaneHandoff/MpscControl.c.o.export",
    "LeanIn/Task/Basic.c.o.export",
    "LeanIn/Task/Send.c.o.export",
    "LeanIn/Task/Error.c.o.export",
    "LeanIn/Task/Registry.c.o.export",
    "LeanIn/Task/Sync.c.o.export",
    "LeanIn/Sched/Basic.c.o.export",
    "LeanIn/Sched/LaneProvenance.c.o.export",
    "LeanIn/Sched/Executor.c.o.export",
    "LeanIn/Sched/OwnerCell.c.o.export",
    "LeanIn/Runtime/PinnedCell.c.o.export",
    "LeanIn/Sched/Pool.c.o.export",
    "LeanIn/Sched/Scheduler.c.o.export",
    "LeanIn/Data/Deque.c.o.export",
    "LeanIn/Data/Ring.c.o.export",
    "LeanIn/Data/Slots.c.o.export",
    "LeanIn/Model/Pool.c.o.export",
    "LeanIn/Model/Scheduler.c.o.export",
    "LeanIn/Model/Inject.c.o.export",
    "LeanIn/Model/Multi.c.o.export",
    "LeanIn/Net/Capability.c.o.export",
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
import LeanIn.Runtime.Basic

open LeanIn

/-! The temporary public caller for tests/stop-drain-contract.sh. It creates one metered executor with a single
carrier numbered 0, drives the public foreign admission verbs and `stop`, starts the worker-`0` carrier with
`Runtime.startCarriers` and joins it with `Carriers.join`, and prints one record per scenario. Its observations
are the public `Snapshot` lanes and
inject list, the fire callback's own list, and `Snapshot.stopping`; no private route, readiness word or queue
internal is read. -/

private def errorKind : IO.Error → String
  | .userError _ => "userError"
  | _            => "other"

private def idsText (ids : List Nat) : String :=
  String.intercalate "," (ids.map toString)

/-- Worker `i`'s public pinned-lane depth: the snapshot carries one scalar depth per worker and no payloads. -/
private def laneLen (s : Sched.Snapshot LeanIn.Task.Item 256) (i : Nat) : Nat :=
  (s.pinned[i]?).getD 0

private def stopText (b : Bool) : String := if b then "1" else "0"

private def mark (cell : Std.Mutex (List Nat)) (x : Nat) : IO Unit :=
  cell.atomically do modify (fun ids => ids ++ [x])

private def awaitCarriers (c : Runtime.Carriers cap) : IO Bool := do
  try
    c.join
    return true
  catch err =>
    IO.println s!"sd|error|{errorKind err}"
    return false

/-- SD1 — a post-close foreign pinned enqueue leaves no owner-lane entry and is never delivered. -/
private def runSD1 : IO UInt32 := do
  let e ← Sched.Executor.newMetered LeanIn.Task.Item 256 1
  let fired ← Std.Mutex.new ([] : List Nat)
  let fire : Nat → Nat → IO Unit := fun _ x => mark fired x
  -- The affirmative control: the same public lane detector is read with an accepted pre-close push queued, and
  -- that item is delivered exactly once before the post-close push is made.
  e.pushPinnedRaw 0 (LeanIn.Task.Item.ofIndexed none (fun i => fire i 11))
  let laneAfterPrePush := laneLen (← e.snapshot) 0
  let carriers ← Runtime.startCarriers e 1
  e.stop
  unless ← awaitCarriers carriers do return 2
  let s1 ← e.snapshot
  let idsAfterLoop ← fired.atomically do pure (← get)
  let laneAfterLoop := laneLen s1 0
  -- The measured boundary: the executor has stopped and its owner loop has left. A foreign pinned enqueue here
  -- is a post-close admission; nothing is left to take it, so an accepted entry would be stranded.
  e.pushPinnedRaw 0 (LeanIn.Task.Item.ofIndexed none (fun i => fire i 22))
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
  let e ← Sched.Executor.newMetered LeanIn.Task.Item 256 1
  let fired ← Std.Mutex.new ([] : List Nat)
  let fire : Nat → Nat → IO Unit := fun _ x => mark fired x
  -- The affirmative control: a pre-close push is seen by the same public `Snapshot.inject` detector, and the
  -- owner loop takes and fires it. The push is issued as a statement, which is the best-effort caller's allowed
  -- discard: the contract's own assertion is the public effect, and the typed admission is pinned by a caller
  -- that observes it.
  let _ ← e.pushInjectRaw (LeanIn.Task.Item.ofIndexed none (fun i => fire i 11))
  let injectAfterPrePush := (← e.snapshot).inject.length
  let carriers ← Runtime.startCarriers e 1
  e.stop
  unless ← awaitCarriers carriers do return 2
  let s1 ← e.snapshot
  let idsAfterLoop ← fired.atomically do pure (← get)
  let injectAfterLoop := s1.inject.length
  -- The measured boundary: a foreign shared push after the close leaves nothing for a drain that has already
  -- passed. Issued as a statement, which is the best-effort caller's discard of the admission value.
  let _ ← e.pushInjectRaw (LeanIn.Task.Item.ofIndexed none (fun i => fire i 22))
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
  let e ← Sched.Executor.newMetered LeanIn.Task.Item 256 1
  let fired ← Std.Mutex.new ([] : List Nat)
  let fire : Nat → Nat → IO Unit := fun _ x => mark fired x
  e.pushItems [LeanIn.Task.Item.ofIndexed none (fun i => fire i 11)]
  let injectAfterPre := (← e.snapshot).inject.length
  let carriers ← Runtime.startCarriers e 1
  e.stop
  unless ← awaitCarriers carriers do return 2
  let s1 ← e.snapshot
  let idsAfterLoop ← fired.atomically do pure (← get)
  -- The sink is open after the close: a transfer of work already accepted in a local queue appends.
  e.pushItems [LeanIn.Task.Item.ofIndexed none (fun i => fire i 22)]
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

# The no-capability stopping distinction is a `Channel`-boundary case with no executor in it: the caller steps one
# public `Channel` operation under a context it built itself, and the observable is the result that operation's own
# continuation receives at that step (or does not), plus the state the next public channel operation reads. A
# `Ctx.unbound` context — no executor token, no owner-stop registration — is the live control: it may still park
# and is woken on the route the caller supplied. `Ctx.at` and the `Channel` operations exist on both revisions, so
# this caller is kept free of the typed admission and the owner-stop capability.
channel_source() {
  cat >"$tmp/StopDrainChannel.lean" <<'LEAN'
module

import LeanIn.Task.Sync

open LeanIn

/-! The temporary public caller for the no-capability channel case. It builds two contexts with the public
`Ctx.unbound` constructor: one is a genuinely synthetic context (no executor token, no registration), and the other
is the same context with only the executor's minted token filled in, which is the stoppable shape a `Task.Ctx.at`
context can have. Each channel operation is stepped directly with that context, so the result the operation's own
continuation receives — or the fact that it has not run at the step's return — is a synchronous observation. A
parked synthetic waiter is woken by the next public channel operation through the caller's own push, and the
queued retry is fired by the caller. -/

private def sendText : Task.Sync.SendResult → String
  | .sent   => "sent"
  | .full   => "full"
  | .closed => "closed"

private def recvText : Task.Sync.RecvResult Nat → String
  | .value v => s!"value:{v}"
  | .empty   => "empty"
  | .closed  => "closed"

private def sendOpt : Option Task.Sync.SendResult → String
  | some r => sendText r
  | none   => "none"

private def recvOpt : Option (Task.Sync.RecvResult Nat) → String
  | some r => recvText r
  | none   => "none"

private def tokenText (ctx : Task.Ctx) : String :=
  match ctx.executorToken with
  | some _ => "some"
  | none   => "none"

private def readCell {α : Type} (cell : Std.Mutex (Option α)) : IO (Option α) :=
  cell.atomically do pure (← get)

private def runSendStep (ch : Task.Sync.Channel Nat) (v : Nat) (ctx : Task.Ctx)
    (cell : Std.Mutex (Option Task.Sync.SendResult)) : IO Unit :=
  (Task.Sync.Channel.send ch v).step (fun r _ => cell.atomically do set (some r)) ctx

private def runRecvStep (ch : Task.Sync.Channel Nat) (ctx : Task.Ctx)
    (cell : Std.Mutex (Option (Task.Sync.RecvResult Nat))) : IO Unit :=
  (Task.Sync.Channel.recv ch).step (fun r _ => cell.atomically do set (some r)) ctx

/-- Fire every retry the caller's push received, until none is left. A parked synthetic waiter's retry may itself
wake another waiter on the same caller push, so this drains to quiescence rather than one batch. -/
private partial def drainRetries (cell : Std.Mutex (List Task.Item)) : IO Unit := do
  let items ← cell.atomically do
    let xs : List Task.Item ← get
    set ([] : List Task.Item)
    pure xs
  unless items.isEmpty do
    for it in items do it.fire
    drainRetries cell

private def cancelNow (c : Task.Cancel) : IO Unit := BaseIO.toIO (Task.Cancel.set c)

private def runSD4N : IO UInt32 := do
  let e ← Sched.Executor.newMetered Task.Item 256 1
  let retries ← Std.Mutex.new ([] : List Task.Item)
  let parkPush : Task.Item → BaseIO Unit := fun it =>
    retries.atomically do set ((← get) ++ [it])
  -- The synthetic control the stopping distinction preserves: no executor identity, no close hook, so the step
  -- may serve directly or park on the caller's own route.
  let syntheticCancel ← Task.Cancel.new
  let synthetic : Task.Ctx := Task.Ctx.unbound syntheticCancel parkPush
  -- The stoppable no-capability shape: the same unbound context with only the executor's minted token present.
  let stoppableCancel ← Task.Cancel.new
  let stoppable : Task.Ctx :=
    { (Task.Ctx.unbound stoppableCancel parkPush) with
        executorToken := some (Sched.Executor.ownerToken e) }

  -- Ready and already-closed fast outcomes under the stoppable no-capability context.
  let readyCh ← Task.Sync.Channel.new Nat 2
  let readySendCell ← Std.Mutex.new (none : Option Task.Sync.SendResult)
  runSendStep readyCh 5 stoppable readySendCell
  drainRetries retries
  let readySend ← readCell readySendCell
  let readyRecvCell ← Std.Mutex.new (none : Option (Task.Sync.RecvResult Nat))
  runRecvStep readyCh stoppable readyRecvCell
  drainRetries retries
  let readyRecv ← readCell readyRecvCell
  let closedCh ← Task.Sync.Channel.new Nat 1
  Task.Sync.Channel.close closedCh
  let closedSendCell ← Std.Mutex.new (none : Option Task.Sync.SendResult)
  runSendStep closedCh 7 stoppable closedSendCell
  drainRetries retries
  let closedSend ← readCell closedSendCell
  let closedRecvCell ← Std.Mutex.new (none : Option (Task.Sync.RecvResult Nat))
  runRecvStep closedCh stoppable closedRecvCell
  drainRetries retries
  let closedRecv ← readCell closedRecvCell

  -- A send that would park on a full open channel: the stoppable no-capability step reports closed before any
  -- waiter is installed. The next two receives read the channel the refusal left behind.
  let fullCh ← Task.Sync.Channel.new Nat 1
  let _ ← Task.Sync.Channel.trySend fullCh 11 parkPush
  drainRetries retries
  let stopSendCell ← Std.Mutex.new (none : Option Task.Sync.SendResult)
  runSendStep fullCh 22 stoppable stopSendCell
  drainRetries retries
  let stopSend ← readCell stopSendCell
  let sendDrained ← Task.Sync.Channel.tryRecv fullCh parkPush
  drainRetries retries
  let sendResidue ← Task.Sync.Channel.tryRecv fullCh parkPush
  drainRetries retries

  -- A receive that would park on an empty open channel: the same refusal, and the queued value remains for the
  -- next public receive instead of being consumed by a parked waiter.
  let emptyCh ← Task.Sync.Channel.new Nat 1
  let stopRecvCell ← Std.Mutex.new (none : Option (Task.Sync.RecvResult Nat))
  runRecvStep emptyCh stoppable stopRecvCell
  drainRetries retries
  let stopRecv ← readCell stopRecvCell
  let _ ← Task.Sync.Channel.trySend emptyCh 33 parkPush
  drainRetries retries
  let recvQueued ← Task.Sync.Channel.tryRecv emptyCh parkPush
  drainRetries retries

  -- The synthetic live controls: both operations park at the step, and the next public operation wakes them on
  -- the caller's push, so their own continuation reports the committed or dequeued result.
  let synSendCh ← Task.Sync.Channel.new Nat 1
  let _ ← Task.Sync.Channel.trySend synSendCh 11 parkPush
  drainRetries retries
  let synSendCell ← Std.Mutex.new (none : Option Task.Sync.SendResult)
  runSendStep synSendCh 22 synthetic synSendCell
  let synSendBefore ← readCell synSendCell
  let _ ← Task.Sync.Channel.tryRecv synSendCh parkPush
  drainRetries retries
  let synSendLater ← readCell synSendCell
  let synSendQueued ← Task.Sync.Channel.tryRecv synSendCh parkPush
  drainRetries retries
  let synRecvCh ← Task.Sync.Channel.new Nat 1
  let synRecvCell ← Std.Mutex.new (none : Option (Task.Sync.RecvResult Nat))
  runRecvStep synRecvCh synthetic synRecvCell
  let synRecvBefore ← readCell synRecvCell
  let _ ← Task.Sync.Channel.trySend synRecvCh 44 parkPush
  drainRetries retries
  let synRecvLater ← readCell synRecvCell
  let _ ← cancelNow syntheticCancel
  let _ ← cancelNow stoppableCancel
  IO.println
    (s!"sd|scenario=SD4N|stoppableToken={tokenText stoppable}|syntheticToken={tokenText synthetic}" ++
     s!"|readySend={sendOpt readySend}|readyRecv={recvOpt readyRecv}" ++
     s!"|closedSend={sendOpt closedSend}|closedRecv={recvOpt closedRecv}" ++
     s!"|stoppableSend={sendOpt stopSend}|sendDrained={recvText sendDrained}" ++
     s!"|sendResidue={recvText sendResidue}|stoppableRecv={recvOpt stopRecv}" ++
     s!"|recvQueued={recvText recvQueued}|syntheticSendBefore={sendOpt synSendBefore}" ++
     s!"|syntheticSendLater={sendOpt synSendLater}|syntheticSendQueued={recvText synSendQueued}" ++
     s!"|syntheticRecvBefore={recvOpt synRecvBefore}|syntheticRecvLater={recvOpt synRecvLater}|done=1")
  return 0

private def runGuarded (act : IO UInt32) : IO UInt32 := do
  try
    act
  catch _ =>
    IO.println "sd|error|SD4N"
    return 2

public def main (args : List String) : IO UInt32 := do
  match args with
  | "SD4N" :: _ => runGuarded runSD4N
  | _ =>
      IO.println "sd|usage=SD4N"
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
import LeanIn.Runtime.Basic

open LeanIn

/-! The temporary caller for the owner-stop capability scenario. It mints the public opaque capability for two
workers of one executor and drives `register`, `cancel` and `commit`; its observations are the public `Snapshot`
pinned lanes and the admissions the operations answer. -/

private def stopText (b : Bool) : String := if b then "1" else "0"

private def idsText (ids : List Nat) : String :=
  String.intercalate "," (ids.map toString)

/-- Worker `i`'s public pinned-lane depth: the snapshot carries one scalar depth per worker and no payloads. -/
private def laneLenOf (s : Sched.Snapshot Nat 256) (i : Nat) : Nat :=
  (s.pinned[i]?).getD 0

/-- Worker `i`'s public pinned-lane depth on an executor over steps. -/
private def laneDepth (s : Sched.Snapshot LeanIn.Task.Item 256) (i : Nat) : Nat :=
  (s.pinned[i]?).getD 0

/-- A payload that records its own identity together with the worker index it fires on. A settlement's
identity is therefore observed by delivering it, not by reading it back out of a snapshot. -/
private def tagged (id : Nat) (seen : Std.Mutex (List (Nat × Nat))) : LeanIn.Task.Item :=
  LeanIn.Task.Item.ofIndexed none (fun w => seen.atomically do modify (fun s => s ++ [(id, w)]))

/-- Deliver every entry of worker `i`'s pinned lane through the public take, firing each on the lane's own
worker, and answer how many entries it held. -/
private def deliverLane (e : Sched.Executor LeanIn.Task.Item 256) (i : Nat) : IO Nat := do
  let mut n : Nat := 0
  let mut more := true
  while more do
    match ← e.takePinned i with
    | none    => more := false
    | some it => do
        it.fireWith i
        n := n + 1
  return n

private def pairsText (seen : List (Nat × Nat)) : String :=
  if seen.isEmpty then "-"
  else String.intercalate "," (seen.map fun (id, w) => s!"{id}@{w}")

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

private def awaitCarriers (c : Runtime.Carriers cap) : IO Bool := do
  try
    c.join
    return true
  catch err =>
    IO.println s!"sd|error|{errorKind err}"
    return false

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
  let e ← Sched.Executor.newMetered LeanIn.Task.Item 256 1
  let fired ← Std.Mutex.new ([] : List Nat)
  let fire : Nat → Nat → IO Unit := fun _ x => fired.atomically do modify (fun ids => ids ++ [x])
  let pre ← e.pushInjectRaw (LeanIn.Task.Item.ofIndexed none (fun i => fire i 11))
  let injectAfterPrePush := (← e.snapshot).inject.length
  let carriers ← Runtime.startCarriers e 1
  e.stop
  unless ← awaitCarriers carriers do return 2
  let idsAfterLoop ← fired.atomically do pure (← get)
  let injectAfterLoop := (← e.snapshot).inject.length
  let post ← e.pushInjectRaw (LeanIn.Task.Item.ofIndexed none (fun i => fire i 22))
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
  let seen ← Std.Mutex.new ([] : List (Nat × Nat))
  let e ← Sched.Executor.newMetered LeanIn.Task.Item 256 2
  let cap0 := Sched.Executor.ownerStop e (e.workerId 0)
  let cap1 := Sched.Executor.ownerStop e (e.workerId 1)
  let r0 ← Sched.Executor.OwnerStop.register cap0 (tagged 11 seen)
  let r1 ← Sched.Executor.OwnerStop.register cap1 (tagged 22 seen)
  e.stop
  let s ← e.snapshot
  let delivered0 ← deliverLane e 0
  let delivered1 ← deliverLane e 1
  let pairs ← seen.atomically do pure (← get)
  IO.println
    (s!"sd|scenario=SD14|workers={e.workerCount}|register0={match r0 with | some _ => "some" | none => "none"}" ++
     s!"|register1={match r1 with | some _ => "some" | none => "none"}" ++
     s!"|lane0={laneDepth s 0}|lane1={laneDepth s 1}" ++
     s!"|delivered0={delivered0}|delivered1={delivered1}|pairs={pairsText pairs}" ++
     s!"|stopping={stopText s.stopping}|done=1")
  return 0

/-- SD8S — the `Task.Send` route's current public return, `BaseIO (Except IO.Error Unit)`: the caller observes
`.ok ()` before the close and `.error e` after it, with nothing appended on the refusal. -/
private def runSD8S : IO UInt32 := do
  let e ← Sched.Executor.newMetered LeanIn.Task.Item 256 1
  let fired ← Std.Mutex.new (0 : Nat)
  let count : IO Unit := fired.atomically do modify (fun n => n + 1)
  let pre ← e.pushInject (LeanIn.Task.Item.sendable (LeanIn.Task.Item.ofAction count))
  let injectAfterPrePush := (← e.snapshot).inject.length
  let deliveredAfterPre ← fired.atomically do pure (← get)
  let carriers ← Runtime.startCarriers e 1
  e.stop
  unless ← awaitCarriers carriers do return 2
  let injectAfterLoop := (← e.snapshot).inject.length
  let deliveredAfterLoop ← fired.atomically do pure (← get)
  let post ← e.pushInject (LeanIn.Task.Item.sendable (LeanIn.Task.Item.ofAction count))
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
  let seen ← Std.Mutex.new ([] : List (Nat × Nat))
  let e1 ← Sched.Executor.newMetered LeanIn.Task.Item 256 1
  let e2 ← Sched.Executor.newMetered LeanIn.Task.Item 256 1
  let cap1 := Sched.Executor.ownerStop e1 (e1.workerId 0)
  let cap2 := Sched.Executor.ownerStop e2 (e2.workerId 0)
  let sameIndex : Bool := (e1.workerId 0).index == (e2.workerId 0).index
  let sameOwner : Bool := Sched.Executor.OwnerStop.same cap1 cap2
  let id1 ← Sched.Executor.OwnerStop.register cap1 (tagged 11 seen)
  let foreignCommit ← match id1 with
    | some id => Sched.Executor.OwnerStop.commit cap2 id (tagged 11 seen)
    | none    => pure .refused
  let laneAfterForeign := laneDepth (← e1.snapshot) 0
  let ownerCommit ← match id1 with
    | some id => Sched.Executor.OwnerStop.commit cap1 id (tagged 11 seen)
    | none    => pure .refused
  let laneAfterOwner := laneDepth (← e1.snapshot) 0
  let id2 ← Sched.Executor.OwnerStop.register cap1 (tagged 22 seen)
  e1.stop
  let sA ← e1.snapshot
  let sB ← e2.snapshot
  let deliveredOwner ← deliverLane e1 0
  let deliveredOther ← deliverLane e2 0
  let pairs ← seen.atomically do pure (← get)
  IO.println
    (s!"sd|scenario=SD21|sameIndex={stopText sameIndex}|sameOwner={stopText sameOwner}" ++
     s!"|foreignCommit={admissionTextOf foreignCommit}|laneAfterForeign={laneAfterForeign}" ++
     s!"|ownerCommit={admissionTextOf ownerCommit}|laneAfterOwner={laneAfterOwner}" ++
     s!"|secondRegister={match id2 with | some _ => "some" | none => "none"}" ++
     s!"|laneAfterStop={laneDepth sA 0}|laneOtherExecutor={laneDepth sB 0}" ++
     s!"|deliveredOwner={deliveredOwner}|deliveredOther={deliveredOther}" ++
     s!"|pairs={pairsText pairs}" ++
     s!"|stopping={stopText sA.stopping}|done=1")
  return 0

private def runSD18 : IO UInt32 := do
  let seen ← Std.Mutex.new ([] : List (Nat × Nat))
  let e ← Sched.Executor.newMetered LeanIn.Task.Item 256 2
  let cap0 := Sched.Executor.ownerStop e (e.workerId 0)
  let cap1 := Sched.Executor.ownerStop e (e.workerId 1)
  -- The snapshot's lane reading is a scalar depth; a payload's identity is observed by delivering it at the
  -- end of the sequence (`pairs`), so the depth evidence and the identity evidence are separate readings.
  let laneOf (s : Sched.Snapshot LeanIn.Task.Item 256) (i : Nat) : Nat := (s.pinned[i]?).getD 0
  -- A cancelled registration is not placed by the stop: the owner capability retires it.
  let idCancel ← Sched.Executor.OwnerStop.register cap0 (tagged 11 seen)
  let ownerCancel ← match idCancel with
    | some id => do Sched.Executor.OwnerStop.cancel cap0 id; pure "ok"
    | none    => pure "none"
  -- A cancel through a capability minted for another worker must not retire this registration.
  let idWrong ← Sched.Executor.OwnerStop.register cap0 (tagged 22 seen)
  let wrongOwnerCancel ← match idWrong with
    | some id => do Sched.Executor.OwnerStop.cancel cap1 id; pure "ok"
    | none    => pure "none"
  -- A commit through the wrong owner is refused with no lane mutation; the owning capability commits once.
  let idCommit ← Sched.Executor.OwnerStop.register cap0 (tagged 33 seen)
  let wrongOwnerCommit ← match idCommit with
    | some id => Sched.Executor.OwnerStop.commit cap1 id (tagged 33 seen)
    | none    => pure .refused
  let laneAfterWrongOwner := laneOf (← e.snapshot) 0
  let ownerCommit ← match idCommit with
    | some id => Sched.Executor.OwnerStop.commit cap0 id (tagged 33 seen)
    | none    => pure .refused
  let laneAfterOwner := laneOf (← e.snapshot) 0
  let repeatCommit ← match idCommit with
    | some id => Sched.Executor.OwnerStop.commit cap0 id (tagged 33 seen)
    | none    => pure .refused
  let laneAfterRepeat := laneOf (← e.snapshot) 0
  -- Stop places the still-registered items on their owner's lane and publishes the close.
  e.stop
  let s1 ← e.snapshot
  let lanesAfterStop := laneOf s1 0
  let laneWorker1 := laneOf s1 1
  -- After the close, registration answers none and a commit is refused with no lane mutation.
  let postStopRegister ← Sched.Executor.OwnerStop.register cap0 (tagged 44 seen)
  let postStopCommit ← match idCommit with
    | some id => Sched.Executor.OwnerStop.commit cap0 id (tagged 44 seen)
    | none    => pure .refused
  let s2 ← e.snapshot
  -- Deliver what the lanes hold, so every surviving settlement reports its own identity and its worker.
  let delivered0 ← deliverLane e 0
  let delivered1 ← deliverLane e 1
  let pairs ← seen.atomically do pure (← get)
  IO.println
    (s!"sd|scenario=SD18|workers={e.workerCount}|ownerCancel={ownerCancel}" ++
     s!"|wrongOwnerCancel={wrongOwnerCancel}|wrongOwnerCommit={admissionText wrongOwnerCommit}" ++
     s!"|ownerCommit={admissionText ownerCommit}|repeatCommit={admissionText repeatCommit}" ++
     s!"|laneAfterWrongOwnerCommit={laneAfterWrongOwner}" ++
     s!"|laneAfterOwnerCommit={laneAfterOwner}|laneAfterRepeatCommit={laneAfterRepeat}" ++
     s!"|postStopRegister={match postStopRegister with | some _ => "some" | none => "none"}" ++
     s!"|postStopCommit={admissionText postStopCommit}" ++
     s!"|laneAfterStop={lanesAfterStop}" ++
     s!"|laneWorker1AfterStop={laneWorker1}" ++
     s!"|delivered0={delivered0}|delivered1={delivered1}|pairs={pairsText pairs}" ++
     s!"|stopping={stopText s2.stopping}|laneAfterPostCommit={laneOf s2 0}|done=1")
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

# The stopped `Handle.spawn` case: the handle is the public off-carrier route, so its refusal is the executor's
# typed closed admission on the IO channel. The caller spawns once while the executor is live (the affirmative
# control, awaited through the public task handle) and once after `e.stop`, where the expected outcome is the
# closed error before any handle is returned. No carrier loop is bound, so `Runtime.run` drives worker 0 itself.
spawn_source() {
  cat >"$tmp/StopDrainSpawn.lean" <<'LEAN'
module

import LeanIn.Runtime.Basic

open LeanIn

private def closedRefusal : IO.Error → String
  | .userError message =>
      if message == "Executor.pushInjectRaw: the shared list has closed admission" then "closed" else "userError"
  | _ => "other"

private def stopText (b : Bool) : String := if b then "1" else "0"

private def runSD23 : IO UInt32 := do
  let e ← Sched.Executor.newMetered LeanIn.Task.Item 256 1
  let h : Runtime.Handle LeanIn.Task.Item 256 := Runtime.handle e
  let runs ← Std.Mutex.new (0 : Nat)
  let liveBody : LeanIn.Task.Async Unit :=
    LeanIn.Task.Async.ofIO (runs.atomically do modify (fun n => n + 1))
  let prog : LeanIn.Task.Async Unit := do
    let job ← LeanIn.Task.Async.ofIO (h.spawn .normal liveBody)
    LeanIn.Task.Async.await (show LeanIn.Task.Task Unit from job)
  let _ ← Runtime.run e prog
  let liveRuns ← runs.atomically do pure (← get)
  e.stop
  let stopping ← e.isStopping
  -- The measured boundary: the same public handle spawn after the close. A returned handle is the failure the
  -- assertion names; the exact closed error is the expected outcome.
  let stopped ← try
      let _ ← h.spawn .normal (LeanIn.Task.Async.ofIO (pure ()))
      pure "handle"
    catch err => pure (closedRefusal err)
  IO.println
    (s!"sd|scenario=SD23|liveSpawn=handle|liveRuns={liveRuns}" ++
     s!"|stopping={stopText stopping}|stoppedSpawn={stopped}|done=1")
  return 0

private def runGuarded (act : IO UInt32) : IO UInt32 := do
  try
    act
  catch _ =>
    IO.println "sd|error|SD23"
    return 2

public def main (args : List String) : IO UInt32 := do
  match args with
  | "SD23" :: _ => runGuarded runSD23
  | _ =>
      IO.println "sd|usage=SD23"
      return 2
LEAN
}

# The stopped-root `serveShared` cases: a real loopback client peer opens the accepted connection(s), ordered by
# two contract-owned flag files, and records in a result file whether the server closed each connection and whether
# the listener refused a later connect. The serving caller drives `Runtime.serveShared` on a caller-owned loop and
# stops the executor from a steward thread after the accepted body has entered. SD24's prior body completes before
# the stop (its trigger item is queued before its completion item), so the refused root is a later accepted
# connection. SD26's single body parks at a gate and finishes after the stop. Nothing here reads a registry, a
# listener field or a private serving function.
serve_source() {
  cat >"$tmp/StopDrainServe.lean" <<'LEAN'
module

import LeanIn.Runtime.Net
import LeanIn.Runtime.Basic
import LeanIn.Sched.Executor

open LeanIn

private abbrev Item := LeanIn.Task.Item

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

/-- Two one-shot flags under one lock: the steward leaves when either the clock polls or the serve call has
returned, so a fixture whose gate is never reached is a setup error rather than a watchdog. -/
private structure Gate where
  state : Std.Mutex (Bool × Bool)
  cv    : Std.Condvar

private def Gate.new : IO Gate := do
  return { state := ← Std.Mutex.new (false, false), cv := ← Std.Condvar.new }

private def Gate.polled (g : Gate) : IO Unit := do
  g.state.atomically do
    let (_, done) ← get
    set (true, done)
    g.cv.notifyAll

private def Gate.served (g : Gate) : IO Unit := do
  g.state.atomically do
    let (polled, _) ← get
    set (polled, true)
    g.cv.notifyAll

private def Gate.waitPollOrServed (g : Gate) : IO Bool := do
  g.state.atomicallyOnce g.cv (pred := do let (p, d) ← get; return p || d) (k := pure ())
  g.state.atomically do
    let (polled, _) ← get
    pure polled

private def oneLine (text : String) : String := (text.replace "|" "/").replace "\n" "/"

private def errorText : IO.Error → String
  | .userError message => oneLine message
  | other              => oneLine (toString other)

private def errorKind : IO.Error → String
  | .userError _ => "userError"
  | _            => "other"

private def stopText (b : Bool) : String := if b then "1" else "0"

private def addrText : Std.Net.SocketAddress → String
  | .v4 a => s!"127.0.0.1:{a.port}"
  | .v6 _ => "127.0.0.1:0"

private def bump (cell : Std.Mutex Nat) : IO Unit := cell.atomically do modify (fun n => n + 1)

private def recvText : Except IO.Error (Option ByteArray) → String
  | .ok none => "ok:none"
  | .ok (some bytes) => s!"ok:bytes{bytes.size}:{oneLine (String.fromUTF8! bytes)}"
  | .error err => "error:" ++ errorKind err

private def runServe (mode stopFlag servedFlag : String) : IO UInt32 := do
  let e ← Sched.Executor.newMetered Item 256 1
  let hooks ← Runtime.Hooks.new
  let bodyRuns ← Std.Mutex.new (0 : Nat)
  let stoppingAtReturn ← Std.Mutex.new false
  let releasedBeforeServed ← Std.Mutex.new false
  let entered ← Event.new
  let release ← Event.new
  let stewardFailure ← Std.Mutex.new (none : Option String)
  let steward ← IO.asTask (do
    try
      Event.wait entered
      e.stop
      IO.FS.writeFile ⟨stopFlag⟩ ""
      if mode == "SD26" then
        -- The only release this fixture performs itself: the body is gated, so the served marker cannot exist
        -- yet; record that reading, then release the gated body after the stop. The body has not reached its
        -- commit, so its prompt is not in the owner-poll sink yet; the affirmative pre-release prompt control is
        -- SD25E's already-settled child, not this gate.
        let servedAlready ← BaseIO.toIO (System.FilePath.pathExists (⟨servedFlag⟩ : System.FilePath))
        releasedBeforeServed.atomically do set (!servedAlready)
        Event.signal release
    catch err =>
      stewardFailure.atomically do set (some (oneLine (toString err)))) _root_.Task.Priority.dedicated
  let body : Runtime.Conn → Runtime.Shared (Except IO.Error Unit) := fun c =>
    Runtime.Shared.ofEAsync (show LeanIn.Task.EAsync IO.Error Unit from do
      monadLift (show IO Unit from bump bodyRuns)
      monadLift (show IO Unit from Event.signal entered)
      if mode == "SD24" then
        -- The prior accepted body is held by the peer's own I/O: it returns only after the loopback client
        -- writes on this accepted connection, which the client does only after the refused root's connection has
        -- closed. So this body is still pending while the refused root is recorded, and its terminal arrives after
        -- the stop.
        let _ ← LeanIn.Runtime.Conn.recv c hooks 4096
        monadLift (show IO Unit from do
          let stopping ← e.isStopping
          stoppingAtReturn.atomically do set stopping)
        pure ()
      else
        -- SD26: the accepted body parks at a deterministic in-process gate the steward releases after the stop.
        monadLift (show IO Unit from Event.wait release)
        monadLift (show IO Unit from do
          let stopping ← e.isStopping
          stoppingAtReturn.atomically do set stopping)
        pure ())
  let addrCell ← Std.Mutex.new (none : Option String)
  let announce : Std.Net.SocketAddress → Runtime.ListenerRoute → IO Unit := fun addr _ => do
    addrCell.atomically do set (some (addrText addr))
    IO.println s!"sd|ready|addr={addrText addr}"
    (← IO.getStdout).flush
  let accepted := if mode == "SD24" then 2 else 1
  let serve : Except IO.Error Unit ← Runtime.withCarrierLoop fun lp => do
    let r ← Runtime.serveShared lp e hooks (Runtime.loopback 0) (some accepted) announce body
    IO.FS.writeFile ⟨servedFlag⟩ ""
    pure r
  match ← IO.wait steward with
  | .ok () => pure ()
  | .error _ => pure ()
  let runs ← bodyRuns.atomically do pure (← get)
  let stopping ← e.isStopping
  let atReturn ← stoppingAtReturn.atomically do pure (← get)
  let released ← releasedBeforeServed.atomically do pure (← get)
  let stewardErr ← stewardFailure.atomically do pure ((← get).getD "-")
  let serveWord := match serve with
    | .ok () => "ok"
    | .error _ => "error"
  let serveKind := match serve with
    | .ok () => "-"
    | .error err => errorKind err
  let serveText := match serve with
    | .ok () => "-"
    | .error err => errorText err
  let releaseField := if mode == "SD26" then
    s!"|releasedBeforeServed={stopText released}"
  else ""
  IO.println
    (s!"sd|scenario={mode}|serve={serveWord}|serveKind={serveKind}|serveText={serveText}" ++
      s!"|bodyRuns={runs}|stopping={stopText stopping}" ++
      s!"|stoppingAtBodyReturn={stopText atReturn}{releaseField}|steward={stewardErr}|done=1")
  return 0

private def runSD44 (stopFlag servedFlag : String) : IO UInt32 := do
  let e ← Sched.Executor.newMetered Item 256 1
  let hooks ← Runtime.Hooks.new
  let bodyRuns ← Std.Mutex.new (0 : Nat)
  let recvCell ← Std.Mutex.new (none : Option String)
  let stoppingAtReturn ← Std.Mutex.new false
  let entered ← Event.new
  let stewardFailure ← Std.Mutex.new (none : Option String)
  let steward ← IO.asTask (do
    try
      Event.wait entered
      e.stop
      IO.FS.writeFile ⟨stopFlag⟩ ""
    catch err =>
      stewardFailure.atomically do set (some (oneLine (toString err)))) _root_.Task.Priority.dedicated
  let body : Runtime.Conn → Runtime.Shared (Except IO.Error Unit) := fun c =>
    Runtime.Shared.ofEAsync (show LeanIn.Task.EAsync IO.Error Unit from
      ⟨fun k ctx => do
        bump bodyRuns
        Event.signal entered
        -- The non-pinned accepted body's awaited read stays live through the stop and completes from the
        -- peer's byte through the provider route; the outcome is recorded before the body settles.
        (LeanIn.Runtime.Conn.recv c hooks 4096).step (fun r ctx' => do
          let stopping ← e.isStopping
          stoppingAtReturn.atomically do set stopping
          recvCell.atomically do set (some (recvText r))
          match r with
          | .ok _ => k (.ok ()) ctx'
          | .error err => k (.error err) ctx') ctx⟩)
  let announce : Std.Net.SocketAddress → Runtime.ListenerRoute → IO Unit := fun addr _ => do
    IO.println s!"sd|ready|addr={addrText addr}"
    (← IO.getStdout).flush
  let serve : Except IO.Error Unit ← Runtime.withCarrierLoop fun lp => do
    let r ← Runtime.serveShared lp e hooks (Runtime.loopback 0) (some 1) announce body
    IO.FS.writeFile ⟨servedFlag⟩ ""
    pure r
  match ← IO.wait steward with
  | .ok () => pure ()
  | .error _ => pure ()
  let runs ← bodyRuns.atomically do pure (← get)
  let stopping ← e.isStopping
  let atReturn ← stoppingAtReturn.atomically do pure (← get)
  let recv? ← recvCell.atomically do pure (← get)
  let stewardErr ← stewardFailure.atomically do pure ((← get).getD "-")
  let serveWord := match serve with
    | .ok () => "ok"
    | .error _ => "error"
  let serveKind := match serve with
    | .ok () => "-"
    | .error err => errorKind err
  IO.println
    (s!"sd|scenario=SD44|serve={serveWord}|serveKind={serveKind}" ++
     s!"|bodyRuns={runs}|recv={recv?.getD "none"}" ++
     s!"|stopping={stopText stopping}|stoppingAtBodyReturn={stopText atReturn}" ++
     s!"|steward={stewardErr}|done=1")
  return 0

private def runGuarded (name : String) (act : IO UInt32) : IO UInt32 := do
  try
    act
  catch _ =>
    IO.println s!"sd|error|{name}"
    return 2

public def main (args : List String) : IO UInt32 := do
  match args with
  | mode :: stopFlag :: servedFlag :: _ =>
      if mode == "SD24" || mode == "SD26" then
        runGuarded mode (runServe mode stopFlag servedFlag)
      else if mode == "SD44" then
        runGuarded mode (runSD44 stopFlag servedFlag)
      else
        IO.println "sd|usage=SD24|SD26|SD44"
        return 2
  | _ =>
      IO.println "sd|usage=SD24|SD26|SD44 <stop-flag> <served-flag>"
      return 2
LEAN
}

# The foreign-stop selectors: one caller-owned carrier loop serves the loopback connections through the public
# single-owner direct-view route (`Runtime.serveSingleOwner`), with one pending direct `Io.recvRaw` on the owner
# loop thread and one or two pending general ticketed `Io.recvRaw` calls submitted from a non-owner thread (the
# direct-view fallback to the general path). A foreign steward thread invokes public `Runtime.Io.stop`; same-process
# loopback peers hold the connections open and silent. The test-only private externs call existing production
# exports `np_ctx_raw_live_t` (ticketed raw live) and `np_ctx_direct_live` (owner-thread direct live); no new
# production export is added and no private registry/list is read.
foreign_source() {
  cat >"$tmp/StopDrainForeign.lean" <<'LEAN'
module

import LeanIn.Runtime.Net
import LeanIn.Runtime.Basic
import LeanIn.Sched.Executor

open LeanIn

@[extern "np_ctx_raw_live_t"] private opaque rawLiveT (handle : UInt64) : IO Bool
@[extern "np_ctx_direct_live"] private opaque directLiveT (handle : UInt64) : IO Bool

private abbrev Item := LeanIn.Task.Item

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

private def oneLine (text : String) : String := (text.replace "|" "/").replace "\n" "/"

private def errorText : IO.Error → String
  | .userError message => oneLine message
  | other              => oneLine (toString other)

private def errorKind : IO.Error → String
  | .userError _ => "userError"
  | _            => "other"

private def liveNat (b : Bool) : Nat := if b then 1 else 0

private def addrText : Std.Net.SocketAddress → String
  | .v4 a => s!"127.0.0.1:{a.port}"
  | .v6 _ => "127.0.0.1:0"

private structure Obs46 where
  stopWord : String := "error"
  stopKind : String := "-"
  stopText : String := "-"
  rawSettled : Nat := 0
  rawErrorKind : String := "-"
  rawErrorText : String := "-"
  rawLiveBefore : Nat := 0
  rawLiveAfter : Nat := 0
  directSettled : Nat := 0
  directErrorKind : String := "-"
  directErrorText : String := "-"
  directLiveBefore : Nat := 0
  directLiveAfter : Nat := 0
  postRawAdmission : String := "accepted"
  postRawErrorKind : String := "-"
  postRawLive : Nat := 0
  postDirectAdmission : String := "accepted"
  postDirectErrorKind : String := "-"
  postDirectLive : Nat := 0
  cleanupClose : Bool := false
  steward : String := "-"
  directConn : Option Runtime.Conn := none
  rawConn : Option Runtime.Conn := none
deriving Inhabited

private structure Obs47 where
  stopWord : String := "error"
  stopKind : String := "-"
  stopText : String := "-"
  rawAInvoked : Nat := 0
  rawBInvoked : Nat := 0
  rawFirst : String := "-"
  directSettled : Nat := 0
  directErrorKind : String := "-"
  directErrorText : String := "-"
  rawLiveBefore : Nat := 0
  rawLiveAfter : Nat := 0
  directLiveBefore : Nat := 0
  directLiveAfter : Nat := 0
  steward : String := "-"
deriving Inhabited

private def runSD46 : IO UInt32 := do
  let e ← Sched.Executor.newMetered Item 256 1
  let hooks ← Runtime.Hooks.new
  let obs ← Std.Mutex.new ({} : Obs46)
  let bodySeq ← Std.Mutex.new (0 : Nat)
  let armedDirect ← Event.new
  let armedRaw ← Event.new
  let settledDirect ← Event.new
  let settledRaw ← Event.new
  let stopDone ← Event.new
  let record ← Runtime.withCarrierLoop fun lp => do
    let handle := lp.nativeHandle
    let announce : Std.Net.SocketAddress → Runtime.ListenerRoute → IO Unit := fun addr _ => do
      IO.println s!"sd|ready|addr={addrText addr}"
      (← IO.getStdout).flush
    let body : Runtime.Conn → LeanIn.Async.CompletionOf IO.Error Unit → IO Unit := fun c completion => do
      try
        let idx ← bodySeq.atomically do
          let n ← get
          set (n + 1)
          pure n
        if idx == 0 then
          obs.atomically do modify (fun o => { o with directConn := some c })
          Runtime.Io.recvRaw c 64 (fun r => do
            let (kind, text) := match r with
              | .error err => (errorKind err, errorText err)
              | .ok _ => ("-", "-")
            obs.atomically do modify (fun o =>
              { o with directSettled := o.directSettled + 1,
                       directErrorKind := kind, directErrorText := text })
            completion.done ()
            Event.signal settledDirect)
          let live ← directLiveT handle
          obs.atomically do modify (fun o => { o with directLiveBefore := liveNat live })
          Event.signal armedDirect
        else if idx == 1 then
          obs.atomically do modify (fun o => { o with rawConn := some c })
          let _ ← IO.asTask (do
            try
              Runtime.Io.recvRaw c 64 (fun r => do
                let (kind, text) := match r with
                  | .error err => (errorKind err, errorText err)
                  | .ok _ => ("-", "-")
                obs.atomically do modify (fun o =>
                  { o with rawSettled := o.rawSettled + 1,
                           rawErrorKind := kind, rawErrorText := text })
                completion.done ()
                Event.signal settledRaw)
              Event.signal armedRaw
            catch err =>
              obs.atomically do modify (fun o => { o with steward := oneLine (toString err) })
              completion.fail err
              Event.signal armedRaw) _root_.Task.Priority.dedicated
          pure ()
        else
          completion.fail (IO.userError "SD46: accepted more than two connections")
      catch err =>
        completion.fail err
    let steward ← IO.asTask (do
      try
        Event.wait armedDirect
        Event.wait armedRaw
        let before ← rawLiveT handle
        obs.atomically do modify (fun o => { o with rawLiveBefore := liveNat before })
        try
          Runtime.Io.stop
          obs.atomically do modify (fun o =>
            { o with stopWord := "ok", stopKind := "-", stopText := "-" })
        catch err =>
          obs.atomically do modify (fun o =>
            { o with stopWord := "error", stopKind := errorKind err, stopText := errorText err })
        Event.signal stopDone
      catch err =>
        obs.atomically do modify (fun o => { o with steward := oneLine (toString err) })
        Event.signal stopDone) _root_.Task.Priority.dedicated
    let serve ← try
        Runtime.serveSingleOwner lp e hooks (Runtime.loopback 0) (some 2) announce body
      catch err => pure (.error err)
    let serveWord := match serve with
      | .ok () => "ok"
      | .error err => "error:" ++ errorKind err ++ ":" ++ errorText err
    if serveWord != "ok" then
      obs.atomically do modify (fun o =>
        if o.steward == "-" then { o with steward := serveWord } else o)
    Event.wait settledDirect
    Event.wait settledRaw
    Event.wait stopDone
    match ← IO.wait steward with
    | .ok () => pure ()
    | .error _ => pure ()
    let rawAfter ← rawLiveT handle
    let directAfter ← directLiveT handle
    obs.atomically do modify (fun o =>
      { o with rawLiveAfter := liveNat rawAfter, directLiveAfter := liveNat directAfter })
    let snap ← obs.atomically do pure (← get)
    match snap.rawConn with
    | some rc =>
        let result ← Std.Mutex.new (none : Option (Except IO.Error Unit))
        let doneEv ← Event.new
        let _ ← IO.asTask (do
          try
            Runtime.Io.recvRaw rc 64 (fun r => do
              result.atomically do
                set (some (match r with | Except.error err => Except.error err | Except.ok _ => Except.ok ())))
            let seen ← result.atomically do pure (← get)
            match seen with
            | some (.error err) =>
                obs.atomically do modify (fun o =>
                  { o with postRawAdmission := "refused", postRawErrorKind := errorKind err })
            | _ =>
                obs.atomically do modify (fun o =>
                  { o with postRawAdmission := "accepted", postRawErrorKind := "-" })
          catch err =>
            obs.atomically do modify (fun o =>
              { o with postRawAdmission := "refused", postRawErrorKind := errorKind err })
          Event.signal doneEv) _root_.Task.Priority.dedicated
        Event.wait doneEv
    | none =>
        obs.atomically do modify (fun o => { o with steward := "no-raw-connection" })
    let postRaw ← rawLiveT handle
    obs.atomically do modify (fun o => { o with postRawLive := liveNat postRaw })
    match snap.directConn with
    | some dc =>
        let dres ← Std.Mutex.new (none : Option (Except IO.Error Unit))
        Runtime.Io.recvRaw dc 64 (fun r => do
          dres.atomically do
            set (some (match r with | Except.error err => Except.error err | Except.ok _ => Except.ok ())))
        let seen ← dres.atomically do pure (← get)
        match seen with
        | some (.error err) =>
            obs.atomically do modify (fun o =>
              { o with postDirectAdmission := "refused", postDirectErrorKind := errorKind err })
        | _ =>
            obs.atomically do modify (fun o =>
              { o with postDirectAdmission := "accepted", postDirectErrorKind := "-" })
    | none =>
        obs.atomically do modify (fun o => { o with steward := "no-direct-connection" })
    let postDirect ← directLiveT handle
    obs.atomically do modify (fun o => { o with postDirectLive := liveNat postDirect })
    match snap.rawConn with
    | some rc =>
        let closed ← Runtime.Io.closeRaw rc
        obs.atomically do modify (fun o => { o with cleanupClose := closed })
    | none => pure ()
    let o ← obs.atomically do pure (← get)
    pure (s!"sd|scenario=SD46|stop={o.stopWord}|stopErrorKind={o.stopKind}|stopErrorText={o.stopText}" ++
      s!"|rawSettled={o.rawSettled}|rawErrorKind={o.rawErrorKind}|rawErrorText={o.rawErrorText}" ++
      s!"|rawLiveBefore={o.rawLiveBefore}|rawLiveAfter={o.rawLiveAfter}" ++
      s!"|directSettled={o.directSettled}|directErrorKind={o.directErrorKind}|directErrorText={o.directErrorText}" ++
      s!"|directLiveBefore={o.directLiveBefore}|directLiveAfter={o.directLiveAfter}" ++
      s!"|postRawAdmission={o.postRawAdmission}|postRawErrorKind={o.postRawErrorKind}|postRawLive={o.postRawLive}" ++
      s!"|postDirectAdmission={o.postDirectAdmission}|postDirectErrorKind={o.postDirectErrorKind}|postDirectLive={o.postDirectLive}" ++
      s!"|cleanupClose={(if o.cleanupClose then "1" else "0")}|steward={o.steward}|done=1")
  IO.println record
  return 0

private def runSD47 : IO UInt32 := do
  let e ← Sched.Executor.newMetered Item 256 1
  let hooks ← Runtime.Hooks.new
  let obs ← Std.Mutex.new ({} : Obs47)
  let bodySeq ← Std.Mutex.new (0 : Nat)
  let armedRawA ← Event.new
  let armedRawB ← Event.new
  let armedDirect ← Event.new
  let rawADone ← Event.new
  let rawBDone ← Event.new
  let directDone ← Event.new
  let stopDone ← Event.new
  let record ← Runtime.withCarrierLoop fun lp => do
    let handle := lp.nativeHandle
    let announce : Std.Net.SocketAddress → Runtime.ListenerRoute → IO Unit := fun addr _ => do
      IO.println s!"sd|ready|addr={addrText addr}"
      (← IO.getStdout).flush
    let body : Runtime.Conn → LeanIn.Async.CompletionOf IO.Error Unit → IO Unit := fun c completion => do
      try
        let idx ← bodySeq.atomically do
          let n ← get
          set (n + 1)
          pure n
        if idx == 0 || idx == 1 then
          let (label, sentinel, armed, doneEv) :=
            if idx == 0 then ("A", "SD47_RAW_A", armedRawA, rawADone)
            else ("B", "SD47_RAW_B", armedRawB, rawBDone)
          let _ ← IO.asTask (do
            try
              Runtime.Io.recvRaw c 64 (fun _r => do
                obs.atomically do modify (fun o =>
                  if label == "A" then
                    { o with rawAInvoked := o.rawAInvoked + 1,
                             rawFirst := if o.rawAInvoked == 0 && o.rawBInvoked == 0 then "A" else o.rawFirst }
                  else
                    { o with rawBInvoked := o.rawBInvoked + 1,
                             rawFirst := if o.rawAInvoked == 0 && o.rawBInvoked == 0 then "B" else o.rawFirst })
                completion.done ()
                Event.signal doneEv
                throw (IO.userError sentinel))
              Event.signal armed
            catch err =>
              obs.atomically do modify (fun o => { o with steward := oneLine (toString err) })
              completion.fail err
              Event.signal armed) _root_.Task.Priority.dedicated
          pure ()
        else if idx == 2 then
          Runtime.Io.recvRaw c 64 (fun r => do
            let (kind, text) := match r with
              | .error err => (errorKind err, errorText err)
              | .ok _ => ("-", "-")
            obs.atomically do modify (fun o =>
              { o with directSettled := o.directSettled + 1,
                       directErrorKind := kind, directErrorText := text })
            completion.done ()
            Event.signal directDone)
          let live ← directLiveT handle
          obs.atomically do modify (fun o => { o with directLiveBefore := liveNat live })
          Event.signal armedDirect
        else
          completion.fail (IO.userError "SD47: accepted more than three connections")
      catch err =>
        completion.fail err
    let steward ← IO.asTask (do
      try
        Event.wait armedRawA
        Event.wait armedRawB
        Event.wait armedDirect
        let before ← rawLiveT handle
        obs.atomically do modify (fun o => { o with rawLiveBefore := liveNat before })
        try
          Runtime.Io.stop
          obs.atomically do modify (fun o =>
            { o with stopWord := "ok", stopKind := "-", stopText := "-" })
        catch err =>
          obs.atomically do modify (fun o =>
            { o with stopWord := "error", stopKind := errorKind err, stopText := errorText err })
        Event.signal stopDone
      catch err =>
        obs.atomically do modify (fun o => { o with steward := oneLine (toString err) })
        Event.signal stopDone) _root_.Task.Priority.dedicated
    let serve ← try
        Runtime.serveSingleOwner lp e hooks (Runtime.loopback 0) (some 3) announce body
      catch err => pure (.error err)
    let serveWord := match serve with
      | .ok () => "ok"
      | .error err => "error:" ++ errorKind err ++ ":" ++ errorText err
    if serveWord != "ok" then
      obs.atomically do modify (fun o =>
        if o.steward == "-" then { o with steward := serveWord } else o)
    Event.wait rawADone
    Event.wait rawBDone
    Event.wait directDone
    Event.wait stopDone
    match ← IO.wait steward with
    | .ok () => pure ()
    | .error _ => pure ()
    let rawAfter ← rawLiveT handle
    let directAfter ← directLiveT handle
    obs.atomically do modify (fun o =>
      { o with rawLiveAfter := liveNat rawAfter, directLiveAfter := liveNat directAfter })
    let o ← obs.atomically do pure (← get)
    let order := if o.rawFirst == "A" then "A-first" else if o.rawFirst == "B" then "B-first" else "-"
    pure (s!"sd|scenario=SD47|stop={o.stopWord}|stopErrorKind={o.stopKind}|stopErrorText={o.stopText}" ++
      s!"|rawAInvoked={o.rawAInvoked}|rawBInvoked={o.rawBInvoked}|rawOrder={order}" ++
      s!"|directSettled={o.directSettled}|directErrorKind={o.directErrorKind}|directErrorText={o.directErrorText}" ++
      s!"|rawLiveBefore={o.rawLiveBefore}|rawLiveAfter={o.rawLiveAfter}" ++
      s!"|directLiveBefore={o.directLiveBefore}|directLiveAfter={o.directLiveAfter}" ++
      s!"|steward={o.steward}|done=1")
  IO.println record
  return 0

private def runGuarded (name : String) (act : IO UInt32) : IO UInt32 := do
  try
    act
  catch _ =>
    IO.println s!"sd|error|{name}"
    return 2

public def main (args : List String) : IO UInt32 := do
  match args with
  | mode :: _ =>
      if mode == "SD46" then
        runGuarded mode runSD46
      else if mode == "SD47" then
        runGuarded mode runSD47
      else
        IO.println "sd|usage=SD46|SD47"
        return 2
  | _ =>
      IO.println "sd|usage=SD46|SD47"
      return 2
LEAN
}

# SD31 (C3): the public Ctx identity map. A runtime identity map read inside a genuine worker-1 driver is the
# registered control; a same-executor WorkerId minted for index 0 supplied under lookup key 1, another executor's
# WorkerId supplied under key 1, and the same runtime OwnerStop capability evaluated from an unregistered caller
# thread must all leave the context without a current owner stop. Pinned/PinnedConn constructors are private, so
# their spawn/await/cancel guard is source-only evidence; this caller binds the public identity-map values only.

# SD18TO is its own generated caller. On a revision whose owner check reads the writable `worker` metadata the
# forged close is accepted. The identity variant passes the runtime's identity-only helper,
# `Runtime.ownerIdentities`, at both manual contexts; a probe selects it by that helper, and no `OwnerStop`
# capability is minted for identity.
ctx_has_identity_helper() {
  cat >"$repo_root/.lake/sdc-owner-probe.lean" <<'LEAN'
module

import LeanIn.Runtime.Basic

open LeanIn

private def sdcProbe (e : Sched.Executor Task.Item 256) : Nat → Option Sched.Executor.WorkerId :=
  LeanIn.Runtime.ownerIdentities e
LEAN
  bounded_build lake env lean -o "$repo_root/.lake/sdc-owner-probe.olean" \
    "$repo_root/.lake/sdc-owner-probe.lean" >/dev/null 2>&1
  local rc=$?
  rm -f "$repo_root/.lake/sdc-owner-probe.lean" "$repo_root/.lake/sdc-owner-probe.olean"
  return "$rc"
}
# The pre-change variant: the old public `Ctx.at` arity, a context built for worker 1, and only the writable
# `worker` forged to worker 0. Its owner check reads that pair, so the close is accepted; that acceptance is the
# red this selector is for. The same client's owner close still succeeds.
to_source_old() {
  cat >"$tmp/StopDrainTo.lean" <<'LEAN'
module

import LeanIn.Runtime.Net
import LeanIn.Runtime.Basic
import LeanIn.Sched.Executor
import LeanIn.Net.Tcp

open LeanIn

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

private def runSD18TO (port : UInt16) : IO UInt32 := do
  let e ← Sched.Executor.newMetered Item 256 2
  let addr := LeanIn.Runtime.loopback port
  let line ← LeanIn.Runtime.withCarrierLoop fun lp => do
    match ← LeanIn.Runtime.runOn lp e (LeanIn.Net.Tcp.PinnedClient.connect addr) with
    | .error err => return s!"connect=error:{kindWord err}"
    | .ok pc =>
      let forgedCell ← Std.Mutex.new (none : Option String)
      let ownerCell ← Std.Mutex.new (none : Option String)
      let sig ← LeanIn.Task.Join.new (α := Unit)
      let sigToken ← LeanIn.Task.Cancel.new
      let table : Nat → Item → BaseIO Unit := fun i it => (e.route i).enqueue it
      let prog : LeanIn.Task.Async Unit := do
        let forgedCancel ← LeanIn.Task.Async.ofIO LeanIn.Task.Cancel.new
        let forged : LeanIn.Task.Ctx :=
          { (LeanIn.Task.Ctx.at forgedCancel table (LeanIn.Runtime.sharedPush e) table
              (Sched.Executor.ownerToken e) ({} : LeanIn.Task.Local) 1)
            with worker := 0 }
        LeanIn.Task.Async.ofIO ((LeanIn.Net.Tcp.PinnedClient.close pc).step
          (fun r (_ : LeanIn.Task.Ctx) => forgedCell.atomically do set (some (words r))) forged)
        let ownerCancel ← LeanIn.Task.Async.ofIO LeanIn.Task.Cancel.new
        let ownerCtx : LeanIn.Task.Ctx :=
          LeanIn.Task.Ctx.at ownerCancel table (LeanIn.Runtime.sharedPush e) table
            (Sched.Executor.ownerToken e) ({} : LeanIn.Task.Local) 0
        LeanIn.Task.Async.ofIO ((LeanIn.Net.Tcp.PinnedClient.close pc).step
          (fun r (_ : LeanIn.Task.Ctx) => do
            ownerCell.atomically do set (some (words r))
            let _ ← LeanIn.Task.Join.resolveFirst? sig (LeanIn.Runtime.sharedPush e) ()
            pure ()) ownerCtx)
        let _ ← LeanIn.Task.Async.await (show LeanIn.Task.Task Unit from ⟨sig, sigToken⟩)
        pure ()
      let _ ← LeanIn.Runtime.runOn lp e prog
      let f ← forgedCell.atomically do pure ((← get).getD "none")
      let o ← ownerCell.atomically do pure ((← get).getD "none")
      return s!"variant=old|connect=ok|toForgedClose={f}|toOwnerClose={o}"
  IO.println s!"sd|scenario=SD18TO|{line}|done=1"
  return 0

private def runGuarded (name : String) (act : IO UInt32) : IO UInt32 := do
  try
    act
  catch _ =>
    IO.println s!"sd|error|{name}"
    return 2

public def main (args : List String) : IO UInt32 := do
  match args with
  | "SD18TO" :: port :: _ =>
      match port.toNat? with
      | some n => runGuarded "SD18TO" (runSD18TO (UInt16.ofNat n))
      | none =>
          IO.println "sd|error|bad-port"
          return 2
  | _ =>
      IO.println "sd|usage=SD18TO <port>"
      return 2
LEAN
}

# The identity variant: the same construction with the runtime's identity-only worker lookup, so the current
# firing identity is worker 1's for the forged context and worker 0's for the owner context even though the
# writable `worker` is forged to 0. No settlement capability is supplied on either context, and no `OwnerStop`
# capability is minted for identity.
to_source_new() {
  cat >"$tmp/StopDrainTo.lean" <<'LEAN'
module

import LeanIn.Runtime.Net
import LeanIn.Runtime.Basic
import LeanIn.Sched.Executor
import LeanIn.Net.Tcp

open LeanIn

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

private def laneText (ctx : LeanIn.Task.Ctx) : String :=
  match ctx.currentOwnerLane? with
  | some (_, j) => s!"some:{j}"
  | none        => "none"

private def runSD18TO (port : UInt16) : IO UInt32 := do
  let e ← Sched.Executor.newMetered Item 256 2
  let addr := LeanIn.Runtime.loopback port
  let line ← LeanIn.Runtime.withCarrierLoop fun lp => do
    match ← LeanIn.Runtime.runOn lp e (LeanIn.Net.Tcp.PinnedClient.connect addr) with
    | .error err => return s!"connect=error:{kindWord err}"
    | .ok pc =>
      let forgedCell ← Std.Mutex.new (none : Option String)
      let invalidCell ← Std.Mutex.new (none : Option String)
      let liveCell ← Std.Mutex.new (none : Option String)
      let invalidLaneCell ← Std.Mutex.new (none : Option String)
      let liveLaneCell ← Std.Mutex.new (none : Option String)
      let invalidStopCell ← Std.Mutex.new (none : Option Bool)
      let liveStopCell ← Std.Mutex.new (none : Option Bool)
      let invalidTokenCell ← Std.Mutex.new (none : Option Bool)
      let sig ← LeanIn.Task.Join.new (α := Unit)
      let sigToken ← LeanIn.Task.Cancel.new
      let table : Nat → Item → BaseIO Unit := fun i it => (e.route i).enqueue it
      let ownerWake : Nat → Item → BaseIO Sched.Executor.PinnedAdmission :=
        fun i it => Sched.Executor.tryPushPinnedRaw e i it
      let prog : LeanIn.Task.Async Unit := do
        let forgedCancel ← LeanIn.Task.Async.ofIO LeanIn.Task.Cancel.new
        let forged : LeanIn.Task.Ctx :=
          { (LeanIn.Task.Ctx.at forgedCancel table (LeanIn.Runtime.sharedPush e) ownerWake
              (Sched.Executor.ownerToken e) ({} : LeanIn.Task.Local) 1 (none) (none)
              (LeanIn.Runtime.ownerIdentities e))
            with worker := 0 }
        LeanIn.Task.Async.ofIO ((LeanIn.Net.Tcp.PinnedClient.close pc).step
          (fun r (_ : LeanIn.Task.Ctx) => forgedCell.atomically do set (some (words r))) forged)
        -- A runtime-built context retains the executor token and a settlement capability, but its identity
        -- state is cleared and only the writable worker is forged to the saved owner. A token-bearing step
        -- must not fall back to the settlement capability, so the close is refused.
        let capture : LeanIn.Task.Async LeanIn.Task.Ctx := ⟨fun k ctx => k ctx ctx⟩
        let rt ← capture
        let invalid : LeanIn.Task.Ctx :=
          { rt with ownerState := none, worker := 0, workerKnown := true }
        LeanIn.Task.Async.ofIO (invalidLaneCell.atomically do set (some (laneText invalid)))
        LeanIn.Task.Async.ofIO (invalidStopCell.atomically do set (some invalid.ownerStop.isSome))
        LeanIn.Task.Async.ofIO (invalidTokenCell.atomically do set (some invalid.executorToken.isSome))
        LeanIn.Task.Async.ofIO (liveLaneCell.atomically do set (some (laneText rt)))
        LeanIn.Task.Async.ofIO (liveStopCell.atomically do set (some rt.ownerStop.isSome))
        LeanIn.Task.Async.ofIO ((LeanIn.Net.Tcp.PinnedClient.close pc).step
          (fun r (_ : LeanIn.Task.Ctx) => invalidCell.atomically do set (some (words r))) invalid)
        -- The same runtime context, identity intact, is the live control and owns the client.
        LeanIn.Task.Async.ofIO ((LeanIn.Net.Tcp.PinnedClient.close pc).step
          (fun r (_ : LeanIn.Task.Ctx) => do
            liveCell.atomically do set (some (words r))
            let _ ← LeanIn.Task.Join.resolveFirst? sig (LeanIn.Runtime.sharedPush e) ()
            pure ()) rt)
        let _ ← LeanIn.Task.Async.await (show LeanIn.Task.Task Unit from ⟨sig, sigToken⟩)
        pure ()
      let _ ← LeanIn.Runtime.runOn lp e prog
      let f ← forgedCell.atomically do pure ((← get).getD "none")
      let i ← invalidCell.atomically do pure ((← get).getD "none")
      let l ← liveCell.atomically do pure ((← get).getD "none")
      let il ← invalidLaneCell.atomically do pure ((← get).getD "none")
      let ll ← liveLaneCell.atomically do pure ((← get).getD "none")
      let invStopB ← invalidStopCell.atomically do pure ((← get).getD false)
      let liveStopB ← liveStopCell.atomically do pure ((← get).getD false)
      let invTokB ← invalidTokenCell.atomically do pure ((← get).getD false)
      let invStop := if invStopB then 1 else 0
      let liveStop := if liveStopB then 1 else 0
      let invTok := if invTokB then 1 else 0
      return s!"variant=new|connect=ok|toForgedClose={f}|toInvalidClose={i}|toLiveClose={l}" ++
        s!"|invalidLane={il}|invalidOwnerStop={invStop}|invalidToken={invTok}" ++
        s!"|liveLane={ll}|liveOwnerStop={liveStop}"
  IO.println s!"sd|scenario=SD18TO|{line}|done=1"
  return 0

private def runGuarded (name : String) (act : IO UInt32) : IO UInt32 := do
  try
    act
  catch _ =>
    IO.println s!"sd|error|{name}"
    return 2

public def main (args : List String) : IO UInt32 := do
  match args with
  | "SD18TO" :: port :: _ =>
      match port.toNat? with
      | some n => runGuarded "SD18TO" (runSD18TO (UInt16.ofNat n))
      | none =>
          IO.println "sd|error|bad-port"
          return 2
  | _ =>
      IO.println "sd|usage=SD18TO <port>"
      return 2
LEAN
}

# SD27: the connection's awaited-completion admission on an ordinary, non-pinned route. The body owns a
# public accepted `Conn` from `serveShared`; it steps `Conn.recv` under two caller-built contexts: a stoppable
# no-capability shape (`executorToken = some`, no settlement capability) and a token-less synthetic shape. On the
# contracted tree the stoppable step settles through the operation's pre-park error (no route can arbitrate its
# close) and only the synthetic step keeps the shared Unit route and completes from the peer's byte. No private
# route cell or parked list is read.
join_source() {
  cat >"$tmp/StopDrainJoin.lean" <<'LEAN'
module

import LeanIn.Runtime.Net
import LeanIn.Runtime.Basic
import LeanIn.Sched.Executor

open LeanIn

private abbrev Item := LeanIn.Task.Item

private def errorKind : IO.Error → String
  | .userError _ => "userError"
  | _            => "other"

private def recvText : Except IO.Error (Option ByteArray) → String
  | .ok none          => "ok:none"
  | .ok (some bytes)  => s!"ok:bytes{bytes.size}"
  | .error err        => "error:" ++ errorKind err

private def addrText : Std.Net.SocketAddress → String
  | .v4 a => s!"127.0.0.1:{a.port}"
  | .v6 _ => "127.0.0.1:0"

private def runSD27 (_stopFlag servedFlag : String) : IO UInt32 := do
  let e ← Sched.Executor.newMetered Item 256 1
  let hooks ← Runtime.Hooks.new
  let stoppableCell ← Std.Mutex.new (none : Option String)
  let syntheticCell ← Std.Mutex.new (none : Option String)
  let sig ← LeanIn.Task.Join.new (α := Unit)
  let sigToken ← LeanIn.Task.Cancel.new
  let body : Runtime.Conn → Runtime.Shared (Except IO.Error Unit) := fun c =>
    Runtime.Shared.ofEAsync (show LeanIn.Task.EAsync IO.Error Unit from do
      let shared := LeanIn.Runtime.sharedPush e
      -- The stoppable no-capability shape: an executor token, no settlement capability.
      let cancel1 ← monadLift (show IO LeanIn.Task.Cancel from LeanIn.Task.Cancel.new)
      let stoppable : LeanIn.Task.Ctx :=
        { (LeanIn.Task.Ctx.unbound cancel1 shared) with
            executorToken := some (Sched.Executor.ownerToken e) }
      monadLift (show IO Unit from
        (LeanIn.Runtime.Conn.recv c hooks 4096).step
          (fun r _ => stoppableCell.atomically do set (some (recvText r))) stoppable)
      -- The synthetic control: no executor token, so the shared Unit route is kept.
      let cancel2 ← monadLift (show IO LeanIn.Task.Cancel from LeanIn.Task.Cancel.new)
      let synthetic : LeanIn.Task.Ctx := LeanIn.Task.Ctx.unbound cancel2 shared
      monadLift (show IO Unit from
        (LeanIn.Runtime.Conn.recv c hooks 4096).step
          (fun r _ => do
            syntheticCell.atomically do set (some (recvText r))
            let _ ← LeanIn.Task.Join.resolveFirst? sig shared ()
            pure ()) synthetic)
      let _ ← LeanIn.Task.EAsync.ofAsync
        (LeanIn.Task.Async.await (show LeanIn.Task.Task Unit from ⟨sig, sigToken⟩))
      pure ())
  let addrCell ← Std.Mutex.new (none : Option String)
  let announce : Std.Net.SocketAddress → Runtime.ListenerRoute → IO Unit := fun addr _ => do
    addrCell.atomically do set (some (addrText addr))
    IO.println s!"sd|ready|addr={addrText addr}"
    (← IO.getStdout).flush
  let serve : Except IO.Error Unit ← Runtime.withCarrierLoop fun lp => do
    let r ← Runtime.serveShared lp e hooks (Runtime.loopback 0) (some 1) announce body
    IO.FS.writeFile ⟨servedFlag⟩ ""
    pure r
  let stoppable ← stoppableCell.atomically do pure ((← get).getD "none")
  let synthetic ← syntheticCell.atomically do pure ((← get).getD "none")
  let serveWord := match serve with
    | .ok () => "ok"
    | .error _ => "error"
  IO.println
    (s!"sd|scenario=SD27|stoppable={stoppable}|synthetic={synthetic}" ++
     s!"|serve={serveWord}|done=1")
  return 0

private def runGuarded (name : String) (act : IO UInt32) : IO UInt32 := do
  try
    act
  catch _ =>
    IO.println s!"sd|error|{name}"
    return 2

public def main (args : List String) : IO UInt32 := do
  match args with
  | "SD27" :: stopFlag :: servedFlag :: _ =>
      runGuarded "SD27" (runSD27 stopFlag servedFlag)
  | _ =>
      IO.println "sd|usage=SD27 <stop-flag> <served-flag>"
      return 2
LEAN
}

# SD25E: the drain's all-settled release. A live `serveUntilStoppedWithClock` polls on a harness
# clock; the steward stops the executor at the poll event and releases the clock. Membership is one already-settled
# child, so the stop's membership is final and the drain's re-check releases at once: the serve call returns
# cleanly without any parked body. Event-gated; no elapsed-time outcome.
drain_control_source() {
  cat >"$tmp/StopDrainDrain.lean" <<'LEAN'
module

import LeanIn.Runtime.Net
import LeanIn.Runtime.Basic
import LeanIn.Sched.Executor

open LeanIn

private abbrev Item := LeanIn.Task.Item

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

/-- Two one-shot flags under one lock: the steward leaves when either the clock polls or the serve call has
returned, so a fixture whose gate is never reached is a setup error rather than a watchdog. -/
private structure Gate where
  state : Std.Mutex (Bool × Bool)
  cv    : Std.Condvar

private def Gate.new : IO Gate := do
  return { state := ← Std.Mutex.new (false, false), cv := ← Std.Condvar.new }

private def Gate.polled (g : Gate) : IO Unit := do
  g.state.atomically do
    let (_, done) ← get
    set (true, done)
    g.cv.notifyAll

private def Gate.served (g : Gate) : IO Unit := do
  g.state.atomically do
    let (polled, _) ← get
    set (polled, true)
    g.cv.notifyAll

private def Gate.waitPollOrServed (g : Gate) : IO Bool := do
  g.state.atomicallyOnce g.cv (pred := do let (p, d) ← get; return p || d) (k := pure ())
  g.state.atomically do
    let (polled, _) ← get
    pure polled

private def errorKind : IO.Error → String
  | .userError _ => "userError"
  | _            => "other"

private def runSD25E : IO UInt32 := do
  let e ← Sched.Executor.newMetered Item 256 1
  let hooks ← Runtime.Hooks.new
  -- One child already settled before the stop: the drain's re-check covers the all-settled membership.
  let cell ← LeanIn.Task.Join.new (α := Except IO.Error Unit)
  let token ← LeanIn.Task.Cancel.new
  LeanIn.Task.Join.resolve cell (LeanIn.Runtime.sharedPush e) (.ok ())
  let child : LeanIn.Task.Task (Except IO.Error Unit) := ⟨cell, token⟩
  let body : Runtime.Conn → LeanIn.Task.EAsync IO.Error Unit := fun _ => pure ()
  let preOwnerPoll ← Std.Mutex.new (0 : Nat)
  let preHeld ← Std.Mutex.new (0 : Nat)
  let preReady ← Std.Mutex.new (0 : Nat)
  let polled ← Std.Mutex.new false
  -- The injected public clock boundary: on the driver's own thread, after the settled child's prompt offer,
  -- the sleep takes the same-sample readings, closes admission, and only then resumes the loop.
  let clock : Runtime.Clock :=
    { now := pure 0
      sleep := fun _ => ⟨fun k ctx => do
        let s ← e.snapshot
        preOwnerPoll.atomically do set s.ownerPoll.length
        preHeld.atomically do set s.held
        let metrics ← (LeanIn.Runtime.handle e).metrics
        preReady.atomically do set metrics.ready
        e.stop
        polled.atomically do set true
        k () ctx⟩
      schedule := fun _ _ _ => pure ()
      scheduleCancel := fun _ _ _ _ => pure (pure ())
      swept := false }
  let serve : Except IO.Error Unit ← LeanIn.Runtime.withCarrierLoop fun lp => do
    let l ← Runtime.Listener.bind (Runtime.loopback 0)
    let r ← LeanIn.Runtime.runOn lp e
      (LeanIn.Runtime.serveUntilStoppedWithClock hooks clock e l
        (10 : Std.Time.Millisecond.Offset) body [child])
    Runtime.Listener.close l
    pure r
  let after ← e.snapshot
  let postMetrics ← (LeanIn.Runtime.handle e).metrics
  let preP ← preOwnerPoll.atomically do pure (← get)
  let preH ← preHeld.atomically do pure (← get)
  let preR ← preReady.atomically do pure (← get)
  let polledVal ← polled.atomically do pure (← get)
  let serveText := match serve with
    | .ok () => "ok"
    | .error err => "error:" ++ errorKind err
  -- Second phase: a distinct fresh executor with an empty membership (`hs = []`), the same gate/stop and no
  -- child sample.
  let e2 ← Sched.Executor.newMetered Item 256 1
  let polled2 ← Std.Mutex.new false
  let body2 : Runtime.Conn → LeanIn.Task.EAsync IO.Error Unit := fun _ => pure ()
  let clock2 : Runtime.Clock :=
    { now := pure 0
      sleep := fun _ => ⟨fun k ctx => do
        e2.stop
        polled2.atomically do set true
        k () ctx⟩
      schedule := fun _ _ _ => pure ()
      scheduleCancel := fun _ _ _ _ => pure (pure ())
      swept := false }
  let serve2 : Except IO.Error Unit ← LeanIn.Runtime.withCarrierLoop fun lp => do
    let l2 ← Runtime.Listener.bind (Runtime.loopback 0)
    let r ← LeanIn.Runtime.runOn lp e2
      (LeanIn.Runtime.serveUntilStoppedWithClock hooks clock2 e2 l2
        (10 : Std.Time.Millisecond.Offset) body2 [])
    Runtime.Listener.close l2
    pure r
  let emptyAfter ← e2.snapshot
  let polled2Val ← polled2.atomically do pure (← get)
  let serve2Text := match serve2 with
    | .ok () => "ok"
    | .error err => "error:" ++ errorKind err
  IO.println
    (s!"sd|scenario=SD25E|serve={serveText}|child=settled" ++
     s!"|clockPolled={if polledVal then "1" else "0"}" ++
     s!"|preOwnerPoll={preP}|preHeld={preH}|preReady={preR}" ++
     s!"|postOwnerPoll={after.ownerPoll.length}|postHeld={after.held}" ++
     s!"|postReady={postMetrics.ready}" ++
     s!"|emptyServe={serve2Text}|emptyClockPolled={if polled2Val then "1" else "0"}" ++
     s!"|emptyOwnerPoll={emptyAfter.ownerPoll.length}|done=1")
  return 0

private def runGuarded (act : IO UInt32) : IO UInt32 := do
  try
    act
  catch _ =>
    IO.println "sd|error|SD25E"
    return 2

public def main (args : List String) : IO UInt32 := do
  match args with
  | "SD25E" :: _ => runGuarded runSD25E
  | _ =>
      IO.println "sd|usage=SD25E"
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

/-- Two one-shot flags under one lock: the steward leaves when either the clock polls or the serve call has
returned, so a fixture whose gate is never reached is a setup error rather than a watchdog. -/
private structure Gate where
  state : Std.Mutex (Bool × Bool)
  cv    : Std.Condvar

private def Gate.new : IO Gate := do
  return { state := ← Std.Mutex.new (false, false), cv := ← Std.Condvar.new }

private def Gate.polled (g : Gate) : IO Unit := do
  g.state.atomically do
    let (_, done) ← get
    set (true, done)
    g.cv.notifyAll

private def Gate.served (g : Gate) : IO Unit := do
  g.state.atomically do
    let (polled, _) ← get
    set (polled, true)
    g.cv.notifyAll

private def Gate.waitPollOrServed (g : Gate) : IO Bool := do
  g.state.atomicallyOnce g.cv (pred := do let (p, d) ← get; return p || d) (k := pure ())
  g.state.atomically do
    let (polled, _) ← get
    pure polled

private def oneLine (text : String) : String := (text.replace "|" "/").replace "\n" " "

private def errorKind : IO.Error → String
  | .userError _ => "userError"
  | _            => "otherError"

/-- The settlement label for a recorded pinned settlement error: only the contract's exact designated closed
message is `closed`; every other user error stays `userError`, and a non-user error is `otherError`. -/
private def settlementKind (e : IO.Error) : String :=
  match e with
  | .userError message =>
      if message == "Pinned: the connection owner's executor closed before the awaited work settled; the pinned delivery could not reach its owner lane; redial or resume on a live connection, or catch the closed settlement with Pinned.handle" then
        "closed"
      else "userError"
  | _ => "otherError"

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

/-- Worker `i`'s public pinned-lane depth: the snapshot carries one scalar depth per worker and no payloads. -/
private def laneLen (s : Sched.Snapshot LeanIn.Task.Item 256) (i : Nat) : Nat :=
  (listAt? s.pinned i).getD 0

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
    c.kind.atomically do set (some (match err with | some e => settlementKind e | none => "-")))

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
        tw.atomically do set (some (settlementKind err))
        twSettles.atomically do modify (fun n => n + 1)
        Event.signal resumed))
    Runtime.Pinned.handle
      (do
        Runtime.Pinned.sleep (timingClock fire2 armed2) 60000
        ownerIO pc (do
          sw.atomically do set (some "value")
          swSettles.atomically do modify (fun n => n + 1)))
      (fun err => ownerIO pc (do
        sw.atomically do set (some (settlementKind err))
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

/-- SD45 — the served pinned body stops its own executor and then enters a public `Pinned.sleep` on a clock
that never fires. No stop section remains to drain a registration made now, so the sleep must settle closed
inline on its owner lane, under `Pinned.handle`, exactly once, and the route must return cleanly. -/
private def runSD45 : IO UInt32 := do
  let e ← Sched.Executor.newMetered LeanIn.Task.Item 256 1
  let hooks ← Runtime.Hooks.new
  let bodyRuns ← Std.Mutex.new (0 : Nat)
  let cells : Cells :=
    { outcome := ← Std.Mutex.new none
    , kind := ← Std.Mutex.new none
    , contTid := ← Std.Mutex.new none
    , settles := ← Std.Mutex.new 0
    , control := ← Std.Mutex.new none }
  let addrCell ← Std.Mutex.new (none : Option String)
  let addrEv ← Event.new
  let routeOutcome ← Std.Mutex.new (none : Option String)
  let announce : Std.Net.SocketAddress → Runtime.ListenerRoute → IO Unit := fun addr _ => do
    addrCell.atomically do set (some (addrText addr))
    Event.signal addrEv
  let body (pc : Runtime.PinnedConn) : Runtime.Pinned Unit := do
    ownerIO pc (bodyRuns.atomically do modify (fun n => n + 1))
    ownerIO pc e.stop
    Runtime.Pinned.handle
      (do
        Runtime.Pinned.sleep idleClock 60000
        recordOutcome pc cells "value" none)
      (fun err => recordOutcome pc cells "error" (some err))
  let routeTask ← startRoute e hooks announce body routeOutcome
  Event.wait addrEv
  let addr := match ← addrCell.atomically do pure (← get) with
    | some a => a
    | none   => "127.0.0.1:0"
  IO.println s!"sd|ready|addr={addr}"
  (← IO.getStdout).flush
  awaitRoute routeTask "pinned"
  let s ← e.snapshot
  let stopping ← e.isStopping
  let outcome? ← cells.outcome.atomically do pure (← get)
  let kind? ← cells.kind.atomically do pure (← get)
  let settles ← cells.settles.atomically do pure (← get)
  let cont? ← cells.contTid.atomically do pure (← get)
  let routeOut ← routeOutcome.atomically do pure ((← get).getD "none")
  let runs ← bodyRuns.atomically do pure (← get)
  let tids ← metricTids e
  let w := match cont? with
    | some t => natText (workerOf tids t)
    | none   => "none"
  IO.println
    (s!"sd|scenario=SD45|bodyRuns={runs}|stopping={stopText stopping}" ++
     s!"|outcome={match outcome? with | some v => v | none => "none"}" ++
     s!"|outcomeKind={match kind? with | some v => v | none => "none"}" ++
     s!"|settles={settles}|contWorker={w}|routeOutcome={routeOut}|done=1")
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
  | "SD45" :: _ => runGuarded runSD45
  | _ =>
      IO.println "sd|usage=SD11|SD12|SD15|SD17|SD45"
      return 2
LEAN
}

# SD42 compiles its own public caller: it imports only `LeanIn.Sched.Executor` and `LeanIn.Runtime.Basic`, mints
# the worker-`1` `OwnerStop` capability through `Executor.ownerStop`, starts the sole worker-`1` carrier through
# `Runtime.startCarriersFrom`, and runs the owner-control item on that carrier. The two foreign calls are made on
# this unregistered caller thread. The caller remains live on the same thread while the carrier runs, so a
# `Task.Ctx` wrapper, a forged identity map and a private route are all absent; every observation is a public
# snapshot field or the capability's own returned value. It prints one record and leaves the verdict to the
# checker.
sd42_source() {
  cat >"$tmp/StopDrainOwnerProvenance.lean" <<'LEAN'
module

import LeanIn.Sched.Executor
import LeanIn.Runtime.Basic

open LeanIn

/-! The temporary public caller for SD42. It creates one metered executor with two worker identities but starts
only the real worker-`1` carrier. Three one-shot registrations carry ordinary public `Task.Item` actions: the
owner-lane control, the foreign-broadcast detector control, and the measured direct commit. The owner-control
item runs on the carrier and commits its own registration from its genuine firing lane. The unregistered caller
then observes the parked carrier through public snapshots, commits the detector control with the ordinary
`commit`, waits for its action and a renewed park, and finally commits the measured registration with a direct
`commitOwner`. -/

private def errorKind : IO.Error → String
  | .userError _ => "userError"
  | _            => "other"

private def matchText : Option Bool → String
  | some true  => "some:true"
  | some false => "some:false"
  | none       => "none"

private def admissionText : Sched.Executor.PinnedAdmission → String
  | .accepted => "accepted"
  | .refused  => "refused"

private def requireCell {α : Type} (name : String) (cell : Std.Mutex (Option α)) : IO α := do
  match ← cell.atomically do pure (← get) with
  | some value => pure value
  | none => throw (IO.userError s!"SD42 setup: the {name} reading was not sampled")

private def runSD42 : IO UInt32 := do
  let e ← Sched.Executor.newMetered LeanIn.Task.Item 256 2
  let cap := Sched.Executor.ownerStop e (Sched.Executor.workerId e 1)
  let ownerMatch    ← Std.Mutex.new (none : Option String)
  let ownerAdmission ← Std.Mutex.new (none : Option String)
  let ownerBefore   ← Std.Mutex.new (none : Option Nat)
  let ownerAfter    ← Std.Mutex.new (none : Option Nat)
  let ownerGate     ← Std.Mutex.new false
  let ownerFailure  ← Std.Mutex.new (none : Option String)
  let detectorParked ← Std.Mutex.new (none : Option Nat)
  let detectorAdmission ← Std.Mutex.new (none : Option String)
  let detectorBefore ← Std.Mutex.new (none : Option Nat)
  let detectorAfter  ← Std.Mutex.new (none : Option Nat)
  let detectorRan    ← Std.Mutex.new (0 : Nat)
  let directParked   ← Std.Mutex.new (none : Option Nat)
  let directMatch    ← Std.Mutex.new (none : Option String)
  let directAdmission ← Std.Mutex.new (none : Option String)
  let directBefore   ← Std.Mutex.new (none : Option Nat)
  let directAfter    ← Std.Mutex.new (none : Option Nat)
  let firstFiring    ← Std.Mutex.new true
  let ownerSlot      ← Std.Mutex.new (LeanIn.Task.Item.ofAction (pure ()))
  let ownerIdCell    ← Std.Mutex.new (none : Option Nat)

  -- The owner-lane control item: it is pushed as ordinary work on worker `1`'s lane, so its first firing runs
  -- on the actual registered carrier lane. It reads that lane's own classifier and commits its own one-shot
  -- registration from there. The commit places the same item on the lane once more; the second firing is
  -- ordinary work for the same registration and performs no measurement.
  let ownerItem : LeanIn.Task.Item := LeanIn.Task.Item.ofIndexed none (fun _ => do
    let first ← firstFiring.atomically do
      let f ← get
      set false
      pure f
    if first then
      match ← ownerIdCell.atomically do pure (← get) with
      | none => ownerFailure.atomically do set (some "the owner-control registration number was not staged")
      | some id =>
          let m ← Sched.Executor.OwnerStop.firesOnRegisteredLane? cap
          let before ← e.snapshot
          let item ← ownerSlot.atomically do pure (← get)
          let admission ← Sched.Executor.OwnerStop.commitOwner cap id item
          let after ← e.snapshot
          ownerMatch.atomically do set (some (matchText m))
          ownerBefore.atomically do set (some before.pinnedBroadcasts)
          ownerAfter.atomically do set (some after.pinnedBroadcasts)
          ownerAdmission.atomically do set (some (admissionText admission))
          ownerGate.atomically do set true)

  let detectorItem : LeanIn.Task.Item := LeanIn.Task.Item.ofIndexed none (fun _ =>
    detectorRan.atomically do set 1)

  let measuredItem : LeanIn.Task.Item := LeanIn.Task.Item.ofIndexed none (fun _ => pure ())

  let ownerId ←
    match ← Sched.Executor.OwnerStop.register cap ownerItem with
    | none => throw (IO.userError "SD42 setup: the owner-control registration was refused")
    | some id => pure id
  let detectorId ←
    match ← Sched.Executor.OwnerStop.register cap detectorItem with
    | none => throw (IO.userError "SD42 setup: the detector-control registration was refused")
    | some id => pure id
  let measuredId ←
    match ← Sched.Executor.OwnerStop.register cap measuredItem with
    | none => throw (IO.userError "SD42 setup: the measured registration was refused")
    | some id => pure id
  ownerIdCell.atomically do set (some ownerId)
  ownerSlot.atomically do set ownerItem

  -- The ordinary work that carries the owner-control item to the real lane is pushed while the executor is
  -- live and no waiter is parked, so this push is not a broadcast reading.
  e.pushPinnedRaw 1 ownerItem
  let carriers ← Runtime.startCarriersFrom e 1 1
  try
    -- The owner control must be staged from the sole carrier's own genuine lane, and that carrier must be
    -- parked before either foreign call. Exhausting either finite read is setup, not an outcome.
    let mut ownerParked := false
    for _ in [:8192] do
      unless ownerParked do
        let s ← e.snapshot
        let gated ← ownerGate.atomically do pure (← get)
        ownerParked := s.parked > 0 && gated
    match ← ownerFailure.atomically do pure (← get) with
    | some why => throw (IO.userError s!"SD42 setup: {why}")
    | none => pure ()
    unless ownerParked do
      throw (IO.userError "SD42 setup: the bounded public snapshot reads did not observe the parked worker after the owner control")

    -- The ordinary foreign `commit` is the affirmative control for the broadcast counter: it runs only after
    -- the public snapshot shows the worker parked and must leave the action consumed and the worker parked.
    let mut detectorParkedValue : Option Nat := none
    for _ in [:8192] do
      if detectorParkedValue.isNone then
        let s ← e.snapshot
        if s.parked > 0 then
          detectorParkedValue := some s.parked
    match detectorParkedValue with
    | none =>
        throw (IO.userError "SD42 setup: the bounded public snapshot reads did not observe the parked worker before the detector control")
    | some parked =>
        detectorParked.atomically do set (some parked)
        let before ← e.snapshot
        let admission ← Sched.Executor.OwnerStop.commit cap detectorId detectorItem
        let after ← e.snapshot
        detectorBefore.atomically do set (some before.pinnedBroadcasts)
        detectorAfter.atomically do set (some after.pinnedBroadcasts)
        detectorAdmission.atomically do set (some (admissionText admission))

    let mut directParkedValue : Option Nat := none
    for _ in [:8192] do
      if directParkedValue.isNone then
        let s ← e.snapshot
        let ran ← detectorRan.atomically do pure (← get)
        if ran == 1 && s.parked > 0 then
          directParkedValue := some s.parked
    match directParkedValue with
    | none =>
        throw (IO.userError "SD42 setup: the detector control was not consumed with the worker parked again")
    | some parked =>
        directParked.atomically do set (some parked)
        -- The measured boundary: this thread carries no runtime lane registration, and the direct operation is
        -- issued from it without any context or forged identity.
        let m ← Sched.Executor.OwnerStop.firesOnRegisteredLane? cap
        directMatch.atomically do set (some (matchText m))
        let before ← e.snapshot
        let admission ← Sched.Executor.OwnerStop.commitOwner cap measuredId measuredItem
        let after ← e.snapshot
        directBefore.atomically do set (some before.pinnedBroadcasts)
        directAfter.atomically do set (some after.pinnedBroadcasts)
        directAdmission.atomically do set (some (admissionText admission))
  finally
    e.stop
    carriers.join

  let ownerMatchText ← requireCell "ownerMatch" ownerMatch
  let ownerAdmissionText ← requireCell "ownerAdmission" ownerAdmission
  let ownerBeforeValue ← requireCell "ownerBefore" ownerBefore
  let ownerAfterValue ← requireCell "ownerAfter" ownerAfter
  let detectorParkedValue ← requireCell "detectorParked" detectorParked
  let detectorAdmissionText ← requireCell "detectorAdmission" detectorAdmission
  let detectorBeforeValue ← requireCell "detectorBefore" detectorBefore
  let detectorAfterValue ← requireCell "detectorAfter" detectorAfter
  let directParkedValue ← requireCell "directParked" directParked
  let directMatchText ← requireCell "directMatch" directMatch
  let directAdmissionText ← requireCell "directAdmission" directAdmission
  let directBeforeValue ← requireCell "directBefore" directBefore
  let directAfterValue ← requireCell "directAfter" directAfter
  let detectorConsumed := ← detectorRan.atomically do pure (← get)
  IO.println
    (s!"sd|scenario=SD42|ownerMatch={ownerMatchText}|ownerAdmission={ownerAdmissionText}" ++
     s!"|ownerBefore={ownerBeforeValue}|ownerAfter={ownerAfterValue}" ++
     s!"|ownerWakeDelta={ownerAfterValue - ownerBeforeValue}" ++
     s!"|detectorParked={detectorParkedValue}|detectorAdmission={detectorAdmissionText}" ++
     s!"|detectorBefore={detectorBeforeValue}|detectorAfter={detectorAfterValue}" ++
     s!"|detectorWakeDelta={detectorAfterValue - detectorBeforeValue}" ++
     s!"|detectorConsumed={detectorConsumed}" ++
     s!"|directParked={directParkedValue}|directMatch={directMatchText}" ++
     s!"|directAdmission={directAdmissionText}" ++
     s!"|directBefore={directBeforeValue}|directAfter={directAfterValue}" ++
     s!"|foreignWakeDelta={directAfterValue - directBeforeValue}|done=1")
  return 0

private def runGuarded (act : IO UInt32) : IO UInt32 := do
  try
    act
  catch err =>
    IO.println s!"sd|error|{errorKind err}"
    return 2

public def main (args : List String) : IO UInt32 := do
  match args with
  | "SD42" :: _ => runGuarded runSD42
  | _ =>
      IO.println "sd|usage=SD42"
      return 2
LEAN
}

# SD41 compiles each probe with `lake env lean`, which resolves the probed imports from this checkout's
# `.olean` files rather than from the sources beside them. A `.lake/build` left from another revision, or one
# whose objects predate the current source, would answer the probes about a tree that no longer exists, so the
# three supported public surfaces are built from the current source before the first probe. A build failure, a
# module target the tree does not have, an object the build did not produce, or a timeout is a setup error
# before any probe, never the scenario's own Then.
sd41_build_public_modules() {
  local log="$tmp/sd41.build.log" module
  bounded_build lake build LeanIn.Sched.Executor LeanIn.Runtime.Basic LeanIn >"$log" 2>&1 ||
    setup_error "the SD41 public surfaces did not build from this source tree" "$(tail -n 30 "$log")"
  for module in LeanIn/Sched/Executor LeanIn/Runtime/Basic LeanIn; do
    [ -s "$repo_root/.lake/build/lib/lean/$module.olean" ] ||
      setup_error "the SD41 build produced no object for $module" "$(tail -n 30 "$log")"
  done
}

build_driver() {
  case "$label" in
    SD28 | SD29 | SD30) return 0 ;;
    SD41)
      sd41_build_public_modules
      return 0 ;;
  esac
  prepare_link
  local source="$tmp/StopDrainContract.lean" cfile="$tmp/StopDrainContract.c"
  case "$label" in
    SD4N)
      channel_source
      source="$tmp/StopDrainChannel.lean"
      cfile="$tmp/StopDrainChannel.c" ;;
    SD23)
      spawn_source
      source="$tmp/StopDrainSpawn.lean"
      cfile="$tmp/StopDrainSpawn.c" ;;
    SD24 | SD26 | SD44)
      serve_source
      source="$tmp/StopDrainServe.lean"
      cfile="$tmp/StopDrainServe.c" ;;
    SD46 | SD47)
      foreign_source
      source="$tmp/StopDrainForeign.lean"
      cfile="$tmp/StopDrainForeign.c" ;;
    SD27)
      join_source
      source="$tmp/StopDrainJoin.lean"
      cfile="$tmp/StopDrainJoin.c" ;;
    SD25E)
      drain_control_source
      source="$tmp/StopDrainDrain.lean"
      cfile="$tmp/StopDrainDrain.c" ;;
    SD18TO)
      if ctx_has_identity_helper; then
        to_source_new
      else
        to_source_old
      fi
      source="$tmp/StopDrainTo.lean"
      cfile="$tmp/StopDrainTo.c" ;;
    SD8S | SD8T | SD13 | SD14 | SD18 | SD21)
      capability_source
      source="$tmp/StopDrainCapability.lean"
      cfile="$tmp/StopDrainCapability.c" ;;
    SD11 | SD12 | SD15 | SD17 | SD45)
      pinned_source
      source="$tmp/StopDrainPinned.lean"
      cfile="$tmp/StopDrainPinned.c" ;;
    SD18T | SD18TN | SD43)
      tcp_source
      source="$tmp/StopDrainTcp.lean"
      cfile="$tmp/StopDrainTcp.c" ;;
    SD42)
      sd42_source
      source="$tmp/StopDrainOwnerProvenance.lean"
      cfile="$tmp/StopDrainOwnerProvenance.c" ;;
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
# closed result rather than `ok`. Each pair records its own completion count when its run returns, so the two
# distinct closes must finish exactly once each. The common prelude is emitted for either selector; each
# scenario's own declarations and entry point are emitted only for its selector, so SD18T's caller names only
# public interfaces that a revision without the owner-stop capability and the typed admission already provides.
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
LEAN

  case "$label" in
    SD18T)
      # The close-arbitration caller needs only the public carrier loop, the pinned client and the executor,
      # so it is kept free of the capability and typed-admission declarations that a revision predating the
      # owner-stop capability does not have.
      cat >>"$tmp/StopDrainTcp.lean" <<'LEAN'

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
      -- Each close's completion increments this counter once; it is read as soon as the run returns so the
      -- count belongs to the same observation point as the outcome cells beside it.
      let un ← u.n.atomically do pure (← get)
      let c2 ← LeanIn.Runtime.runOn lp e (LeanIn.Net.Tcp.PinnedClient.connect addr)
      match c2 with
      | .error err => return s!"connect1=ok|connect2=error:{kindWord err}"
      | .ok pc2 =>
        let g ← LeanIn.Runtime.runOn lp e
          (closeStep e pc2 (LeanIn.Task.Item.ofAction e.stop))
        let gn ← g.n.atomically do pure (← get)
        let ua ← u.a.atomically do pure ((← get).getD "none")
        let ub ← u.b.atomically do pure ((← get).getD "none")
        let ga ← g.a.atomically do pure ((← get).getD "none")
        let gb ← g.b.atomically do pure ((← get).getD "none")
        return s!"connect1=ok|connect2=ok|ungatedA={ua}|ungatedB={ub}|ungatedSettles={un}|gatedA={ga}|gatedB={gb}|gatedSettles={gn}"
  IO.println s!"sd|scenario=SD18T|{line}|done=1"
  return 0

private def runGuarded (name : String) (act : IO UInt32) : IO UInt32 := do
  try
    act
  catch _ =>
    IO.println s!"sd|error|{name}"
    return 2

public def main (args : List String) : IO UInt32 := do
  match args with
  | "SD18T" :: port :: _ =>
      match port.toNat? with
      | some n => runGuarded "SD18T" (runSD18T (UInt16.ofNat n))
      | none =>
          IO.println "sd|error|bad-port"
          return 2
  | _ =>
      IO.println "sd|usage=SD18T <port>"
      return 2
LEAN
      ;;
    SD18TN)
      # This caller needs the extended `Ctx.at` and the typed admission, so it is compiled on its own and is
      # prerequisite-blocked on a revision that has neither.
      cat >>"$tmp/StopDrainTcp.lean" <<'LEAN'

/-- SD18TN — a follower that registered with its own capability must receive the leader's exact result even
when the leader's otherwise-valid context carries `ownerStop := none`. -/
private def runSD18TN (port : UInt16) : IO UInt32 := do
  let e ← Sched.Executor.newMetered Item 256 1
  let addr := LeanIn.Runtime.loopback port
  let line ← LeanIn.Runtime.withCarrierLoop fun lp => do
    match ← LeanIn.Runtime.runOn lp e (LeanIn.Net.Tcp.PinnedClient.connect addr) with
    | .error err => return s!"connect=error:{kindWord err}"
    | .ok pc =>
      let leaderCell ← Std.Mutex.new (none : Option (Except LeanIn.Net.Error Unit))
      let followerCell ← Std.Mutex.new (none : Option (Except LeanIn.Net.Error Unit))
      let secondCell ← Std.Mutex.new (none : Option (Except LeanIn.Net.Error Unit))
      let secondNowCell ← Std.Mutex.new (none : Option String)
      let leaderAtSecondCell ← Std.Mutex.new (none : Option String)
      let stopAtSecondCell ← Std.Mutex.new false
      let settles ← Std.Mutex.new (0 : Nat)
      let added ← Std.Mutex.new (0 : Nat)
      let prog : LeanIn.Task.Async Unit := do
        let sig ← LeanIn.Task.Async.ofIO (LeanIn.Task.Join.new : IO (LeanIn.Task.Join Unit))
        let sigToken ← LeanIn.Task.Async.ofIO LeanIn.Task.Cancel.new
        let followerDone (r : Except LeanIn.Net.Error Unit) (_ : LeanIn.Task.Ctx) : IO Unit := do
          followerCell.atomically do set (some r)
          settles.atomically do modify (fun n => n + 1)
          let _ ← LeanIn.Task.Join.resolveFirst? sig (LeanIn.Runtime.sharedPush e) ()
          pure ()
        -- One follower close with the runtime context: it carries this executor's owner-stop capability, so it
        -- parks on its own registration while the leader's native close is in flight.
        let fCancel ← LeanIn.Task.Async.ofIO LeanIn.Task.Cancel.new
        let fItem ← LeanIn.Task.Async.ofIO (pure (LeanIn.Task.Item.ofIndexed (some fCancel)
          (fun i => LeanIn.Runtime.fired fCancel e (LeanIn.Net.Tcp.PinnedClient.close pc) followerDone i)))
        LeanIn.Task.Async.ofIO (e.spawn fItem)
        -- The leader's context: the live executor token, the live worker route table, the live shared route
        -- with its typed admission, the live foreign-safe owner-wake table and the local context, with only the
        -- owner-stop capability absent.
        let cancel ← LeanIn.Task.Async.ofIO LeanIn.Task.Cancel.new
        let table : Nat → Item → BaseIO Unit := fun i it => (e.route i).enqueue it
        let ownerWake : Nat → Item → BaseIO Sched.Executor.PinnedAdmission :=
          fun i it => Sched.Executor.tryPushPinnedRaw e i it
        let admitted : Item → BaseIO Sched.Executor.PinnedAdmission :=
          fun it => Sched.Executor.tryPushInjectRaw e it
        let ctx : LeanIn.Task.Ctx :=
          LeanIn.Task.Ctx.at cancel table (LeanIn.Runtime.sharedPush e) ownerWake
            (Sched.Executor.ownerToken e) ({} : LeanIn.Task.Local) 0 (some admitted) (none)
            (LeanIn.Runtime.ownerIdentities e)
        let leaderDone (r : Except LeanIn.Net.Error Unit) (_ : LeanIn.Task.Ctx) : IO Unit :=
          leaderCell.atomically do set (some r)
        -- Start the leader close under the capability-less context and let it run in flight.
        LeanIn.Task.Async.ofIO ((LeanIn.Net.Tcp.PinnedClient.close pc).step leaderDone ctx)
        -- A second owner-bearing close with neither a capability nor the typed admission, while the leader is in
        -- flight: it must be refused locally before it inserts or parks a close waiter, so its Unit route is
        -- never given a settlement.
        let cancel2 ← monadLift (show IO LeanIn.Task.Cancel from LeanIn.Task.Cancel.new)
        let ctx2 : LeanIn.Task.Ctx :=
          LeanIn.Task.Ctx.at cancel2 table (LeanIn.Runtime.sharedPush e) ownerWake
            (Sched.Executor.ownerToken e) ({} : LeanIn.Task.Local) 0 (none) (none)
            (LeanIn.Runtime.ownerIdentities e)
        let secondDone (r : Except LeanIn.Net.Error Unit) (_ : LeanIn.Task.Ctx) : IO Unit :=
          secondCell.atomically do set (some r)
        LeanIn.Task.Async.ofIO ((LeanIn.Net.Tcp.PinnedClient.close pc).step secondDone ctx2)
        -- The public state at the instant the second close returned: a local refusal settles synchronously,
        -- before the leader's native completion can produce its result.
        LeanIn.Task.Async.ofIO (do
          let now ← secondCell.atomically do pure ((← get).map words)
          let atLeader ← leaderCell.atomically do pure ((← get).map words)
          let stopNow ← e.isStopping
          secondNowCell.atomically do set (some (now.getD "none"))
          leaderAtSecondCell.atomically do set (some (atLeader.getD "none"))
          stopAtSecondCell.atomically do set stopNow)
        let _ ← LeanIn.Task.Async.await (show LeanIn.Task.Task Unit from ⟨sig, sigToken⟩)
        LeanIn.Task.Async.ofIO (added.atomically do modify (fun n => n + 1))
      let _ ← LeanIn.Runtime.runOn lp e prog
      let l ← leaderCell.atomically do pure ((← get).map words)
      let f ← followerCell.atomically do pure ((← get).map words)
      let sec ← secondCell.atomically do pure ((← get).map words)
      let secNow ← secondNowCell.atomically do pure ((← get).getD "none")
      let atLeader ← leaderAtSecondCell.atomically do pure ((← get).getD "none")
      let stopAtSecond ← stopAtSecondCell.atomically do pure (← get)
      let n ← settles.atomically do pure (← get)
      let a ← added.atomically do pure (← get)
      let stopText := if stopAtSecond then "1" else "0"
      let phaseOne :=
        s!"connect=ok|leader={l.getD "none"}|follower={f.getD "none"}|followerSettles={n}" ++
        s!"|second={sec.getD "none"}|secondNow={secNow}|leaderAtSecond={atLeader}" ++
        s!"|stoppingAtSecond={stopText}|programRuns={a}"
      -- **SD18TNC**, inside the same selector: the typed-sidecar, capability-less follower that parked is
      -- cancelled before the leader's otherwise-identical live follower is refused. A second connection carries a
      -- typed-sidecar leader with two typed-sidecar followers; the leader's result delivery answers `refused` once
      -- admission closes, and the refused route's fallback is fired through the item's own token gate at the
      -- follower's worker. The cancelled follower must run no continuation; the live control must receive exactly
      -- `.error .closed`. Neither follower settles at its own step, which is the staged park.
      match ← LeanIn.Runtime.runOn lp e (LeanIn.Net.Tcp.PinnedClient.connect addr) with
      | .error err =>
          return phaseOne ++
            s!"|ncConnect=error:{kindWord err}|ncLeader=none|ncCanceledTerminal=none" ++
            s!"|ncCanceledContinuations=0|ncLiveTerminal=none|ncLiveContinuations=0" ++
            s!"|ncParkedBeforeStop=0|ncStopping=0"
      | .ok pc2 =>
        let ncLeaderCell ← Std.Mutex.new (none : Option (Except LeanIn.Net.Error Unit))
        let ncCanceledCell ← Std.Mutex.new (none : Option (Except LeanIn.Net.Error Unit))
        let ncLiveCell ← Std.Mutex.new (none : Option (Except LeanIn.Net.Error Unit))
        let ncCanceledCount ← Std.Mutex.new (0 : Nat)
        let ncLiveCount ← Std.Mutex.new (0 : Nat)
        let ncParked ← Std.Mutex.new false
        let ncSignal ← LeanIn.Task.Join.new (α := Unit)
        let ncSignalToken ← LeanIn.Task.Cancel.new
        let table : Nat → Item → BaseIO Unit := fun i it => (e.route i).enqueue it
        let ownerWake : Nat → Item → BaseIO Sched.Executor.PinnedAdmission :=
          fun i it => Sched.Executor.tryPushPinnedRaw e i it
        let admitted : Item → BaseIO Sched.Executor.PinnedAdmission :=
          fun it => Sched.Executor.tryPushInjectRaw e it
        let typedCtx (cancel : LeanIn.Task.Cancel) : LeanIn.Task.Ctx :=
          LeanIn.Task.Ctx.at cancel table (LeanIn.Runtime.sharedPush e) ownerWake
            (Sched.Executor.ownerToken e) ({} : LeanIn.Task.Local) 0 (some admitted) (none)
            (LeanIn.Runtime.ownerIdentities e)
        let ncWake : Item → BaseIO Unit := fun it =>
          Sched.Executor.pushPinnedOwnerRaw e 0 (LeanIn.Task.Item.sendable it).val
        let follower (cancel : LeanIn.Task.Cancel)
            (cell : Std.Mutex (Option (Except LeanIn.Net.Error Unit)))
            (count : Std.Mutex Nat) : IO Unit :=
          (LeanIn.Net.Tcp.PinnedClient.close pc2).step
            (fun r (_ : LeanIn.Task.Ctx) => do
              cell.atomically do set (some r)
              count.atomically do modify (fun k => k + 1)
              let _ ← LeanIn.Task.Join.resolveFirst? ncSignal ncWake ()
              pure ())
            (typedCtx cancel)
        let ncProg : LeanIn.Task.Async Unit := do
          let leaderCancel ← LeanIn.Task.Async.ofIO LeanIn.Task.Cancel.new
          LeanIn.Task.Async.ofIO ((LeanIn.Net.Tcp.PinnedClient.close pc2).step
            (fun r (_ : LeanIn.Task.Ctx) => ncLeaderCell.atomically do set (some r))
            (typedCtx leaderCancel))
          let canceledCancel ← LeanIn.Task.Async.ofIO LeanIn.Task.Cancel.new
          let liveCancel ← LeanIn.Task.Async.ofIO LeanIn.Task.Cancel.new
          LeanIn.Task.Async.ofIO (follower canceledCancel ncCanceledCell ncCanceledCount)
          LeanIn.Task.Async.ofIO (follower liveCancel ncLiveCell ncLiveCount)
          LeanIn.Task.Async.ofIO do
            let c ← ncCanceledCount.atomically do pure (← get)
            let l ← ncLiveCount.atomically do pure (← get)
            ncParked.atomically do set (c == 0 && l == 0)
          LeanIn.Task.Async.ofIO (BaseIO.toIO (LeanIn.Task.Cancel.set canceledCancel))
          LeanIn.Task.Async.ofIO e.stop
          let _ ← LeanIn.Task.Async.await (show LeanIn.Task.Task Unit from ⟨ncSignal, ncSignalToken⟩)
          pure ()
        let _ ← LeanIn.Runtime.runOn lp e ncProg
        let ncL ← ncLeaderCell.atomically do pure ((← get).map words)
        let ncC ← ncCanceledCell.atomically do pure ((← get).map words)
        let ncLv ← ncLiveCell.atomically do pure ((← get).map words)
        let ncCC ← ncCanceledCount.atomically do pure (← get)
        let ncLC ← ncLiveCount.atomically do pure (← get)
        let ncPk ← ncParked.atomically do pure (← get)
        let ncSt ← e.isStopping
        return phaseOne ++
          s!"|ncConnect=ok|ncLeader={ncL.getD "none"}|ncCanceledTerminal={ncC.getD "none"}" ++
          s!"|ncCanceledContinuations={ncCC}|ncLiveTerminal={ncLv.getD "none"}" ++
          s!"|ncLiveContinuations={ncLC}|ncParkedBeforeStop={if ncPk then "1" else "0"}" ++
          s!"|ncStopping={if ncSt then "1" else "0"}"
  IO.println s!"sd|scenario=SD18TN|{line}|done=1"
  return 0

private def runGuarded (name : String) (act : IO UInt32) : IO UInt32 := do
  try
    act
  catch _ =>
    IO.println s!"sd|error|{name}"
    return 2

public def main (args : List String) : IO UInt32 := do
  match args with
  | "SD18TN" :: port :: _ =>
      match port.toNat? with
      | some n => runGuarded "SD18TN" (runSD18TN (UInt16.ofNat n))
      | none =>
          IO.println "sd|error|bad-port"
          return 2
  | _ =>
      IO.println "sd|usage=SD18TN <port>"
      return 2
LEAN
      ;;
    SD43)
      # The carrier-driven close settlement caller. A real worker-0 carrier runs the connect and queues
      # closeB (LIFO slot), closeA (ring) and the stop-gate (ring) before any is taken, so the gate stops the
      # executor while both closes park. It never awaits a close barrier, so a lost settlement returns from
      # Carriers.join and leaves the outcome cell empty instead of hanging.
      cat >>"$tmp/StopDrainTcp.lean" <<'LEAN'

private structure PairResult where
  connect : String
  a : String
  b : String
  settles : Nat

private structure CapResult where
  connect : String
  leader : String
  follower : String
  leaderSettles : Nat
  followerSettles : Nat

private def mkCloseItem (e : Sched.Executor Item 256) (pc : LeanIn.Net.Tcp.PinnedClient)
    (finish : Except LeanIn.Net.Error Unit → LeanIn.Task.Ctx → IO Unit) : IO Item := do
  let cancel ← LeanIn.Task.Cancel.new
  pure (LeanIn.Task.Item.ofIndexed (some cancel)
    (fun i => LeanIn.Runtime.fired cancel e (LeanIn.Net.Tcp.PinnedClient.close pc) finish i))

private def rootItem (e : Sched.Executor Item 256) (cancel : LeanIn.Task.Cancel)
    (prog : LeanIn.Task.EAsync LeanIn.Net.Error Unit)
    (connectCell : Std.Mutex (Option String))
    (wake : IO Unit) : Item :=
  LeanIn.Task.Item.ofIndexed (some cancel)
    (fun i => LeanIn.Runtime.fired cancel e prog (fun r _ => do
      match r with
      | .ok () => pure ()
      | .error err => do
          connectCell.atomically do
            modify (fun o => match o with | some _ => o | none => some s!"error:{kindWord err}")
          wake
          e.stop) i)

private structure UObs where
  a : Std.Mutex (Option String)
  b : Std.Mutex (Option String)
  n : Std.Mutex Nat
  sig : LeanIn.Task.Join Unit
  token : LeanIn.Task.Cancel

private def uFinish (o : UObs) (slot : Std.Mutex (Option String))
    (r : Except LeanIn.Net.Error Unit) (ctx : LeanIn.Task.Ctx) : IO Unit := do
  slot.atomically do set (some (words r))
  let k ← o.n.atomically do
    let k ← get
    set (k + 1)
    pure (k + 1)
  if k == 2 then
    let _ ← LeanIn.Task.Join.resolveFirst? o.sig ctx.resume ()
    pure ()
  else pure ()

private def runSD43Ungated (port : UInt16) : IO PairResult := do
  let e ← Sched.Executor.newMetered Item 256 1
  let addr := LeanIn.Runtime.loopback port
  let connCell ← Std.Mutex.new (none : Option String)
  let aOut ← Std.Mutex.new (none : Option String)
  let bOut ← Std.Mutex.new (none : Option String)
  let nOut ← Std.Mutex.new (0 : Nat)
  let _ ← LeanIn.Runtime.withCarrierLoop fun lp => do
    match ← LeanIn.Runtime.runOn lp e (LeanIn.Net.Tcp.PinnedClient.connect addr) with
    | .error err =>
        connCell.atomically do set (some s!"error:{kindWord err}")
        pure ()
    | .ok pc =>
        connCell.atomically do set (some "ok")
        let a ← Std.Mutex.new (none : Option String)
        let b ← Std.Mutex.new (none : Option String)
        let n ← Std.Mutex.new (0 : Nat)
        let sig ← LeanIn.Task.Join.new (α := Unit)
        let token ← LeanIn.Task.Cancel.new
        let o : UObs := { a := a, b := b, n := n, sig := sig, token := token }
        let prog : LeanIn.Task.Async Unit := do
          let ca ← LeanIn.Task.Async.ofIO LeanIn.Task.Cancel.new
          let cb ← LeanIn.Task.Async.ofIO LeanIn.Task.Cancel.new
          let itemA ← LeanIn.Task.Async.ofIO (pure (LeanIn.Task.Item.ofIndexed (some ca)
            (fun i => LeanIn.Runtime.fired ca e (LeanIn.Net.Tcp.PinnedClient.close pc)
              (fun r ctx => uFinish o o.a r ctx) i)))
          let itemB ← LeanIn.Task.Async.ofIO (pure (LeanIn.Task.Item.ofIndexed (some cb)
            (fun i => LeanIn.Runtime.fired cb e (LeanIn.Net.Tcp.PinnedClient.close pc)
              (fun r ctx => uFinish o o.b r ctx) i)))
          LeanIn.Task.Async.ofIO (e.submit itemA)
          LeanIn.Task.Async.ofIO (e.submit (LeanIn.Task.Item.ofAction (pure ())))
          LeanIn.Task.Async.ofIO (e.spawn itemB)
          let _ ← LeanIn.Task.Async.await (show LeanIn.Task.Task Unit from ⟨o.sig, o.token⟩)
          pure ()
        let _ ← LeanIn.Runtime.runOn lp e prog
        let na ← o.a.atomically do pure (← get)
        let nb ← o.b.atomically do pure (← get)
        let nn ← o.n.atomically do pure (← get)
        aOut.atomically do set na
        bOut.atomically do set nb
        nOut.atomically do set nn
        pure ()
  let conn ← connCell.atomically do pure ((← get).getD "none")
  let a ← aOut.atomically do pure ((← get).getD "none")
  let b ← bOut.atomically do pure ((← get).getD "none")
  let n ← nOut.atomically do pure (← get)
  pure { connect := conn, a := a, b := b, settles := n }

private def runSD43Gated (port : UInt16) : IO PairResult := do
  let e ← Sched.Executor.newMetered Item 256 1
  let addr := LeanIn.Runtime.loopback port
  let connectCell ← Std.Mutex.new (none : Option String)
  let aCell ← Std.Mutex.new (none : Option String)
  let bCell ← Std.Mutex.new (none : Option String)
  let nCell ← Std.Mutex.new (0 : Nat)
  let finish (slot : Std.Mutex (Option String)) (r : Except LeanIn.Net.Error Unit)
      (_ : LeanIn.Task.Ctx) : IO Unit := do
    slot.atomically do set (some (words r))
    nCell.atomically do modify (fun k => k + 1)
  let cancel ← LeanIn.Task.Cancel.new
  let prog : LeanIn.Task.EAsync LeanIn.Net.Error Unit := do
    let pc ← LeanIn.Net.Tcp.PinnedClient.connect addr
    let _ ← LeanIn.Task.EAsync.ofAsync (LeanIn.Task.Async.ofIO (connectCell.atomically do set (some "ok")))
    let _ ← LeanIn.Task.EAsync.ofAsync (LeanIn.Task.Async.ofIO do
      let itemA ← mkCloseItem e pc (finish aCell)
      let itemB ← mkCloseItem e pc (finish bCell)
      e.submit itemA
      e.submit (LeanIn.Task.Item.ofAction e.stop)
      e.spawn itemB)
    pure ()
  e.pushPinnedRaw 0 (rootItem e cancel prog connectCell (pure ()))
  let carriers ← LeanIn.Runtime.startCarriers e 1
  carriers.join
  let conn ← connectCell.atomically do pure ((← get).getD "none")
  let a ← aCell.atomically do pure ((← get).getD "none")
  let b ← bCell.atomically do pure ((← get).getD "none")
  let n ← nCell.atomically do pure (← get)
  pure { connect := conn, a := a, b := b, settles := n }

private def runSD43Cap (port : UInt16) : IO CapResult := do
  let e ← Sched.Executor.newMetered Item 256 1
  let addr := LeanIn.Runtime.loopback port
  let connectCell ← Std.Mutex.new (none : Option String)
  let leaderCell ← Std.Mutex.new (none : Option String)
  let followerCell ← Std.Mutex.new (none : Option String)
  let leaderN ← Std.Mutex.new (0 : Nat)
  let followerN ← Std.Mutex.new (0 : Nat)
  let finishLeader (r : Except LeanIn.Net.Error Unit) (_ : LeanIn.Task.Ctx) : IO Unit := do
    leaderCell.atomically do set (some (words r))
    leaderN.atomically do modify (fun k => k + 1)
  let finishFollower (r : Except LeanIn.Net.Error Unit) (_ : LeanIn.Task.Ctx) : IO Unit := do
    followerCell.atomically do set (some (words r))
    followerN.atomically do modify (fun k => k + 1)
  let cancel ← LeanIn.Task.Cancel.new
  let prog : LeanIn.Task.EAsync LeanIn.Net.Error Unit := do
    let pc ← LeanIn.Net.Tcp.PinnedClient.connect addr
    let _ ← LeanIn.Task.EAsync.ofAsync (LeanIn.Task.Async.ofIO (connectCell.atomically do set (some "ok")))
    let _ ← LeanIn.Task.EAsync.ofAsync (LeanIn.Task.Async.ofIO do
      let fItem ← mkCloseItem e pc finishFollower
      let leaderCancel ← LeanIn.Task.Cancel.new
      let table : Nat → Item → BaseIO Unit := fun i it => (e.route i).enqueue it
      let ownerWake : Nat → Item → BaseIO Sched.Executor.PinnedAdmission :=
        fun i it => Sched.Executor.tryPushPinnedRaw e i it
      let admitted : Item → BaseIO Sched.Executor.PinnedAdmission :=
        fun it => Sched.Executor.tryPushInjectRaw e it
      let capLessCtx : LeanIn.Task.Ctx :=
        LeanIn.Task.Ctx.at leaderCancel table (LeanIn.Runtime.sharedPush e) ownerWake
          (Sched.Executor.ownerToken e) ({} : LeanIn.Task.Local) 0 (some admitted) (none)
          (LeanIn.Runtime.ownerIdentities e)
      let leaderItem := LeanIn.Task.Item.ofIndexed (some leaderCancel)
        (fun _ => (LeanIn.Net.Tcp.PinnedClient.close pc).step finishLeader capLessCtx)
      e.spawn leaderItem
      e.submit fItem
      e.submit (LeanIn.Task.Item.ofAction e.stop))
    pure ()
  e.pushPinnedRaw 0 (rootItem e cancel prog connectCell (pure ()))
  let carriers ← LeanIn.Runtime.startCarriers e 1
  carriers.join
  let conn ← connectCell.atomically do pure ((← get).getD "none")
  let leader ← leaderCell.atomically do pure ((← get).getD "none")
  let follower ← followerCell.atomically do pure ((← get).getD "none")
  let ln ← leaderN.atomically do pure (← get)
  let fn ← followerN.atomically do pure (← get)
  pure { connect := conn, leader := leader, follower := follower,
         leaderSettles := ln, followerSettles := fn }

private def runSD43 (port : UInt16) : IO UInt32 := do
  let u ← runSD43Ungated port
  let g ← runSD43Gated port
  let c ← runSD43Cap port
  IO.println
    (s!"sd|scenario=SD43|connect1={u.connect}|ungatedA={u.a}|ungatedB={u.b}" ++
     s!"|ungatedSettles={u.settles}|connect2={g.connect}|gatedA={g.a}|gatedB={g.b}" ++
     s!"|gatedSettles={g.settles}|connect3={c.connect}|capLeader={c.leader}" ++
     s!"|capFollower={c.follower}|capLeaderSettles={c.leaderSettles}" ++
     s!"|capFollowerSettles={c.followerSettles}|done=1")
  return 0

private def runGuarded (name : String) (act : IO UInt32) : IO UInt32 := do
  try
    act
  catch _ =>
    IO.println s!"sd|error|{name}"
    return 2

public def main (args : List String) : IO UInt32 := do
  match args with
  | "SD43" :: port :: _ =>
      match port.toNat? with
      | some n => runGuarded "SD43" (runSD43 (UInt16.ofNat n))
      | none =>
          IO.println "sd|error|bad-port"
          return 2
  | _ =>
      IO.println "sd|usage=SD43 <port>"
      return 2
LEAN
      ;;
  esac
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
# and holds them open until this invocation ends. SD18TN makes two (phase 1, SD18TNC) and SD18TO one; a selector that
# makes fewer leaves the peer waiting on the next accept and the runner retires it.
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
    while len(conns) < 3:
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

# The loopback client peer for the stopped-root `serveShared` cases. It opens the accepted connection, reads it to
# the server's close, waits for the fixture's stop flag (SD24 only) before opening the refused connection, waits
# for the serving call's return flag, and then attempts one more connect to read whether the route closed its
# listener. Both flag waits are handshakes with the caller, not outcome measurements; a missing flag is a nonzero
# exit the runner reports as a setup error.
serve_client_source() {
  cat >"$tmp/sdc-serve-client.py" <<'PY'
import os
import socket
import sys
import time

mode, port, stop_flag, served_flag, result_path = sys.argv[1:6]
port = int(port)


def connect():
    s = socket.create_connection(("127.0.0.1", port), timeout=30)
    s.settimeout(30)
    return s


def read_to_close(s):
    try:
        while True:
            chunk = s.recv(4096)
            if not chunk:
                return "closed"
    except socket.timeout:
        return "timeout"
    except OSError:
        return "closed"


def wait_flag(path):
    deadline = time.time() + 20
    while time.time() < deadline:
        if os.path.exists(path):
            return True
        time.sleep(0.01)
    return False


first = "none"
second = "none"
third = "none"
released = 1
c1 = connect()
if mode == "SD27":
    # The peer's byte is what the synthetic shared-route read completes on; the stoppable step must not consume it.
    try:
        c1.sendall(b"x")
    except OSError:
        pass
    first = read_to_close(c1)
if mode == "SD26":
    first = read_to_close(c1)
if mode == "SD44":
    if not wait_flag(stop_flag):
        sys.exit(3)
    try:
        c1.sendall(b"x")
    except OSError:
        pass
    first = read_to_close(c1)
if mode != "SD27" and not wait_flag(stop_flag):
    sys.exit(3)
if mode == "SD24":
    c2 = connect()
    # The accepted connection's peer I/O: on a tree that accepts this root, the byte lets that body finish; on the
    # contracted tree the root is refused and the byte is sent to a closing socket, so its failure is ignored.
    try:
        c2.sendall(b"x")
    except OSError:
        pass
    second = read_to_close(c2)
    # The serve-return marker, read at the release instant: the serving call must still be pending on the prior
    # accepted body, which this byte releases through its accepted connection.
    released = 0 if os.path.exists(served_flag) else 1
    try:
        c1.sendall(b"r")
    except OSError:
        pass
if not wait_flag(served_flag):
    sys.exit(4)
if mode == "SD24":
    first = read_to_close(c1)
try:
    c3 = connect()
    third = "open"
    c3.close()
except ConnectionRefusedError:
    third = "refused"
except OSError:
    third = "error"
if mode == "SD24":
    line = "client|first=%s|second=%s|third=%s|releasedBeforeServed=%d\n" % (first, second, third, released)
else:
    line = "client|first=%s|second=%s|third=%s\n" % (first, second, third)
with open(result_path, "w") as f:
    f.write(line)
PY
}

scenario_record() {
  local log="$1" n
  n="$(grep -c "^sd|scenario=$label|.*|done=1$" "$log" || true)"
  [ "$n" -eq 1 ] ||
    setup_error "$label produced $n complete records, not exactly one" "$(tail -n 30 "$log")"
  grep "^sd|scenario=$label|.*|done=1$" "$log" | head -n 1
}

run_serve_scenario() {
  local log="$tmp/$label.log" client_log="$tmp/$label.client.log" stop="$tmp/$label.stop" \
    served="$tmp/$label.served" result="$tmp/$label.client" port rc crc ready
  rm -f "$stop" "$served" "$result"
  timeout "$watchdog" "$driver" "$label" "$stop" "$served" >"$log" 2>&1 &
  driver_pid=$!
  ready="$(wait_for_ready "$log")"
  case "$?" in
    0) ;;
    1) setup_error "the caller exited before announcing its route address" "$(tail -n 30 "$log")" ;;
    *) setup_error "the caller did not announce its route address" "$(tail -n 30 "$log")" ;;
  esac
  port="$(printf '%s' "$ready" | sed -n 's/^.*addr=127\.0\.0\.1:\([0-9][0-9]*\)$/\1/p')"
  is_nat "$port" || setup_error "the announced route address is malformed" "$ready"
  serve_client_source
  python3 "$tmp/sdc-serve-client.py" "$label" "$port" "$stop" "$served" "$result" \
    >"$client_log" 2>&1 &
  peer_pid=$!
  wait "$driver_pid"
  rc=$?
  driver_pid=""
  wait "$peer_pid"
  crc=$?
  peer_pid=""
  if [ "$rc" -eq 124 ]; then
    printf 'stop-drain-contract: SETUP ERROR: %s: the serving route did not return within %ss — a bounded invocation, never the scenario'"'"'s own Then\n' \
      "$label" "$watchdog" >&2
    exit 2
  fi
  [ "$rc" -eq 0 ] || setup_error "the caller exited $rc before producing a record" "$(tail -n 30 "$log")"
  grep -q '^sd|error|' "$log" && setup_error "the caller reported an error" "$(grep '^sd|error|' "$log")"
  [ "$crc" -eq 0 ] ||
    setup_error "the loopback client peer exited $crc" "$(tail -n 20 "$client_log")"
  [ -s "$result" ] ||
    setup_error "the loopback client peer recorded no connection outcomes" "$(tail -n 20 "$client_log")"
  client_record="$(head -n 1 "$result")"
  scenario_record "$log"
}

# The silent loopback peer for the foreign-stop selectors: it opens the declared number of connections and holds
# them open without sending any bytes until the runner retires it. Its result is only the connection count and
# the zero-sent observation; no byte or close outcome decides the scenario.
foreign_peer_source() {
  cat >"$tmp/sdc-silent-peer.py" <<'PY'
import socket
import sys
import time

port = int(sys.argv[1])
count = int(sys.argv[2])
result = sys.argv[3]
conns = []
for _ in range(count):
    s = socket.create_connection(("127.0.0.1", port), timeout=60)
    s.settimeout(60)
    conns.append(s)
with open(result, "w") as f:
    f.write("peer|connected=%d|sent=0\n" % len(conns))
while True:
    time.sleep(3600)
PY
}

# sd46_record_fields <line> — exact SD46 shape: field order, closed vocabularies, decimal counters and done=1.
sd46_record_fields() {
  local line="$1" i key
  local -a toks keys
  IFS='|' read -r -a toks <<< "$line"
  [ "${#toks[@]}" -eq 24 ] || return 1
  [ "${toks[0]}" = "sd" ] || return 1
  [ "${toks[1]}" = "scenario=SD46" ] || return 1
  keys=(stop stopErrorKind stopErrorText rawSettled rawErrorKind rawErrorText rawLiveBefore rawLiveAfter \
    directSettled directErrorKind directErrorText directLiveBefore directLiveAfter postRawAdmission \
    postRawErrorKind postRawLive postDirectAdmission postDirectErrorKind postDirectLive cleanupClose steward done)
  for i in "${!keys[@]}"; do
    key="${keys[$i]}"
    case "${toks[$((i + 2))]}" in
      "$key="?*) : ;;
      *) return 1 ;;
    esac
  done
  case "$(field "$line" stop)" in ok | error) ;; *) return 1 ;; esac
  case "$(field "$line" stopErrorKind)" in userError | other | -) ;; *) return 1 ;; esac
  case "$(field "$line" rawErrorKind)" in userError | other | -) ;; *) return 1 ;; esac
  case "$(field "$line" directErrorKind)" in userError | other | -) ;; *) return 1 ;; esac
  case "$(field "$line" postRawAdmission)" in refused | accepted) ;; *) return 1 ;; esac
  case "$(field "$line" postDirectAdmission)" in refused | accepted) ;; *) return 1 ;; esac
  case "$(field "$line" postRawErrorKind)" in userError | other | -) ;; *) return 1 ;; esac
  case "$(field "$line" postDirectErrorKind)" in userError | other | -) ;; *) return 1 ;; esac
  case "$(field "$line" cleanupClose)" in 0 | 1) ;; *) return 1 ;; esac
  case "$(field "$line" done)" in 1) ;; *) return 1 ;; esac
  for key in rawSettled rawLiveBefore rawLiveAfter directSettled directLiveBefore directLiveAfter \
      postRawLive postDirectLive; do
    is_nat "$(field "$line" "$key")" || return 1
  done
  return 0
}

# sd47_record_fields <line> — exact SD47 shape: field order, closed vocabularies, decimal counters and done=1.
sd47_record_fields() {
  local line="$1" i key
  local -a toks keys
  IFS='|' read -r -a toks <<< "$line"
  [ "${#toks[@]}" -eq 17 ] || return 1
  [ "${toks[0]}" = "sd" ] || return 1
  [ "${toks[1]}" = "scenario=SD47" ] || return 1
  keys=(stop stopErrorKind stopErrorText rawAInvoked rawBInvoked rawOrder directSettled directErrorKind \
    directErrorText rawLiveBefore rawLiveAfter directLiveBefore directLiveAfter steward done)
  for i in "${!keys[@]}"; do
    key="${keys[$i]}"
    case "${toks[$((i + 2))]}" in
      "$key="?*) : ;;
      *) return 1 ;;
    esac
  done
  case "$(field "$line" stop)" in ok | error) ;; *) return 1 ;; esac
  case "$(field "$line" stopErrorKind)" in userError | other | -) ;; *) return 1 ;; esac
  case "$(field "$line" rawAInvoked)" in 0 | 1) ;; *) return 1 ;; esac
  case "$(field "$line" rawBInvoked)" in 0 | 1) ;; *) return 1 ;; esac
  case "$(field "$line" rawOrder)" in A-first | B-first | -) ;; *) return 1 ;; esac
  case "$(field "$line" directErrorKind)" in userError | other | -) ;; *) return 1 ;; esac
  case "$(field "$line" done)" in 1) ;; *) return 1 ;; esac
  for key in directSettled rawLiveBefore rawLiveAfter directLiveBefore directLiveAfter; do
    is_nat "$(field "$line" "$key")" || return 1
  done
  return 0
}

# sd_foreign_stop_parser_control — both shape parsers on well-formed records and absent/repeated/reordered/
# malformed near misses that must be rejected as setup errors in the same invocation.
sd_foreign_stop_parser_control() {
  local sd46_valid='sd|scenario=SD46|stop=ok|stopErrorKind=-|stopErrorText=-|rawSettled=1|rawErrorKind=userError|rawErrorText=Io: the loop was stopped while a raw operation was outstanding|rawLiveBefore=1|rawLiveAfter=0|directSettled=1|directErrorKind=userError|directErrorText=Io: the loop was stopped while a raw operation was outstanding|directLiveBefore=1|directLiveAfter=0|postRawAdmission=refused|postRawErrorKind=userError|postRawLive=0|postDirectAdmission=refused|postDirectErrorKind=userError|postDirectLive=0|cleanupClose=1|steward=-|done=1'
  local sd47_valid='sd|scenario=SD47|stop=error|stopErrorKind=userError|stopErrorText=Io: raw drain: SD47_RAW_A; later teardown steps also failed: SD47_RAW_B|rawAInvoked=1|rawBInvoked=1|rawOrder=A-first|directSettled=1|directErrorKind=userError|directErrorText=Io: the loop was stopped while a raw operation was outstanding|rawLiveBefore=1|rawLiveAfter=0|directLiveBefore=1|directLiveAfter=0|steward=-|done=1'
  sd46_record_fields "$sd46_valid" ||
    setup_error "the SD46 record parser rejected a well-formed record"
  sd46_record_fields 'sd|scenario=SD46|stop=ok|stopErrorKind=-|stopErrorText=-|rawErrorKind=userError|rawErrorText=Io: the loop was stopped while a raw operation was outstanding|rawLiveBefore=1|rawLiveAfter=0|directSettled=1|directErrorKind=userError|directErrorText=Io: the loop was stopped while a raw operation was outstanding|directLiveBefore=1|directLiveAfter=0|postRawAdmission=refused|postRawErrorKind=userError|postRawLive=0|postDirectAdmission=refused|postDirectErrorKind=userError|postDirectLive=0|cleanupClose=1|steward=-|done=1' &&
    setup_error "the SD46 record parser accepted a record with no rawSettled field"
  sd46_record_fields 'sd|scenario=SD46|stop=ok|stop=ok|stopErrorKind=-|stopErrorText=-|rawSettled=1|rawErrorKind=userError|rawErrorText=Io: the loop was stopped while a raw operation was outstanding|rawLiveBefore=1|rawLiveAfter=0|directSettled=1|directErrorKind=userError|directErrorText=Io: the loop was stopped while a raw operation was outstanding|directLiveBefore=1|directLiveAfter=0|postRawAdmission=refused|postRawErrorKind=userError|postRawLive=0|postDirectAdmission=refused|postDirectErrorKind=userError|postDirectLive=0|cleanupClose=1|steward=-|done=1' &&
    setup_error "the SD46 record parser accepted a repeated field"
  sd46_record_fields 'sd|scenario=SD46|stopErrorKind=-|stop=ok|stopErrorText=-|rawSettled=1|rawErrorKind=userError|rawErrorText=Io: the loop was stopped while a raw operation was outstanding|rawLiveBefore=1|rawLiveAfter=0|directSettled=1|directErrorKind=userError|directErrorText=Io: the loop was stopped while a raw operation was outstanding|directLiveBefore=1|directLiveAfter=0|postRawAdmission=refused|postRawErrorKind=userError|postRawLive=0|postDirectAdmission=refused|postDirectErrorKind=userError|postDirectLive=0|cleanupClose=1|steward=-|done=1' &&
    setup_error "the SD46 record parser accepted reordered fields"
  sd46_record_fields 'sd|scenario=SD46|stop=maybe|stopErrorKind=-|stopErrorText=-|rawSettled=1|rawErrorKind=userError|rawErrorText=Io: the loop was stopped while a raw operation was outstanding|rawLiveBefore=1|rawLiveAfter=0|directSettled=1|directErrorKind=userError|directErrorText=Io: the loop was stopped while a raw operation was outstanding|directLiveBefore=1|directLiveAfter=0|postRawAdmission=refused|postRawErrorKind=userError|postRawLive=0|postDirectAdmission=refused|postDirectErrorKind=userError|postDirectLive=0|cleanupClose=1|steward=-|done=1' &&
    setup_error "the SD46 record parser accepted an unknown stop value"
  sd46_record_fields 'sd|scenario=SD46|stop=ok|stopErrorKind=-|stopErrorText=-|rawSettled=x|rawErrorKind=userError|rawErrorText=Io: the loop was stopped while a raw operation was outstanding|rawLiveBefore=1|rawLiveAfter=0|directSettled=1|directErrorKind=userError|directErrorText=Io: the loop was stopped while a raw operation was outstanding|directLiveBefore=1|directLiveAfter=0|postRawAdmission=refused|postRawErrorKind=userError|postRawLive=0|postDirectAdmission=refused|postDirectErrorKind=userError|postDirectLive=0|cleanupClose=1|steward=-|done=1' &&
    setup_error "the SD46 record parser accepted a non-numeric settlement count"
  sd46_record_fields 'sd|scenario=SD46|stop=ok|stopErrorKind=-|stopErrorText=-|rawSettled=1|rawErrorKind=userError|rawErrorText=Io: the loop was stopped while a raw operation was outstanding|rawLiveBefore=1|rawLiveAfter=0|directSettled=1|directErrorKind=userError|directErrorText=Io: the loop was stopped while a raw operation was outstanding|directLiveBefore=1|directLiveAfter=0|postRawAdmission=refused|postRawErrorKind=userError|postRawLive=0|postDirectAdmission=refused|postDirectErrorKind=userError|postDirectLive=0|cleanupClose=2|steward=-|done=1' &&
    setup_error "the SD46 record parser accepted an invalid cleanupClose value"
  sd46_record_fields 'sd|scenario=SD46|stop=ok|stopErrorKind=-|stopErrorText=-|rawSettled=1|rawErrorKind=userError|rawErrorText=Io: the loop was stopped while a raw operation was outstanding|rawLiveBefore=1|rawLiveAfter=0|directSettled=1|directErrorKind=userError|directErrorText=Io: the loop was stopped while a raw operation was outstanding|directLiveBefore=1|directLiveAfter=0|postRawAdmission=refused|postRawErrorKind=userError|postRawLive=0|postDirectAdmission=refused|postDirectErrorKind=userError|postDirectLive=0|cleanupClose=1|steward=-|done=0' &&
    setup_error "the SD46 record parser accepted a missing completion marker"
  sd47_record_fields "$sd47_valid" ||
    setup_error "the SD47 record parser rejected a well-formed record"
  sd47_record_fields 'sd|scenario=SD47|stop=error|stopErrorKind=userError|stopErrorText=Io: raw drain: SD47_RAW_A; later teardown steps also failed: SD47_RAW_B|rawAInvoked=1|rawBInvoked=1|directSettled=1|directErrorKind=userError|directErrorText=Io: the loop was stopped while a raw operation was outstanding|rawLiveBefore=1|rawLiveAfter=0|directLiveBefore=1|directLiveAfter=0|steward=-|done=1' &&
    setup_error "the SD47 record parser accepted a record with no rawOrder field"
  sd47_record_fields 'sd|scenario=SD47|stop=error|stop=error|stopErrorKind=userError|stopErrorText=Io: raw drain: SD47_RAW_A; later teardown steps also failed: SD47_RAW_B|rawAInvoked=1|rawBInvoked=1|rawOrder=A-first|directSettled=1|directErrorKind=userError|directErrorText=Io: the loop was stopped while a raw operation was outstanding|rawLiveBefore=1|rawLiveAfter=0|directLiveBefore=1|directLiveAfter=0|steward=-|done=1' &&
    setup_error "the SD47 record parser accepted a repeated field"
  sd47_record_fields 'sd|scenario=SD47|stopErrorKind=userError|stop=error|stopErrorText=Io: raw drain: SD47_RAW_A; later teardown steps also failed: SD47_RAW_B|rawAInvoked=1|rawBInvoked=1|rawOrder=A-first|directSettled=1|directErrorKind=userError|directErrorText=Io: the loop was stopped while a raw operation was outstanding|rawLiveBefore=1|rawLiveAfter=0|directLiveBefore=1|directLiveAfter=0|steward=-|done=1' &&
    setup_error "the SD47 record parser accepted reordered fields"
  sd47_record_fields 'sd|scenario=SD47|stop=error|stopErrorKind=userError|stopErrorText=Io: raw drain: SD47_RAW_A; later teardown steps also failed: SD47_RAW_B|rawAInvoked=1|rawBInvoked=1|rawOrder=C-first|directSettled=1|directErrorKind=userError|directErrorText=Io: the loop was stopped while a raw operation was outstanding|rawLiveBefore=1|rawLiveAfter=0|directLiveBefore=1|directLiveAfter=0|steward=-|done=1' &&
    setup_error "the SD47 record parser accepted an unknown rawOrder value"
  sd47_record_fields 'sd|scenario=SD47|stop=error|stopErrorKind=userError|stopErrorText=Io: raw drain: SD47_RAW_A; later teardown steps also failed: SD47_RAW_B|rawAInvoked=2|rawBInvoked=1|rawOrder=A-first|directSettled=1|directErrorKind=userError|directErrorText=Io: the loop was stopped while a raw operation was outstanding|rawLiveBefore=1|rawLiveAfter=0|directLiveBefore=1|directLiveAfter=0|steward=-|done=1' &&
    setup_error "the SD47 record parser accepted an out-of-vocabulary invoked flag"
  sd47_record_fields 'sd|scenario=SD47|stop=error|stopErrorKind=userError|stopErrorText=Io: raw drain: SD47_RAW_A; later teardown steps also failed: SD47_RAW_B|rawAInvoked=1|rawBInvoked=1|rawOrder=A-first|directSettled=x|directErrorKind=userError|directErrorText=Io: the loop was stopped while a raw operation was outstanding|rawLiveBefore=1|rawLiveAfter=0|directLiveBefore=1|directLiveAfter=0|steward=-|done=1' &&
    setup_error "the SD47 record parser accepted a non-numeric direct settlement count"
  sd47_record_fields 'sd|scenario=SD47|stop=error|stopErrorKind=userError|stopErrorText=Io: raw drain: SD47_RAW_A; later teardown steps also failed: SD47_RAW_B|rawAInvoked=1|rawBInvoked=1|rawOrder=A-first|directSettled=1|directErrorKind=userError|directErrorText=Io: the loop was stopped while a raw operation was outstanding|rawLiveBefore=1|rawLiveAfter=0|directLiveBefore=1|directLiveAfter=0|steward=-|done=0' &&
    setup_error "the SD47 record parser accepted a missing completion marker"
}

run_foreign_stop_scenario() {
  local log="$tmp/$label.log" peer_log="$tmp/$label.peer.log" peer_result="$tmp/$label.peer" ready port rc n \
    peer_rec attempt
  rm -f "$peer_result"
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
  case "$label" in
    SD46) n=2 ;;
    SD47) n=3 ;;
  esac
  foreign_peer_source
  python3 "$tmp/sdc-silent-peer.py" "$port" "$n" "$peer_result" >"$peer_log" 2>&1 &
  peer_pid=$!
  for attempt in $(seq 1 3000); do
    [ -s "$peer_result" ] && break
    if [ -n "$peer_pid" ] && ! kill -0 "$peer_pid" 2>/dev/null; then break; fi
    sleep 0.02
  done
  wait "$driver_pid"
  rc=$?
  driver_pid=""
  kill "$peer_pid" 2>/dev/null || true
  wait "$peer_pid" 2>/dev/null || true
  peer_pid=""
  if [ "$rc" -eq 124 ]; then
    printf 'stop-drain-contract: SETUP ERROR: %s: the foreign-stop fixture did not return within %ss — a bounded invocation, never the scenario'"'"'s own Then\n' \
      "$label" "$watchdog" >&2
    exit 2
  fi
  [ "$rc" -eq 0 ] || setup_error "the caller exited $rc before producing a record" "$(tail -n 30 "$log")"
  grep -q '^sd|error|' "$log" && setup_error "the caller reported an error" "$(grep '^sd|error|' "$log")"
  [ -s "$peer_result" ] ||
    setup_error "the silent loopback peer recorded no connection outcome" "$(tail -n 20 "$peer_log")"
  peer_rec="$(head -n 1 "$peer_result")"
  [ "$peer_rec" = "peer|connected=$n|sent=0" ] ||
    setup_error "the silent loopback peer outcome is [$peer_rec], not $n silent connections" \
      "peer: $peer_rec"
  scenario_record "$log"
}

run_stop_drain_control() {
  local log="$tmp/$label.log" rc
  lake build controls >/dev/null 2>&1 ||
    setup_error "the stop-drain control fixture did not build" "invocation: lake build controls"
  timeout "$watchdog" ./.lake/build/bin/controls --stop-drain-contract "$label" >"$log" 2>&1
  rc=$?
  [ "$rc" -ne 124 ] ||
    setup_error "the stop-drain control did not finish within ${watchdog}s — a bounded wait, not a Then result" \
      "$(tail -n 20 "$log")"
  [ "$rc" -eq 0 ] ||
    setup_error "the stop-drain control exited $rc" "$(tail -n 20 "$log")"
  case "$label" in
    SD29)
      local n
      n="$(grep -c "^sd|scenario=SD29|.*|done=1$" "$log" || true)"
      [ "$n" -eq 2 ] ||
        setup_error "SD29 produced $n records, expected the commitWins and stopWins arms" "$(tail -n 30 "$log")"
      grep "^sd|scenario=SD29|.*|done=1$" "$log"
      ;;
    *) scenario_record "$log" ;;
  esac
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
  local rec="$1" fields sorted
  fields="$(record_fields "${rec#sd|}")"
  [ "$fields" = "scenario workers register0 register1 lane0 lane1 delivered0 delivered1 pairs stopping done" ] ||
    setup_error "SD14 record fields are [$fields], not the staged order" "record: $rec"
  require_nats "$rec" workers stopping
  [ "$(field "$rec" workers)" = "2" ] || setup_error "the executor does not have the staged two workers" "record: $rec"
  [ "$(field "$rec" register0)" = "some" ] && [ "$(field "$rec" register1)" = "some" ] ||
    setup_error "a staged registration was answered none" "record: $rec"
  [ "$(field "$rec" stopping)" = "1" ] || setup_error "the executor was not stopping" "record: $rec"

  # Depth evidence: each lane holds its own worker's single settlement.
  [ "$(field "$rec" lane0)" = "1" ] ||
    assertion_failed "worker 0's lane does not hold worker 0's single settlement" \
      "lane0=$(field "$rec" lane0)" "lane1=$(field "$rec" lane1)" "record: $rec"
  [ "$(field "$rec" lane1)" = "1" ] ||
    assertion_failed "worker 1's lane does not hold worker 1's single settlement" \
      "lane0=$(field "$rec" lane0)" "lane1=$(field "$rec" lane1)" "record: $rec"
  # Identity evidence: every entry of a lane is delivered through the public take and reports its own
  # identity with the worker it fired on. `11` must come from worker 0's lane and `22` from worker 1's.
  [ "$(field "$rec" delivered0)" = "1" ] && [ "$(field "$rec" delivered1)" = "1" ] ||
    setup_error "a lane did not yield exactly one entry to deliver" "record: $rec"
  sorted="$(printf '%s\n' "$(field "$rec" pairs)" | tr ',' '\n' | sort | paste -sd, -)"
  [ "$sorted" = "11@0,22@1" ] ||
    assertion_failed "a registration was delivered on a worker other than the one it named" \
      "pairs=$(field "$rec" pairs)" "sorted=$sorted" \
      "lane0=$(field "$rec" lane0)" "lane1=$(field "$rec" lane1)" "record: $rec"
  printf 'SD14 Then holds — lane0=1|lane1=1|pairs=%s\n' "$(field "$rec" pairs)"
}


# --- SD4N ------------------------------------------------------------------------------------------
check_sd4n() {
  local rec="$1" fields
  fields="$(record_fields "${rec#sd|}")"
  [ "$fields" = "scenario stoppableToken syntheticToken readySend readyRecv closedSend closedRecv stoppableSend sendDrained sendResidue stoppableRecv recvQueued syntheticSendBefore syntheticSendLater syntheticSendQueued syntheticRecvBefore syntheticRecvLater done" ] ||
    setup_error "SD4N record fields are [$fields], not the staged order" "record: $rec"

  # Staged contexts and the fast outcomes the refusal must not disturb: the stoppable shape carries only an
  # executor token, the control carries none, and a ready or already-closed channel still answers its fast result.
  [ "$(field "$rec" stoppableToken)" = "some" ] ||
    setup_error "the stoppable context did not carry an executor token" "record: $rec"
  [ "$(field "$rec" syntheticToken)" = "none" ] ||
    setup_error "the control context carried an executor token" "record: $rec"
  [ "$(field "$rec" readySend)" = "sent" ] ||
    setup_error "a ready send under the stoppable no-capability context did not commit" "record: $rec"
  [ "$(field "$rec" readyRecv)" = "value:5" ] ||
    setup_error "a ready receive under the stoppable no-capability context did not dequeue" "record: $rec"
  [ "$(field "$rec" closedSend)" = "closed" ] ||
    setup_error "a send on a closed channel under the stoppable no-capability context did not report closed" \
      "record: $rec"
  [ "$(field "$rec" closedRecv)" = "closed" ] ||
    setup_error "a receive on a closed channel under the stoppable no-capability context did not report closed" \
      "record: $rec"
  [ "$(field "$rec" syntheticSendBefore)" = "none" ] ||
    setup_error "the synthetic control's would-park send did not park" "record: $rec"
  [ "$(field "$rec" syntheticRecvBefore)" = "none" ] ||
    setup_error "the synthetic control's would-park receive did not park" "record: $rec"

  # The scenario's own Then: a would-park step under the stoppable no-capability context reports closed at its own
  # step, before installing a waiter, and leaves the channel exactly as it found it.
  [ "$(field "$rec" stoppableSend)" = "closed" ] ||
    assertion_failed "the stoppable no-capability send did not report closed before parking" \
      "stoppableSend=$(field "$rec" stoppableSend)" \
      "note: a parked sender would leave no result here until a later wake" "record: $rec"
  [ "$(field "$rec" sendDrained)" = "value:11" ] ||
    assertion_failed "the refused send mutated the full channel's queue" \
      "sendDrained=$(field "$rec" sendDrained)" "record: $rec"
  [ "$(field "$rec" sendResidue)" = "empty" ] ||
    assertion_failed "the refused send installed a waiter that later enqueued its value" \
      "sendResidue=$(field "$rec" sendResidue)" "record: $rec"
  [ "$(field "$rec" stoppableRecv)" = "closed" ] ||
    assertion_failed "the stoppable no-capability receive did not report closed before parking" \
      "stoppableRecv=$(field "$rec" stoppableRecv)" "record: $rec"
  [ "$(field "$rec" recvQueued)" = "value:33" ] ||
    assertion_failed "the refused receive installed a waiter that consumed the next value" \
      "recvQueued=$(field "$rec" recvQueued)" "record: $rec"
  [ "$(field "$rec" syntheticSendLater)" = "sent" ] ||
    assertion_failed "the synthetic control's parked send did not commit on its own route" \
      "syntheticSendLater=$(field "$rec" syntheticSendLater)" "record: $rec"
  [ "$(field "$rec" syntheticSendQueued)" = "value:22" ] ||
    assertion_failed "the synthetic control's parked send did not enqueue its value after waking" \
      "syntheticSendQueued=$(field "$rec" syntheticSendQueued)" "record: $rec"
  [ "$(field "$rec" syntheticRecvLater)" = "value:44" ] ||
    assertion_failed "the synthetic control's parked receive did not dequeue on its own route" \
      "syntheticRecvLater=$(field "$rec" syntheticRecvLater)" "record: $rec"
  printf 'SD4N Then holds — stoppableSend=closed|sendDrained=value:11|sendResidue=empty|stoppableRecv=closed|recvQueued=value:33|syntheticSendLater=sent|syntheticRecvLater=value:44\n'
}

# --- SD23 ------------------------------------------------------------------------------------------
check_sd23() {
  local rec="$1" fields
  fields="$(record_fields "${rec#sd|}")"
  [ "$fields" = "scenario liveSpawn liveRuns stopping stoppedSpawn done" ] ||
    setup_error "SD23 record fields are [$fields], not the staged order" "record: $rec"
  require_nats "$rec" liveRuns stopping
  [ "$(field "$rec" liveSpawn)" = "handle" ] ||
    setup_error "the live handle spawn did not return a handle" "record: $rec"
  [ "$(field "$rec" liveRuns)" = "1" ] ||
    setup_error "the live handle's body did not run" "liveRuns=$(field "$rec" liveRuns)" "record: $rec"
  [ "$(field "$rec" stopping)" = "1" ] ||
    setup_error "the executor was not stopping at the refused handle spawn" "record: $rec"

  [ "$(field "$rec" stoppedSpawn)" = "closed" ] ||
    assertion_failed "Handle.spawn against a stopped executor did not raise the exact closed IO error before returning a handle" \
      "stoppedSpawn=$(field "$rec" stoppedSpawn)" \
      "note: \`handle\` means a handle was returned after the refusal was ignored; another kind means a different error" \
      "record: $rec"
  printf 'SD23 Then holds — liveSpawn=handle|liveRuns=1|stoppedSpawn=closed\n'
}

# --- SD24 / SD26 -----------------------------------------------------------------------------------
serve_client_fields() {
  printf '%s\n' "$client_record" | tr '|' '\n' | sed -n 's/^\([A-Za-z][A-Za-z0-9_]*\)=.*$/\1/p' | paste -sd' ' -
}

check_sd24() {
  local rec="$1" fields
  client_record="$(head -n 1 "$tmp/$label.client" 2>/dev/null || true)"
  fields="$(record_fields "${rec#sd|}")"
  [ "$fields" = "scenario serve serveKind serveText bodyRuns stopping stoppingAtBodyReturn steward done" ] ||
    setup_error "SD24 record fields are [$fields], not the staged order" "record: $rec"
  [ "$(serve_client_fields)" = "first second third releasedBeforeServed" ] ||
    setup_error "SD24 client record fields are [$(serve_client_fields)], not the staged order" \
      "record: $client_record"
  require_nats "$rec" bodyRuns stopping stoppingAtBodyReturn
  [ "$(field "$rec" steward)" = "-" ] ||
    setup_error "the contract steward failed before closing admission" "steward=$(field "$rec" steward)"
  [ "$(field "$rec" stopping)" = "1" ] ||
    setup_error "admission was not closed for the refused root" "record: $rec"
  [ "$(field "$rec" bodyRuns)" -ge 1 ] ||
    setup_error "the accepted prior body never ran" "bodyRuns=$(field "$rec" bodyRuns)" "record: $rec"
  [ "$(field "$rec" stoppingAtBodyReturn)" = "1" ] ||
    setup_error "the prior accepted body returned before admission closed" "record: $rec"

  # The scenario's own Then: the refused root returns the spawn refusal as the serving terminal error, accepts no
  # body for its connection, joins the prior accepted body, closes that connection, and the listener refuses a
  # later connect. No private registry, listener field or serving function is read.
  [ "$(field "$client_record" releasedBeforeServed)" = "1" ] ||
    assertion_failed "serveShared returned before the pending prior body was released" \
      "releasedBeforeServed=$(field "$client_record" releasedBeforeServed)" \
      "note: the serving call must remain pending on the accepted body while the refused root is recorded" \
      "client: $client_record" "record: $rec"
  [ "$(field "$client_record" first)" = "closed" ] ||
    assertion_failed "the pending prior connection was not closed after its release" \
      "client: $client_record"
  [ "$(field "$rec" serve)" = "error" ] ||
    assertion_failed "serveShared returned a clean result after a refused root" \
      "serve=$(field "$rec" serve)" "bodyRuns=$(field "$rec" bodyRuns)" \
      "note: an accepted root after the stop means the refusal was ignored" "record: $rec"
  [ "$(field "$rec" serveKind)" = "userError" ] ||
    assertion_failed "the refused root's terminal error is not the spawn refusal" \
      "serveKind=$(field "$rec" serveKind)" "serveText=$(field "$rec" serveText)" "record: $rec"
  [ "$(field "$rec" serveText)" = "Runtime.Spawn.spawnCallerLane: worker 0's pinned lane has closed admission, so the launch root was not enqueued; launch before the executor stops admitting work or use Runtime.serveShared, which opens an owner-poll session for drain deliveries" ] ||
    assertion_failed "the serving terminal error is not exactly the spawn refusal" \
      "serveText=$(field "$rec" serveText)" "record: $rec"
  [ "$(field "$rec" bodyRuns)" = "1" ] ||
    assertion_failed "the refused root started a body" \
      "bodyRuns=$(field "$rec" bodyRuns)" "record: $rec"
  [ "$(field "$client_record" second)" = "closed" ] ||
    assertion_failed "the connection whose root was refused was not closed" \
      "client: $client_record"
  [ "$(field "$client_record" third)" = "refused" ] ||
    assertion_failed "the serving route's listener still accepted a connect after it returned" \
      "client: $client_record" \
      "note: the close is attempted once by the serving program's single-close route; a later connect is the public reading that it ran" \
      "record: $rec"
  printf 'SD24 Then holds — serve=error|serveKind=userError|bodyRuns=1|priorBodyJoined=1|refusedConnClosed=1|listenerClosed=1\n'
}

check_sd26() {
  local rec="$1" fields
  client_record="$(head -n 1 "$tmp/$label.client" 2>/dev/null || true)"
  fields="$(record_fields "${rec#sd|}")"
  [ "$fields" = "scenario serve serveKind serveText bodyRuns stopping stoppingAtBodyReturn releasedBeforeServed steward done" ] ||
    setup_error "SD26 record fields are [$fields], not the staged order" "record: $rec"
  [ "$(serve_client_fields)" = "first second third" ] ||
    setup_error "SD26 client record fields are [$(serve_client_fields)], not the staged order" \
      "record: $client_record"
  require_nats "$rec" bodyRuns stopping stoppingAtBodyReturn
  [ "$(field "$rec" steward)" = "-" ] ||
    setup_error "the contract steward failed before closing admission" "steward=$(field "$rec" steward)"
  [ "$(field "$rec" stopping)" = "1" ] ||
    setup_error "admission was not closed while the accepted body was pending" "record: $rec"
  [ "$(field "$rec" bodyRuns)" = "1" ] ||
    setup_error "the accepted body did not run exactly once" "bodyRuns=$(field "$rec" bodyRuns)" "record: $rec"
  [ "$(field "$rec" stoppingAtBodyReturn)" = "1" ] ||
    setup_error "the accepted body returned before admission closed" "record: $rec"
  [ "$(field "$rec" releasedBeforeServed)" = "1" ] ||
    setup_error "the serving call returned before the gated body was released" "record: $rec"
  [ "$(field "$client_record" first)" = "closed" ] ||
    setup_error "the accepted connection was not closed after its body finished" "client: $client_record"

  # The scenario's own Then: the accepted body finished after the stop, its outcome was observed by the serving
  # drain (the call returns cleanly rather than losing the wake), and the listener cleanup ran. The public record
  # carries one serving result; it does not count private settlements, so exactly-once is stated as the single
  # observed return, not as a callback count.
  [ "$(field "$rec" serve)" = "ok" ] ||
    assertion_failed "serveShared did not observe its accepted body's result after the stop" \
      "serve=$(field "$rec" serve)" "serveText=$(field "$rec" serveText)" "record: $rec"
  [ "$(field "$client_record" third)" = "refused" ] ||
    assertion_failed "the serving route's listener cleanup did not run after the body completed" \
      "client: $client_record" "record: $rec"
  printf 'SD26 Then holds — serve=ok|bodyRuns=1|stoppingAtBodyReturn=1|listenerClosed=1\n'
}

# --- SD31 ------------------------------------------------------------------------------------------
check_sd28() {
  local rec="$1" fields
  fields="$(record_fields "${rec#sd|}")"
  [ "$fields" = "scenario faultKind faults continuationsBefore continuationsAfter outstanding done" ] ||
    setup_error "SD28 record fields are [$fields], not the staged order" "record: $rec"
  require_nats "$rec" faults continuationsBefore continuationsAfter outstanding
  [ "$(field "$rec" continuationsBefore)" = "1" ] ||
    setup_error "the same-counter live control did not run before the held phase" "record: $rec"
  [ "$(field "$rec" faultKind)" = "closed" ] ||
    assertion_failed "the Local.onOwner stop-before-callback terminal is not the exact closed fault" \
      "faultKind=$(field "$rec" faultKind)" "record: $rec"
  [ "$(field "$rec" faults)" = "1" ] ||
    assertion_failed "the held Local entry did not settle with exactly one fault" "record: $rec"
  [ "$(field "$rec" continuationsAfter)" = "$(field "$rec" continuationsBefore)" ] ||
    assertion_failed "the held Local continuation was not suppressed" \
      "continuationsBefore=$(field "$rec" continuationsBefore)" \
      "continuationsAfter=$(field "$rec" continuationsAfter)" "record: $rec"
  [ "$(field "$rec" outstanding)" = "0" ] ||
    assertion_failed "the held Local entry was left outstanding" "record: $rec"
  printf 'SD28 Then holds — faultKind=closed|faults=1|continuationsBefore=1|continuationsAfter=1|outstanding=0\n'
}

check_sd29() {
  local rec="$1" commit stop cf sf
  commit="$(printf '%s\n' "$rec" | grep '^sd|scenario=SD29|arm=commitWins|' || true)"
  stop="$(printf '%s\n' "$rec" | grep '^sd|scenario=SD29|arm=stopWins|' || true)"
  [ -n "$commit" ] && [ -n "$stop" ] ||
    setup_error "SD29 did not emit both the commitWins and stopWins arms" "records: $rec"
  cf="$(record_fields "${commit#sd|}")"; sf="$(record_fields "${stop#sd|}")"
  [ "$cf" = "scenario arm faultKind error faults outstanding done" ] ||
    setup_error "SD29 commitWins fields are [$cf], not the staged order" "record: $commit"
  [ "$sf" = "scenario arm faultKind faults outstanding done" ] ||
    setup_error "SD29 stopWins fields are [$sf], not the staged order" "record: $stop"
  require_nats "$commit" faults outstanding
  require_nats "$stop" faults outstanding
  # Actor: the handler catches the Local.onOwner error locally, so runEntry's shell fallback cannot settle the
  # entry; only the OwnerStop error/closed item can settle it. The classifier reports the raw op.step user error
  # as `userError`.
  [ "$(field "$commit" faultKind)" = "userError" ] ||
    assertion_failed "the commit-wins arm did not report the raw op.step user error" \
      "faultKind=$(field "$commit" faultKind)" "record: $commit"
  [ "$(field "$commit" error)" = "SD29_OP_STEP_SENTINEL" ] ||
    assertion_failed "the commit-wins arm did not propagate the exact op.step error" \
      "error=$(field "$commit" error)" "record: $commit"
  [ "$(field "$commit" faults)" = "1" ] ||
    assertion_failed "the commit-wins arm did not settle exactly one fault" "record: $commit"
  [ "$(field "$commit" outstanding)" = "0" ] ||
    assertion_failed "the commit-wins arm left accepted work outstanding" "record: $commit"
  [ "$(field "$stop" faultKind)" = "closed" ] ||
    assertion_failed "the stop-wins arm's sole terminal is not the exact closed fault" \
      "faultKind=$(field "$stop" faultKind)" "record: $stop"
  [ "$(field "$stop" faults)" = "1" ] ||
    assertion_failed "the stop-wins arm did not settle exactly one terminal" "record: $stop"
  [ "$(field "$stop" outstanding)" = "0" ] ||
    assertion_failed "the stop-wins arm left accepted work outstanding" "record: $stop"
  printf 'SD29 Then holds — commitWins=userError|SD29_OP_STEP_SENTINEL|faults=1|outstanding=0; stopWins=closed|faults=1|outstanding=0\n'
}

check_sd30() {
  local rec="$1" fields
  fields="$(record_fields "${rec#sd|}")"
  [ "$fields" = "scenario continuationsRan publicationsRan faultsBefore faultsAfter caseFaults sentinelReported outstanding done" ] ||
    setup_error "SD30 record fields are [$fields], not the staged order" "record: $rec"
  require_nats "$rec" continuationsRan publicationsRan faultsBefore faultsAfter caseFaults sentinelReported outstanding
  [ "$(field "$rec" faultsBefore)" -ge 1 ] ||
    setup_error "the same-run positive-Fault control did not increment the reporter" "record: $rec"
  # A first successful Local.onOwner, then the deferred resume (the second Local.onOwner) whose callback throws;
  # no stop, close or drain step participates. The calibrated delta is one, sentinelReported is the public onFault
  # observation, and the committed continuation/publication each run once. No exact sentinel text is carried by
  # the record; that identity is a documented limitation.
  [ "$(field "$rec" continuationsRan)" = "1" ] ||
    assertion_failed "the committed continuation did not run exactly once" "record: $rec"
  [ "$(field "$rec" publicationsRan)" = "1" ] ||
    assertion_failed "the committed publication did not run exactly once" "record: $rec"
  [ "$(field "$rec" caseFaults)" -eq "$(( $(field "$rec" faultsAfter) - $(field "$rec" faultsBefore) ))" ] ||
    setup_error "the caseFaults field does not bind to the before/after operands" "record: $rec"
  [ "$(field "$rec" caseFaults)" = "1" ] ||
    assertion_failed "the deferred-resume throw did not settle exactly one Fault" "record: $rec"
  [ "$(field "$rec" sentinelReported)" = "1" ] ||
    assertion_failed "the public onFault callback did not report the deferred-resume sentinel" "record: $rec"
  [ "$(field "$rec" outstanding)" = "0" ] ||
    assertion_failed "the callback-then-throw left the entry outstanding" "record: $rec"
  printf 'SD30 Then holds — continuationsRan=1|publicationsRan=1|caseFaults=1|sentinelReported=1|outstanding=0\n'
}

check_sd31() {
  local rec="$1" fields
  fields="$(record_fields "${rec#sd|}")"
  [ "$fields" = "scenario worker validLane wrongIndexLane wrongTokenLane validToken validStopMatch unregisteredCapMatch identityOnlyMatch alteredTokenMatch clearedTokenMatch done" ] ||
    setup_error "SD31 record fields are [$fields], not the expected field order" "record: $rec"
  [ "$(field "$rec" worker)" = "1" ] ||
    setup_error "the SD31 contexts were not built at writable worker 1" "record: $rec"
  # Fixture controls: the registered worker-1 driver's runtime capability reports the current owner stop, and the
  # capability-less context's identity observation names worker 1's lane. A detector that cannot report either
  # cannot distinguish the mutated readings below, so both are fixture requirements rather than the scenario's
  # own Then.
  [ "$(field "$rec" validStopMatch)" = "some:true" ] ||
    setup_error "the registered worker-1 runtime capability did not report the current owner stop" "record: $rec"
  [ "$(field "$rec" identityOnlyMatch)" = "some:true" ] ||
    setup_error "the identity-only observation did not name worker 1's lane" "record: $rec"
  # The scenario's own Then, first: the same runtime capability evaluated from an unregistered caller thread is
  # not the current owner stop, even though the retained identity and the capability agree. A caller thread the
  # runtime did not register as that lane is not its owner.
  [ "$(field "$rec" unregisteredCapMatch)" = "some:false" ] ||
    assertion_failed "a runtime OwnerStop capability used from a thread the runtime did not register as its lane was treated as the current owner stop" \
      "unregisteredCapMatch=$(field "$rec" unregisteredCapMatch)" "record: $rec"
  [ "$(field "$rec" validLane)" = "some:1" ] && [ "$(field "$rec" validToken)" = "1" ] ||
    assertion_failed "the valid runtime identity map did not expose worker 1's full lane" "record: $rec"
  [ "$(field "$rec" wrongIndexLane)" = "none" ] ||
    assertion_failed "a same-executor WorkerId under the wrong key was accepted as a firing lane" "record: $rec"
  [ "$(field "$rec" wrongTokenLane)" = "none" ] ||
    assertion_failed "another executor's WorkerId was accepted as a firing lane" "record: $rec"
  # The retained identity outlives the writable token: a token belonging to another executor, and an absent
  # token, are not the current owner stop.
  [ "$(field "$rec" alteredTokenMatch)" = "some:false" ] ||
    assertion_failed "a retained identity under another executor's token was treated as the current owner stop" \
      "alteredTokenMatch=$(field "$rec" alteredTokenMatch)" "record: $rec"
  [ "$(field "$rec" clearedTokenMatch)" = "some:false" ] ||
    assertion_failed "a retained identity with no current token was treated as the current owner stop" \
      "clearedTokenMatch=$(field "$rec" clearedTokenMatch)" "record: $rec"
  printf 'SD31 Then holds — validLane=some:1|wrongIndexLane=none|wrongTokenLane=none|validToken=1|validStopMatch=some:true|unregisteredCapMatch=some:false|identityOnlyMatch=some:true|alteredTokenMatch=some:false|clearedTokenMatch=some:false\n'
}

check_sd32() {
  local rec="$1" fields
  fields="$(record_fields "${rec#sd|}")"
  [ "$fields" = "scenario onFaultCalls error outstanding done" ] ||
    setup_error "SD32 record fields are [$fields], not the staged order" "record: $rec"
  require_nats "$rec" onFaultCalls outstanding
  # The reporter's one report and its throw reach the public carrier boundary unchanged. `onFaultCalls` is the
  # emitted reporter-invocation count (one).
  [ "$(field "$rec" onFaultCalls)" = "1" ] ||
    assertion_failed "the reporter was not called exactly once" \
      "onFaultCalls=$(field "$rec" onFaultCalls)" "record: $rec"
  [ "$(field "$rec" error)" = "SD32_REPORTER_THROW_SENTINEL" ] ||
    assertion_failed "the reporter's exact exception did not reach the public carrier boundary" \
      "error=$(field "$rec" error)" "record: $rec"
  # Fatal-reporter outcome: the owner carrier dies at the reporter's throw before the resumed item executes,
  # so the entry remains outstanding. `outstanding = 1` is the expected public reading, not a defect.
  [ "$(field "$rec" outstanding)" = "1" ] ||
    assertion_failed "the fatal reporter outcome did not leave the expected single outstanding entry" \
      "outstanding=$(field "$rec" outstanding)" "record: $rec"
  printf 'SD32 Then holds — onFaultCalls=1|error=SD32_REPORTER_THROW_SENTINEL|outstanding=1 (carrier dies before the resumed item)\n'
}

# --- SD35 ------------------------------------------------------------------------------------------
check_sd35() {
  local rec="$1" fields
  fields="$(record_fields "${rec#sd|}")"
  [ "$fields" = "scenario firstValue secondValue firstRuns secondRuns outstanding done" ] ||
    setup_error "SD35 record fields are [$fields], not the staged order" "record: $rec"
  require_nats "$rec" firstRuns secondRuns outstanding
  [ "$(field "$rec" firstRuns)" = "1" ] && [ "$(field "$rec" secondRuns)" = "1" ] ||
    assertion_failed "the two overlapping Local.onOwner continuations did not each run exactly once" \
      "firstRuns=$(field "$rec" firstRuns)" "secondRuns=$(field "$rec" secondRuns)" "record: $rec"
  # The two invocation-value fields carry the distinct Nat results of their own continuations (not markers).
  [ "$(field "$rec" firstValue)" = "11" ] && [ "$(field "$rec" secondValue)" = "22" ] ||
    assertion_failed "the two invocations did not carry their distinct Nat results (11 in the first, 22 in the second)" \
      "firstValue=$(field "$rec" firstValue)" "secondValue=$(field "$rec" secondValue)" "record: $rec"
  [ "$(field "$rec" outstanding)" = "0" ] ||
    assertion_failed "the overlapping invocations left accepted work outstanding" "record: $rec"
  printf 'SD35 Then holds — firstRuns=1|secondRuns=1|outstanding=0\n'
}

# --- SD36 ------------------------------------------------------------------------------------------
# Checks that the onFault reports are attribution only and the drain completion is the settlement.
check_sd36() {
  local rec="$1" fields
  fields="$(record_fields "${rec#sd|}")"
  [ "$fields" = "scenario aReport aReports bReport bReports drainDone outstanding aContinued done" ] ||
    setup_error "SD36 record fields are [$fields], not the staged order" "record: $rec"
  require_nats "$rec" aReports bReports aContinued drainDone outstanding
  [ "$(field "$rec" aReport)" = "SD36_A_SENTINEL" ] && [ "$(field "$rec" aReports)" = "1" ] ||
    assertion_failed "A's report was not observed exactly once through onFault" "record: $rec"
  [ "$(field "$rec" bReport)" = "SD36_B_SENTINEL" ] && [ "$(field "$rec" bReports)" = "1" ] ||
    assertion_failed "B's report was not bound exactly once to B" "record: $rec"
  [ "$(field "$rec" aContinued)" = "1" ] ||
    assertion_failed "A's accepted continuation did not run" "record: $rec"
  # The drain completion is the entry's terminal witness; the onFault fields are attribution only.
  [ "$(field "$rec" drainDone)" = "1" ] ||
    assertion_failed "the accepted entry's drain did not complete" "record: $rec"
  [ "$(field "$rec" outstanding)" = "0" ] ||
    assertion_failed "the two-invocation reporter/terminal case left accepted work outstanding" "record: $rec"
  printf 'SD36 Then holds — aReport=SD36_A_SENTINEL|aReports=1|bReport=SD36_B_SENTINEL|bReports=1|aContinued=1|drainDone=1|outstanding=0\n'
}

# --- SD37 ------------------------------------------------------------------------------------------
# Checks that a live reporter error from A crosses the nested B boundary unchanged, classified as foreign rather
# than taken as B's own report.
check_sd37() {
  local rec="$1" fields
  fields="$(record_fields "${rec#sd|}")"
  [ "$fields" = "scenario aReports bReports bUnexpected bUnexpectedControl bReportsControl bBoundary outerError outstanding done" ] ||
    setup_error "SD37 record fields are [$fields], not the staged order" "record: $rec"
  require_nats "$rec" aReports bReports bReportsControl outstanding
  [ "$(field "$rec" aReports)" = "1" ] ||
    assertion_failed "A's report was not observed exactly once" "record: $rec"
  [ "$(field "$rec" bReports)" = "0" ] ||
    assertion_failed "the nested B boundary took A's reporter error as its own report" "record: $rec"
  [ "$(field "$rec" bUnexpected)" = "none" ] ||
    assertion_failed "a B-owned unexpected report/terminal was recorded" "record: $rec"
  [ "$(field "$rec" bUnexpectedControl)" = "SD37_B_CONTROL_SENTINEL" ] ||
    assertion_failed "the public control arm did not capture its exact sentinel through the shared reporter" "record: $rec"
  [ "$(field "$rec" bReportsControl)" = "1" ] ||
    assertion_failed "the public control arm did not record its report count through the shared reporter" "record: $rec"
  [ "$(field "$rec" bBoundary)" = "foreign" ] ||
    assertion_failed "the non-B-owned reporter error did not cross the B boundary as foreign" "record: $rec"
  [ "$(field "$rec" outerError)" = "SD37_A_REPORTER_SENTINEL" ] ||
    assertion_failed "the public carrier join did not surface the exact original A reporter sentinel" \
      "outerError=$(field "$rec" outerError)" "record: $rec"
  [ "$(field "$rec" outstanding)" = "1" ] ||
    assertion_failed "the fatal reporter outcome did not leave one outstanding target entry" "record: $rec"
  printf 'SD37 Then holds — aReports=1|bReports=0|bUnexpected=none|bUnexpectedControl=SD37_B_CONTROL_SENTINEL|bReportsControl=1|bBoundary=foreign|outerError=SD37_A_REPORTER_SENTINEL|outstanding=1\n'
}

# --- SD39 ------------------------------------------------------------------------------------------
# A refused stall read on the caller's own carrier loop reports the cleanup-close refusal, and the stopped
# owner's lane holds only the one known hook. The fill's own refusal and the pre-operation lane reading are the
# same-run controls for the two public Then outcomes.
check_sd39() {
  local rec="$1" fields
  fields="$(record_fields "${rec#sd|}")"
  [ "$fields" = "scenario submissionRefused recvError calibrationHook ownerLaneItems done" ] ||
    setup_error "SD39 record fields are [$fields], not the staged order" "record: $rec"
  require_nats "$rec" submissionRefused calibrationHook ownerLaneItems
  [ "$(field "$rec" calibrationHook)" = "1" ] ||
    setup_error "the public snapshot does not show the known committed lane-0 item in pinned[0]" "record: $rec"
  [ "$(field "$rec" submissionRefused)" = "1" ] ||
    setup_error "the carrier's native submission queue never refused a fill submission" "record: $rec"

  [ "$(field "$rec" recvError)" = "cleanup-close-refused" ] ||
    assertion_failed "the refused stall read did not report the cleanup-close refusal" \
      "recvError=$(field "$rec" recvError)" "record: $rec"
  [ "$(field "$rec" ownerLaneItems)" = "1" ] ||
    assertion_failed "the stopped owner's lane holds more than the one known hook: the refused stall read left a delivery behind" \
      "ownerLaneItems=$(field "$rec" ownerLaneItems)" "record: $rec"
  printf 'SD39 Then holds — submissionRefused=1|recvError=cleanup-close-refused|calibrationHook=1|ownerLaneItems=1\n'
}

# --- SD40 ------------------------------------------------------------------------------------------
# The actor parks a public `Channel.recv` on the owner carrier at worker 1 and drives the public `Channel.send`
# from the caller root on worker 0 under a caller-built `Task.Ctx.at` claiming lane 1. The settlement must
# classify as the foreign-safe one: exactly one public `pinnedBroadcasts` increment. The owner-issued context is
# the same-run control. The receiver is parked before the measurement: the actor polls the public
# `Executor.snapshot` under a finite no-sleep bound, and an exhausted bound is a setup error before this checker,
# never a Then result. `route` is the recorded classifier of the public delta alone, never a caller-owned marker,
# a delivery-timing reading or a private commit branch.
check_sd40() {
  local rec="$1" fields derived_route
  fields="$(record_fields "${rec#sd|}")"
  [ "$fields" = "scenario forgedMatch control route beforeWake afterWake wakeDelta done" ] ||
    setup_error "SD40 record fields are [$fields], not the staged order" "record: $rec"
  require_nats "$rec" beforeWake afterWake wakeDelta
  # The same-run control: the owner-issued context's identity names the settlement lane, so the detector can
  # report a match at all. A detector that cannot report this cannot distinguish the forged reading below.
  [ "$(field "$rec" control)" = "some:true" ] ||
    setup_error "the owner-issued control context did not report the settlement lane's owner stop" "record: $rec"
  # `route` is the recorded classifier of the public wake delta: one increment is the foreign-safe commit,
  # none is the owner-only commit, and any other delta is `other`. A label that disagrees is a malformed record.
  case "$(field "$rec" wakeDelta)" in
    0) derived_route="commitStopOwner" ;;
    1) derived_route="commitStop" ;;
    *) derived_route="other" ;;
  esac
  [ "$(field "$rec" route)" = "$derived_route" ] ||
    setup_error "the route classifier does not match the public wake delta" \
      "route=$(field "$rec" route)" "wakeDelta=$(field "$rec" wakeDelta)" "record: $rec"
  # The caller-built lane-1 claim is evaluated on worker 0, so it is not owner provenance; the public delta
  # classifies the settlement as the foreign-safe one.
  [ "$(field "$rec" forgedMatch)" = "some:false" ] ||
    assertion_failed "the caller-built identity map carrying the owner lane's claim read as owner provenance" \
      "forgedMatch=$(field "$rec" forgedMatch)" "record: $rec"
  [ "$(field "$rec" route)" = "commitStop" ] ||
    assertion_failed "the public wake observation did not classify the forged settlement as the foreign-safe commit" \
      "route=$(field "$rec" route)" "record: $rec"
  [ "$(field "$rec" wakeDelta)" -eq "$(( $(field "$rec" afterWake) - $(field "$rec" beforeWake) ))" ] ||
    assertion_failed "the wakeDelta field is not the observed difference of the two public readings" \
      "beforeWake=$(field "$rec" beforeWake)" "afterWake=$(field "$rec" afterWake)" \
      "wakeDelta=$(field "$rec" wakeDelta)" "record: $rec"
  [ "$(field "$rec" wakeDelta)" = "1" ] ||
    assertion_failed "the foreign-safe settlement did not raise the public wake counter exactly once" \
      "beforeWake=$(field "$rec" beforeWake)" "afterWake=$(field "$rec" afterWake)" \
      "wakeDelta=$(field "$rec" wakeDelta)" "record: $rec"
  [ "$(field "$rec" afterWake)" = "$(( $(field "$rec" beforeWake) + 1 ))" ] ||
    assertion_failed "afterWake is not beforeWake plus one" \
      "beforeWake=$(field "$rec" beforeWake)" "afterWake=$(field "$rec" afterWake)" "record: $rec"
  printf 'SD40 Then holds — forgedMatch=some:false|control=some:true|route=commitStop|wakeDelta=1\n'
}

# --- SD41 ------------------------------------------------------------------------------------------
# The boundary is a downstream consumer compiling its own module against the supported public imports. The
# three surfaces are imported one at a time, never through an internal module, and each name is probed in its
# own module so an absence cannot conceal a second failure. Every helper returns 0 with its observation on
# stdout, or a non-zero status carrying a diagnostic, because a scenario runner's `exit` would otherwise end
# only the subshell the probe runs in.
sd41_probe_module() {
  local id="$1" surface="$2" file="$3"
  cat >"$file" <<LEAN
module

import $surface

#check $id
LEAN
}

# `sd41_name_available <identifier> <surface>` compiles one module that names `identifier` under the public
# `surface` and prints `available` or `unavailable`. Absence is exactly the unknown-identifier error naming the
# probed identifier; any other compile failure is a setup error (status 2) whose diagnostic is printed here,
# so a library that did not build, a malformed import or a second error is never read as absence. A probe that
# outlives the build watchdog is likewise a setup error, never a result.
sd41_name_available() {
  local id="$1" surface="$2" name log rc
  rc=0
  name="sd41_$(printf '%s' "$id" | tr -c 'A-Za-z0-9\n' '_')_$(printf '%s' "$surface" | tr -c 'A-Za-z0-9\n' '_')"
  sd41_probe_module "$id" "$surface" "$tmp/$name.lean" || exit 2
  log="$tmp/$name.log"
  bounded_build lake env lean "$tmp/$name.lean" >"$log" 2>&1 || rc=$?
  if [ "$rc" -eq 0 ]; then
    printf 'available\n'
    return 0
  fi
  if [ "$rc" -eq 124 ]; then
    printf 'probing `%s` against %s did not finish within %ss\n' "$id" "$surface" "$build_watchdog" >&2
    exit 2
  fi
  if grep -q "error(lean.unknownIdentifier)" "$log" &&
     { grep -Fq "Unknown identifier \`$id\`" "$log" ||
       grep -Fq "Unknown constant \`$id\`" "$log"; }; then
    printf 'unavailable\n'
    return 0
  fi
  printf 'probing `%s` against %s failed for a reason other than its absence:\n%s\n' \
    "$id" "$surface" "$(sed -n '1,12p' "$log")" >&2
  exit 2
}

# `sd41_name_status <identifier>` reports whether the name resolves through any supported public import. On
# success it prints `available` or `unavailable`. A setup error is propagated to the caller as status 2.
sd41_name_status() {
  local id="$1" surface status
  for surface in "LeanIn" "LeanIn.Sched.Executor" "LeanIn.Runtime.Basic"; do
    status="$(sd41_name_available "$id" "$surface")" || exit 2
    [ "$status" != "available" ] || { printf 'available\n'; return 0; }
  done
  printf 'unavailable\n'
}

# The classifier's own control: a spelling that cannot exist must come back `unavailable`, so a resolver that
# reports every failure as a setup error (or every compile as available) is caught before the real names are read.
sd41_classifier_control() {
  local status rc
  rc=0
  status="$(sd41_name_available "LeanIn.Sched.Executor.sd41NoSuchEntryPoint" "LeanIn")" || rc=$?
  if [ "$rc" -ne 0 ]; then
    printf 'the classifier did not report a deliberately non-resolving spelling as unavailable (status %s)\n' \
      "$rc" >&2
    exit 2
  fi
  [ "$status" = "unavailable" ] || {
    printf 'the deliberately non-resolving spelling did not classify as unavailable: %s\n' "$status" >&2
    exit 2
  }
}

# The control: the safe classifier must resolve under the umbrella public import, and the type the compiled
# module records for it must be exactly `BaseIO (Option Bool)`. The signature is read from the module's own
# `#check` output, so the record carries the type the public module declares rather than a value written here.
# A misspelt control spelling is a setup error, so a broken probe cannot be mistaken for a changed signature.
sd41_control() {
  local file="$tmp/SD41OwnerRead.lean" log signature
  rc=0
  sd41_probe_module "LeanIn.Sched.Executor.OwnerStop.firesOnRegisteredLane?" "LeanIn" "$file" || exit 2
  log="$tmp/SD41OwnerRead.log"
  bounded_build lake env lean "$file" >"$log" 2>&1 || rc=$?
  if [ "$rc" -ne 0 ]; then
    printf 'the safe owner classifier did not resolve under the public import:\n%s\n' \
      "$(sed -n '1,12p' "$log")" >&2
    exit 2
  fi
  [ -s "$log" ] || { printf 'the safe owner classifier probe printed no signature\n' >&2; exit 2; }
  signature="$(python3 - "$log" <<'PY'
import re, sys

# The `#check` output is a source location, then the declaration, then its type. Join the continued lines,
# take the text after the declaration's final `:`, and report the return type, or the whole text when it has
# no such split, so the caller can report what was seen.
lines = [l.rstrip("\n") for l in open(sys.argv[1]) if l.strip()]
decl = next((l for l in lines if "firesOnRegisteredLane?" in l), "")
text = " ".join(lines[lines.index(decl):]) if decl else ""
text = re.sub(r"\s+", " ", text).strip()
if ":" in text:
    print(text.rsplit(":", 1)[-1].strip())
else:
    print(text)
PY
)"
  [ "$signature" = "BaseIO (Option Bool)" ] && printf 'OptionBool\n' || printf '%s\n' "$signature"
}

# `run_sd41` prints the scenario record. The three caller-controlled lane/TID helper names — the two lane-entry
# helpers and the `noteTid` metric TID/index setter — must be unknown identifiers on every one of the three
# supported public imports; a name that resolves through any of them is recorded as available, and the
# checker's absent-assertion is what fails. The positive control runs in the same invocation, so a record whose
# names are absent still proves the consumer boundary is live.
run_sd41() {
  local with_firing worker_loop note_tid owner
  with_firing="$(sd41_name_status "LeanIn.Sched.Executor.withFiringLane")" || exit 2
  worker_loop="$(sd41_name_status "LeanIn.Sched.Executor.workerLoop")" || exit 2
  note_tid="$(sd41_name_status "LeanIn.Sched.Executor.noteTid")" || exit 2
  sd41_classifier_control || exit 2
  owner="$(sd41_control)" || exit 2
  if [ "$owner" != "OptionBool" ]; then
    printf 'the safe owner classifier resolved with a return type other than BaseIO (Option Bool): %s\n' \
      "$owner" >&2
    exit 2
  fi
  printf 'sd|scenario=SD41|withFiringLane=%s|workerLoop=%s|noteTid=%s|ownerRead=%s|done=1\n' \
    "$with_firing" "$worker_loop" "$note_tid" "$owner"
}

check_sd41() {
  local rec="$1" fields with_firing worker_loop note_tid
  fields="$(record_fields "${rec#sd|}")"
  [ "$fields" = "scenario withFiringLane workerLoop noteTid ownerRead done" ] ||
    setup_error "SD41 record fields are [$fields], not the staged order" "record: $rec"
  # The positive control: the safe public classifier resolved in the same invocation, so the probe surface is
  # live and the absence below is a reading about exported names rather than a broken consumer.
  [ "$(field "$rec" ownerRead)" = "OptionBool" ] ||
    setup_error "the safe owner classifier did not resolve as BaseIO (Option Bool) under the public import" \
      "ownerRead=$(field "$rec" ownerRead)" "record: $rec"
  with_firing="$(field "$rec" withFiringLane)"
  worker_loop="$(field "$rec" workerLoop)"
  note_tid="$(field "$rec" noteTid)"
  if [ "$with_firing" = "available" ] || [ "$worker_loop" = "available" ] ||
     [ "$note_tid" = "available" ]; then
    # The scenario's own Then. The record is printed before this failure so the observed availability is
    # visible beside the assertion.
    printf '%s\n' "$rec" >&2
    assertion_failed "a caller-selected lane/TID helper remains resolvable from the supported public imports" \
      "withFiringLane=$with_firing" "workerLoop=$worker_loop" "noteTid=$note_tid" \
      "note: a consumer importing LeanIn, LeanIn.Sched.Executor and LeanIn.Runtime.Basic must not resolve the two lane-entry helpers or the noteTid metric TID/index setter" \
      "record: $rec"
  fi
  [ "$with_firing" = "unavailable" ] ||
    setup_error "withFiringLane carries an unrecognised classification" \
      "withFiringLane=$with_firing" "record: $rec"
  [ "$worker_loop" = "unavailable" ] ||
    setup_error "workerLoop carries an unrecognised classification" \
      "workerLoop=$worker_loop" "record: $rec"
  [ "$note_tid" = "unavailable" ] ||
    setup_error "noteTid carries an unrecognised classification" \
      "noteTid=$note_tid" "record: $rec"
  printf '%s\n' "$rec"
  printf 'SD41 Then holds — withFiringLane=unavailable|workerLoop=unavailable|noteTid=unavailable|ownerRead=OptionBool\n'
}

# --- SD42 ------------------------------------------------------------------------------------------
# The measured registration's direct `OwnerStop.commitOwner` is issued from the unregistered caller thread; its
# public `Snapshot.pinnedBroadcasts` delta is SD42's own Then. The owner-lane control and the ordinary foreign
# `commit` are the same-run positive controls for the classifier and for the counter detector.
check_sd42() {
  local rec="$1" fields
  fields="$(record_fields "${rec#sd|}")"
  [ "$fields" = "scenario ownerMatch ownerAdmission ownerBefore ownerAfter ownerWakeDelta detectorParked detectorAdmission detectorBefore detectorAfter detectorWakeDelta detectorConsumed directParked directMatch directAdmission directBefore directAfter foreignWakeDelta done" ] ||
    setup_error "SD42 record fields are [$fields], not the staged order" "record: $rec"
  require_nats "$rec" ownerBefore ownerAfter ownerWakeDelta detectorParked detectorBefore \
    detectorAfter detectorWakeDelta detectorConsumed directParked directBefore directAfter foreignWakeDelta
  # The staged state both foreign calls were made in: the sole carrier was parked at each call, and the detector
  # control's action was consumed before the measured one was issued. An absent park is setup, never the Then.
  [ "$(field "$rec" detectorParked)" -gt 0 ] && [ "$(field "$rec" directParked)" -gt 0 ] ||
    setup_error "a foreign control was issued without the public snapshot showing the carrier parked" "record: $rec"
  [ "$(field "$rec" detectorConsumed)" -eq 1 ] ||
    setup_error "the detector control's action was not consumed before the measured call" "record: $rec"
  # The deltas are the observed differences of the public readings; a record that disagrees with its own
  # numbers is malformed rather than an outcome.
  [ "$(field "$rec" ownerWakeDelta)" -eq "$(( $(field "$rec" ownerAfter) - $(field "$rec" ownerBefore) ))" ] ||
    setup_error "ownerWakeDelta is not the observed difference of the public readings" "record: $rec"
  [ "$(field "$rec" detectorWakeDelta)" -eq "$(( $(field "$rec" detectorAfter) - $(field "$rec" detectorBefore) ))" ] ||
    setup_error "detectorWakeDelta is not the observed difference of the public readings" "record: $rec"
  [ "$(field "$rec" foreignWakeDelta)" -eq "$(( $(field "$rec" directAfter) - $(field "$rec" directBefore) ))" ] ||
    setup_error "foreignWakeDelta is not the observed difference of the public readings" "record: $rec"
  # The owner-lane positive control: the item ran on worker 1's genuine registered firing lane, committed its
  # own registration as accepted, and left the broadcast counter alone.
  [ "$(field "$rec" ownerMatch)" = "some:true" ] ||
    assertion_failed "the owner-control item did not run on worker 1's registered firing lane" \
      "ownerMatch=$(field "$rec" ownerMatch)" "record: $rec"
  [ "$(field "$rec" ownerAdmission)" = "accepted" ] ||
    assertion_failed "the owner-control commit was not accepted" \
      "ownerAdmission=$(field "$rec" ownerAdmission)" "record: $rec"
  [ "$(field "$rec" ownerWakeDelta)" = "0" ] ||
    assertion_failed "the owner-lane commit raised the public broadcast counter" \
      "ownerWakeDelta=$(field "$rec" ownerWakeDelta)" "record: $rec"
  # The ordinary foreign `commit` is the affirmative control for the same counter detector.
  [ "$(field "$rec" detectorAdmission)" = "accepted" ] ||
    assertion_failed "the ordinary foreign commit was not accepted" \
      "detectorAdmission=$(field "$rec" detectorAdmission)" "record: $rec"
  [ "$(field "$rec" detectorWakeDelta)" = "1" ] ||
    assertion_failed "the ordinary foreign commit did not raise the public broadcast counter exactly once" \
      "detectorWakeDelta=$(field "$rec" detectorWakeDelta)" "record: $rec"
  # The measured boundary. The unregistered caller carries no runtime lane, so the classifier must answer none,
  # and the direct operation must still take the broadcast-safe route.
  [ "$(field "$rec" directMatch)" = "none" ] ||
    assertion_failed "the unregistered caller thread read as a registered owner lane" \
      "directMatch=$(field "$rec" directMatch)" "record: $rec"
  [ "$(field "$rec" directAdmission)" = "accepted" ] ||
    assertion_failed "the direct commitOwner from the unregistered caller was not accepted" \
      "directAdmission=$(field "$rec" directAdmission)" "record: $rec"
  [ "$(field "$rec" foreignWakeDelta)" = "1" ] ||
    assertion_failed "the direct commitOwner from the unregistered caller did not raise the public broadcast counter exactly once" \
      "directBefore=$(field "$rec" directBefore)" "directAfter=$(field "$rec" directAfter)" \
      "foreignWakeDelta=$(field "$rec" foreignWakeDelta)" "record: $rec"
  printf 'SD42 Then holds — ownerMatch=some:true|ownerAdmission=accepted|ownerWakeDelta=0|detectorAdmission=accepted|detectorWakeDelta=1|directMatch=none|directAdmission=accepted|foreignWakeDelta=1\n'
}

# --- SD25E -----------------------------------------------------------------------------------------
check_sd25e() {
  local rec="$1" fields
  fields="$(record_fields "${rec#sd|}")"
  [ "$fields" = "scenario serve child clockPolled preOwnerPoll preHeld preReady postOwnerPoll postHeld postReady emptyServe emptyClockPolled emptyOwnerPoll done" ] ||
    setup_error "SD25E record fields are [$fields], not the staged order" "record: $rec"
  [ "$(field "$rec" child)" = "settled" ] ||
    setup_error "the SD25E child was not the staged already-settled handle" "record: $rec"
  [ "$(field "$rec" clockPolled)" = "1" ] ||
    setup_error "the harness clock's poll gate was never reached; the stop order was not staged" "record: $rec"
  [ "$(field "$rec" emptyClockPolled)" = "1" ] ||
    setup_error "the empty-membership phase never reached a poll before the stop" "record: $rec"
  require_nats "$rec" preOwnerPoll preHeld preReady postOwnerPoll postHeld postReady emptyOwnerPoll
  # Exactly one owner-poll prompt per child completion: the scenario stages one already-settled child, so the
  # sink holds exactly one prompt before the stop.
  [ "$(field "$rec" preOwnerPoll)" = "1" ] ||
    assertion_failed "the owner-poll sink did not hold exactly one prompt for the one settled child" \
      "preOwnerPoll=$(field "$rec" preOwnerPoll)" "preHeld=$(field "$rec" preHeld)" "record: $rec"
  [ "$(field "$rec" preHeld)" -ge "$(field "$rec" preOwnerPoll)" ] ||
    assertion_failed "held did not include the pending owner-poll prompt in the same sample" \
      "preOwnerPoll=$(field "$rec" preOwnerPoll)" "preHeld=$(field "$rec" preHeld)" "record: $rec"
  [ "$(field "$rec" preReady)" -ge "$(field "$rec" preOwnerPoll)" ] ||
    assertion_failed "ready did not include the pending owner-poll prompt in the same sample" \
      "preOwnerPoll=$(field "$rec" preOwnerPoll)" "preReady=$(field "$rec" preReady)" "record: $rec"
  [ "$(field "$rec" serve)" = "ok" ] ||
    assertion_failed "the all-settled drain did not release cleanly after the stop" \
      "serve=$(field "$rec" serve)" "record: $rec"
  [ "$(field "$rec" postOwnerPoll)" = "0" ] ||
    assertion_failed "the post-drain owner-poll sink still held an item" \
      "postOwnerPoll=$(field "$rec" postOwnerPoll)" "record: $rec"
  [ "$(field "$rec" postHeld)" = "0" ] ||
    assertion_failed "the post-drain executor still held work" \
      "postHeld=$(field "$rec" postHeld)" "record: $rec"
  [ "$(field "$rec" postReady)" = "0" ] ||
    assertion_failed "the post-drain executor still reported ready work" \
      "postReady=$(field "$rec" postReady)" "record: $rec"
  # The empty-membership phase completes with an empty membership, so its own executor's owner-poll sink holds
  # zero prompts.
  [ "$(field "$rec" emptyOwnerPoll)" = "0" ] ||
    assertion_failed "the empty-membership phase left an owner-poll prompt in its sink" \
      "emptyOwnerPoll=$(field "$rec" emptyOwnerPoll)" "record: $rec"
  [ "$(field "$rec" emptyServe)" = "ok" ] ||
    assertion_failed "the empty-membership drain did not release cleanly after the stop" \
      "emptyServe=$(field "$rec" emptyServe)" "record: $rec"
  printf 'SD25E holds — preOwnerPoll=%s|preHeld=%s|preReady=%s|serve=ok|postOwnerPoll=0|postHeld=0|postReady=0|emptyServe=ok|emptyOwnerPoll=0\n' \
    "$(field "$rec" preOwnerPoll)" "$(field "$rec" preHeld)" "$(field "$rec" preReady)"
}

# --- SD43 ------------------------------------------------------------------------------------------
check_sd43() {
  local rec="$1" fields
  fields="$(record_fields "${rec#sd|}")"
  [ "$fields" = "scenario connect1 ungatedA ungatedB ungatedSettles connect2 gatedA gatedB gatedSettles connect3 capLeader capFollower capLeaderSettles capFollowerSettles done" ] ||
    setup_error "SD43 record fields are [$fields], not the staged order" "record: $rec"
  require_nats "$rec" ungatedSettles gatedSettles capLeaderSettles capFollowerSettles

  # Staged prerequisites: all three loopback connects succeeded and the ungated live pair is the both-ok
  # positive control with one completion per close.
  [ "$(field "$rec" connect1)" = "ok" ] || setup_error "the ungated loopback connect did not succeed" \
    "connect1=$(field "$rec" connect1)" "record: $rec"
  [ "$(field "$rec" connect2)" = "ok" ] || setup_error "the gated loopback connect did not succeed" \
    "connect2=$(field "$rec" connect2)" "record: $rec"
  [ "$(field "$rec" connect3)" = "ok" ] || setup_error "the capability-less leader loopback connect did not succeed" \
    "connect3=$(field "$rec" connect3)" "record: $rec"
  [ "$(field "$rec" ungatedA)" = "ok" ] && [ "$(field "$rec" ungatedB)" = "ok" ] ||
    setup_error "the ungated both-ok control did not hold" \
      "ungatedA=$(field "$rec" ungatedA)" "ungatedB=$(field "$rec" ungatedB)" "record: $rec"
  [ "$(field "$rec" ungatedSettles)" = "2" ] ||
    setup_error "the ungated positive control did not finish exactly once per close" \
      "ungatedSettles=$(field "$rec" ungatedSettles)" "record: $rec"

  # The scenario's own Then: both gated closes settle with the designated closed error and both completion
  # continuations run on the owner lane after the stop.
  [ "$(field "$rec" gatedA)" = "error:closed" ] ||
    assertion_failed "the gated follower close did not settle with the designated closed error after the stop" \
      "gatedA=$(field "$rec" gatedA)" "gatedB=$(field "$rec" gatedB)" \
      "gatedSettles=$(field "$rec" gatedSettles)" "record: $rec"
  [ "$(field "$rec" gatedB)" = "error:closed" ] ||
    assertion_failed "the gated leader close did not settle with the designated closed error after the stop" \
      "gatedA=$(field "$rec" gatedA)" "gatedB=$(field "$rec" gatedB)" \
      "gatedSettles=$(field "$rec" gatedSettles)" \
      "note: an empty gatedB is a lost close-settlement continuation after the stop" "record: $rec"
  [ "$(field "$rec" gatedSettles)" = "2" ] ||
    assertion_failed "the gated pair did not finish exactly once per close" \
      "gatedSettles=$(field "$rec" gatedSettles)" \
      "note: each gated close must run its completion continuation exactly once after the stop" \
      "record: $rec"

  # The capability-less leader phase: the leader close under the context with ownerStop none and the
  # capability-bearing follower each settle with the designated closed error exactly once.
  [ "$(field "$rec" capLeader)" = "error:closed" ] ||
    assertion_failed "the capability-less leader close did not settle with the designated closed error" \
      "capLeader=$(field "$rec" capLeader)" "capFollower=$(field "$rec" capFollower)" \
      "capLeaderSettles=$(field "$rec" capLeaderSettles)" \
      "capFollowerSettles=$(field "$rec" capFollowerSettles)" \
      "note: an empty capLeader is a lost post-stop settlement continuation" "record: $rec"
  [ "$(field "$rec" capFollower)" = "error:closed" ] ||
    assertion_failed "the capability-bearing follower close did not settle with the designated closed error" \
      "capLeader=$(field "$rec" capLeader)" "capFollower=$(field "$rec" capFollower)" "record: $rec"
  [ "$(field "$rec" capLeaderSettles)" = "1" ] ||
    assertion_failed "the capability-less leader close did not run its continuation exactly once" \
      "capLeaderSettles=$(field "$rec" capLeaderSettles)" "record: $rec"
  [ "$(field "$rec" capFollowerSettles)" = "1" ] ||
    assertion_failed "the capability-bearing follower close did not run its continuation exactly once" \
      "capFollowerSettles=$(field "$rec" capFollowerSettles)" "record: $rec"
  printf 'SD43 Then holds — gatedA=%s|gatedB=%s|gatedSettles=%s|capLeader=%s|capFollower=%s|capLeaderSettles=1|capFollowerSettles=1\n' \
    "$(field "$rec" gatedA)" "$(field "$rec" gatedB)" "$(field "$rec" gatedSettles)" \
    "$(field "$rec" capLeader)" "$(field "$rec" capFollower)"
}

# --- SD44 ------------------------------------------------------------------------------------------
check_sd44() {
  local rec="$1" fields
  client_record="$(head -n 1 "$tmp/$label.client" 2>/dev/null || true)"
  fields="$(record_fields "${rec#sd|}")"
  [ "$fields" = "scenario serve serveKind bodyRuns recv stopping stoppingAtBodyReturn steward done" ] ||
    setup_error "SD44 record fields are [$fields], not the staged order" "record: $rec"
  [ "$(serve_client_fields)" = "first second third" ] ||
    setup_error "SD44 client record fields are [$(serve_client_fields)], not the staged order" \
      "record: $client_record"
  require_nats "$rec" bodyRuns stopping stoppingAtBodyReturn
  [ "$(field "$rec" steward)" = "-" ] ||
    setup_error "the contract steward failed before closing admission" "steward=$(field "$rec" steward)"
  [ "$(field "$rec" bodyRuns)" = "1" ] ||
    setup_error "the accepted body did not run exactly once" "bodyRuns=$(field "$rec" bodyRuns)" "record: $rec"
  [ "$(field "$rec" stopping)" = "1" ] ||
    setup_error "the executor was not stopping after the read" "record: $rec"
  [ "$(field "$rec" stoppingAtBodyReturn)" = "1" ] ||
    setup_error "the accepted body returned before admission closed" "record: $rec"
  [ "$(field "$client_record" first)" = "closed" ] ||
    setup_error "the accepted connection was not closed after its body finished" "client: $client_record"

  # The scenario's own Then: the non-pinned body's awaited read stays live through the stop and completes with
  # the peer's one-byte data value, the body returns normally after the stop, and the serving call returns ok.
  [ "$(field "$rec" recv)" = "ok:bytes1:x" ] ||
    assertion_failed "the non-pinned body's awaited read did not complete with the peer's byte after the stop" \
      "recv=$(field "$rec" recv)" "serve=$(field "$rec" serve)" \
      "serveKind=$(field "$rec" serveKind)" \
      "note: a closed/loop-gone error means the stop hook closed the body rather than keeping it live on the provider route" \
      "record: $rec"
  [ "$(field "$rec" serve)" = "ok" ] ||
    assertion_failed "serveShared did not return cleanly after the accepted body completed post-stop" \
      "serve=$(field "$rec" serve)" "serveKind=$(field "$rec" serveKind)" "record: $rec"
  printf 'SD44 Then holds — recv=%s|serve=ok|stoppingAtBodyReturn=1|clientFirst=closed\n' \
    "$(field "$rec" recv)"
}

# --- SD46 / SD47 -----------------------------------------------------------------------------------
check_sd46() {
  local rec="$1"
  sd_foreign_stop_parser_control
  sd46_record_fields "$rec" ||
    setup_error "SD46 record is absent, repeated, reordered or malformed" "record: $rec"
  require_nats "$rec" rawSettled rawLiveBefore rawLiveAfter directSettled directLiveBefore directLiveAfter \
    postRawLive postDirectLive
  [ "$(field "$rec" steward)" = "-" ] ||
    setup_error "the contract steward failed before or around closing admission" \
      "steward=$(field "$rec" steward)"
  [ "$(field "$rec" rawLiveBefore)" = "1" ] ||
    setup_error "the pre-stop ticketed raw live detector did not read 1" \
      "rawLiveBefore=$(field "$rec" rawLiveBefore)" "record: $rec"
  [ "$(field "$rec" directLiveBefore)" = "1" ] ||
    setup_error "the owner-thread pre-stop direct live detector did not read 1" \
      "directLiveBefore=$(field "$rec" directLiveBefore)" "record: $rec"

  # The scenario's own Then: foreign stop returns cleanly with no throwing callback, both pending callbacks settle
  # once with the exact existing stopped error, both same-detector live readings drop to 0, post-stop admissions on
  # both connections are refused as userError with no new live registration, and cleanup close succeeds.
  [ "$(field "$rec" stop)" = "ok" ] && [ "$(field "$rec" stopErrorKind)" = "-" ] &&
    [ "$(field "$rec" stopErrorText)" = "-" ] ||
    assertion_failed "the foreign Runtime.Io.stop did not return cleanly" \
      "stop=$(field "$rec" stop)" "stopErrorKind=$(field "$rec" stopErrorKind)" \
      "stopErrorText=$(field "$rec" stopErrorText)" "record: $rec"
  [ "$(field "$rec" rawSettled)" = "1" ] ||
    assertion_failed "the pending general ticketed raw callback did not settle exactly once" \
      "rawSettled=$(field "$rec" rawSettled)" "rawErrorKind=$(field "$rec" rawErrorKind)" \
      "rawErrorText=$(field "$rec" rawErrorText)" "record: $rec"
  [ "$(field "$rec" rawErrorKind)" = "userError" ] &&
    [ "$(field "$rec" rawErrorText)" = "Io: the loop was stopped while a raw operation was outstanding" ] ||
    assertion_failed "the raw callback did not receive the exact stopped error" \
      "rawErrorKind=$(field "$rec" rawErrorKind)" "rawErrorText=$(field "$rec" rawErrorText)" \
      "record: $rec"
  [ "$(field "$rec" directSettled)" = "1" ] ||
    assertion_failed "the pending direct callback did not settle exactly once" \
      "directSettled=$(field "$rec" directSettled)" "directErrorKind=$(field "$rec" directErrorKind)" \
      "directErrorText=$(field "$rec" directErrorText)" "record: $rec"
  [ "$(field "$rec" directErrorKind)" = "userError" ] &&
    [ "$(field "$rec" directErrorText)" = "Io: the loop was stopped while a raw operation was outstanding" ] ||
    assertion_failed "the direct callback did not receive the exact stopped error" \
      "directErrorKind=$(field "$rec" directErrorKind)" \
      "directErrorText=$(field "$rec" directErrorText)" "record: $rec"
  [ "$(field "$rec" rawLiveAfter)" = "0" ] ||
    assertion_failed "the ticketed raw detector still reported a live registration after foreign stop" \
      "rawLiveBefore=$(field "$rec" rawLiveBefore)" "rawLiveAfter=$(field "$rec" rawLiveAfter)" \
      "record: $rec"
  [ "$(field "$rec" directLiveAfter)" = "0" ] ||
    assertion_failed "the direct live detector still reported a live registration after foreign stop" \
      "directLiveBefore=$(field "$rec" directLiveBefore)" "directLiveAfter=$(field "$rec" directLiveAfter)" \
      "record: $rec"
  [ "$(field "$rec" postRawAdmission)" = "refused" ] &&
    [ "$(field "$rec" postRawErrorKind)" = "userError" ] ||
    assertion_failed "the post-stop general raw admission was not refused with a userError" \
      "postRawAdmission=$(field "$rec" postRawAdmission)" \
      "postRawErrorKind=$(field "$rec" postRawErrorKind)" "record: $rec"
  [ "$(field "$rec" postRawLive)" = "0" ] ||
    assertion_failed "the refused post-stop raw admission left a live registration" \
      "postRawLive=$(field "$rec" postRawLive)" "record: $rec"
  [ "$(field "$rec" postDirectAdmission)" = "refused" ] &&
    [ "$(field "$rec" postDirectErrorKind)" = "userError" ] ||
    assertion_failed "the post-stop direct admission was not refused with a userError" \
      "postDirectAdmission=$(field "$rec" postDirectAdmission)" \
      "postDirectErrorKind=$(field "$rec" postDirectErrorKind)" "record: $rec"
  [ "$(field "$rec" postDirectLive)" = "0" ] ||
    assertion_failed "the refused post-stop direct admission left a live registration" \
      "postDirectLive=$(field "$rec" postDirectLive)" "record: $rec"
  [ "$(field "$rec" cleanupClose)" = "1" ] ||
    assertion_failed "the public cleanup close was refused after foreign stop" \
      "cleanupClose=$(field "$rec" cleanupClose)" "record: $rec"
  printf 'SD46 Then holds — stop=ok|rawSettled=1|directSettled=1|rawLive=1->0|directLive=1->0|postRaw=refused|postDirect=refused|cleanupClose=1\n'
}

check_sd47() {
  local rec="$1" first second stop_text before_first before_second
  sd_foreign_stop_parser_control
  sd47_record_fields "$rec" ||
    setup_error "SD47 record is absent, repeated, reordered or malformed" "record: $rec"
  require_nats "$rec" directSettled rawLiveBefore rawLiveAfter directLiveBefore directLiveAfter
  [ "$(field "$rec" steward)" = "-" ] ||
    setup_error "the contract steward failed before or around closing admission" \
      "steward=$(field "$rec" steward)"
  [ "$(field "$rec" rawLiveBefore)" = "1" ] ||
    setup_error "the pre-stop ticketed raw live detector did not read 1" \
      "rawLiveBefore=$(field "$rec" rawLiveBefore)" "record: $rec"
  [ "$(field "$rec" directLiveBefore)" = "1" ] ||
    setup_error "the owner-thread pre-stop direct live detector did not read 1" \
      "directLiveBefore=$(field "$rec" directLiveBefore)" "record: $rec"

  # The scenario's own Then: both throwing raw callbacks were invoked despite the first throw, the direct drain
  # phase ran after the raw throw, the foreign stop raised the userError aggregate naming the first-thrown
  # sentinel first according to rawOrder and carrying the other sentinel, the direct callback got the exact
  # stopped error, and both live detectors read 0 afterwards.
  [ "$(field "$rec" rawAInvoked)" = "1" ] && [ "$(field "$rec" rawBInvoked)" = "1" ] ||
    assertion_failed "not both pending throwing raw callbacks were attempted" \
      "rawAInvoked=$(field "$rec" rawAInvoked)" "rawBInvoked=$(field "$rec" rawBInvoked)" \
      "rawOrder=$(field "$rec" rawOrder)" "record: $rec"
  case "$(field "$rec" rawOrder)" in
    A-first) first="SD47_RAW_A"; second="SD47_RAW_B" ;;
    B-first) first="SD47_RAW_B"; second="SD47_RAW_A" ;;
    *) first=""; second="" ;;
  esac
  [ -n "$first" ] ||
    assertion_failed "rawOrder did not name which throwing raw callback was attempted first" \
      "rawOrder=$(field "$rec" rawOrder)" "record: $rec"
  [ "$(field "$rec" stop)" = "error" ] && [ "$(field "$rec" stopErrorKind)" = "userError" ] ||
    assertion_failed "the foreign Runtime.Io.stop did not raise a userError aggregate" \
      "stop=$(field "$rec" stop)" "stopErrorKind=$(field "$rec" stopErrorKind)" \
      "stopErrorText=$(field "$rec" stopErrorText)" "record: $rec"
  stop_text="$(field "$rec" stopErrorText)"
  case "$stop_text" in
    *"$first"*) ;;
    *) assertion_failed "the foreign stop error text does not carry the first-thrown sentinel named by rawOrder" \
         "rawOrder=$(field "$rec" rawOrder)" "stopErrorText=$(field "$rec" stopErrorText)" \
         "expected first=$first" "record: $rec" ;;
  esac
  case "$stop_text" in
    *"$second"*) ;;
    *) assertion_failed "the aggregate foreign stop error text dropped the other throwing raw sentinel" \
         "rawOrder=$(field "$rec" rawOrder)" "stopErrorText=$(field "$rec" stopErrorText)" \
         "expected second=$second" "record: $rec" ;;
  esac
  before_first="${stop_text%%"$first"*}"
  before_second="${stop_text%%"$second"*}"
  [ "${#before_first}" -lt "${#before_second}" ] ||
    assertion_failed "the first-thrown sentinel named by rawOrder is not first in the aggregate stop error text" \
      "rawOrder=$(field "$rec" rawOrder)" "stopErrorText=$(field "$rec" stopErrorText)" \
      "record: $rec"
  [ "$(field "$rec" directSettled)" = "1" ] ||
    assertion_failed "the direct callback did not settle once across the throwing raw drain phase" \
      "directSettled=$(field "$rec" directSettled)" "directErrorKind=$(field "$rec" directErrorKind)" \
      "directErrorText=$(field "$rec" directErrorText)" "record: $rec"
  [ "$(field "$rec" directErrorKind)" = "userError" ] &&
    [ "$(field "$rec" directErrorText)" = "Io: the loop was stopped while a raw operation was outstanding" ] ||
    assertion_failed "the direct callback did not receive the exact stopped error" \
      "directErrorKind=$(field "$rec" directErrorKind)" \
      "directErrorText=$(field "$rec" directErrorText)" "record: $rec"
  [ "$(field "$rec" rawLiveAfter)" = "0" ] ||
    assertion_failed "the ticketed raw detector still reported a live registration after the throwing drain" \
      "rawLiveBefore=$(field "$rec" rawLiveBefore)" "rawLiveAfter=$(field "$rec" rawLiveAfter)" \
      "record: $rec"
  [ "$(field "$rec" directLiveAfter)" = "0" ] ||
    assertion_failed "the direct live detector still reported a live registration after foreign stop" \
      "directLiveBefore=$(field "$rec" directLiveBefore)" "directLiveAfter=$(field "$rec" directLiveAfter)" \
      "record: $rec"
  printf 'SD47 Then holds — rawOrder=%s|rawA=1|rawB=1|stop=error:userError|directSettled=1|rawLive=1->0|directLive=1->0\n' \
    "$(field "$rec" rawOrder)"
}

# --- SD45 ------------------------------------------------------------------------------------------
check_sd45() {
  local rec="$1" fields
  fields="$(record_fields "${rec#sd|}")"
  [ "$fields" = "scenario bodyRuns stopping outcome outcomeKind settles contWorker routeOutcome done" ] ||
    setup_error "SD45 record fields are [$fields], not the staged order" "record: $rec"
  require_nats "$rec" bodyRuns stopping settles
  [ "$(field "$rec" bodyRuns)" = "1" ] ||
    setup_error "the served pinned body did not run exactly once" "bodyRuns=$(field "$rec" bodyRuns)" "record: $rec"
  [ "$(field "$rec" stopping)" = "1" ] ||
    setup_error "the executor was not stopping after the body's own stop" "record: $rec"

  # The scenario's own Then: the post-stop Pinned.sleep settles with the designated closed error exactly once
  # on the owner lane and the pinned serving route returns cleanly.
  [ "$(field "$rec" outcome)" = "error" ] ||
    assertion_failed "the post-stop pinned sleep did not settle closed" \
      "outcome=$(field "$rec" outcome)" "outcomeKind=$(field "$rec" outcomeKind)" \
      "settles=$(field "$rec" settles)" "routeOutcome=$(field "$rec" routeOutcome)" \
      "note: an unsettled body leaves no recorded outcome and the route with no result" "record: $rec"
  [ "$(field "$rec" outcomeKind)" = "closed" ] ||
    assertion_failed "the post-stop pinned sleep did not settle with the designated closed error" \
      "outcomeKind=$(field "$rec" outcomeKind)" "record: $rec" \
      "note: only the exact designated closed message labels \`closed\`"
  [ "$(field "$rec" settles)" = "1" ] ||
    assertion_failed "the post-stop pinned sleep did not settle exactly once" \
      "settles=$(field "$rec" settles)" "record: $rec"
  [ "$(field "$rec" contWorker)" = "0" ] ||
    assertion_failed "the settlement did not run on the owner's carrier" \
      "contWorker=$(field "$rec" contWorker)" "record: $rec"
  [ "$(field "$rec" routeOutcome)" = "ok" ] ||
    assertion_failed "the pinned serving route did not return cleanly after the post-stop settlement" \
      "routeOutcome=$(field "$rec" routeOutcome)" "record: $rec"
  printf 'SD45 Then holds — outcome=error|outcomeKind=closed|settles=1|contWorker=0|routeOutcome=ok\n'
}

# --- SD27 ------------------------------------------------------------------------------------------
check_sd27() {
  local rec="$1" fields
  client_record="$(head -n 1 "$tmp/$label.client" 2>/dev/null || true)"
  fields="$(record_fields "${rec#sd|}")"
  [ "$fields" = "scenario stoppable synthetic serve done" ] ||
    setup_error "SD27 record fields are [$fields], not the staged order" "record: $rec"
  [ "$(serve_client_fields)" = "first second third" ] ||
    setup_error "SD27 client record fields are [$(serve_client_fields)], not the staged order" \
      "record: $client_record"
  [ "$(field "$rec" serve)" = "ok" ] ||
    setup_error "the SD27 serving route did not return cleanly" "record: $rec"
  [ "$(field "$client_record" first)" = "closed" ] ||
    setup_error "the SD27 accepted connection was not closed" "client: $client_record"

  # The scenario's own Then: the stoppable no-capability awaited completion settles through the operation's
  # pre-park error, while the token-less synthetic context keeps the shared route and completes from the peer's
  # byte. A parked stoppable step reads `none` here.
  [ "$(field "$rec" stoppable)" = "error:userError" ] ||
    assertion_failed "the stoppable no-capability awaited completion did not settle through its pre-park error" \
      "stoppable=$(field "$rec" stoppable)" \
      "note: a parked step leaves no result at the step's own return; the no-route path must refuse before parking" \
      "record: $rec"
  [ "$(field "$rec" synthetic)" = "ok:bytes1" ] ||
    assertion_failed "the synthetic token-less context did not keep the shared route" \
      "synthetic=$(field "$rec" synthetic)" "record: $rec"
  printf 'SD27 Then holds — stoppable=error:userError|synthetic=ok:bytes1\n'
}

# --- SD18TO ----------------------------------------------------------------------------------------
check_sd18to() {
  local rec="$1" fields
  fields="$(record_fields "${rec#sd|}")"
  [ "$(field "$rec" connect)" = "ok" ] ||
    setup_error "the SD18TO loopback connect did not succeed" \
      "connect=$(field "$rec" connect)" "record: $rec"
  case "$(field "$rec" variant)" in
    old)
      [ "$fields" = "scenario variant connect toForgedClose toOwnerClose done" ] ||
        setup_error "SD18TO old-variant record fields are [$fields], not the staged order" "record: $rec"
      if [ "$(field "$rec" toForgedClose)" = "error:io" ] && [ "$(field "$rec" toOwnerClose)" = "error:io" ]; then
        setup_error "SD18TO: the identity helper is not present; both closes carry no current identity, so the owner close cannot be distinguished" "record: $rec"
      fi
      [ "$(field "$rec" toForgedClose)" = "error:io" ] ||
        assertion_failed "a close under a context forged to worker 0 but identified as worker 1 was not refused as not the owner" \
          "toForgedClose=$(field "$rec" toForgedClose)" "record: $rec"
      [ "$(field "$rec" toOwnerClose)" = "ok" ] ||
        assertion_failed "the same client no longer closed under its owner lane's context" \
          "toOwnerClose=$(field "$rec" toOwnerClose)" "record: $rec"
      printf 'SD18TO Then holds (old variant) — toForgedClose=error:io|toOwnerClose=ok\n'
      ;;
    new)
      [ "$fields" = "scenario variant connect toForgedClose toInvalidClose toLiveClose invalidLane invalidOwnerStop invalidToken liveLane liveOwnerStop done" ] ||
        setup_error "SD18TO record fields are [$fields], not the staged order" "record: $rec"
      [ "$(field "$rec" invalidOwnerStop)" = "1" ] && [ "$(field "$rec" invalidToken)" = "1" ] &&
        [ "$(field "$rec" liveOwnerStop)" = "1" ] ||
        setup_error "the runtime-built contexts did not retain the executor token and settlement capability" "record: $rec"
      if [ "$(field "$rec" toLiveClose)" = "error:io" ]; then
        setup_error "SD18TO: the identity helper is not present; the live identity control was refused too" "record: $rec"
      fi
      [ "$(field "$rec" toForgedClose)" = "error:io" ] ||
        assertion_failed "a close under a context forged to worker 0 but identified as worker 1 was not refused as not the owner" \
          "toForgedClose=$(field "$rec" toForgedClose)" "record: $rec"
      [ "$(field "$rec" invalidLane)" = "none" ] ||
        assertion_failed "the invalid identity context still exposed a firing lane" \
          "invalidLane=$(field "$rec" invalidLane)" "record: $rec"
      [ "$(field "$rec" toInvalidClose)" = "error:io" ] ||
        assertion_failed "a token-bearing context with no current identity and a settlement capability was not refused" \
          "toInvalidClose=$(field "$rec" toInvalidClose)" \
          "note: the token-bearing step must not fall back to ownerStop; the fallback is synthetic-only" "record: $rec"
      [ "$(field "$rec" liveLane)" = "some:0" ] ||
        setup_error "the live identity control did not expose worker 0's lane" "liveLane=$(field "$rec" liveLane)" "record: $rec"
      [ "$(field "$rec" toLiveClose)" = "ok" ] ||
        assertion_failed "the live identity control could not close under the runtime context" \
          "toLiveClose=$(field "$rec" toLiveClose)" "record: $rec"
      printf 'SD18TO Then holds — toForgedClose=error:io|toInvalidClose=error:io|toLiveClose=ok|invalidLane=none|liveLane=some:0\n'
      ;;
    *)
      setup_error "SD18TO record carried no recognised variant" "record: $rec"
      ;;
  esac
}

# --- SD18T -----------------------------------------------------------------------------------------
check_sd18t() {
  local rec="$1" fields
  fields="$(record_fields "${rec#sd|}")"
  [ "$fields" = "scenario connect1 connect2 ungatedA ungatedB ungatedSettles gatedA gatedB gatedSettles done" ] ||
    setup_error "SD18T record fields are [$fields], not the staged order" "record: $rec"
  require_nats "$rec" ungatedSettles gatedSettles
  [ "$(field "$rec" connect1)" = "ok" ] && [ "$(field "$rec" connect2)" = "ok" ] ||
    setup_error "a loopback pinned connect did not succeed" \
      "connect1=$(field "$rec" connect1)" "connect2=$(field "$rec" connect2)" "record: $rec"
  [ "$(field "$rec" ungatedA)" = "ok" ] && [ "$(field "$rec" ungatedB)" = "ok" ] ||
    setup_error "the ungated both-ok control did not hold" \
      "ungatedA=$(field "$rec" ungatedA)" "ungatedB=$(field "$rec" ungatedB)" "record: $rec"

  [ "$(field "$rec" gatedA)" = "error:closed" ] ||
    assertion_failed "the follower close did not settle with the designated closed error after the stop" \
      "gatedA=$(field "$rec" gatedA)" "gatedB=$(field "$rec" gatedB)" \
      "note: only the close arbitration's designated closed result labels \`error:closed\`; another error kind means the close failed for a different reason, and \`ok\` means it was not settled by the close arbitration" \
      "record: $rec"
  [ "$(field "$rec" gatedB)" = "error:closed" ] ||
    assertion_failed "the leader close did not settle with the designated closed error after the stop" \
      "gatedA=$(field "$rec" gatedA)" "gatedB=$(field "$rec" gatedB)" "record: $rec"
  [ "$(field "$rec" ungatedSettles)" = "2" ] ||
    assertion_failed "the ungated pair did not finish exactly once per close" \
      "ungatedSettles=$(field "$rec" ungatedSettles)" \
      "note: the two distinct ungated outcome cells were populated, so the shared completion counter must show one finish for closeA and one for closeB" \
      "record: $rec"
  [ "$(field "$rec" gatedSettles)" = "2" ] ||
    assertion_failed "the gated pair did not finish exactly once per close" \
      "gatedSettles=$(field "$rec" gatedSettles)" \
      "note: the two distinct gated outcome cells were populated, so the shared completion counter must show one finish for closeA and one for closeB" \
      "record: $rec"
  printf 'SD18T Then holds — gatedA=%s|gatedB=%s|ungatedA=ok|ungatedB=ok|ungatedSettles=%s|gatedSettles=%s\n' \
    "$(field "$rec" gatedA)" "$(field "$rec" gatedB)" \
    "$(field "$rec" ungatedSettles)" "$(field "$rec" gatedSettles)"
}

# --- SD18TN ----------------------------------------------------------------------------------------
check_sd18tn() {
  local rec="$1" fields
  fields="$(record_fields "${rec#sd|}")"
  [ "$fields" = "scenario connect leader follower followerSettles second secondNow leaderAtSecond stoppingAtSecond programRuns ncConnect ncLeader ncCanceledTerminal ncCanceledContinuations ncLiveTerminal ncLiveContinuations ncParkedBeforeStop ncStopping done" ] ||
    setup_error "SD18TN record fields are [$fields], not the staged order" "record: $rec"
  require_nats "$rec" followerSettles stoppingAtSecond programRuns ncCanceledContinuations \
    ncLiveContinuations ncParkedBeforeStop ncStopping
  [ "$(field "$rec" connect)" = "ok" ] ||
    setup_error "the loopback pinned connect did not succeed" \
      "connect=$(field "$rec" connect)" "record: $rec"
  [ "$(field "$rec" leader)" = "ok" ] ||
    setup_error "the capability-less leader close did not produce its live result" \
      "leader=$(field "$rec" leader)" "record: $rec"
  [ "$(field "$rec" programRuns)" = "1" ] ||
    setup_error "the caller did not reach the follower's settlement" "record: $rec"
  [ "$(field "$rec" stoppingAtSecond)" = "0" ] ||
    setup_error "the executor was already stopping when the second close ran" "record: $rec"
  [ "$(field "$rec" leaderAtSecond)" = "none" ] ||
    setup_error "the leader had already produced its result when the second close ran" \
      "leaderAtSecond=$(field "$rec" leaderAtSecond)" "record: $rec"

  # The scenario's own Then, in this order: the no-capability/no-admission close returns the local `.io`
  # refusal at that call instant (before the leader result), and the registered follower later receives the
  # leader's exact result exactly once.
  [ "$(field "$rec" secondNow)" = "error:io" ] ||
    assertion_failed "the no-capability/no-admission close did not return the local .io refusal before the leader result" \
      "secondNow=$(field "$rec" secondNow)" "leaderAtSecond=$(field "$rec" leaderAtSecond)" \
      "note: a parked follower would show none here and would later receive the leader result" \
      "record: $rec"
  [ "$(field "$rec" second)" = "error:io" ] ||
    assertion_failed "the no-capability/no-admission close did not settle with the local .io refusal" \
      "second=$(field "$rec" second)" "record: $rec"
  [ "$(field "$rec" follower)" = "$(field "$rec" leader)" ] ||
    assertion_failed "the capability-bearing follower did not receive the leader's exact result" \
      "leader=$(field "$rec" leader)" "follower=$(field "$rec" follower)" "record: $rec"
  [ "$(field "$rec" followerSettles)" = "1" ] ||
    assertion_failed "the follower's continuation did not run exactly once" \
      "followerSettles=$(field "$rec" followerSettles)" "record: $rec"

  # SD18TNC's staged prerequisites: the second close stage ran on a fresh live connection, both typed-sidecar
  # followers had parked at their own step (neither continuation ran synchronously), and admission was closed.
  [ "$(field "$rec" ncConnect)" = "ok" ] ||
    setup_error "the SD18TNC second loopback connect did not succeed" \
      "ncConnect=$(field "$rec" ncConnect)" "record: $rec"
  [ "$(field "$rec" ncParkedBeforeStop)" = "1" ] ||
    setup_error "a typed-sidecar follower did not park at its close step before the stop" \
      "ncCanceledContinuations=$(field "$rec" ncCanceledContinuations)" \
      "ncLiveContinuations=$(field "$rec" ncLiveContinuations)" "record: $rec"
  [ "$(field "$rec" ncStopping)" = "1" ] ||
    setup_error "admission was not closed for the SD18TNC refusal" "record: $rec"

  # SD18TNC's own Then: the cancelled follower's local terminal is the cancellation gate — no user continuation
  # and no fabricated result — while the identical live-token control receives exactly the designated closed error
  # once. The public record does not read the close-waiter list or any OwnerStop registry.
  [ "$(field "$rec" ncCanceledContinuations)" = "0" ] ||
    assertion_failed "the cancelled typed-sidecar follower ran its user continuation" \
      "ncCanceledTerminal=$(field "$rec" ncCanceledTerminal)" \
      "ncCanceledContinuations=$(field "$rec" ncCanceledContinuations)" "record: $rec"
  [ "$(field "$rec" ncCanceledTerminal)" = "none" ] ||
    assertion_failed "the cancelled typed-sidecar follower reported a result" \
      "ncCanceledTerminal=$(field "$rec" ncCanceledTerminal)" "record: $rec"
  [ "$(field "$rec" ncLiveTerminal)" = "error:closed" ] ||
    assertion_failed "the live typed-sidecar control did not receive the exact closed error" \
      "ncLiveTerminal=$(field "$rec" ncLiveTerminal)" \
      "note: the live follower must receive exactly the designated closed Net error from the refused delivery" \
      "record: $rec"
  [ "$(field "$rec" ncLiveContinuations)" = "1" ] ||
    assertion_failed "the live typed-sidecar control did not run exactly once" \
      "ncLiveContinuations=$(field "$rec" ncLiveContinuations)" "record: $rec"
  printf 'SD18TN Then holds — secondNow=error:io before leader|follower=%s|followerSettles=1|ncCanceledContinuations=0|ncLiveTerminal=error:closed|ncLiveContinuations=1\n' \
    "$(field "$rec" follower)"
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
  [ "$(field "$rec" stopWins)" = "closed" ] ||
    assertion_failed "the pending sleep did not settle with the designated closed error when the STOP won" \
      "stopWins=$(field "$rec" stopWins)" "routeOutcome=$(field "$rec" routeOutcome)" \
      "note: only the exact designated closed message labels `closed`; a plain userError means the stop's settlement did not reach the sleep" \
      "record: $rec"
  [ "$(field "$rec" stopWinsSettles)" = "1" ] ||
    assertion_failed "the stop-wins order did not settle the sleep exactly once" \
      "stopWinsSettles=$(field "$rec" stopWinsSettles)" "record: $rec"
  [ "$(field "$rec" lateAdds)" = "1" ] ||
    assertion_failed "the late timer added a second settlement or a lane entry after the drain" \
      "lateAdds=$(field "$rec" lateAdds)" "record: $rec"
  [ "$(field "$rec" laneResidue)" = "0" ] ||
    assertion_failed "the late timer left an entry on the owner's lane" \
      "laneResidue=$(field "$rec" laneResidue)" "record: $rec"
  printf 'SD12 Then holds — timerWins=value|stopWins=closed|lateAdds=1|laneResidue=0\n'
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
  [ "$(field "$rec" outcomeKind)" = "closed" ] ||
    assertion_failed "the settlement is not the designated closed error" \
      "outcomeKind=$(field "$rec" outcomeKind)" "record: $rec" \
      "note: only the exact designated closed message labels `closed`; a plain userError means the stop's settlement did not reach the parked computation"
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
  printf '%s Then holds — outcome=error|outcomeKind=closed|settles=1|contWorker=0|laneResidue=0\n' "$label"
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
  local rec="$1" fields sorted
  fields="$(record_fields "${rec#sd|}")"
  [ "$fields" = "scenario sameIndex sameOwner foreignCommit laneAfterForeign ownerCommit laneAfterOwner secondRegister laneAfterStop laneOtherExecutor deliveredOwner deliveredOther pairs stopping done" ] ||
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
  # Depth evidence: the registering executor's lane holds the committed settlement and the still-registered
  # one; the other executor's lane holds nothing.
  [ "$(field "$rec" deliveredOther)" = "0" ] ||
    assertion_failed "the other executor's lane delivered a settlement" \
      "deliveredOther=$(field "$rec" deliveredOther)" "record: $rec"
  [ "$(field "$rec" deliveredOwner)" = "2" ] ||
    setup_error "the registering executor's lane did not yield the two staged settlements" "record: $rec"
  # Identity evidence: both deliveries report their own identity and worker 0, the owner that named them; the
  # refused foreign commit contributed no third entry.
  sorted="$(printf '%s\n' "$(field "$rec" pairs)" | tr ',' '\n' | sort | paste -sd, -)"
  [ "$sorted" = "11@0,22@0" ] ||
    assertion_failed "a settlement was delivered on a worker other than the owner that named it" \
      "pairs=$(field "$rec" pairs)" "sorted=$sorted" \
      "laneAfterStop=$(field "$rec" laneAfterStop)" \
      "laneOtherExecutor=$(field "$rec" laneOtherExecutor)" "record: $rec"
  printf 'SD21 Then holds — sameOwner=0|foreignCommit=refused|ownerCommit=accepted|laneAfterStop=2|pairs=%s\n' \
    "$(field "$rec" pairs)"
}

# --- SD18 ------------------------------------------------------------------------------------------
check_sd18() {
  local rec="$1" fields sorted
  fields="$(record_fields "${rec#sd|}")"
  [ "$fields" = "scenario workers ownerCancel wrongOwnerCancel wrongOwnerCommit ownerCommit repeatCommit laneAfterWrongOwnerCommit laneAfterOwnerCommit laneAfterRepeatCommit postStopRegister postStopCommit laneAfterStop laneWorker1AfterStop delivered0 delivered1 pairs stopping laneAfterPostCommit done" ] ||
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
  # Depth evidence: the stop left exactly the two registrations that were still live.
  [ "$(field "$rec" laneAfterStop)" = "2" ] ||
    assertion_failed "the stop did not place exactly the two still-registered settlements on the owner's lane" \
      "laneAfterStop=$(field "$rec" laneAfterStop)" \
      "laneAfterRepeatCommit=$(field "$rec" laneAfterRepeatCommit)" "record: $rec"
  # Identity evidence: the surviving entries are delivered through the public take on worker 0's lane and
  # report their own identities. `11` is retired by the owner's cancel, so it must not appear; `22` (left live
  # by the wrong-owner cancel) and `33` (the accepted commit) must, both on worker 0; nothing may be delivered
  # on worker 1, and the refused post-close `44` must not appear either.
  [ "$(field "$rec" delivered1)" = "0" ] ||
    assertion_failed "worker 1's lane delivered a settlement it was never registered for" \
      "delivered1=$(field "$rec" delivered1)" "record: $rec"
  [ "$(field "$rec" delivered0)" = "2" ] ||
    setup_error "worker 0's lane did not yield the two staged settlements" \
      "delivered0=$(field "$rec" delivered0)" "record: $rec"
  sorted="$(printf '%s\n' "$(field "$rec" pairs)" | tr ',' '\n' | sort | paste -sd, -)"
  [ "$sorted" = "22@0,33@0" ] ||
    assertion_failed "the delivered settlements are not the retired/retained arbitration the stop performed" \
      "pairs=$(field "$rec" pairs)" "sorted=$sorted" \
      "laneAfterStop=$(field "$rec" laneAfterStop)" \
      "laneAfterPostCommit=$(field "$rec" laneAfterPostCommit)" "record: $rec"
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
  printf 'SD18 Then holds — wrongOwnerCommit=refused|ownerCommit=accepted|repeatCommit=refused|laneAfterStop=%s|pairs=%s|postStopRegister=none|postStopCommit=refused\n' \
    "$(field "$rec" laneAfterStop)" "$(field "$rec" pairs)"
}

build_driver
peer_source
case "$label" in
  SD11 | SD12 | SD15 | SD17 | SD45) rec="$(run_pinned_scenario)" ;;
  SD18T | SD18TN | SD18TO | SD43) rec="$(run_tcp_scenario)" ;;
  SD24 | SD26 | SD27 | SD44) rec="$(run_serve_scenario)" ;;
  SD46 | SD47) rec="$(run_foreign_stop_scenario)" ;;
  SD28 | SD29 | SD30 | SD31 | SD32 | SD35 | SD36 | SD37 | SD39 | SD40) rec="$(run_stop_drain_control)" ;;
  SD41) rec="$(run_sd41)" ;;
  *) rec="$(run_scenario)" ;;
esac
case "$label" in
  SD1) check_sd1 "$rec" ;;
  SD4N) check_sd4n "$rec" ;;
  SD8) check_sd8 "$rec" ;;
  SD8S) check_sd8s "$rec" ;;
  SD8T) check_sd8t "$rec" ;;
  SD9) check_sd9 "$rec" ;;
  SD13) check_sd13 "$rec" ;;
  SD14) check_sd14 "$rec" ;;
  SD18) check_sd18 "$rec" ;;
  SD21) check_sd21 "$rec" ;;
  SD23) check_sd23 "$rec" ;;
  SD24) check_sd24 "$rec" ;;
  SD26) check_sd26 "$rec" ;;
  SD11 | SD15 | SD17) check_pinned "$rec" ;;
  SD12) check_sd12 "$rec" ;;
  SD18T) check_sd18t "$rec" ;;
  SD18TN) check_sd18tn "$rec" ;;
  SD18TO) check_sd18to "$rec" ;;
  SD43) check_sd43 "$rec" ;;
  SD44) check_sd44 "$rec" ;;
  SD46) check_sd46 "$rec" ;;
  SD47) check_sd47 "$rec" ;;
  SD45) check_sd45 "$rec" ;;
  SD25E) check_sd25e "$rec" ;;
  SD31) check_sd31 "$rec" ;;
  SD32) check_sd32 "$rec" ;;
  SD35) check_sd35 "$rec" ;;
  SD37) check_sd37 "$rec" ;;
  SD36) check_sd36 "$rec" ;;
  SD39) check_sd39 "$rec" ;;
  SD40) check_sd40 "$rec" ;;
  SD28) check_sd28 "$rec" ;;
  SD29) check_sd29 "$rec" ;;
  SD30) check_sd30 "$rec" ;;
  SD27) check_sd27 "$rec" ;;
  SD41) check_sd41 "$rec" ;;
  SD42) check_sd42 "$rec" ;;
esac
