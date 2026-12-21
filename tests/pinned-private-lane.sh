#!/usr/bin/env bash
#
# Private pinned lane: carrier-local lifecycle and scalar diagnostic shape. See tests/pinned-private-lane.md.
#
# The boundary is this invocation. It builds the library's static artifact and the socket shim, compiles and links
# the caller a selector needs, and asserts only the relations the selected scenario names.
#
# PPL1 drives the public runtime lifecycle (Runtime.startCarriers, Runtime.startCarriersWith,
# Sched.Executor.tryPushPinnedRaw, Sched.Executor.stop, Carriers.join and the executor's own release) and counts
# payload deliveries, so it never reaches a cell, a destroy operation or a readiness word. PPL2 elaborates consumer
# probes of the public diagnostic fields and reads the public Snapshot.pinned depths, and Snapshot.toModel, around
# one accepted push, the public carrier close and join, and one refused post-close push. PPL3 submits one producer
# through worker 0's public runtime driver with a constant clock and counts the order in which its owner-lane
# pushes are retrieved.
#
# A failure before a scenario's own relations - the library, a caller or a probe did not build or link, a record is
# absent, repeated or malformed, or a staged premise was not reached - is a setup error with exit 2. Only a
# relation the scenario itself names exits 1. The host watchdog can bound an incomplete run, but an expiry is
# never an assertion result.
#
# Usage, from the repository root:
#   nix develop -c bash tests/pinned-private-lane.sh PPL1
#   nix develop -c bash tests/pinned-private-lane.sh PPL2
#   nix develop -c bash tests/pinned-private-lane.sh PPL3
#   nix develop -c bash tests/pinned-private-lane.sh --lifecycle | --lifecycle-fallback
#   nix develop -c bash tests/pinned-private-lane.sh --snapshot-type | --snapshot-model | --snapshot-held
#   nix develop -c bash tests/pinned-private-lane.sh --native-marking
#   nix develop -c bash tests/pinned-private-lane.sh --native-lifecycle
#   nix develop -c bash tests/pinned-private-lane.sh --native-lifecycle-fallback
#   nix develop -c bash tests/pinned-private-lane.sh --owner-lock
#   nix develop -c bash tests/pinned-private-lane.sh --stress
#   nix develop -c bash tests/pinned-private-lane.sh --measure

set -uo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root" || {
  printf 'setup error: cannot enter %s\n' "$repo_root" >&2
  exit 2
}

readonly scenario="${1:-}"
readonly watchdog="${LEANIN_PINNED_PRIVATE_LANE_WATCHDOG:-300}"
readonly build_watchdog="${LEANIN_PINNED_PRIVATE_LANE_BUILD_WATCHDOG:-1800}"

# The candidate's C cell source is the gate for the separate extern archive and its manual link argument. It is
# absent on the base revision, where the build and link keep their pre-change shape; a present source whose target
# or link fails is reported as a setup error rather than mistaken for that base absence.
candidate_cell_source=""
[ -f "$repo_root/c/pinned_cell.c" ] && candidate_cell_source=1

mode=""
cases=""
native_mode=""
native_log=""
probe_log=""
case "$scenario" in
PPL1 | --lifecycle | --lifecycle-fallback)
  mode="lifecycle"
  ;;
PPL2 | --snapshot-type | --snapshot-model)
  mode="snapshot"
  ;;
PPL3)
  mode="pinned3"
  ;;
--snapshot-held)
  mode="snapshot-held"
  ;;
--native-marking)
  mode="native"
  native_mode="--marking"
  ;;
--native-lifecycle)
  mode="native"
  native_mode="--lifecycle"
  ;;
--native-lifecycle-fallback)
  mode="native"
  native_mode="--lifecycle-fallback"
  ;;
--owner-lock)
  mode="owner-lock"
  native_mode="--owner-lock"
  ;;
--stress)
  mode="stress"
  native_mode="--stress"
  ;;
--measure)
  mode="measure"
  ;;
*)
  printf 'setup error: usage: %s PPL1|PPL2|PPL3|--lifecycle|--lifecycle-fallback|--snapshot-type|--snapshot-model|--snapshot-held|--native-marking|--native-lifecycle|--native-lifecycle-fallback|--owner-lock|--stress|--measure\n' "$0" >&2
  exit 2
  ;;
esac

case "$scenario" in
PPL1) cases="owner-exit start-hook unstarted" ;;
--lifecycle) cases="owner-exit" ;;
--lifecycle-fallback) cases="start-hook unstarted" ;;
esac
case "$scenario" in
PPL2) cases="probes model" ;;
--snapshot-type) cases="probes" ;;
--snapshot-model) cases="model" ;;
esac

setup_error() {
  printf 'pinned-private-lane: SETUP ERROR: %s\n' "$1" >&2
  shift
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 2
}

assertion_failed() {
  printf 'pinned-private-lane: %s assertion failed: %s\n' "$scenario" "$1" >&2
  shift
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 1
}

bounded_build() {
  timeout "$build_watchdog" "$@"
}

# field <record> <key> - the single nonempty `key=value` member of a `|`-separated record. A missing, repeated
# or empty key fails, so a value is never bound from a neighbouring field or from a longer key's tail.
field() {
  local rec="$1" key="$2" tok n=0 val=""
  while IFS= read -r tok; do
    case "$tok" in
    "$key="*)
      n=$((n + 1))
      val="${tok#"$key="}"
      ;;
    esac
  done < <(printf '%s\n' "$rec" | tr '|' '\n')
  [ "$n" -eq 1 ] && [ -n "$val" ] || return 1
  printf '%s' "$val"
}

is_nat() {
  case "$1" in
  '' | *[!0-9]*) return 1 ;;
  *) return 0 ;;
  esac
}

require_nats() {
  local rec="$1" f v
  shift
  for f in "$@"; do
    v="$(field "$rec" "$f")" || setup_error "$scenario record has no single nonempty $f field" "record: [$rec]"
    is_nat "$v" || setup_error "$scenario record field '$f' is not decimal" "record: [$rec]"
  done
}

# require_value <record> <key> <allowed...> - the field holds one of the enumerated values.
require_value() {
  local rec="$1" f="$2" v allowed
  shift 2
  v="$(field "$rec" "$f")" || setup_error "$scenario record has no single nonempty $f field" "record: [$rec]"
  for allowed in "$@"; do
    [ "$v" = "$allowed" ] && return 0
  done
  setup_error "$scenario record field '$f' holds '$v', not one of: $*" "record: [$rec]"
}

require_fields() {
  require_fields_from "$1" "ppl|" "$2"
}

# require_fields_from <record> <prefix> <expected field names, space separated> - the record's own `key=value`
# members in order, with the record's prefix removed before the fields are compared.
require_fields_from() {
  local rec="$1" prefix="$2" expected="$3" fields
  fields="$(printf '%s' "${rec#"$prefix"}" | tr '|' '\n' | cut -d= -f1 | paste -sd' ' -)"
  [ "$fields" = "$expected" ] ||
    setup_error "$scenario record fields are [$fields], not the staged order" "record: [$rec]"
}

tmp="$(mktemp -d)" || setup_error "cannot create a temporary directory"
caller_pid=""
trap 'if [ -n "$caller_pid" ] && kill -0 "$caller_pid" 2>/dev/null; then kill "$caller_pid" 2>/dev/null || true; wait "$caller_pid" 2>/dev/null || true; fi; rm -rf "$tmp"' EXIT

library_built=""
build_library() {
  [ -n "$library_built" ] && return 0
  if [ -n "$candidate_cell_source" ]; then
    bounded_build lake build LeanIn:static netuv pinned_cell >"$tmp/library-build.log" 2>&1 ||
      setup_error "the library's static artifact, socket shim or candidate cell archive did not build" \
        "$(tail -n 30 "$tmp/library-build.log")"
  else
    bounded_build lake build LeanIn:static netuv >"$tmp/library-build.log" 2>&1 ||
      setup_error "the library's static artifact and socket shim did not build" \
        "$(tail -n 30 "$tmp/library-build.log")"
  fi
  library_built=1
}

# build_caller <ModuleFile> <Executable> - compile the module in `$tmp` to C and link it against this checkout's
# objects, the same way the pinned lane's other contracts do.
build_caller() {
  local module="$1" exe="$2" c link_args
  local sync_core_obj="$repo_root/leanin-core/.lake/build/ir/LeanInCore/Native/SyncCore.c.o.export"
  local ops_obj="$repo_root/leanin-core/.lake/build/ir/LeanInCore/Sync/Ops.c.o.export"
  local sync_core_lib="$repo_root/leanin-core/.lake/build/lib/libsync_core.a"
  c="$tmp/$module.c"
  build_library
  if [ ! -f "$sync_core_obj" ] || [ ! -f "$ops_obj" ] || [ ! -f "$sync_core_lib" ]; then
    bounded_build lake build LeanIn:shared >"$tmp/core-build.log" 2>&1 ||
      setup_error "the dependency Lean objects needed to link the caller did not build" \
        "$(tail -n 30 "$tmp/core-build.log")"
  fi
  [ -f "$sync_core_obj" ] || setup_error "the SyncCore Lean object is absent: $sync_core_obj"
  [ -f "$ops_obj" ] || setup_error "the Ops Lean object is absent: $ops_obj"
  [ -f "$sync_core_lib" ] || setup_error "the sync_core native archive is absent: $sync_core_lib"
  bounded_build lake env lean --stdin -c "$c" <"$tmp/$module.lean" >"$tmp/$module.lean.log" 2>&1 ||
    setup_error "the $module caller did not compile" "$(tail -n 40 "$tmp/$module.lean.log")"
  [ -s "$c" ] || setup_error "the $module caller produced no C output"
  link_args=(-L .lake/build/lib -lleanin_LeanIn)
  if [ -n "$candidate_cell_source" ]; then
    link_args+=(-lpinned_cell)
  fi
  link_args+=(-lnetuv -luv -pthread "$sync_core_obj" "$ops_obj" \
    -L "$repo_root/leanin-core/.lake/build/lib" -lsync_core)
  bounded_build lake env leanc -o "$exe" "$c" "${link_args[@]}" >"$tmp/$module.link.log" 2>&1 ||
    setup_error "the $module caller did not link" "$(tail -n 30 "$tmp/$module.link.log")"
  [ -x "$exe" ] || setup_error "the $module caller executable was not produced"
}

# run_caller <Executable> <case> - run one case with the host watchdog and require exactly one complete record.
run_caller() {
  local exe="$1" case_name="$2" log rc count
  log="$tmp/$case_name.log"
  : >"$log"
  timeout "$watchdog" "$exe" "$case_name" >"$log" 2>&1 &
  caller_pid=$!
  wait "$caller_pid"
  rc=$?
  caller_pid=""
  [ "$rc" -ne 124 ] ||
    setup_error "$case_name did not finish before the host watchdog" "log: $(tail -n 40 "$log")"
  [ "$rc" -eq 0 ] || setup_error "$case_name exited $rc" "$(tail -n 40 "$log")"
  count="$(grep -c "^ppl|scenario=PPL1|case=$case_name|" "$log" || true)"
  [ "$count" -eq 1 ] ||
    setup_error "$case_name produced no single record" "found $count record(s)" "log: $(tail -n 40 "$log")"
  grep "^ppl|scenario=PPL1|case=$case_name|" "$log" | head -1
}

lifecycle_source() {
  cat >"$tmp/PinnedPrivateLifecycle.lean" <<'LEAN'
module

import LeanIn

open LeanIn

/-! The temporary caller for tests/pinned-private-lane.sh's lifecycle scenario. It drives only public
operations: the metered executor, the public typed pinned admission, the public carrier start and start-hook
routes, `stop` and `Carriers.join`. Each payload is a `Task.Item` whose action appends its own identity to a
caller-owned list, so a delivery is the payload's own effect. -/

private def say (line : String) : IO Unit := do
  IO.println line
  (← IO.getStdout).flush

private def idsText (ids : List Nat) : String :=
  String.intercalate "," (ids.map toString)

private def errorKind : IO.Error → String
  | .userError _ => "userError"
  | _            => "other"

private def admissionText : Sched.Executor.PinnedAdmission → String
  | .accepted => "accepted"
  | .refused  => "refused"

private def boolText (b : Bool) : String := if b then "1" else "0"

private def mark (cell : Std.Mutex (List Nat)) (id : Nat) : IO Unit :=
  cell.atomically do modify (fun ids => ids ++ [id])

private def readIds (cell : Std.Mutex (List Nat)) : IO (List Nat) :=
  cell.atomically do pure (← get)

private def payload (cell : Std.Mutex (List Nat)) (id : Nat) : LeanIn.Task.Item :=
  LeanIn.Task.Item.ofIndexed none (fun _ => mark cell id)

private def startHookRefusal : IO Unit :=
  throw (IO.userError "ppl1: the start hook refused this carrier")

private structure Lifetime where
  acceptedCount      : Nat
  joinOutcome        : String
  postAdmission      : String
  deliveredAfterJoin : Nat
  deliveredAfterPost : Nat

/-- One executor lifetime at the public boundary: two accepted pinned pushes are queued before any carrier
runs, the carriers start and take them, the close is published, the carriers are joined, and one more push
crosses the post-close boundary. -/
private def lifetime (observed : Std.Mutex (List Nat)) (first second post : Nat) : IO Lifetime := do
  let e ← Sched.Executor.newMetered LeanIn.Task.Item 256 2
  let a ← e.tryPushPinnedRaw 0 (payload observed first)
  let b ← e.tryPushPinnedRaw 0 (payload observed second)
  let carriers ← Runtime.startCarriers e 2
  e.stop
  let joinOutcome ←
    try
      carriers.join
      pure "ok"
    catch _ =>
      pure "error"
  let afterJoin ← readIds observed
  let p ← e.tryPushPinnedRaw 0 (payload observed post)
  let afterPost ← readIds observed
  let accepted :=
    (match a with | .accepted => 1 | .refused => 0) + (match b with | .accepted => 1 | .refused => 0)
  pure { acceptedCount := accepted
         joinOutcome := joinOutcome
         postAdmission := admissionText p
         deliveredAfterJoin := afterJoin.length
         deliveredAfterPost := afterPost.length }

/-- PPL1's owner-exit case: two consecutive lifetimes, so a teardown that left the lane in a state the next
lifetime could see shows up in the second. -/
private def runOwnerExit : IO UInt32 := do
  let observed ← Std.Mutex.new ([] : List Nat)
  let one ← lifetime observed 11 12 13
  let two ← lifetime observed 21 22 23
  let ids ← readIds observed
  say (s!"ppl|scenario=PPL1|case=owner-exit|cycle1Accepted={one.acceptedCount}" ++
    s!"|cycle2Accepted={two.acceptedCount}" ++
    s!"|cycle1Join={one.joinOutcome}|cycle2Join={two.joinOutcome}" ++
    s!"|deliveredIds={idsText ids}|deliveredCount={ids.length}" ++
    s!"|cycle1Post={one.postAdmission}|cycle2Post={two.postAdmission}" ++
    s!"|deliveredCountAfterPost={two.deliveredAfterPost}|done=1")
  return 0

/-- PPL1's throwing-start-hook case: the hook refuses on the carrier's own thread before that thread adopts its
loop or enters service, so the carrier never takes the accepted payload. -/
private def runStartHook : IO UInt32 := do
  let observed ← Std.Mutex.new ([] : List Nat)
  let e ← Sched.Executor.newMetered LeanIn.Task.Item 256 1
  let pre ← e.tryPushPinnedRaw 0 (payload observed 31)
  let carriers ← Runtime.startCarriersWith e 0 1 (fun _ => startHookRefusal)
  let (joinOutcome, hookKind) ←
    try
      carriers.join
      pure ("ok", "-")
    catch err =>
      pure ("error", errorKind err)
  let ids ← readIds observed
  e.stop
  let post ← e.tryPushPinnedRaw 0 (payload observed 32)
  let afterPost ← readIds observed
  say (s!"ppl|scenario=PPL1|case=start-hook|preAdmission={admissionText pre}" ++
    s!"|joinOutcome={joinOutcome}|hookKind={hookKind}" ++
    s!"|deliveredCount={ids.length}|postAdmission={admissionText post}" ++
    s!"|deliveredCountAfterPost={afterPost.length}|done=1")
  return 0

/-- PPL1's never-started case: an accepted payload whose carrier never runs, then the close and a refused push. -/
private def runUnstarted : IO UInt32 := do
  let observed ← Std.Mutex.new ([] : List Nat)
  let e ← Sched.Executor.newMetered LeanIn.Task.Item 256 1
  let pre ← e.tryPushPinnedRaw 0 (payload observed 41)
  e.stop
  let stopping ← e.isStopping
  let post ← e.tryPushPinnedRaw 0 (payload observed 42)
  let ids ← readIds observed
  say (s!"ppl|scenario=PPL1|case=unstarted|preAdmission={admissionText pre}" ++
    s!"|stopping={boolText stopping}|postAdmission={admissionText post}" ++
    s!"|deliveredCount={ids.length}|done=1")
  return 0

public def main (args : List String) : IO UInt32 := do
  match args with
  | "owner-exit" :: _ => runOwnerExit
  | "start-hook" :: _ => runStartHook
  | "unstarted" :: _ => runUnstarted
  | _ =>
      say "ppl|usage=owner-exit|start-hook|unstarted"
      return 2
LEAN
}

snapshot_source() {
  cat >"$tmp/PinnedPrivateSnapshot.lean" <<'LEAN'
module

import LeanIn

open LeanIn

/-! The temporary caller for tests/pinned-private-lane.sh's diagnostic-shape scenario. It reads the public
`Snapshot.pinned` depths and applies the public `Snapshot.toModel` to a snapshot whose depths are all zero and to
one whose pushed worker's depth is not. It fabricates nothing: a nonzero depth must withhold the model.

The same `Snapshot.pinned[0]` detector reads the retained depth after one accepted public push, the depth after
the public carriers have taken the item and `Carriers.join` has completed, and the depth after one refused
post-close push. The affirmative reading and the two zeros therefore come from one detector in one run. -/

private def say (line : String) : IO Unit := do
  IO.println line
  (← IO.getStdout).flush

private def admissionText : Sched.Executor.PinnedAdmission → String
  | .accepted => "accepted"
  | .refused  => "refused"

private def mark (cell : Std.Mutex (List Nat)) (id : Nat) : IO Unit :=
  cell.atomically do modify (fun ids => ids ++ [id])

private def readIds (cell : Std.Mutex (List Nat)) : IO (List Nat) :=
  cell.atomically do pure (← get)

private def payload (cell : Std.Mutex (List Nat)) (id : Nat) : LeanIn.Task.Item :=
  LeanIn.Task.Item.ofIndexed none (fun _ => mark cell id)

/-- Position `i` of a list, or `none`. -/
private def listAt? {α : Type} : List α → Nat → Option α
  | [], _ => none
  | a :: _, 0 => some a
  | _ :: rest, n + 1 => listAt? rest n

/-- Worker `i`'s public pinned-lane depth. -/
private def depth (s : Sched.Snapshot LeanIn.Task.Item 256) (i : Nat) : Nat :=
  (listAt? s.pinned i).getD 0

private def projectionText (m : Option (Model.Multi LeanIn.Task.Item 256)) : String :=
  match m with
  | some _ => "some"
  | none   => "none"

public def main (_args : List String) : IO UInt32 := do
  let observed ← Std.Mutex.new ([] : List Nat)
  let e ← Sched.Executor.newMetered LeanIn.Task.Item 256 2
  let zero ← e.snapshot
  let depths : List Nat := zero.pinned
  let zeroSum := depths.sum
  let zeroHeld : Nat := zero.held
  let zeroModel := zero.toModel
  let (zeroLanes, zeroItems) :=
    match zeroModel with
    | some m => (m.pinned.length, (m.pinned.map List.length).sum)
    | none   => (0, 0)
  let admission ← e.tryPushPinnedRaw 0 (payload observed 71)
  let pushed ← e.snapshot
  let depthsAfter : List Nat := pushed.pinned
  let depthSumAfterPush := depthsAfter.sum
  let heldAfterPush : Nat := pushed.held
  let nonzeroModel := pushed.toModel
  let carriers ← Runtime.startCarriers e 2
  e.stop
  let ownerJoin ←
    try
      carriers.join
      pure "ok"
    catch _ =>
      pure "error"
  let afterJoin ← e.snapshot
  let delivered ← readIds observed
  let post ← e.tryPushPinnedRaw 0 (payload observed 72)
  let afterRefusal ← e.snapshot
  say (s!"ppl|scenario=PPL2|workerCount={e.workerCount}|depthCount={depths.length}" ++
    s!"|zeroDepthSum={zeroSum}|zeroHeld={zeroHeld}|zeroProjection={projectionText zeroModel}" ++
    s!"|zeroModelPinnedLanes={zeroLanes}|zeroModelPinnedItems={zeroItems}" ++
    s!"|pushAdmission={admissionText admission}" ++
    s!"|depth0AfterPush={depth pushed 0}|depth1AfterPush={depth pushed 1}" ++
    s!"|depthSumAfterPush={depthSumAfterPush}|heldAfterPush={heldAfterPush}" ++
    s!"|nonzeroProjection={projectionText nonzeroModel}" ++
    s!"|ownerJoin={ownerJoin}|deliveredCount={delivered.length}" ++
    s!"|depth0AfterJoin={depth afterJoin 0}" ++
    s!"|postAdmission={admissionText post}|depth0AfterRefusal={depth afterRefusal 0}|done=1")
  return 0
LEAN
}

held_source() {
  cat >"$tmp/PinnedPrivateHeld.lean" <<'LEAN'
module

import LeanIn

open LeanIn

/-! The temporary caller for the isolated ready-work aggregate. It binds only the public `Snapshot.held`
projection, never a pinned payload list, so the two-worker executor's empty reading and its reading after one
accepted pinned push are the same two public numbers on every revision that has the aggregate. -/

private def say (line : String) : IO Unit := do
  IO.println line
  (← IO.getStdout).flush

private def admissionText : Sched.Executor.PinnedAdmission → String
  | .accepted => "accepted"
  | .refused  => "refused"

public def main (_args : List String) : IO UInt32 := do
  let e ← Sched.Executor.newMetered LeanIn.Task.Item 256 2
  let zero ← e.snapshot
  let zeroHeld : Nat := zero.held
  let admission ← e.tryPushPinnedRaw 0 (LeanIn.Task.Item.ofAction (pure ()))
  let pushed ← e.snapshot
  let heldAfterPush : Nat := pushed.held
  say (s!"ppl|scenario=PPL2|case=held|workerCount={e.workerCount}|zeroHeld={zeroHeld}" ++
    s!"|pushAdmission={admissionText admission}|heldAfterPush={heldAfterPush}|done=1")
  return 0
LEAN
}

# --- the lifecycle scenario -------------------------------------------------------------------------
check_owner_exit() {
  local rec="$1"
  require_fields "$rec" \
    "scenario case cycle1Accepted cycle2Accepted cycle1Join cycle2Join deliveredIds deliveredCount cycle1Post cycle2Post deliveredCountAfterPost done"
  require_nats "$rec" cycle1Accepted cycle2Accepted deliveredCount deliveredCountAfterPost
  require_value "$rec" cycle1Join ok error
  require_value "$rec" cycle2Join ok error
  require_value "$rec" cycle1Post accepted refused
  require_value "$rec" cycle2Post accepted refused
  [ "$(field "$rec" done)" = "1" ] || setup_error "the record is not complete" "record: $rec"

  # Staged premise: both lifetimes admitted their pre-close pushes, so the delivery accounting is of accepted
  # work rather than of a refusal.
  [ "$(field "$rec" cycle1Accepted)" = "2" ] && [ "$(field "$rec" cycle2Accepted)" = "2" ] ||
    setup_error "a lifetime did not admit both pre-close pushes" "record: $rec"

  # Each lifetime's carriers must finish through its own close.
  [ "$(field "$rec" cycle1Join)" = "ok" ] ||
    assertion_failed "the first lifetime's carriers did not finish through the close" \
      "cycle1Join=$(field "$rec" cycle1Join)" "record: $rec"
  [ "$(field "$rec" cycle2Join)" = "ok" ] ||
    assertion_failed "the second lifetime's carriers did not finish through the close" \
      "cycle2Join=$(field "$rec" cycle2Join)" "record: $rec"
  [ "$(field "$rec" deliveredCount)" = "4" ] ||
    assertion_failed "the two lifetimes did not serve each accepted payload exactly once" \
      "deliveredIds=$(field "$rec" deliveredIds)" "deliveredCount=$(field "$rec" deliveredCount)" \
      "record: $rec"
  local sorted
  sorted="$(printf '%s\n' "$(field "$rec" deliveredIds)" | tr ',' '\n' | sort -n | paste -sd, -)"
  [ "$sorted" = "11,12,21,22" ] ||
    assertion_failed "the delivered identities are not each accepted payload exactly once" \
      "deliveredIds=$(field "$rec" deliveredIds)" "sorted=$sorted" "record: $rec"
  [ "$(field "$rec" cycle1Post)" = "refused" ] ||
    assertion_failed "the first lifetime's post-close push was admitted behind its drain" \
      "cycle1Post=$(field "$rec" cycle1Post)" "record: $rec"
  [ "$(field "$rec" cycle2Post)" = "refused" ] ||
    assertion_failed "the second lifetime's post-close push was admitted behind its drain" \
      "cycle2Post=$(field "$rec" cycle2Post)" "record: $rec"
  [ "$(field "$rec" deliveredCountAfterPost)" = "4" ] ||
    assertion_failed "the refused post-close push delivered, or an accepted payload was delivered twice" \
      "deliveredCountAfterPost=$(field "$rec" deliveredCountAfterPost)" "record: $rec"
  printf 'pinned-private-lane|PPL1|owner-exit|deliveredCount=%s|cycle1Post=refused|cycle2Post=refused|cycle1Join=ok|cycle2Join=ok\n' \
    "$(field "$rec" deliveredCount)"
}

check_start_hook() {
  local rec="$1"
  require_fields "$rec" \
    "scenario case preAdmission joinOutcome hookKind deliveredCount postAdmission deliveredCountAfterPost done"
  require_nats "$rec" deliveredCount deliveredCountAfterPost
  require_value "$rec" preAdmission accepted refused
  require_value "$rec" joinOutcome ok error
  require_value "$rec" hookKind userError other -
  require_value "$rec" postAdmission accepted refused
  [ "$(field "$rec" done)" = "1" ] || setup_error "the record is not complete" "record: $rec"

  [ "$(field "$rec" preAdmission)" = "accepted" ] ||
    setup_error "the payload before the failed start was refused, so the case staged nothing" "record: $rec"
  [ "$(field "$rec" joinOutcome)" = "error" ] ||
    assertion_failed "the start hook's failure did not surface from the carrier join" \
      "joinOutcome=$(field "$rec" joinOutcome)" "record: $rec"
  [ "$(field "$rec" hookKind)" = "userError" ] ||
    assertion_failed "the join reported a failure other than the start hook's own error" \
      "hookKind=$(field "$rec" hookKind)" "record: $rec"
  [ "$(field "$rec" deliveredCount)" = "0" ] ||
    assertion_failed "a carrier that never entered service delivered the accepted payload" \
      "deliveredCount=$(field "$rec" deliveredCount)" "record: $rec"
  [ "$(field "$rec" postAdmission)" = "refused" ] ||
    assertion_failed "the close did not refuse a push after the failed start" \
      "postAdmission=$(field "$rec" postAdmission)" "record: $rec"
  [ "$(field "$rec" deliveredCountAfterPost)" = "0" ] ||
    assertion_failed "the refused push after the failed start delivered" \
      "deliveredCountAfterPost=$(field "$rec" deliveredCountAfterPost)" "record: $rec"
  printf 'pinned-private-lane|PPL1|start-hook|joinOutcome=error|hookKind=userError|deliveredCount=0\n'
}

check_unstarted() {
  local rec="$1"
  require_fields "$rec" \
    "scenario case preAdmission stopping postAdmission deliveredCount done"
  require_nats "$rec" stopping deliveredCount
  require_value "$rec" preAdmission accepted refused
  require_value "$rec" postAdmission accepted refused
  [ "$(field "$rec" done)" = "1" ] || setup_error "the record is not complete" "record: $rec"

  [ "$(field "$rec" preAdmission)" = "accepted" ] ||
    setup_error "the pre-close push onto the never-started executor was refused" "record: $rec"
  [ "$(field "$rec" stopping)" = "1" ] ||
    assertion_failed "the executor did not publish its close" "record: $rec"
  [ "$(field "$rec" postAdmission)" = "refused" ] ||
    assertion_failed "a never-started executor admitted work after its close" \
      "postAdmission=$(field "$rec" postAdmission)" "record: $rec"
  [ "$(field "$rec" deliveredCount)" = "0" ] ||
    assertion_failed "a lane with no carrier delivered" \
      "deliveredCount=$(field "$rec" deliveredCount)" "record: $rec"
  printf 'pinned-private-lane|PPL1|unstarted|stopping=1|postAdmission=refused|deliveredCount=0\n'
}

run_lifecycle() {
  lifecycle_source
  build_caller PinnedPrivateLifecycle "$tmp/pinnedPrivateLifecycle"
  local case_name rec
  for case_name in $cases; do
    rec="$(run_caller "$tmp/pinnedPrivateLifecycle" "$case_name")"
    case "$case_name" in
    owner-exit) check_owner_exit "$rec" ;;
    start-hook) check_start_hook "$rec" ;;
    unstarted) check_unstarted "$rec" ;;
    *) setup_error "unknown lifecycle case $case_name" ;;
    esac
  done
}

# --- the diagnostic-shape scenario ------------------------------------------------------------------
# expect_accepted <probe> - the probe must elaborate; a refusal is a setup failure that names the observed type.
expect_accepted() {
  local probe="$1" out rc
  out="$(bounded_build lake env lean "$tmp/$probe.lean" 2>&1)"
  rc=$?
  if [ "$rc" -ne 0 ]; then
    setup_error "the $probe consumer did not elaborate against the public diagnostic shape" \
      "$(printf '%s\n' "$out" | head -n 12)"
  fi
  printf 'pinned-private-lane: %s elaborated\n' "$probe"
}

# expect_rejected <probe> <why> - the probe must be refused, and for a type error: the refusal's own reason is
# what distinguishes a shape that was narrowed from one that broke for another reason.
expect_rejected() {
  local probe="$1" why="$2" out rc
  out="$(bounded_build lake env lean "$tmp/$probe.lean" 2>&1)"
  rc=$?
  if [ "$rc" -eq 0 ]; then
    setup_error "the $probe probe elaborated, so $why" "$(printf '%s\n' "$out" | head -n 12)"
  fi
  printf '%s\n' "$out" | grep -qF "Type mismatch" ||
    setup_error "the $probe probe was refused, but not for a type error, so it proves nothing about the shape" \
      "$(printf '%s\n' "$out" | head -n 12)"
  printf 'pinned-private-lane: %s rejected for a type error\n' "$probe"
}

probe_source() {
  cat >"$tmp/pos-held.lean" <<'LEAN'
import LeanIn.Sched.Executor

open LeanIn

example (s : Sched.Snapshot Nat 256) : Nat := s.held
LEAN
  cat >"$tmp/pos-pinned.lean" <<'LEAN'
import LeanIn.Sched.Executor

open LeanIn

example (s : Sched.Snapshot Nat 256) : List Nat := s.pinned
LEAN
  cat >"$tmp/pos-model.lean" <<'LEAN'
import LeanIn.Sched.Executor

open LeanIn

example (s : Sched.Snapshot Nat 256) : Option (Model.Multi Nat 256) := s.toModel
LEAN
  cat >"$tmp/neg-payloads.lean" <<'LEAN'
import LeanIn.Sched.Executor

open LeanIn

example (s : Sched.Snapshot Nat 256) : List (List Nat) := s.pinned
LEAN
  cat >"$tmp/neg-total.lean" <<'LEAN'
import LeanIn.Sched.Executor

open LeanIn

example (s : Sched.Snapshot Nat 256) : Model.Multi Nat 256 := s.toModel
LEAN
  cat >"$tmp/control-bad.lean" <<'LEAN'
import LeanIn.Sched.Executor

open LeanIn

example (s : Sched.Snapshot Nat 256) : String := s.pinned
LEAN
}

run_probes() {
  probe_source
  # The ready-work aggregate first: it already has its `Nat` projection on the unchanged tree, so this line
  # elaborating is a baseline observation rather than a claim about the change.
  expect_accepted pos-held
  # The declared scalar shape next: on the unchanged tree these are the probes that do not elaborate, which is
  # that tree's public type rather than an assertion of this scenario.
  expect_accepted pos-pinned
  expect_accepted pos-model
  expect_rejected neg-payloads "the public pinned field still supplies payload lists"
  expect_rejected neg-total "the public projection is still total"
  # The rejection detector's own control: a probe that is ill-typed on every tree.
  expect_rejected control-bad "the rejection detector cannot recognize a type error"
}

check_model_record() {
  local rec="$1"
  require_fields "$rec" \
    "scenario workerCount depthCount zeroDepthSum zeroHeld zeroProjection zeroModelPinnedLanes zeroModelPinnedItems pushAdmission depth0AfterPush depth1AfterPush depthSumAfterPush heldAfterPush nonzeroProjection ownerJoin deliveredCount depth0AfterJoin postAdmission depth0AfterRefusal done"
  require_nats "$rec" workerCount depthCount zeroDepthSum zeroHeld zeroModelPinnedLanes zeroModelPinnedItems \
    depth0AfterPush depth1AfterPush depthSumAfterPush heldAfterPush deliveredCount depth0AfterJoin \
    depth0AfterRefusal
  require_value "$rec" zeroProjection some none
  require_value "$rec" nonzeroProjection some none
  require_value "$rec" pushAdmission accepted refused
  require_value "$rec" ownerJoin ok error
  require_value "$rec" postAdmission accepted refused
  [ "$(field "$rec" done)" = "1" ] || setup_error "the record is not complete" "record: $rec"

  # Staged premises: the two-worker executor, the all-zero snapshot, and an acceptance result - the behaviour being
  # asserted is what the public snapshot reads afterwards, not whether the push was admitted.
  [ "$(field "$rec" workerCount)" = "2" ] ||
    setup_error "the caller did not create the staged two-worker executor" "record: $rec"
  [ "$(field "$rec" zeroDepthSum)" = "0" ] && [ "$(field "$rec" zeroHeld)" = "0" ] ||
    setup_error "the first snapshot did not report an empty composition" \
      "zeroDepthSum=$(field "$rec" zeroDepthSum)" "zeroHeld=$(field "$rec" zeroHeld)" "record: $rec"
  [ "$(field "$rec" pushAdmission)" = "accepted" ] ||
    setup_error "the public pinned push was refused, so the retained-depth case staged nothing" "record: $rec"

  [ "$(field "$rec" depthCount)" = "$(field "$rec" workerCount)" ] ||
    assertion_failed "the public pinned field does not carry one depth per worker" \
      "depthCount=$(field "$rec" depthCount)" "workerCount=$(field "$rec" workerCount)" "record: $rec"
  [ "$(field "$rec" zeroProjection)" = "some" ] ||
    assertion_failed "the all-zero snapshot was not projected onto the model" \
      "zeroProjection=$(field "$rec" zeroProjection)" "record: $rec"
  [ "$(field "$rec" zeroModelPinnedLanes)" = "$(field "$rec" workerCount)" ] ||
    assertion_failed "the projected model's pinned lanes are not one per worker" \
      "zeroModelPinnedLanes=$(field "$rec" zeroModelPinnedLanes)" \
      "workerCount=$(field "$rec" workerCount)" "record: $rec"
  [ "$(field "$rec" zeroModelPinnedItems)" = "0" ] ||
    assertion_failed "the projected model's pinned lanes are not empty" \
      "zeroModelPinnedItems=$(field "$rec" zeroModelPinnedItems)" "record: $rec"
  # The detector's positive control, from the same detector that reads the two later zeros in this run: a
  # detector that always answered zero could not report the retained accepted payload.
  [ "$(field "$rec" depth0AfterPush)" = "1" ] ||
    assertion_failed "the same pinned-depth detector did not report the retained accepted payload" \
      "depth0AfterPush=$(field "$rec" depth0AfterPush)" "record: $rec"
  [ "$(field "$rec" depth1AfterPush)" = "0" ] ||
    assertion_failed "the accepted push raised a worker's depth other than its own" \
      "depth1AfterPush=$(field "$rec" depth1AfterPush)" "record: $rec"
  [ "$(field "$rec" depthSumAfterPush)" = "1" ] ||
    assertion_failed "the accepted push did not leave exactly one pinned depth in the composition" \
      "depthSumAfterPush=$(field "$rec" depthSumAfterPush)" "record: $rec"
  [ "$(field "$rec" heldAfterPush)" = "$(field "$rec" depthSumAfterPush)" ] ||
    assertion_failed "the ready-work aggregate is not the pinned depth sum after the accepted push" \
      "heldAfterPush=$(field "$rec" heldAfterPush)" \
      "depthSumAfterPush=$(field "$rec" depthSumAfterPush)" "record: $rec"
  [ "$(field "$rec" nonzeroProjection)" = "none" ] ||
    assertion_failed "a snapshot with a nonzero pinned depth was projected onto the model" \
      "nonzeroProjection=$(field "$rec" nonzeroProjection)" "record: $rec"

  # The later readings are of the same detector, so delivery and join bind the zeros to a served item rather than
  # to a lane that was never looked at.
  [ "$(field "$rec" ownerJoin)" = "ok" ] ||
    assertion_failed "the public carrier join did not complete cleanly" \
      "ownerJoin=$(field "$rec" ownerJoin)" "record: $rec"
  [ "$(field "$rec" deliveredCount)" = "1" ] ||
    assertion_failed "the accepted payload was not delivered exactly once by the public drain" \
      "deliveredCount=$(field "$rec" deliveredCount)" "record: $rec"
  [ "$(field "$rec" depth0AfterJoin)" = "0" ] ||
    assertion_failed "the same pinned-depth detector still reports a retained depth after the join" \
      "depth0AfterJoin=$(field "$rec" depth0AfterJoin)" "record: $rec"
  [ "$(field "$rec" postAdmission)" = "refused" ] ||
    assertion_failed "the post-close push was not refused" \
      "postAdmission=$(field "$rec" postAdmission)" "record: $rec"
  [ "$(field "$rec" depth0AfterRefusal)" = "0" ] ||
    assertion_failed "a refused post-close push left a retained depth" \
      "depth0AfterRefusal=$(field "$rec" depth0AfterRefusal)" "record: $rec"
  printf 'pinned-private-lane|PPL2|depthCount=%s|zeroProjection=some|nonzeroProjection=none|depth0AfterPush=1|depth0AfterJoin=0|depth0AfterRefusal=0\n' \
    "$(field "$rec" depthCount)"
}

# check_held_record - the isolated aggregate: an empty two-worker composition holds nothing, and one accepted
# worker-0 pinned push makes the aggregate one. It binds no pinned payload list, so it is the same statement on
# both the payload-valued and the scalar diagnostics.
check_held_record() {
  local rec="$1"
  require_fields "$rec" "scenario case workerCount zeroHeld pushAdmission heldAfterPush done"
  require_value "$rec" done 1
  require_nats "$rec" workerCount zeroHeld heldAfterPush
  [ "$(field "$rec" workerCount)" = "2" ] ||
    setup_error "the caller did not create the staged two-worker executor" "record: $rec"
  [ "$(field "$rec" pushAdmission)" = "accepted" ] ||
    setup_error "the public pinned push was refused, so the aggregate's second reading staged nothing" \
      "record: $rec"
  [ "$(field "$rec" zeroHeld)" = "0" ] ||
    assertion_failed "an empty two-worker composition reported ready work" \
      "zeroHeld=$(field "$rec" zeroHeld)" "record: $rec"
  [ "$(field "$rec" heldAfterPush)" = "1" ] ||
    assertion_failed "one accepted pinned push did not make the ready-work aggregate one" \
      "heldAfterPush=$(field "$rec" heldAfterPush)" "record: $rec"
  printf 'pinned-private-lane|PPL2|held|zeroHeld=0|heldAfterPush=1\n'
}

run_snapshot() {
  local rec
  for case_name in $cases; do
    case "$case_name" in
    probes) run_probes ;;
    model)
      snapshot_source
      build_caller PinnedPrivateSnapshot "$tmp/pinnedPrivateSnapshot"
      : >"$tmp/ppl2.log"
      timeout "$watchdog" "$tmp/pinnedPrivateSnapshot" >"$tmp/ppl2.log" 2>&1 &
      caller_pid=$!
      wait "$caller_pid"
      rc=$?
      caller_pid=""
      [ "$rc" -ne 124 ] || setup_error "PPL2 did not finish before the host watchdog" "log: $(tail -n 40 "$tmp/ppl2.log")"
      [ "$rc" -eq 0 ] || setup_error "PPL2 exited $rc" "$(tail -n 40 "$tmp/ppl2.log")"
      local count
      count="$(grep -c '^ppl|scenario=PPL2|' "$tmp/ppl2.log" || true)"
      [ "$count" -eq 1 ] ||
        setup_error "PPL2 produced no single record" "found $count record(s)" "log: $(tail -n 40 "$tmp/ppl2.log")"
      rec="$(grep '^ppl|scenario=PPL2|' "$tmp/ppl2.log" | head -1)"
      check_model_record "$rec"
      ;;
    *) setup_error "unknown snapshot case $case_name" ;;
    esac
  done
}

# --- the owner-route order scenario (PPL3) -------------------------------------------------------------
# One application client schedules one producer on worker 0 through the public runtime driver. That producer's
# own step reads the public owner-stop capability's registered-lane answer for worker 0. When the answer is
# affirmative it pushes six `Task.Item` steps onto worker 0's owner-only lane through the public owner push;
# each step's own action appends the identity it captured, so the record's retrieved sequence is the items' own
# firing order. Any other answer is recorded and the step completes without pushing, so the driver returns on
# the completed step instead of waiting for items that were never pushed.
#
# seq_field <record> <key> - the field's comma-separated decimal members, space separated. A missing, repeated,
# empty or non-decimal member set fails, so a sequence is parsed before any relation is compared.
seq_field() {
  local rec="$1" key="$2" v p out="" parts
  v="$(field "$rec" "$key")" || return 1
  IFS=, read -r -a parts <<<"$v"
  [ "${#parts[@]}" -ge 1 ] || return 1
  for p in "${parts[@]}"; do
    is_nat "$p" || return 1
    out="$out $p"
  done
  printf '%s' "${out# }"
}

# seq_len <sequence> - the number of members in a space-separated sequence.
seq_len() {
  local -a parts
  read -r -a parts <<<"$1"
  printf '%s' "${#parts[@]}"
}

# ids_equal <left sequence> <right sequence> - the two parsed sequences hold the same member in each position,
# so the comparison is positional rather than a sorted set, a token-presence check or a rendered string.
ids_equal() {
  local left="$1" right="$2" i
  local -a la ra
  read -r -a la <<<"$left"
  read -r -a ra <<<"$right"
  [ "${#la[@]}" -eq "${#ra[@]}" ] || return 1
  for i in "${!la[@]}"; do
    [ "${la[$i]}" = "${ra[$i]}" ] || return 1
  done
}

pinned3_source() {
  cat >"$tmp/PinnedPrivateOwnerFifo.lean" <<'LEAN'
module

import LeanIn

open LeanIn

/-! The temporary caller for tests/pinned-private-lane.sh's owner-route order scenario. One application client
schedules one producer on worker `0` through the public runtime driver. That producer's own step asks the public
owner-stop capability whether it is firing on worker `0`'s registered lane; on an affirmative answer it pushes
six `Task.Item` steps onto worker `0`'s owner-only lane through the public owner push, and otherwise it completes
without pushing. Each step's own action appends the identity it captured, so the record's retrieved sequence is
the items' own firing order. -/

private def say (line : String) : IO Unit := do
  IO.println line
  (← IO.getStdout).flush

private def idsText (ids : List Nat) : String :=
  String.intercalate "," (ids.map toString)

private def originText : Option Bool → String
  | some true => "1"
  | _         => "0"

private def mark (cell : Std.Mutex (List Nat)) (id : Nat) : IO Unit :=
  cell.atomically do modify (fun ids => ids ++ [id])

private def readIds (cell : Std.Mutex (List Nat)) : IO (List Nat) :=
  cell.atomically do pure (← get)

private structure Counts where
  pushes : Nat

public def main (_args : List String) : IO UInt32 := do
  let e ← Sched.Executor.newMetered LeanIn.Task.Item 256 1
  let origin ← Std.Mutex.new (none : Option Bool)
  let submitted ← Std.Mutex.new ([] : List Nat)
  let observed ← Std.Mutex.new ([] : List Nat)
  let counts ← Std.Mutex.new (⟨0⟩ : Counts)
  let offLane ← Std.Mutex.new false
  -- The producer's one `Task.Async.ofIO` step, fired by the public runtime driver on worker `0`. It asks the
  -- public owner-stop capability for its own registered lane, records the exact list the push loop iterates,
  -- then pushes one `Task.Item.ofAction` per ID; each action records the ID it captured when the lane item fires.
  -- A step that did not fire on the owner lane records that and completes without pushing anything.
  let producer : LeanIn.Task.Async Unit := LeanIn.Task.Async.ofIO do
    let stop := Sched.Executor.ownerStop e (e.workerId 0)
    let here ← Sched.Executor.OwnerStop.firesOnRegisteredLane? stop
    origin.atomically do set here
    match here with
    | some true =>
      let forward := [11, 12, 13]
      let reversed := [23, 22, 21]
      let ids := forward ++ reversed
      submitted.atomically do set ids
      for id in ids do
        Sched.Executor.pushPinnedOwnerRaw e 0 (LeanIn.Task.Item.ofAction (mark observed id))
        counts.atomically do modify (fun c => { c with pushes := c.pushes + 1 })
    | _ => offLane.atomically do set true
  let _ ← Runtime.Spawn.spawn e Runtime.Priority.normal producer
  -- A constant clock: the driver reads it for metering only, and the scenario asserts nothing about time. On the
  -- owner branch it waits for the six item actions; on the non-owner branch it returns as soon as the step has
  -- completed, because no item will ever be pushed.
  let finished : IO Bool := do
    let off ← offLane.atomically do pure (← get)
    if off then
      return true
    let seen ← readIds observed
    pure (6 ≤ seen.length)
  Runtime.blockOnIo e (pure 0) finished
  let here ← origin.atomically do pure (← get)
  let sub ← readIds submitted
  let ret ← readIds observed
  let c ← counts.atomically do pure (← get)
  say (s!"ppl|scenario=PPL3|ownerLaneOrigin={originText here}" ++
    s!"|ownerPushCount={c.pushes}|ownerRetrievedCount={ret.length}" ++
    s!"|ownerSubmitted={idsText sub}|ownerRetrieved={idsText ret}|done=1")
  return 0
LEAN
}

check_pinned3_record() {
  local rec="$1" sub ret retCount origin pushes
  require_fields "$rec" \
    "scenario ownerLaneOrigin ownerPushCount ownerRetrievedCount ownerSubmitted ownerRetrieved done"
  require_value "$rec" done 1
  require_nats "$rec" ownerLaneOrigin ownerPushCount ownerRetrievedCount

  # Staged premises: the producer's step ran on worker 0's registered lane, so its push is owner-made rather
  # than foreign, and it issued exactly six pushes. Both are read before either sequence is parsed, so a step
  # that never fired on the owner lane is reported as that missing provenance rather than as an empty sequence.
  # A premise that does not hold is never read as an order relation.
  origin="$(field "$rec" ownerLaneOrigin)"
  [ "$origin" = "1" ] ||
    setup_error "the producer's step did not observe worker 0's registered lane, so the owner-origin premise was not staged" \
      "record: $rec"
  pushes="$(field "$rec" ownerPushCount)"
  [ "$pushes" = "6" ] ||
    setup_error "the producer did not issue six owner pushes, so the six-item premise was not staged" \
      "record: $rec"

  sub="$(seq_field "$rec" ownerSubmitted)" ||
    setup_error "the PPL3 record's ownerSubmitted is not a decimal ID sequence" "record: $rec"
  ret="$(seq_field "$rec" ownerRetrieved)" ||
    setup_error "the PPL3 record's ownerRetrieved is not a decimal ID sequence" "record: $rec"
  retCount="$(field "$rec" ownerRetrievedCount)"

  # The iterated list is the declared forward-then-reverse batches, and the reported count matches that sequence.
  ids_equal "$sub" "11 12 13 23 22 21" ||
    setup_error "the producer did not submit [11,12,13] then [23,22,21]" \
      "ownerSubmitted=$sub" "record: $rec"
  [ "$(seq_len "$ret")" = "$retCount" ] ||
    setup_error "the record's ownerRetrievedCount does not match the retrieved sequence it reports" \
      "ownerRetrievedCount=$retCount" "ownerRetrieved=$ret" "record: $rec"

  # Then: the lane served all six pushes, and each retrieved position holds the ID the producer submitted in that
  # position. The reverse batch is submitted in descending order, so matching it is an order relation rather than
  # a sorted-set comparison.
  [ "$retCount" = "6" ] ||
    assertion_failed "the owner lane did not retrieve every pushed item" \
      "ownerRetrievedCount=$retCount" "ownerRetrieved=$ret" "record: $rec"
  ids_equal "$sub" "$ret" ||
    assertion_failed "the owner lane retrieved the pushed items in a different order than the producer submitted them" \
      "ownerSubmitted=$sub" "ownerRetrieved=$ret" "record: $rec"
  printf 'pinned-private-lane|PPL3|ownerLaneOrigin=1|ownerPushCount=6|submitted=%s|retrieved=%s\n' "$sub" "$ret"
}

run_pinned3() {
  local log rc count rec
  pinned3_source
  build_caller PinnedPrivateOwnerFifo "$tmp/pinnedPrivateOwnerFifo"
  log="$tmp/ppl3.log"
  : >"$log"
  timeout "$watchdog" "$tmp/pinnedPrivateOwnerFifo" >"$log" 2>&1 &
  caller_pid=$!
  wait "$caller_pid"
  rc=$?
  caller_pid=""
  [ "$rc" -ne 124 ] ||
    setup_error "PPL3 did not finish before the host watchdog" "log: $(tail -n 40 "$log")"
  [ "$rc" -eq 0 ] || setup_error "PPL3 exited $rc" "$(tail -n 40 "$log")"
  count="$(grep -c '^ppl|scenario=PPL3|' "$log" || true)"
  [ "$count" -eq 1 ] ||
    setup_error "PPL3 produced no single record" "found $count record(s)" "log: $(tail -n 40 "$log")"
  rec="$(grep '^ppl|scenario=PPL3|' "$log" | head -1)"
  check_pinned3_record "$rec"
}

# --- the native probe (selectors that need the instrument) ---------------------------------------------
# The records these selectors assert come from the lane's own instrument, not from a public client: a payload's
# MT flag, a reference count, a tombstone and a finalizer's reclamation are native properties of the cell.
# `lake exe pinnedPrivateBench` is the implementation's executable. A tree without it has no subject for these
# selectors, and that is reported as a named prerequisite (exit 2), never as a usage error and never as an
# assertion result.
# probe_line <log> <record prefix> <case> - the single record of that case under that prefix.
probe_line() {
  local log="$1" prefix="$2" c="$3" n
  n="$(grep -c "^${prefix}case=$c|" "$log" || true)"
  [ "$n" -eq 1 ] || setup_error "the probe produced $n records for $c, not one" "log: $(tail -n 30 "$log")"
  grep "^${prefix}case=$c|" "$log" | head -1
}

native_line() { probe_line "$1" "pplnative|" "$2"; }

# probe_order <log> <record prefix> <expected case order, space separated> - the probe's complete case set, in the
# order it printed them.
probe_order() {
  local log="$1" prefix="$2" expected="$3" got
  got="$(grep -o "^${prefix}case=[A-Za-z][A-Za-z-]*" "$log" |
    sed "s/^${prefix}case=//" | paste -sd' ' -)"
  [ "$got" = "$expected" ] ||
    setup_error "the probe's case records are [$got], not the ordered cases [$expected]" \
      "log: $(tail -n 30 "$log")"
}

native_order() { probe_order "$1" "pplnative|" "$2"; }

# The probe's own log path is what the checks read, so this sets it in the script's scope: a prerequisite failure
# must end the invocation, and a function that reports one cannot do that from a command substitution.
# run_probe <probe mode> <record prefix> - run the instrument and require at least one record under that prefix.
# A tree whose implementation does not carry `pinnedPrivateBench` is a named prerequisite, not a usage error.
run_probe() {
  local mode="$1" prefix="$2" log rc
  log="$tmp/probe$mode.log"
  probe_log="$log"
  : >"$log"
  bounded_build lake exe pinnedPrivateBench "$mode" >"$log" 2>&1
  rc=$?
  if ! grep -q "^$prefix" "$log"; then
    setup_error "the native probe is not present in this tree: 'lake exe pinnedPrivateBench $mode' produced no $prefix record" \
      "prerequisite-blocked: the cell and its instrument are what this selector probes" \
      "diagnostic: $(tail -n 12 "$log")"
  fi
  [ "$rc" -eq 0 ] ||
    setup_error "the probe executable exited $rc after producing its records" "log: $(tail -n 20 "$log")"
}

run_native() {
  run_probe "$native_mode" "pplnative|"
  native_log="$probe_log"
}

check_native_marking() {
  local log="$1" rec
  native_order "$log" "owner-accepted foreign-accepted foreign-refused mark-control foreach-control"

  rec="$(native_line "$log" owner-accepted)"
  require_fields_from "$rec" "pplnative|" "case admission payloadMt taken releaseCount done"
  require_value "$rec" done 1
  require_nats "$rec" payloadMt taken releaseCount
  [ "$(field "$rec" admission)" = "accepted" ] ||
    setup_error "the owner-accepted case did not admit its payload" "record: $rec"
  [ "$(field "$rec" payloadMt)" = "1" ] ||
    assertion_failed "the admitted owner payload was not MT after its mark and before its reference entered the cell" \
      "record: $rec"
  [ "$(field "$rec" taken)" = "1" ] ||
    assertion_failed "the admitted owner payload was not taken exactly once" "record: $rec"
  [ "$(field "$rec" releaseCount)" = "1" ] ||
    assertion_failed "the admitted owner payload's reference was not released exactly once" "record: $rec"

  rec="$(native_line "$log" foreign-accepted)"
  require_fields_from "$rec" "pplnative|" "case admission payloadMt taken releaseCount done"
  require_value "$rec" done 1
  require_nats "$rec" payloadMt taken releaseCount
  [ "$(field "$rec" admission)" = "accepted" ] ||
    setup_error "the foreign-accepted case did not admit its payload" "record: $rec"
  [ "$(field "$rec" payloadMt)" = "1" ] ||
    assertion_failed "the admitted foreign payload was not MT after its mark and before its reference entered the cell" \
      "record: $rec"
  [ "$(field "$rec" taken)" = "1" ] ||
    assertion_failed "the admitted foreign payload was not taken exactly once" "record: $rec"
  [ "$(field "$rec" releaseCount)" = "1" ] ||
    assertion_failed "the admitted foreign payload's reference was not released exactly once" "record: $rec"

  rec="$(native_line "$log" foreign-refused)"
  require_fields_from "$rec" "pplnative|" \
    "case admission preMt postMt rcBefore rcAfter aliasReadable done"
  require_value "$rec" done 1
  require_nats "$rec" preMt postMt rcBefore rcAfter aliasReadable
  [ "$(field "$rec" admission)" = "refused" ] ||
    setup_error "the foreign-refused case was not refused, so it staged no refusal" "record: $rec"
  [ "$(field "$rec" preMt)" = "0" ] ||
    setup_error "the refused payload was already MT before the call, so the case staged nothing" "record: $rec"
  [ "$(field "$rec" rcBefore)" -gt 0 ] ||
    setup_error "the refused payload had no live reference to sample" "record: $rec"
  [ "$(field "$rec" postMt)" = "0" ] ||
    assertion_failed "the refused payload was marked, though no stored payload is it" "record: $rec"
  [ "$(field "$rec" rcAfter)" = "$(field "$rec" rcBefore)" ] ||
    assertion_failed "the refused path retained a reference or changed the object's net count" \
      "rcBefore=$(field "$rec" rcBefore)" "rcAfter=$(field "$rec" rcAfter)" "record: $rec"
  [ "$(field "$rec" aliasReadable)" = "1" ] ||
    assertion_failed "the refused payload was not readable through the caller's alias" "record: $rec"

  rec="$(native_line "$log" mark-control)"
  require_fields_from "$rec" "pplnative|" "case marker positive negative done"
  require_value "$rec" done 1
  require_nats "$rec" positive negative
  [ "$(field "$rec" marker)" = "lean_is_mt" ] ||
    setup_error "the marking control read a detector other than lean_is_mt" "record: $rec"
  [ "$(field "$rec" positive)" = "1" ] && [ "$(field "$rec" negative)" = "0" ] ||
    setup_error "the lean_is_mt control does not separate a marked object from an unmarked one" \
      "positive=$(field "$rec" positive)" "negative=$(field "$rec" negative)" "record: $rec"

  rec="$(native_line "$log" foreach-control)"
  require_fields_from "$rec" "pplnative|" "case controlVisits afterCellMarkVisits done"
  require_value "$rec" done 1
  require_nats "$rec" controlVisits afterCellMarkVisits
  [ "$(field "$rec" controlVisits)" = "1" ] ||
    setup_error "the persistent-mark control did not visit its own object exactly once" \
      "controlVisits=$(field "$rec" controlVisits)" "record: $rec"
  [ "$(field "$rec" afterCellMarkVisits)" = "1" ] ||
    assertion_failed "marking the cell traversed the payloads it queues" \
      "controlVisits=$(field "$rec" controlVisits)" \
      "afterCellMarkVisits=$(field "$rec" afterCellMarkVisits)" "record: $rec"
  printf 'pinned-private-lane|native-marking|owner-accepted|foreign-accepted|foreign-refused|mark-control|foreach-control\n'
}

check_native_owner_destroy() {
  local log="$1" rec
  native_order "$log" "owner-destroy"
  rec="$(native_line "$log" owner-destroy)"
  require_fields_from "$rec" "pplnative|" \
    "case admission payloadMt destroyed tombstone secondDestroy payloadRefDrop payloadFinalizersAfterDestroy payloadFinalizersAfterShellFinalizer cellFinalizerCalls done"
  require_value "$rec" done 1
  require_nats "$rec" payloadMt destroyed tombstone payloadRefDrop payloadFinalizersAfterDestroy \
    payloadFinalizersAfterShellFinalizer cellFinalizerCalls
  [ "$(field "$rec" admission)" = "accepted" ] ||
    setup_error "the owner-destroy case did not admit its payload" "record: $rec"
  [ "$(field "$rec" payloadMt)" = "1" ] ||
    assertion_failed "the payload was not MT after its mark and before its reference entered the cell" "record: $rec"
  [ "$(field "$rec" destroyed)" = "1" ] ||
    assertion_failed "the owner exit did not explicitly destroy the cell" "record: $rec"
  [ "$(field "$rec" tombstone)" = "1" ] ||
    assertion_failed "the destroyed cell left no tombstone" "record: $rec"
  [ "$(field "$rec" secondDestroy)" = "noop" ] ||
    assertion_failed "a second destroy was not a no-op" \
      "secondDestroy=$(field "$rec" secondDestroy)" "record: $rec"
  [ "$(field "$rec" payloadRefDrop)" = "1" ] ||
    assertion_failed "the destroyed cell did not release its payload reference exactly once" "record: $rec"
  [ "$(field "$rec" payloadFinalizersAfterDestroy)" = "1" ] ||
    assertion_failed "the payload's finalizer did not see exactly one release at destruction" "record: $rec"
  [ "$(field "$rec" payloadFinalizersAfterShellFinalizer)" = "1" ] ||
    assertion_failed "the shell finalizer released the payload after destruction" \
      "payloadFinalizersAfterDestroy=$(field "$rec" payloadFinalizersAfterDestroy)" \
      "payloadFinalizersAfterShellFinalizer=$(field "$rec" payloadFinalizersAfterShellFinalizer)" "record: $rec"
  [ "$(field "$rec" cellFinalizerCalls)" = "1" ] ||
    assertion_failed "the bench cell's shell finalizer did not run exactly once" \
      "cellFinalizerCalls=$(field "$rec" cellFinalizerCalls)" "record: $rec"
  printf 'pinned-private-lane|native-lifecycle|owner-destroy|payloadMt=1|destroyed=1|tombstone=1|secondDestroy=noop\n'
}

check_native_fallback() {
  local log="$1" rec
  native_order "$log" "fallback-start-hook fallback-unstarted-stopped fallback-unreached-owner-teardown"

  # A throwing start hook: the carrier fails before it adopts its loop, so no owner teardown can run and only the
  # external finalizer can reclaim the cell, observed through the queued payload reference it releases.
  rec="$(native_line "$log" fallback-start-hook)"
  require_fields_from "$rec" "pplnative|" \
    "case admission payloadMt hookOutcome ownerLoopEntered ownerTeardownReached explicitDestroy payloadRefDrop payloadFinalizers done"
  require_value "$rec" done 1
  require_nats "$rec" payloadMt ownerLoopEntered ownerTeardownReached explicitDestroy payloadRefDrop payloadFinalizers
  [ "$(field "$rec" admission)" = "accepted" ] ||
    setup_error "the start-hook case did not admit its payload" "record: $rec"
  [ "$(field "$rec" hookOutcome)" = "userError" ] && [ "$(field "$rec" ownerLoopEntered)" = "0" ] ||
    setup_error "the start-hook case did not stage a carrier that failed before adopting its loop" \
      "record: $rec"
  [ "$(field "$rec" payloadMt)" = "1" ] ||
    assertion_failed "the start-hook payload was not MT after its mark and before its reference entered the cell" \
      "record: $rec"
  [ "$(field "$rec" ownerTeardownReached)" = "0" ] && [ "$(field "$rec" explicitDestroy)" = "0" ] ||
    assertion_failed "the start-hook path reached an owner destroy, so it never needed the fallback" \
      "record: $rec"
  [ "$(field "$rec" payloadRefDrop)" = "1" ] ||
    assertion_failed "the start-hook path did not release its payload reference exactly once" "record: $rec"
  [ "$(field "$rec" payloadFinalizers)" = "1" ] ||
    assertion_failed "the payload's finalizer did not see exactly one release after the failed start" \
      "record: $rec"

  # A never-started worker that the caller stops: the stop is published, but no owner loop exists to run a drain.
  rec="$(native_line "$log" fallback-unstarted-stopped)"
  require_fields_from "$rec" "pplnative|" \
    "case admission payloadMt workerStarted stopRequested ownerTeardownReached explicitDestroy payloadRefDrop payloadFinalizers done"
  require_value "$rec" done 1
  require_nats "$rec" payloadMt workerStarted stopRequested ownerTeardownReached explicitDestroy \
    payloadRefDrop payloadFinalizers
  [ "$(field "$rec" admission)" = "accepted" ] ||
    setup_error "the unstarted case did not admit its payload" "record: $rec"
  [ "$(field "$rec" workerStarted)" = "0" ] && [ "$(field "$rec" stopRequested)" = "1" ] ||
    setup_error "the unstarted case did not stage a stopped, never-started worker" "record: $rec"
  [ "$(field "$rec" payloadMt)" = "1" ] ||
    assertion_failed "the unstarted payload was not MT after its mark and before its reference entered the cell" \
      "record: $rec"
  [ "$(field "$rec" ownerTeardownReached)" = "0" ] && [ "$(field "$rec" explicitDestroy)" = "0" ] ||
    assertion_failed "the unstarted path reached an owner destroy, so it never needed the fallback" \
      "record: $rec"
  [ "$(field "$rec" payloadRefDrop)" = "1" ] ||
    assertion_failed "the unstarted path did not release its payload reference exactly once" "record: $rec"
  [ "$(field "$rec" payloadFinalizers)" = "1" ] ||
    assertion_failed "the payload's finalizer did not see exactly one release after the stop" "record: $rec"

  # An owner loop that is entered and then throws: the first accepted item throws, the second stays pending, the
  # join surfaces the worker error, nothing stops the executor, and the dropped scope leaves the pending reference
  # to the cell's external finalizer.
  rec="$(native_line "$log" fallback-unreached-owner-teardown)"
  require_fields_from "$rec" "pplnative|" \
    "case trigger firstAdmission pendingAdmission firstPayloadMt pendingPayloadMt firstTaken firstAction joinOutcome stopRequested ownerLoopEntered ownerTeardownReached explicitDestroy pendingCountAfterThrow pendingRefDrop pendingPayloadFinalizers done"
  require_value "$rec" done 1
  require_value "$rec" trigger work-item-throw
  require_nats "$rec" firstPayloadMt pendingPayloadMt firstTaken stopRequested ownerLoopEntered \
    ownerTeardownReached explicitDestroy pendingCountAfterThrow pendingRefDrop pendingPayloadFinalizers
  [ "$(field "$rec" firstAdmission)" = "accepted" ] && [ "$(field "$rec" pendingAdmission)" = "accepted" ] ||
    setup_error "the unreached-teardown case did not admit both staged items" "record: $rec"
  [ "$(field "$rec" firstPayloadMt)" = "1" ] && [ "$(field "$rec" pendingPayloadMt)" = "1" ] ||
    assertion_failed "a staged payload was not MT after its mark and before its reference entered the cell" \
      "record: $rec"
  [ "$(field "$rec" firstTaken)" = "1" ] ||
    assertion_failed "the throwing first item was not taken" "record: $rec"
  [ "$(field "$rec" firstAction)" = "userError" ] ||
    assertion_failed "the first item did not fail with the staged user error" "record: $rec"
  [ "$(field "$rec" joinOutcome)" = "error" ] ||
    assertion_failed "the carrier join did not surface the first item's failure" "record: $rec"
  [ "$(field "$rec" stopRequested)" = "0" ] && [ "$(field "$rec" ownerLoopEntered)" = "1" ] ||
    assertion_failed "the case did not stage an entered owner loop without a stop" "record: $rec"
  [ "$(field "$rec" ownerTeardownReached)" = "0" ] && [ "$(field "$rec" explicitDestroy)" = "0" ] ||
    assertion_failed "the throwing owner loop reached an owner teardown, so it never needed the fallback" \
      "record: $rec"
  [ "$(field "$rec" pendingCountAfterThrow)" = "1" ] ||
    assertion_failed "the pending item was consumed by the throwing step" "record: $rec"
  [ "$(field "$rec" pendingRefDrop)" = "1" ] ||
    assertion_failed "the pending reference was not released exactly once by the fallback" "record: $rec"
  [ "$(field "$rec" pendingPayloadFinalizers)" = "1" ] ||
    assertion_failed "the pending payload's finalizer did not see exactly one release" "record: $rec"

  printf 'pinned-private-lane|native-lifecycle-fallback|fallback-start-hook|fallback-unstarted-stopped|fallback-unreached-owner-teardown\n'
}

# --- the foreign/owner stress run (`--stress`) ----------------------------------------------------------
# Lean-reference evidence: four producers of 10,000 identified items over the actual foreign submission path and
# one owner consumer. The record's order fields are per producer; no global cross-producer order is asserted. The
# finalizer total is Lean reference-count evidence, not proof about native allocation or free.
check_stress() {
  local log="$1" rec n
  n="$(grep -c '^pplstress|' "$log")"
  [ "$n" -eq 1 ] || setup_error "the stress probe produced $n records, not one" "log: $(tail -n 30 "$log")"
  rec="$(grep '^pplstress|' "$log" | head -1)"
  require_fields_from "$rec" "pplstress|" \
    "producerCount itemsPerProducer requested accepted delivered unique duplicates missing fifoViolations payloadFinalizers done"
  require_value "$rec" done 1
  require_nats "$rec" producerCount itemsPerProducer requested accepted delivered unique duplicates \
    missing fifoViolations payloadFinalizers

  # Staged premises: the harness ran its whole four-producer schedule.
  [ "$(field "$rec" producerCount)" = "4" ] && [ "$(field "$rec" itemsPerProducer)" = "10000" ] &&
    [ "$(field "$rec" requested)" = "40000" ] ||
    setup_error "the stress probe did not stage four producers of 10,000 items" "record: $rec"

  [ "$(field "$rec" accepted)" = "40000" ] ||
    assertion_failed "not every requested item was accepted" \
      "requested=$(field "$rec" requested)" "accepted=$(field "$rec" accepted)" "record: $rec"
  [ "$(field "$rec" delivered)" = "40000" ] ||
    assertion_failed "not every accepted item was delivered" \
      "accepted=$(field "$rec" accepted)" "delivered=$(field "$rec" delivered)" "record: $rec"
  [ "$(field "$rec" unique)" = "40000" ] ||
    assertion_failed "the delivered identities are not 40,000 distinct ones" \
      "unique=$(field "$rec" unique)" "record: $rec"
  [ "$(field "$rec" duplicates)" = "0" ] ||
    assertion_failed "a payload identity was delivered more than once" \
      "duplicates=$(field "$rec" duplicates)" "record: $rec"
  [ "$(field "$rec" missing)" = "0" ] ||
    assertion_failed "a requested payload identity was never delivered" \
      "missing=$(field "$rec" missing)" "record: $rec"
  [ "$(field "$rec" fifoViolations)" = "0" ] ||
    assertion_failed "a producer's items were not delivered in its own order" \
      "fifoViolations=$(field "$rec" fifoViolations)" "record: $rec"
  [ "$(field "$rec" payloadFinalizers)" = "40000" ] ||
    assertion_failed "the finalizer total does not match the accepted payloads" \
      "payloadFinalizers=$(field "$rec" payloadFinalizers)" "accepted=$(field "$rec" accepted)" \
      "record: $rec"
  printf 'pinned-private-lane|stress|requested=40000|delivered=40000|unique=40000|fifoViolations=0|payloadFinalizers=40000\n'
}

# --- the owner hot path's lock boundary (`--owner-lock`) ------------------------------------------------
# Two rows, in this order: the owner push, then - once that item is taken and both queues are confirmed empty - the
# owner take with no foreign submission pending. Both run on the actual owner cell while a test-owned foreign
# producer holds the submission mutex. The claim is that the owner operation completes without ever attempting
# that mutex, so the evidence is the attempt count while the holder is held, not elapsed time; an operation that
# does attempt it is released to complete and reports the attempt.
check_owner_lock() {
  local log="$1" c rec got expected
  expected="owner-push empty-take"
  got="$(grep -o '^ppllock|case=[A-Za-z][A-Za-z-]*' "$log" | sed 's/^ppllock|case=//' | paste -sd' ' -)"
  [ "$got" = "$expected" ] ||
    setup_error "the owner-lock probe's cases are [$got], not the ordered cases [$expected]" \
      "log: $(tail -n 30 "$log")"
  for c in owner-push empty-take; do
    rec="$(probe_line "$log" "ppllock|" "$c")"
    require_fields_from "$rec" "ppllock|" "case mutexHeld attempts completedWhileHeld done"
    require_value "$rec" done 1
    require_nats "$rec" mutexHeld attempts completedWhileHeld
    [ "$(field "$rec" mutexHeld)" = "1" ] ||
      setup_error "the $c case ran with no foreign producer holding the submission mutex, so it staged nothing" \
        "record: $rec"
    [ "$(field "$rec" attempts)" = "0" ] ||
      assertion_failed "the $c operation attempted the submission mutex, which the owner path must not take" \
        "attempts=$(field "$rec" attempts)" \
        "completedWhileHeld=$(field "$rec" completedWhileHeld)" "record: $rec"
    [ "$(field "$rec" completedWhileHeld)" = "1" ] ||
      assertion_failed "the $c operation did not complete while the submission mutex was held" \
        "attempts=$(field "$rec" attempts)" \
        "completedWhileHeld=$(field "$rec" completedWhileHeld)" "record: $rec"
  done
  printf 'pinned-private-lane|owner-lock|owner-push|empty-take|attempts=0|completedWhileHeld=1\n'
}

# --- the paired measurement subcase (`--measure`) -------------------------------------------------------
# A performance subcase of PPL1, not a behavior contract: no timing threshold is asserted. The single supported
# route is one invocation of the candidate's own harness, from the repository root. On a tree without the cell
# source there is no instrument to run, so the selector names that absent candidate instrument as a prerequisite
# (exit 2) and produces no measurement instead of invoking anything.
#
# The harness writes the interleaved reference/candidate raw pairs for every workload to its own stdout; the
# selector captures them unchanged and, once the invocation has completed, forwards the whole capture to its own
# stdout before the status marker. The temporary directory is removed on exit, so this forwarding is what keeps
# the pairs observable to the caller; nothing here selects, parses, filters or thresholds them.
run_measure() {
  local log rc
  log="$tmp/measure.log"
  : >"$log"
  [ -n "$candidate_cell_source" ] ||
    setup_error "the candidate measurement instrument is not present in this tree: 'c/pinned_cell.c' and 'lake exe pinnedPrivateBench --measure' are what this selector runs" \
      "prerequisite-blocked: the cell, its extern archive and its benchmark executable arrive with the change" \
      "no measurement was taken and no assertion was reached" \
      "diagnostic: $repo_root/c/pinned_cell.c is absent"
  bounded_build lake exe pinnedPrivateBench --measure >"$log" 2>&1
  rc=$?
  if [ "$rc" -ne 0 ]; then
    setup_error "the candidate measurement did not complete: 'lake exe pinnedPrivateBench --measure' exited $rc" \
      "$(tail -n 30 "$log")"
  fi
  [ -s "$log" ] || setup_error "the candidate measurement completed without producing its pairs"
  cat "$log" || setup_error "cannot forward the captured measurement output" "log: $log"
  printf 'pinned-private-lane|measure|invocations=1|status=completed|threshold=none\n'
}

case "$mode" in
lifecycle) run_lifecycle ;;
snapshot-held)
  held_source
  build_caller PinnedPrivateHeld "$tmp/pinnedPrivateHeld"
  : >"$tmp/held.log"
  timeout "$watchdog" "$tmp/pinnedPrivateHeld" >"$tmp/held.log" 2>&1 &
  caller_pid=$!
  wait "$caller_pid"
  held_rc=$?
  caller_pid=""
  [ "$held_rc" -ne 124 ] ||
    setup_error "the held caller did not finish before the host watchdog" "log: $(tail -n 40 "$tmp/held.log")"
  [ "$held_rc" -eq 0 ] ||
    setup_error "the held caller exited $held_rc" "$(tail -n 40 "$tmp/held.log")"
  held_count="$(grep -c '^ppl|scenario=PPL2|case=held|' "$tmp/held.log" || true)"
  [ "$held_count" -eq 1 ] ||
    setup_error "the held caller produced no single record" "found $held_count" \
      "log: $(tail -n 40 "$tmp/held.log")"
  check_held_record "$(grep '^ppl|scenario=PPL2|case=held|' "$tmp/held.log" | head -1)"
  ;;
snapshot) run_snapshot ;;
pinned3) run_pinned3 ;;
owner-lock)
  run_probe "$native_mode" "ppllock|"
  check_owner_lock "$probe_log"
  ;;
stress)
  run_probe "$native_mode" "pplstress|"
  check_stress "$probe_log"
  ;;
measure)
  run_measure
  ;;
native)
  run_native
  case "$scenario" in
  --native-marking) check_native_marking "$native_log" ;;
  --native-lifecycle) check_native_owner_destroy "$native_log" ;;
  --native-lifecycle-fallback) check_native_fallback "$native_log" ;;
  esac
  ;;
*) setup_error "unknown selector $scenario" ;;
esac

exit 0
