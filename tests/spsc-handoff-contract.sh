#!/usr/bin/env bash
#
# Single-producer/single-consumer lane handoff contract. See tests/spsc-handoff-contract.md.
#
# H1 endpoint ownership and misuse refusal.
# H2 capacity validation, bounded fullness, and refill preservation.
# H3 borrowed publication marking, reference ownership, and take movement.
# H4 packed arm/publish no-lost-wakeup and durable doorbell.
# H5 wake-target owner routing without shared fallback.
# H6 close, cancel, drain settlement, phase monotonicity, and armed-empty wake.
# H7 module import and Spsc operation alongside ParkedLane.Home and Task.Sync.Channel.
# H8 ticketless result shape and absence of wasFull/producer-parking surface.
# H9 no-mutex/lock check on the compiled hot-path object with same-run control.
# H10 owned-path scope, lakefile block, and shared-file preservation.
# H11 paired interleaved Spsc hot/full versus Channel/Home benchmark records.
#
# Every temporary caller, probe source/object and log lives under `mktemp -d`; no tracked file is written outside
# this fixture and its Markdown page. Exit 0: selected scenario's relations hold; exit 1: the selected scenario's
# own Then failed; exit 2: a setup failure before the Then (build/compile/link/run/watchdog, absent/repeated/
# malformed record, or a failed fixed premise/positive control); exit 3: base absence observation on a tree whose
# candidate sources are absent (separate role records).
#
# Usage, from the repository root:
#   nix develop -c bash tests/spsc-handoff-contract.sh H1
#   nix develop -c bash tests/spsc-handoff-contract.sh H2
#   nix develop -c bash tests/spsc-handoff-contract.sh H3
#   nix develop -c bash tests/spsc-handoff-contract.sh H4
#   nix develop -c bash tests/spsc-handoff-contract.sh H5
#   nix develop -c bash tests/spsc-handoff-contract.sh H6
#   nix develop -c bash tests/spsc-handoff-contract.sh H7
#   nix develop -c bash tests/spsc-handoff-contract.sh H8
#   nix develop -c bash tests/spsc-handoff-contract.sh H9
#   nix develop -c bash tests/spsc-handoff-contract.sh H10
#   nix develop -c bash tests/spsc-handoff-contract.sh H11
#   nix develop -c bash tests/spsc-handoff-contract.sh base

set -uo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root" || {
  printf 'spsc: setup error: cannot enter %s\n' "$repo_root" >&2
  exit 2
}

readonly scenario="${1:-}"
readonly watchdog="${LEANIN_SPSC_HANDOFF_WATCHDOG:-300}"
readonly build_watchdog="${LEANIN_SPSC_HANDOFF_BUILD_WATCHDOG:-1800}"
readonly base_commit="${SPSC_BASE_COMMIT:-76c03401d3a23fbdd7e5362e92b99404c48e8bb9}"

setup_error() {
  printf 'spsc-handoff-contract: SETUP ERROR: %s\n' "$1" >&2
  shift
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 2
}

assertion_failed() {
  printf 'spsc-handoff-contract: %s assertion failed: %s\n' "$scenario" "$1" >&2
  shift
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 1
}

case "$scenario" in
H1 | H2 | H3 | H4 | H5 | H6 | H7 | H8 | H9 | H10 | H11 | base) ;;
*)
  printf 'spsc: setup error: usage: %s H1|H2|H3|H4|H5|H6|H7|H8|H9|H10|H11|base\n' "$0" >&2
  exit 2
  ;;
esac

bounded_build() {
  timeout "$build_watchdog" "$@"
}

# field <record> <key> — the single nonempty `key=value` member of a `|`-separated record.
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

# require_fields_from <record> <prefix> <expected field names in order, space separated>
require_fields_from() {
  local rec="$1" prefix="$2" expected="$3" fields
  fields="$(printf '%s' "${rec#"$prefix"}" | tr '|' '\n' | cut -d= -f1 | paste -sd' ' -)"
  [ "$fields" = "$expected" ] ||
    setup_error "$scenario record fields are [$fields], not the declared order" "expected: [$expected]" "record: [$rec]"
}

require_spsc_fields() {
  require_fields_from "$1" "spsc|" "$2"
}

# Require every field value present; fields not listed as non-numeric keys must be decimal.
require_numeric_fields_except() {
  local rec="$1"; shift
  local tok key val e skip
  while IFS= read -r tok; do
    [ -n "$tok" ] || continue
    key="${tok%%=*}"
    val="${tok#*=}"
    [ -n "$val" ] || setup_error "$scenario record field '$key' is empty" "record: [$rec]"
    skip=0
    for e in "$@"; do
      if [ "$key" = "$e" ]; then skip=1; break; fi
    done
    if [ "$skip" -eq 0 ]; then
      is_nat "$val" || setup_error "$scenario record field '$key' is not decimal" "record: [$rec]"
    fi
  done < <(printf '%s\n' "${rec#spsc|}" | tr '|' '\n')
}

premise_field() {
  local rec="$1" key="$2" want="$3" got
  got="$(field "$rec" "$key")" || setup_error "$scenario record has no single nonempty $key field" "record: [$rec]"
  [ "$got" = "$want" ] ||
    setup_error "$scenario fixed premise $key=$got, expected $want" "record: [$rec]"
}

assert_field() {
  local rec="$1" key="$2" want="$3" got
  got="$(field "$rec" "$key")" || setup_error "$scenario record has no single nonempty $key field" "record: [$rec]"
  [ "$got" = "$want" ] ||
    assertion_failed "$key=$got, expected $want" "record: [$rec]"
}

assert_eq_fields() {
  local rec="$1" left="$2" right="$3" what="$4" l r
  l="$(field "$rec" "$left")" || setup_error "$scenario record has no single nonempty $left field" "record: [$rec]"
  r="$(field "$rec" "$right")" || setup_error "$scenario record has no single nonempty $right field" "record: [$rec]"
  [ "$l" = "$r" ] ||
    assertion_failed "$what: $left=$l differs from $right=$r" "record: [$rec]"
}

# assert_add <record> <afterKey> <beforeKey> <delta> <what>
assert_add() {
  local rec="$1" afterKey="$2" beforeKey="$3" delta="$4" what="$5" before after
  before="$(field "$rec" "$beforeKey")" || setup_error "$scenario record has no single nonempty $beforeKey field" "record: [$rec]"
  after="$(field "$rec" "$afterKey")" || setup_error "$scenario record has no single nonempty $afterKey field" "record: [$rec]"
  is_nat "$before" || setup_error "$scenario record field '$beforeKey' is not decimal" "record: [$rec]"
  is_nat "$after" || setup_error "$scenario record field '$afterKey' is not decimal" "record: [$rec]"
  [ $((10#$after)) -eq $((10#$before + delta)) ] ||
    assertion_failed "$what: $afterKey=$after, expected $beforeKey=$before + $delta" "record: [$rec]"
}

# premise_add <record> <afterKey> <beforeKey> <delta> <what> — a positive control that must pass.
premise_add() {
  local rec="$1" afterKey="$2" beforeKey="$3" delta="$4" what="$5" before after
  before="$(field "$rec" "$beforeKey")" || setup_error "$scenario record has no single nonempty $beforeKey field" "record: [$rec]"
  after="$(field "$rec" "$afterKey")" || setup_error "$scenario record has no single nonempty $afterKey field" "record: [$rec]"
  is_nat "$before" || setup_error "$scenario record field '$beforeKey' is not decimal" "record: [$rec]"
  is_nat "$after" || setup_error "$scenario record field '$afterKey' is not decimal" "record: [$rec]"
  [ $((10#$after)) -eq $((10#$before + delta)) ] ||
    setup_error "$what: $afterKey=$after, expected $beforeKey=$before + $delta" "record: [$rec]"
}

# seq_is <record> <key> <expected sequence as space separated members, or empty for none>
seq_is() {
  local rec="$1" key="$2" expected="$3" raw token i
  raw="$(field "$rec" "$key")" || setup_error "$scenario record has no single nonempty $key field" "record: [$rec]"
  if [ "$raw" = "none" ]; then
    [ -z "$expected" ] || assertion_failed "$key is none, expected [$expected]" "record: [$rec]"
    return 0
  fi
  local -a got=()
  IFS=',' read -r -a got <<<"$raw"
  for token in "${got[@]}"; do
    is_nat "$token" || setup_error "$key has non-decimal member '$token'" "record: [$rec]"
  done
  local -a want=()
  if [ -n "$expected" ]; then read -r -a want <<<"$expected"; fi
  [ "${#got[@]}" -eq "${#want[@]}" ] ||
    assertion_failed "$key has ${#got[@]} member(s) [$raw], expected ${#want[@]} member(s) [$expected]" "record: [$rec]"
  for ((i = 0; i < ${#got[@]}; i++)); do
    [ "${got[$i]}" = "${want[$i]}" ] ||
      assertion_failed "$key position $i is ${got[$i]}, expected ${want[$i]}" "record: [$rec]"
  done
}

# str_seq_is <record> <key> <expected comma-separated members, or empty for none>
str_seq_is() {
  local rec="$1" key="$2" expected="$3" raw i
  raw="$(field "$rec" "$key")" || setup_error "$scenario record has no single nonempty $key field" "record: [$rec]"
  if [ "$raw" = "none" ] && [ -z "$expected" ]; then return 0; fi
  [ "$raw" = "$expected" ] ||
    assertion_failed "$key=$raw, expected $expected" "record: [$rec]"
}

# check_fields <record> <assert|premise> key=value ...
check_fields() {
  local rec="$1" mode="$2"; shift 2
  local pair k v
  for pair in "$@"; do
    k="${pair%%=*}"
    v="${pair#*=}"
    if [ "$mode" = premise ]; then
      premise_field "$rec" "$k" "$v"
    else
      assert_field "$rec" "$k" "$v"
    fi
  done
}

tmp="$(mktemp -d)" || {
  printf 'spsc: setup error: cannot create a temporary directory\n' >&2
  exit 2
}
caller_pid=""
trap 'if [ -n "$caller_pid" ] && kill -0 "$caller_pid" 2>/dev/null; then kill "$caller_pid" 2>/dev/null || true; wait "$caller_pid" 2>/dev/null || true; fi; rm -rf "$tmp"' EXIT

library_built=""
candidate_present=""
if [ -f "$repo_root/LeanIn/Runtime/LaneHandoff/Spsc.lean" ] && [ -f "$repo_root/c/lane_handoff_spsc.c" ]; then
  candidate_present=1
fi

build_library() {
  [ -n "$library_built" ] && return 0
  local targets=(LeanIn:static netuv pinned_cell lane_handoff_common)
  if [ -n "$candidate_present" ]; then
    targets+=(lane_handoff_spsc)
  fi
  bounded_build lake build "${targets[@]}" >"$tmp/library-build.log" 2>&1 ||
    setup_error "the library's static artifact, socket shim, pinned cell or lane-handoff archives did not build" \
      "$(tail -n 40 "$tmp/library-build.log")"
  library_built=1
}

count_matches() {
  { grep -rF -- "$1" LeanIn c 2>/dev/null || true; } | wc -l | tr -d ' '
}

count_in_file() {
  { grep -F -- "$1" "$2" 2>/dev/null || true; } | wc -l | tr -d ' '
}

count_in_bench_sources() {
  { grep -rF -- "$1" LeanIn c bench 2>/dev/null || true; } | wc -l | tr -d ' '
}

repo_path_snapshot() {
  local dest="$1"
  local status_file="$1.status" diff_file="$1.diff" others_file="$1.others"
  git status --porcelain=v1 >"$status_file" 2>/dev/null || return 1
  git diff --name-only "$base_commit" >"$diff_file" 2>/dev/null || return 1
  git ls-files --others --exclude-standard >"$others_file" 2>/dev/null || return 1
  {
    sed -e 's/^...//' -e 's/ -> .*//' "$status_file"
    cat "$diff_file"
    cat "$others_file"
  } | sed '/^$/d' | sort -u >"$dest"
}

compile_detector() {
  # <source.lean> <output.c> <log>
  bounded_build lake env lean --stdin -c "$2" <"$1" >"$3" 2>&1
}

probe_source() {
  cat >"$tmp/SpscProbe.c" <<'PROBE'
#include <lean/lean.h>

#include <pthread.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdlib.h>

typedef struct { uint64_t tag; } spsc_probe_t;

static _Atomic(uint64_t) g_spsc_probe_finalizers;
static lean_external_class *g_spsc_probe_class;
static pthread_once_t g_spsc_probe_once = PTHREAD_ONCE_INIT;

static void spsc_probe_finalize(void *data) {
  atomic_fetch_add_explicit(&g_spsc_probe_finalizers, 1, memory_order_relaxed);
  free(data);
}

static void spsc_probe_foreach(void *data, b_lean_obj_arg fn) {
  (void)data;
  (void)fn;
}

static void init_spsc_probe_class(void) {
  g_spsc_probe_class = lean_register_external_class(spsc_probe_finalize, spsc_probe_foreach);
}

LEAN_EXPORT lean_object *spsc_probe_new(uint64_t tag) {
  pthread_once(&g_spsc_probe_once, init_spsc_probe_class);
  spsc_probe_t *payload = (spsc_probe_t *)malloc(sizeof(spsc_probe_t));
  if (payload == NULL)
    return lean_io_result_mk_error(lean_mk_io_user_error(lean_mk_string(
      "spsc-handoff-contract: the probe payload could not be allocated")));
  payload->tag = tag;
  return lean_io_result_mk_ok(lean_alloc_external(g_spsc_probe_class, payload));
}

LEAN_EXPORT uint64_t spsc_probe_tag(b_lean_obj_arg payload) {
  return ((spsc_probe_t *)lean_get_external_data(payload))->tag;
}

LEAN_EXPORT uint64_t spsc_probe_mt(b_lean_obj_arg payload) {
  return lean_is_mt(payload) ? 1 : 0;
}

LEAN_EXPORT uint64_t spsc_probe_rc(b_lean_obj_arg payload) {
  int rc = lean_internal_get_rc(payload);
  return (uint64_t)(rc < 0 ? -rc : rc);
}

LEAN_EXPORT uint64_t spsc_probe_finalized(void) {
  return atomic_load_explicit(&g_spsc_probe_finalizers, memory_order_relaxed);
}

LEAN_EXPORT lean_object *spsc_probe_reset(void) {
  atomic_store_explicit(&g_spsc_probe_finalizers, 0, memory_order_relaxed);
  return lean_box(0);
}
PROBE
}

probe_lean_decls() {
  cat <<'LEAN'
opaque Probe : Type

@[extern "spsc_probe_new"] opaque probeNew (tag : UInt64) : IO Probe
@[extern "spsc_probe_tag"] opaque probeTag (p : @& Probe) : BaseIO UInt64
@[extern "spsc_probe_mt"] opaque probeMt (p : @& Probe) : BaseIO UInt64
@[extern "spsc_probe_rc"] opaque probeRc (p : @& Probe) : BaseIO UInt64
@[extern "spsc_probe_finalized"] opaque probeFinalized : BaseIO UInt64
@[extern "spsc_probe_reset"] opaque probeReset : BaseIO Unit
LEAN
}

probe_built=""
build_probe() {
  [ -n "$probe_built" ] && return 0
  probe_source
  bounded_build cc -c -O2 -I"$(lean --print-prefix)/include" -o "$tmp/spscProbe.o" "$tmp/SpscProbe.c" \
    >"$tmp/probe-build.log" 2>&1 ||
    setup_error "the temporary native probe object did not compile" "$(tail -n 40 "$tmp/probe-build.log")"
  [ -s "$tmp/spscProbe.o" ] || setup_error "the temporary native probe produced no object"
  probe_built=1
}

lean_common_decls() {
  cat <<'LEAN'
private def say (line : String) : IO Unit := do
  IO.println line
  (← IO.getStdout).flush

private def u (x : UInt64) : String := toString x.toNat

private def boolText (b : Bool) : String := if b then "1" else "0"

private def seqNatText (xs : List Nat) : String :=
  if xs.isEmpty then "none" else String.intercalate "," (xs.map toString)

private def seqText (xs : List String) : String :=
  if xs.isEmpty then "none" else String.intercalate "," xs

private def offerText : SpscOffer → String
  | .accepted => "accepted"
  | .full => "full"
  | .closed => "closed"
  | .wrongOwner => "wrongOwner"
  | .wakeFailed => "wakeFailed"

private def cutText : SpscCut → String
  | .cut => "cut"
  | .alreadyCut => "alreadyCut"
  | .wrongOwner => "wrongOwner"
  | .wakeFailed => "wakeFailed"

private def armText : SpscArm → String
  | .armed => "armed"
  | .drain => "drain"
  | .closed => "closed"
  | .wrongOwner => "wrongOwner"
  | .wakeFailed => "wakeFailed"

private def wakeDrainText : SpscWakeDrain → String
  | .noWake => "noWake"
  | .woke => "woke"
  | .wrongOwner => "wrongOwner"
  | .wakeFailed => "wakeFailed"

private def wakeDispatchText : SpscWakeDispatch → String
  | .noWake => "noWake"
  | .ownerAccepted => "ownerAccepted"
  | .ownerRefused => "ownerRefused"
  | .noOwnerRoute => "noOwnerRoute"
  | .wrongOwner => "wrongOwner"
  | .wakeFailed => "wakeFailed"

private def attachText {ep : Type} : SpscAttach ep → String
  | .attached _ => "attached"
  | .alreadyAttached => "alreadyAttached"
  | .closed => "closed"

private def takeText {α : Type} : SpscTake α → String
  | .item _ => "item"
  | .empty => "empty"
  | .closed => "closed"
  | .wrongOwner => "wrongOwner"

private def closePhaseText : ClosePhase → String
  | .open => "open"
  | .closing => "closing"
  | .closed => "closed"

private def drainOutcomeText {α : Type} : SpscDrain α → String
  | .drained _ => "drained"
  | .wrongOwner => "wrongOwner"

private def countAccepted (xs : List String) : Nat :=
  xs.foldl (fun n s => if s == "accepted" then n + 1 else n) 0

private def newRingError (cap : UInt64) : IO String := do
  try
    let _ ← SpscRing.new cap
    pure "ok"
  catch e =>
    match e with
    | .userError msg => pure msg
    | _ => pure "non-user-error"

private def requireProducer (r : SpscRing) (owner : UInt64) : IO SpscProducer := do
  match (← SpscRing.attachProducer r owner) with
  | .attached ep => pure ep
  | _ => throw (IO.userError "spsc-handoff-contract: initial producer attach did not return attached")

private def requireConsumer (r : SpscRing) (owner : UInt64) : IO SpscConsumer := do
  match (← SpscRing.attachConsumer r owner) with
  | .attached ep => pure ep
  | _ => throw (IO.userError "spsc-handoff-contract: initial consumer attach did not return attached")

private structure RouteLog where
  ownerItems : Std.Mutex (List LeanIn.Task.Item)
  fallbackItems : Std.Mutex (List LeanIn.Task.Item)

private def newRouteLog : IO RouteLog := do
  let ownerItems ← Std.Mutex.new ([] : List LeanIn.Task.Item)
  let fallbackItems ← Std.Mutex.new ([] : List LeanIn.Task.Item)
  pure { ownerItems := ownerItems, fallbackItems := fallbackItems }

private def recordOwnerItem (log : RouteLog) (item : LeanIn.Task.Item) : BaseIO Unit :=
  log.ownerItems.atomically do modify (fun xs => xs ++ [item])

private def recordFallbackItem (log : RouteLog) (item : LeanIn.Task.Item) : BaseIO Unit :=
  log.fallbackItems.atomically do modify (fun xs => xs ++ [item])

private def acceptingOwner (log : RouteLog) :
    LeanIn.Task.Item → BaseIO LeanIn.Sched.Executor.PinnedAdmission :=
  fun item => do
    recordOwnerItem log item
    pure .accepted

private def refusingOwner (log : RouteLog) :
    LeanIn.Task.Item → BaseIO LeanIn.Sched.Executor.PinnedAdmission :=
  fun item => do
    recordOwnerItem log item
    pure .refused

private def loggingFallback (log : RouteLog) : LeanIn.Task.Item → BaseIO Unit :=
  fun item => recordFallbackItem log item

private def readItems (m : Std.Mutex (List LeanIn.Task.Item)) : IO (List LeanIn.Task.Item) :=
  m.atomically do pure (← get)

private def markedItem (observed : Std.Mutex (List Nat)) (id : Nat) : LeanIn.Task.Item :=
  LeanIn.Task.Item.ofAction (do
    observed.atomically do modify (fun xs => xs ++ [id]))

private def fireItems (items : List LeanIn.Task.Item) (observed : Std.Mutex (List Nat)) : IO (List Nat) := do
  observed.atomically do set ([] : List Nat)
  for it in items do
    LeanIn.Task.Item.fire it
  observed.atomically do pure (← get)
LEAN
}

build_caller() {
  local module="$1" exe="$2" use_probe="$3" c
  c="$tmp/$module.c"
  build_library
  bounded_build lake env lean --stdin -c "$c" <"$tmp/$module.lean" >"$tmp/$module.lean.log" 2>&1 ||
    setup_error "the $module caller did not compile" "$(tail -n 50 "$tmp/$module.lean.log")"
  [ -s "$c" ] || setup_error "the $module caller produced no C output"
  local link_args=("$c")
  if [ "$use_probe" = yes ]; then
    build_probe
    link_args+=("$tmp/spscProbe.o")
  fi
  bounded_build lake env leanc -o "$exe" "${link_args[@]}" \
    -L .lake/build/lib -lleanin_LeanIn -llane_handoff_spsc -llane_handoff_common -lnetuv -luv \
    >"$tmp/$module.link.log" 2>&1 ||
    setup_error "the $module caller did not link" "$(tail -n 30 "$tmp/$module.link.log")"
  [ -x "$exe" ] || setup_error "the $module caller executable was not produced"
}

run_caller() {
  local exe="$1" sel="$2" log rc count total
  log="$tmp/$sel.log"
  : >"$log"
  timeout "$watchdog" "$exe" >"$log" 2>&1 &
  caller_pid=$!
  wait "$caller_pid"
  rc=$?
  caller_pid=""
  [ "$rc" -ne 124 ] || setup_error "$sel did not finish before the host watchdog" "log: $(tail -n 40 "$log")"
  [ "$rc" -eq 0 ] || setup_error "$sel exited $rc" "$(tail -n 40 "$log")"
  count="$(grep -c "^spsc|scenario=$sel|" "$log" || true)"
  [ "$count" -eq 1 ] || setup_error "$sel produced no single record" "found $count record(s)" "log: $(tail -n 40 "$log")"
  total="$(grep -c '^spsc|' "$log" || true)"
  [ "$total" -eq 1 ] || setup_error "$sel produced an extra spsc record" "found $total spsc record(s)" "log: $(tail -n 40 "$log")"
  grep "^spsc|scenario=$sel|" "$log" | head -1
}

run_base_observation() {
  build_library

  # --- role 1: absence evidence (compile detector + file detector) ---
  cat >"$tmp/absence.lean" <<'LEAN'
module

import LeanIn.Runtime.LaneHandoff.Spsc
LEAN
  local absence_rc=0
  if compile_detector "$tmp/absence.lean" "$tmp/absence.c" "$tmp/absence.log"; then
    absence_rc=0
  else
    absence_rc=$?
  fi
  [ "$absence_rc" -ne 124 ] ||
    setup_error "the absence compile detector did not finish before the build watchdog"
  [ "$absence_rc" -ne 0 ] ||
    setup_error "the compile detector accepted import LeanIn.Runtime.LaneHandoff.Spsc; the base absence observation cannot be made"
  [ -s "$tmp/absence.log" ] ||
    setup_error "the absence compile detector refused the module but produced no diagnostic"

  local spsc_lean_present=0 spsc_native_present=0 lake_spsc_matches
  [ -f LeanIn/Runtime/LaneHandoff/Spsc.lean ] && spsc_lean_present=1
  [ -f c/lane_handoff_spsc.c ] && spsc_native_present=1
  local spsc_matches np_spsc_matches
  spsc_matches="$(count_matches 'Spsc')"
  np_spsc_matches="$(count_matches 'np_spsc_')"
  lake_spsc_matches="$(count_in_file 'lane_handoff_spsc' lakefile.lean)"

  [ "$spsc_lean_present" -eq 0 ] || setup_error "LeanIn/Runtime/LaneHandoff/Spsc.lean is present, so the base absence evidence is inconsistent"
  [ "$spsc_native_present" -eq 0 ] || setup_error "c/lane_handoff_spsc.c is present, so the base absence evidence is inconsistent"
  [ "$spsc_matches" -eq 0 ] || setup_error "the absence file detector found Spsc occurrences ($spsc_matches)"
  [ "$np_spsc_matches" -eq 0 ] || setup_error "the absence file detector found np_spsc_ occurrences ($np_spsc_matches)"
  [ "$lake_spsc_matches" -eq 0 ] || setup_error "lakefile.lean has a lane_handoff_spsc target at base ($lake_spsc_matches)"

  # --- role 2: detector-validity control, same compile and file detectors ---
  cat >"$tmp/control.lean" <<'LEAN'
module

import LeanIn.Runtime.LaneHandoff.Core
import LeanIn.Runtime.PinnedCell
import LeanIn.Runtime.AtomicUInt64
LEAN
  local control_rc=0
  if compile_detector "$tmp/control.lean" "$tmp/control.c" "$tmp/control.log"; then
    control_rc=0
  else
    control_rc=$?
  fi
  [ "$control_rc" -ne 124 ] ||
    setup_error "the detector-validity compile control did not finish before the build watchdog"
  [ "$control_rc" -eq 0 ] ||
    setup_error "the compile detector did not accept Core, PinnedCell, and AtomicUInt64 imports" \
      "$(tail -n 30 "$tmp/control.log")"
  [ -s "$tmp/control.c" ] ||
    setup_error "the detector-validity compile control produced no C output"

  local core_present=0 common_present=0 pinned_lean_present=0 pinned_c_present=0 lake_common_matches
  [ -f LeanIn/Runtime/LaneHandoff/Core.lean ] && core_present=1
  [ -f c/lane_handoff_common.c ] && common_present=1
  [ -f LeanIn/Runtime/PinnedCell.lean ] && pinned_lean_present=1
  [ -f c/pinned_cell.c ] && pinned_c_present=1
  lake_common_matches="$(count_in_file 'extern_lib lane_handoff_common' lakefile.lean)"

  [ "$core_present" -eq 1 ] || setup_error "LeanIn/Runtime/LaneHandoff/Core.lean is absent at base"
  [ "$common_present" -eq 1 ] || setup_error "c/lane_handoff_common.c is absent at base"
  [ "$pinned_lean_present" -eq 1 ] || setup_error "LeanIn/Runtime/PinnedCell.lean is absent at base"
  [ "$pinned_c_present" -eq 1 ] || setup_error "c/pinned_cell.c is absent at base"
  [ "$lake_common_matches" -ge 1 ] || setup_error "the lakefile detector found no lane_handoff_common extern_lib at base"

  # --- equivalent exposure check under another name ---
  local slot_table_matches wake_target_matches pinned_cell_matches parked_lane_matches
  local channel_matches atomic_u64_matches close_phase_matches
  slot_table_matches="$(count_matches 'SlotTable')"
  wake_target_matches="$(count_matches 'WakeTarget')"
  pinned_cell_matches="$(count_matches 'PinnedCell')"
  parked_lane_matches="$(count_matches 'ParkedLane')"
  channel_matches="$(count_matches 'Task.Sync.Channel')"
  atomic_u64_matches="$(count_matches 'AtomicUInt64')"
  close_phase_matches="$(count_matches 'ClosePhase')"

  [ "$slot_table_matches" -gt 0 ] || setup_error "the equivalent-exposure check found no SlotTable surface at base"
  [ "$wake_target_matches" -gt 0 ] || setup_error "the equivalent-exposure check found no WakeTarget surface at base"
  [ "$pinned_cell_matches" -gt 0 ] || setup_error "the equivalent-exposure check found no PinnedCell surface at base"
  [ "$parked_lane_matches" -gt 0 ] || setup_error "the equivalent-exposure check found no ParkedLane surface at base"
  [ "$channel_matches" -gt 0 ] || setup_error "the equivalent-exposure check found no Task.Sync.Channel surface at base"
  [ "$atomic_u64_matches" -gt 0 ] || setup_error "the equivalent-exposure check found no AtomicUInt64 surface at base"
  [ "$close_phase_matches" -gt 0 ] || setup_error "the equivalent-exposure check found no ClosePhase surface at base"

  # --- probe-validity control: the temporary probe class reads a payload's properties at base ---
  probe_source
  bounded_build cc -c -O2 -I"$(lean --print-prefix)/include" -o "$tmp/spscProbe.o" "$tmp/SpscProbe.c" \
    >"$tmp/probe-build.log" 2>&1 ||
    setup_error "the temporary native probe object did not compile at base" "$(tail -n 30 "$tmp/probe-build.log")"
  cat >"$tmp/BaseProbeControl.lean" <<'LEAN'
module

import Std
import LeanIn.Runtime.LaneHandoff.Core

open LeanIn.Runtime
LEAN
  probe_lean_decls >>"$tmp/BaseProbeControl.lean"
  cat >>"$tmp/BaseProbeControl.lean" <<'LEAN'

private def say (line : String) : IO Unit := do
  IO.println line
  (← IO.getStdout).flush

private def u (x : UInt64) : String := toString x.toNat

private def controlDrop : IO (UInt64 × UInt64 × UInt64) := do
  let p ← probeNew 777
  let tag ← probeTag p
  let mt ← probeMt p
  let rc ← probeRc p
  pure (tag, mt, rc)

public def main (args : List String) : IO UInt32 := do
  let commit := match args with
    | c :: _ => c
    | [] => "unspecified"
  let _ ← probeReset
  let before ← probeFinalized
  let (tag, mt, rc) ← controlDrop
  let after ← probeFinalized
  say (s!"spsc|role=probe-validity-control|baseCommit={commit}" ++
    s!"|probeTag={u tag}|probeMt={u mt}|probeRc={u rc}" ++
    s!"|finalizedBefore={u before}|finalizedAfter={u after}|done=1")
  return 0
LEAN
  bounded_build lake env lean --stdin -c "$tmp/BaseProbeControl.c" <"$tmp/BaseProbeControl.lean" \
    >"$tmp/BaseProbeControl.lean.log" 2>&1 ||
    setup_error "the base probe-validity caller did not compile" "$(tail -n 30 "$tmp/BaseProbeControl.lean.log")"
  bounded_build lake env leanc -o "$tmp/baseProbeControl" "$tmp/BaseProbeControl.c" "$tmp/spscProbe.o" \
    -L .lake/build/lib -lleanin_LeanIn -llane_handoff_common -lnetuv -luv >"$tmp/BaseProbeControl.link.log" 2>&1 ||
    setup_error "the base probe-validity caller did not link" "$(tail -n 30 "$tmp/BaseProbeControl.link.log")"
  : >"$tmp/base-probe-control.log"
  timeout "$watchdog" "$tmp/baseProbeControl" "$base_commit" >"$tmp/base-probe-control.log" 2>&1
  local probe_rc=$?
  [ "$probe_rc" -ne 124 ] || setup_error "the base probe-validity control did not finish before the host watchdog"
  [ "$probe_rc" -eq 0 ] || setup_error "the base probe-validity control exited $probe_rc" "$(tail -n 30 "$tmp/base-probe-control.log")"
  local probe_rec
  probe_rec="$(grep '^spsc|role=probe-validity-control|' "$tmp/base-probe-control.log" | head -1)"
  [ -n "$probe_rec" ] || setup_error "the base probe-validity control produced no role record"
  premise_field "$probe_rec" probeTag 777
  premise_field "$probe_rec" probeMt 0
  premise_field "$probe_rec" probeRc 1
  premise_field "$probe_rec" finalizedBefore 0
  premise_field "$probe_rec" finalizedAfter 1
  premise_field "$probe_rec" done 1

  # --- existing-behavior control: the exact Home/Channel smoke runs at base ---
  cat >"$tmp/BaseExisting.lean" <<'LEAN'
module

import Std
import LeanIn.Runtime.Net

open LeanIn

namespace BaseExisting

private def say (line : String) : IO Unit := do
  IO.println line
  (← IO.getStdout).flush

private def offerResultText {β : Type} : LeanIn.Runtime.ParkedLane.OfferResult β → String
  | .offered _ => "offered"
  | .full => "full"
  | .closed => "closed"

private def sendText : LeanIn.Task.Sync.SendResult → String
  | .sent => "sent"
  | .full => "full"
  | .closed => "closed"

private def recvText {α : Type} : LeanIn.Task.Sync.RecvResult α → String
  | .value _ => "value"
  | .empty => "empty"
  | .closed => "closed"

private def noPush : LeanIn.Task.Item → BaseIO Unit :=
  fun _ => pure ()

def runBase (commit : String) : IO UInt32 := do
  let home : LeanIn.Runtime.ParkedLane.Home Nat Nat ← LeanIn.Runtime.ParkedLane.Home.new 2
  let homeOffer1 ← home.tryOffer 5
  let _ ← home.close
  let homeOffer2 ← home.tryOffer 6
  let ch ← LeanIn.Task.Sync.Channel.new Nat 1
  let send1 ← LeanIn.Task.Sync.Channel.trySend ch 5 noPush
  let recv1 ← LeanIn.Task.Sync.Channel.tryRecv ch noPush
  let recvValue := match recv1 with
    | .value v => v
    | _ => 0
  let recvEmpty ← LeanIn.Task.Sync.Channel.tryRecv ch noPush
  let _ ← LeanIn.Task.Sync.Channel.close ch
  let sendClosed ← LeanIn.Task.Sync.Channel.trySend ch 6 noPush
  let recvClosed ← LeanIn.Task.Sync.Channel.tryRecv ch noPush
  say (s!"spsc|role=existing-behavior-control|baseCommit={commit}" ++
    s!"|homeOffer1={offerResultText homeOffer1}|homeOffer2={offerResultText homeOffer2}" ++
    s!"|channelSend={sendText send1}|channelRecvClass={recvText recv1}|channelRecvValue={recvValue}" ++
    s!"|channelRecvEmpty={recvText recvEmpty}|channelSendClosed={sendText sendClosed}" ++
    s!"|channelRecvClosed={recvText recvClosed}|done=1")
  return 0

end BaseExisting

public def main (args : List String) : IO UInt32 :=
  match args with
  | commit :: _ => BaseExisting.runBase commit
  | [] => BaseExisting.runBase "unspecified"
LEAN
  bounded_build lake env lean --stdin -c "$tmp/BaseExisting.c" <"$tmp/BaseExisting.lean" \
    >"$tmp/BaseExisting.lean.log" 2>&1 ||
    setup_error "the base existing-behavior caller did not compile" "$(tail -n 30 "$tmp/BaseExisting.lean.log")"
  bounded_build lake env leanc -o "$tmp/baseExisting" "$tmp/BaseExisting.c" \
    -L .lake/build/lib -lleanin_LeanIn -llane_handoff_common -lnetuv -luv >"$tmp/BaseExisting.link.log" 2>&1 ||
    setup_error "the base existing-behavior caller did not link" "$(tail -n 30 "$tmp/BaseExisting.link.log")"
  : >"$tmp/base-existing.log"
  timeout "$watchdog" "$tmp/baseExisting" "$base_commit" >"$tmp/base-existing.log" 2>&1
  local existing_rc=$?
  [ "$existing_rc" -ne 124 ] || setup_error "the base existing-behavior control did not finish before the host watchdog"
  [ "$existing_rc" -eq 0 ] || setup_error "the base existing-behavior control exited $existing_rc" "$(tail -n 30 "$tmp/base-existing.log")"
  local existing_rec
  existing_rec="$(grep '^spsc|role=existing-behavior-control|' "$tmp/base-existing.log" | head -1)"
  [ -n "$existing_rec" ] || setup_error "the base existing-behavior control produced no role record"
  premise_field "$existing_rec" homeOffer1 offered
  premise_field "$existing_rec" homeOffer2 closed
  premise_field "$existing_rec" channelSend sent
  premise_field "$existing_rec" channelRecvClass value
  premise_field "$existing_rec" channelRecvValue 5
  premise_field "$existing_rec" channelRecvEmpty empty
  premise_field "$existing_rec" channelSendClosed closed
  premise_field "$existing_rec" channelRecvClosed closed
  premise_field "$existing_rec" done 1

  # --- no-lock detector control: same detector finds a mutex in the base pinned_cell object ---
  local spsc_object_present=0
  [ -f .lake/build/c/lane_handoff_spsc.o ] && spsc_object_present=1
  [ "$spsc_object_present" -eq 0 ] ||
    setup_error "the base tree contains a built lane_handoff_spsc.o"
  [ -f .lake/build/c/pinned_cell.o ] ||
    setup_error "the base pinned_cell object was not built"
  local lock_pattern='pthread_mutex_|pthread_cond_|pthread_rwlock_|pthread_spin_|uv_mutex_|uv_cond_|sem_|futex|__lll_|lean_mutex'
  local pinned_lock_symbol_count=0 pinned_lock_call_count=0
  local pinned_lock_symbols=0 pinned_lock_calls=0
  local uv_mutex_lock_present=0 uv_mutex_unlock_present=0 uv_once_present=0
  pinned_lock_symbol_count="$(nm -u .lake/build/c/pinned_cell.o 2>/dev/null | grep -Ec "$lock_pattern" || true)"
  pinned_lock_call_count="$(objdump -dr --no-show-raw-insn .lake/build/c/pinned_cell.o 2>/dev/null | grep -Ec "$lock_pattern" || true)"
  [ "$pinned_lock_symbol_count" -gt 0 ] || setup_error "the no-lock detector found no lock symbol in the base pinned_cell object"
  [ "$pinned_lock_call_count" -gt 0 ] || setup_error "the no-lock detector found no lock call target in the base pinned_cell object"
  nm -u .lake/build/c/pinned_cell.o 2>/dev/null | grep -qE 'uv_mutex_lock$' && uv_mutex_lock_present=1
  [ "$uv_mutex_lock_present" -eq 1 ] ||
    setup_error "the base pinned_cell object does not reference uv_mutex_lock"
  nm -u .lake/build/c/pinned_cell.o 2>/dev/null | grep -qE 'uv_mutex_unlock$' && uv_mutex_unlock_present=1
  [ "$uv_mutex_unlock_present" -eq 1 ] ||
    setup_error "the base pinned_cell object does not reference uv_mutex_unlock"
  nm -u .lake/build/c/pinned_cell.o 2>/dev/null | grep -qE 'uv_once$' && uv_once_present=1
  [ "$uv_once_present" -eq 1 ] ||
    setup_error "the base pinned_cell object does not reference uv_once"
  [ "$pinned_lock_symbol_count" -gt 0 ] && pinned_lock_symbols=1
  [ "$pinned_lock_call_count" -gt 0 ] && pinned_lock_calls=1

  # --- bench absence evidence: file, search (LeanIn/c/bench), and lakefile detectors over the bench driver ---
  local bench_dir_present=0 bench_lean_present=0 bench_runner_present=0
  [ -d tests/spsc-handoff ] && bench_dir_present=1
  [ -f tests/spsc-handoff/SpscBench.lean ] && bench_lean_present=1
  [ -f tests/spsc-handoff/run-bench.sh ] && bench_runner_present=1
  local bench_search_spsc bench_search_spsc_bench bench_search_prefix
  bench_search_spsc="$(count_in_bench_sources 'Spsc')"
  bench_search_spsc_bench="$(count_in_bench_sources 'SpscBench')"
  bench_search_prefix="$(count_in_bench_sources 'spsc-bench')"
  local lake_spsc_bench_matches lake_lane_spsc_matches lake_bench_driver_targets
  lake_spsc_bench_matches="$(count_in_file 'SpscBench' lakefile.lean)"
  lake_lane_spsc_matches="$(count_in_file 'lane_handoff_spsc' lakefile.lean)"
  lake_bench_driver_targets="$(grep -Eic '^lean_exe .*(SpscBench|spsc-bench|Spsc)' lakefile.lean || true)"
  [ "$bench_dir_present" -eq 0 ] ||
    setup_error "tests/spsc-handoff is present, so the base bench absence evidence is inconsistent"
  [ "$bench_lean_present" -eq 0 ] ||
    setup_error "tests/spsc-handoff/SpscBench.lean is present, so the base bench absence evidence is inconsistent"
  [ "$bench_runner_present" -eq 0 ] ||
    setup_error "tests/spsc-handoff/run-bench.sh is present, so the base bench absence evidence is inconsistent"
  [ "$bench_search_spsc" -eq 0 ] ||
    setup_error "the bench absence search detector found Spsc occurrences ($bench_search_spsc)"
  [ "$bench_search_spsc_bench" -eq 0 ] ||
    setup_error "the bench absence search detector found SpscBench occurrences ($bench_search_spsc_bench)"
  [ "$bench_search_prefix" -eq 0 ] ||
    setup_error "the bench absence search detector found spsc-bench occurrences ($bench_search_prefix)"
  [ "$lake_spsc_bench_matches" -eq 0 ] ||
    setup_error "lakefile.lean references SpscBench at base ($lake_spsc_bench_matches)"
  [ "$lake_lane_spsc_matches" -eq 0 ] ||
    setup_error "lakefile.lean has a lane_handoff_spsc target at base ($lake_lane_spsc_matches)"
  [ "$lake_bench_driver_targets" -eq 0 ] ||
    setup_error "lakefile.lean has a bench-driver lean_exe target at base ($lake_bench_driver_targets)"

  # --- bench detector-validity control: same file, search, and lakefile detectors on existing bench artifacts ---
  local bench_protocol_present=0 bench_runtime_present=0 bench_workloads_present=0
  local bench_dispatch_present=0 bench_run_present=0 bench_perf_bench_present=0
  local bench_perf_workloads_present=0
  [ -f bench/PROTOCOL.md ] && bench_protocol_present=1
  [ -f bench/runtime.sh ] && bench_runtime_present=1
  [ -f bench/workloads.sh ] && bench_workloads_present=1
  [ -f bench/dispatch.sh ] && bench_dispatch_present=1
  [ -f bench/run.sh ] && bench_run_present=1
  [ -f LeanIn/Exe/PerfBench.lean ] && bench_perf_bench_present=1
  [ -f LeanIn/Exe/PerfWorkloads.lean ] && bench_perf_workloads_present=1
  [ "$bench_protocol_present" -eq 1 ] ||
    setup_error "bench/PROTOCOL.md is absent at base"
  [ "$bench_runtime_present" -eq 1 ] ||
    setup_error "bench/runtime.sh is absent at base"
  [ "$bench_workloads_present" -eq 1 ] ||
    setup_error "bench/workloads.sh is absent at base"
  [ "$bench_dispatch_present" -eq 1 ] ||
    setup_error "bench/dispatch.sh is absent at base"
  [ "$bench_run_present" -eq 1 ] ||
    setup_error "bench/run.sh is absent at base"
  [ "$bench_perf_bench_present" -eq 1 ] ||
    setup_error "LeanIn/Exe/PerfBench.lean is absent at base"
  [ "$bench_perf_workloads_present" -eq 1 ] ||
    setup_error "LeanIn/Exe/PerfWorkloads.lean is absent at base"

  local bench_search_channel bench_search_parked_lane
  bench_search_channel="$(count_in_bench_sources 'Task.Sync.Channel')"
  bench_search_parked_lane="$(count_in_bench_sources 'ParkedLane')"
  local bench_protocol_channel_matches bench_protocol_parked_matches bench_runtime_parked_matches
  bench_protocol_channel_matches="$(count_in_file 'Task.Sync.Channel' bench/PROTOCOL.md)"
  bench_protocol_parked_matches="$(count_in_file 'ParkedLane' bench/PROTOCOL.md)"
  bench_runtime_parked_matches="$(count_in_file 'ParkedLane' bench/runtime.sh)"
  local lake_perf_bench_exe_matches lake_perf_workloads_exe_matches
  lake_perf_bench_exe_matches="$(count_in_file 'lean_exe perfBench' lakefile.lean)"
  lake_perf_workloads_exe_matches="$(count_in_file 'lean_exe perfWorkloads' lakefile.lean)"
  [ "$bench_search_channel" -gt 0 ] ||
    setup_error "the bench detector-validity search control found no Task.Sync.Channel match"
  [ "$bench_search_parked_lane" -gt 0 ] ||
    setup_error "the bench detector-validity search control found no ParkedLane match"
  [ "$bench_protocol_channel_matches" -gt 0 ] ||
    setup_error "bench/PROTOCOL.md has no Task.Sync.Channel mention at base"
  [ "$bench_protocol_parked_matches" -gt 0 ] ||
    setup_error "bench/PROTOCOL.md has no ParkedLane mention at base"
  [ "$bench_runtime_parked_matches" -gt 0 ] ||
    setup_error "bench/runtime.sh has no ParkedLane mention at base"
  [ "$lake_perf_bench_exe_matches" -ge 1 ] ||
    setup_error "the lakefile detector found no lean_exe perfBench target at base"
  [ "$lake_perf_workloads_exe_matches" -ge 1 ] ||
    setup_error "the lakefile detector found no lean_exe perfWorkloads target at base"

  # --- bench equivalent-exposure check: existing Channel/Home bench rows versus absent Spsc bench rows ---
  local bench_protocol_channel_row_matches bench_protocol_mailbox_row_matches
  local bench_runtime_channel_scenario_matches bench_runtime_mailbox_scenario_matches
  local bench_workloads_mailbox_loop_matches bench_perf_bench_channel_loop_matches
  local bench_perf_workloads_mailbox_loop_matches
  bench_protocol_channel_row_matches="$(grep -Ec '^\| `channel` \|' bench/PROTOCOL.md || true)"
  bench_protocol_mailbox_row_matches="$(grep -Ec '^\| `mailbox` \|' bench/PROTOCOL.md || true)"
  bench_runtime_channel_scenario_matches="$(grep -Ec '^SCENARIOS=.*channel' bench/runtime.sh || true)"
  bench_runtime_mailbox_scenario_matches="$(grep -Ec '^SCENARIOS=.*mailbox' bench/runtime.sh || true)"
  bench_workloads_mailbox_loop_matches="$(grep -Ec '^SCENARIOS=.*mailbox-loop' bench/workloads.sh || true)"
  bench_perf_bench_channel_loop_matches="$(grep -Ec 'def channelLoop' LeanIn/Exe/PerfBench.lean || true)"
  bench_perf_workloads_mailbox_loop_matches="$(grep -Ec 'mailbox-loop' LeanIn/Exe/PerfWorkloads.lean || true)"
  [ "$bench_protocol_channel_row_matches" -gt 0 ] ||
    setup_error "the bench equivalent-exposure check found no channel scenario row in bench/PROTOCOL.md"
  [ "$bench_protocol_mailbox_row_matches" -gt 0 ] ||
    setup_error "the bench equivalent-exposure check found no mailbox scenario row in bench/PROTOCOL.md"
  [ "$bench_runtime_channel_scenario_matches" -gt 0 ] ||
    setup_error "the bench equivalent-exposure check found no channel entry in bench/runtime.sh"
  [ "$bench_runtime_mailbox_scenario_matches" -gt 0 ] ||
    setup_error "the bench equivalent-exposure check found no mailbox entry in bench/runtime.sh"
  [ "$bench_workloads_mailbox_loop_matches" -gt 0 ] ||
    setup_error "the bench equivalent-exposure check found no mailbox-loop entry in bench/workloads.sh"
  [ "$bench_perf_bench_channel_loop_matches" -gt 0 ] ||
    setup_error "the bench equivalent-exposure check found no channel loop in LeanIn/Exe/PerfBench.lean"
  [ "$bench_perf_workloads_mailbox_loop_matches" -gt 0 ] ||
    setup_error "the bench equivalent-exposure check found no mailbox-loop in LeanIn/Exe/PerfWorkloads.lean"

  # --- existing-benchmark control: existing bench suite present and unchanged at base ---
  local bench_protocol_marker_matches
  bench_protocol_marker_matches="$(count_in_file 'BENCH-RECORD' bench/PROTOCOL.md)"
  [ "$bench_protocol_marker_matches" -gt 0 ] ||
    setup_error "bench/PROTOCOL.md carries no BENCH-RECORD protocol marker at base"
  [ "$bench_search_spsc_bench" -eq 0 ] && [ "$bench_search_prefix" -eq 0 ] ||
    setup_error "the existing-benchmark control found SpscBench or spsc-bench matches at base"

  printf 'spsc|role=absence-evidence|baseCommit=%s|compileRefused=1|spscSourcePresent=%s|nativeSourcePresent=%s|spscMatches=%s|npSpscMatches=%s|lakeTargetMatches=%s|done=1\n' \
    "$base_commit" "$spsc_lean_present" "$spsc_native_present" "$spsc_matches" "$np_spsc_matches" "$lake_spsc_matches"
  printf 'spsc|role=detector-validity-control|baseCommit=%s|compileAccepted=1|coreSourcePresent=%s|commonSourcePresent=%s|pinnedCellSourcePresent=%s|pinnedCellNativePresent=%s|lakeCommonTargetMatches=%s|done=1\n' \
    "$base_commit" "$core_present" "$common_present" "$pinned_lean_present" "$pinned_c_present" "$lake_common_matches"
  printf 'spsc|role=equivalent-exposure-check|baseCommit=%s|slotTableMatches=%s|wakeTargetMatches=%s|pinnedCellMatches=%s|parkedLaneMatches=%s|channelMatches=%s|atomicUInt64Matches=%s|closePhaseMatches=%s|spscMatches=%s|npSpscMatches=%s|done=1\n' \
    "$base_commit" "$slot_table_matches" "$wake_target_matches" "$pinned_cell_matches" "$parked_lane_matches" \
    "$channel_matches" "$atomic_u64_matches" "$close_phase_matches" "$spsc_matches" "$np_spsc_matches"
  printf 'spsc|role=no-lock-detector-control|baseCommit=%s|spscObjectPresent=%s|spscSymbolMatches=%s|pinnedLockSymbols=%s|pinnedLockCalls=%s|pinnedLockSymbolMatches=%s|pinnedLockCallMatches=%s|uvMutexLockPresent=%s|uvMutexUnlockPresent=%s|uvOncePresent=%s|done=1\n' \
    "$base_commit" "$spsc_object_present" "$np_spsc_matches" "$pinned_lock_symbols" "$pinned_lock_calls" \
    "$pinned_lock_symbol_count" "$pinned_lock_call_count" "$uv_mutex_lock_present" "$uv_mutex_unlock_present" "$uv_once_present"
  printf 'spsc|role=bench-absence-evidence|baseCommit=%s|benchDirPresent=%s|spscBenchSourcePresent=%s|runnerSourcePresent=%s|spscMatches=%s|spscBenchMatches=%s|spscBenchPrefixMatches=%s|lakeSpscBenchMatches=%s|lakeLaneSpscMatches=%s|lakeBenchDriverTargets=%s|done=1\n' \
    "$base_commit" "$bench_dir_present" "$bench_lean_present" "$bench_runner_present" \
    "$bench_search_spsc" "$bench_search_spsc_bench" "$bench_search_prefix" \
    "$lake_spsc_bench_matches" "$lake_lane_spsc_matches" "$lake_bench_driver_targets"
  printf 'spsc|role=bench-detector-validity-control|baseCommit=%s|protocolPresent=%s|runtimeDriverPresent=%s|workloadsDriverPresent=%s|dispatchDriverPresent=%s|runDriverPresent=%s|perfBenchLeanPresent=%s|perfWorkloadsLeanPresent=%s|searchChannelMatches=%s|searchParkedLaneMatches=%s|protocolChannelMatches=%s|protocolParkedLaneMatches=%s|runtimeParkedLaneMatches=%s|lakePerfBenchExeMatches=%s|lakePerfWorkloadsExeMatches=%s|done=1\n' \
    "$base_commit" "$bench_protocol_present" "$bench_runtime_present" "$bench_workloads_present" \
    "$bench_dispatch_present" "$bench_run_present" "$bench_perf_bench_present" "$bench_perf_workloads_present" \
    "$bench_search_channel" "$bench_search_parked_lane" "$bench_protocol_channel_matches" \
    "$bench_protocol_parked_matches" "$bench_runtime_parked_matches" \
    "$lake_perf_bench_exe_matches" "$lake_perf_workloads_exe_matches"
  printf 'spsc|role=bench-equivalent-exposure-check|baseCommit=%s|protocolChannelRowMatches=%s|protocolMailboxRowMatches=%s|runtimeChannelScenarioMatches=%s|runtimeMailboxScenarioMatches=%s|workloadMailboxLoopMatches=%s|perfBenchChannelLoopMatches=%s|perfWorkloadsMailboxLoopMatches=%s|lakePerfBenchExeMatches=%s|lakePerfWorkloadsExeMatches=%s|spscBenchMatches=%s|spscBenchPrefixMatches=%s|benchDirPresent=%s|spscBenchSourcePresent=%s|runnerSourcePresent=%s|done=1\n' \
    "$base_commit" "$bench_protocol_channel_row_matches" "$bench_protocol_mailbox_row_matches" \
    "$bench_runtime_channel_scenario_matches" "$bench_runtime_mailbox_scenario_matches" \
    "$bench_workloads_mailbox_loop_matches" "$bench_perf_bench_channel_loop_matches" \
    "$bench_perf_workloads_mailbox_loop_matches" "$lake_perf_bench_exe_matches" \
    "$lake_perf_workloads_exe_matches" "$bench_search_spsc_bench" "$bench_search_prefix" \
    "$bench_dir_present" "$bench_lean_present" "$bench_runner_present"
  printf 'spsc|role=existing-benchmark-control|baseCommit=%s|protocolPresent=%s|runtimeDriverPresent=%s|workloadsDriverPresent=%s|dispatchDriverPresent=%s|runDriverPresent=%s|perfBenchLeanPresent=%s|perfWorkloadsLeanPresent=%s|protocolMarkerMatches=%s|protocolChannelRowMatches=%s|protocolMailboxRowMatches=%s|spscBenchMatches=%s|spscBenchPrefixMatches=%s|done=1\n' \
    "$base_commit" "$bench_protocol_present" "$bench_runtime_present" "$bench_workloads_present" \
    "$bench_dispatch_present" "$bench_run_present" "$bench_perf_bench_present" \
    "$bench_perf_workloads_present" "$bench_protocol_marker_matches" \
    "$bench_protocol_channel_row_matches" "$bench_protocol_mailbox_row_matches" \
    "$bench_search_spsc_bench" "$bench_search_prefix"
  printf '%s\n' "$probe_rec"
  printf '%s\n' "$existing_rec"
}

if [ -z "$candidate_present" ]; then
  run_base_observation
  exit 3
fi

if [ "$scenario" = base ]; then
  setup_error "base absence observation requested, but LeanIn/Runtime/LaneHandoff/Spsc.lean and c/lane_handoff_spsc.c are present"
fi

# =====================================================================================================
# H1 — Endpoint ownership and misuse refusal
# =====================================================================================================

h1_source() {
  cat >"$tmp/SpscH1.lean" <<'LEAN'
module

import Std
import LeanIn.Runtime.LaneHandoff.Spsc

open LeanIn.Runtime.LaneHandoff

namespace SpscH1
LEAN
  probe_lean_decls >>"$tmp/SpscH1.lean"
  lean_common_decls >>"$tmp/SpscH1.lean"
  cat >>"$tmp/SpscH1.lean" <<'LEAN'

private def wrongOfferProbe (p : SpscProducer) (r : SpscRing) :
    IO (String × UInt64 × UInt64 × UInt64 × UInt64 × UInt64 × UInt64) := do
  let payload ← probeNew 201
  let mtBefore ← probeMt payload
  let rcBefore ← probeRc payload
  let out ← SpscProducer.tryOffer p 0 payload
  let mtAfter ← probeMt payload
  let rcAfter ← probeRc payload
  let tag ← probeTag payload
  let queued ← SpscRing.queuedCount r
  pure (offerText out, mtBefore, mtAfter, rcBefore, rcAfter, tag, queued)

private def correctOfferTake (p : SpscProducer) (c : SpscConsumer) : IO String := do
  let payload ← probeNew 202
  let out ← SpscProducer.tryOffer p 11 payload
  match out with
  | .accepted =>
    match (← SpscConsumer.tryTake (α := Probe) c 22) with
    | .item taken =>
      let tag ← probeTag taken
      let mt ← probeMt taken
      let rc ← probeRc taken
      if tag == 202 && mt == 1 && rc == 1 then pure "accepted" else pure "takeMismatch"
    | _ => pure "takeWrong"
  | _ => pure (offerText out)

def runH1 : IO UInt32 := do
  let ring ← SpscRing.new 4
  let producer ← requireProducer ring 11
  let consumer ← requireConsumer ring 22

  let dupProducer ← do
    let out ← SpscRing.attachProducer ring 11
    pure (attachText out)
  let dupConsumer ← do
    let out ← SpscRing.attachConsumer ring 22
    pure (attachText out)

  let wrongOfferFinalizedBefore ← probeFinalized
  let (wrongOfferOutcome, wrongOfferMtBefore, wrongOfferMtAfter,
      wrongOfferRcBefore, wrongOfferRcAfter, wrongOfferTag,
      wrongOfferQueuedAfter) ← wrongOfferProbe producer ring
  let wrongOfferFinalizedAfter ← probeFinalized

  let correctOfferOutcome ← correctOfferTake producer consumer

  let wrongCloseOutcome ← SpscProducer.close producer 0
  let wrongClosePhase ← SpscRing.closePhase ring
  let wrongCloseCancelled ← SpscRing.isCancelled ring
  let wrongCancelOutcome ← SpscProducer.cancel producer 0
  let wrongCancelPhase ← SpscRing.closePhase ring
  let wrongCancelCancelled ← SpscRing.isCancelled ring

  let wrongTakeOutcome : SpscTake Nat ← SpscConsumer.tryTake (α := Nat) consumer 0
  let wrongDrainOutcome : SpscDrain Nat ← SpscConsumer.drain (α := Nat) consumer 0
  let wrongArmOutcome ← SpscConsumer.arm consumer 0
  let wrongDrainWakeOutcome ← SpscConsumer.tryDrainWake consumer 0

  let armOut ← SpscConsumer.arm consumer 22
  let offer203 ← SpscProducer.tryOffer producer 11 (203 : Nat)
  let log ← newRouteLog
  let target := WakeTarget.owner (acceptingOwner log) (loggingFallback log)
  let item := LeanIn.Task.Item.ofAction (pure ())
  let wrongDeliverOutcome ← SpscConsumer.deliverWake consumer 0 target item
  let wrongDeliverOwnerItems ← readItems log.ownerItems
  let wrongDeliverFallbackItems ← readItems log.fallbackItems
  let correctDrainWakeOutcome ← SpscConsumer.tryDrainWake consumer 22
  let _ := armOut
  let _ := offer203

  let closeRing ← SpscRing.new 2
  let closeProducer ← requireProducer closeRing 1
  let closeCut ← SpscProducer.close closeProducer 1
  let afterCloseAttachOutcome ← do
    let out ← SpscRing.attachConsumer closeRing 2
    pure (attachText out)
  let afterClosePhase ← SpscRing.closePhase closeRing
  let _ := closeCut

  let cancelRing ← SpscRing.new 2
  let cancelProducer ← requireProducer cancelRing 1
  let cancelCut ← SpscProducer.cancel cancelProducer 1
  let afterCancelAttachOutcome ← do
    let out ← SpscRing.attachConsumer cancelRing 2
    pure (attachText out)
  let afterCancelCancelled ← SpscRing.isCancelled cancelRing
  let _ := cancelCut

  say (s!"spsc|scenario=H1|dupProducer={dupProducer}|dupConsumer={dupConsumer}" ++
    s!"|wrongOfferOutcome={wrongOfferOutcome}|wrongOfferMtBefore={u wrongOfferMtBefore}|wrongOfferMtAfter={u wrongOfferMtAfter}" ++
    s!"|wrongOfferRcBefore={u wrongOfferRcBefore}|wrongOfferRcAfter={u wrongOfferRcAfter}" ++
    s!"|wrongOfferTag={u wrongOfferTag}|wrongOfferFinalizedBefore={u wrongOfferFinalizedBefore}" ++
    s!"|wrongOfferFinalizedAfter={u wrongOfferFinalizedAfter}|wrongOfferQueuedAfter={u wrongOfferQueuedAfter}" ++
    s!"|correctOfferOutcome={correctOfferOutcome}" ++
    s!"|wrongCloseOutcome={cutText wrongCloseOutcome}|wrongClosePhase={closePhaseText wrongClosePhase}|wrongCloseCancelled={boolText wrongCloseCancelled}" ++
    s!"|wrongCancelOutcome={cutText wrongCancelOutcome}|wrongCancelPhase={closePhaseText wrongCancelPhase}|wrongCancelCancelled={boolText wrongCancelCancelled}" ++
    s!"|wrongTakeOutcome={takeText wrongTakeOutcome}|wrongDrainOutcome={drainOutcomeText wrongDrainOutcome}" ++
    s!"|wrongArmOutcome={armText wrongArmOutcome}|wrongDrainWakeOutcome={wakeDrainText wrongDrainWakeOutcome}" ++
    s!"|wrongDeliverOutcome={wakeDispatchText wrongDeliverOutcome}" ++
    s!"|wrongDeliverOwnerCount={wrongDeliverOwnerItems.length}|wrongDeliverFallbackCount={wrongDeliverFallbackItems.length}" ++
    s!"|correctDrainWakeOutcome={wakeDrainText correctDrainWakeOutcome}" ++
    s!"|afterCloseAttachOutcome={afterCloseAttachOutcome}|afterClosePhase={closePhaseText afterClosePhase}" ++
    s!"|afterCancelAttachOutcome={afterCancelAttachOutcome}|afterCancelCancelled={boolText afterCancelCancelled}|done=1")
  return 0

end SpscH1

public def main (_args : List String) : IO UInt32 := SpscH1.runH1
LEAN
}

check_h1() {
  local rec="$1"
  require_spsc_fields "$rec" \
    "scenario dupProducer dupConsumer wrongOfferOutcome wrongOfferMtBefore wrongOfferMtAfter wrongOfferRcBefore wrongOfferRcAfter wrongOfferTag wrongOfferFinalizedBefore wrongOfferFinalizedAfter wrongOfferQueuedAfter correctOfferOutcome wrongCloseOutcome wrongClosePhase wrongCloseCancelled wrongCancelOutcome wrongCancelPhase wrongCancelCancelled wrongTakeOutcome wrongDrainOutcome wrongArmOutcome wrongDrainWakeOutcome wrongDeliverOutcome wrongDeliverOwnerCount wrongDeliverFallbackCount correctDrainWakeOutcome afterCloseAttachOutcome afterClosePhase afterCancelAttachOutcome afterCancelCancelled done"
  require_numeric_fields_except "$rec" \
    scenario done dupProducer dupConsumer wrongOfferOutcome correctOfferOutcome \
    wrongCloseOutcome wrongClosePhase wrongCancelOutcome wrongCancelPhase \
    wrongTakeOutcome wrongDrainOutcome wrongArmOutcome wrongDrainWakeOutcome wrongDeliverOutcome \
    correctDrainWakeOutcome afterCloseAttachOutcome afterClosePhase afterCancelAttachOutcome
  check_fields "$rec" premise \
    wrongOfferMtBefore=0 wrongOfferRcBefore=1 wrongOfferQueuedAfter=0 \
    wrongClosePhase=open wrongCloseCancelled=0 wrongCancelPhase=open wrongCancelCancelled=0 \
    wrongDeliverOwnerCount=0 wrongDeliverFallbackCount=0
  check_fields "$rec" assert \
    scenario=H1 dupProducer=alreadyAttached dupConsumer=alreadyAttached \
    wrongOfferOutcome=wrongOwner wrongOfferMtAfter=0 wrongOfferRcAfter=1 wrongOfferTag=201 \
    wrongOfferQueuedAfter=0 correctOfferOutcome=accepted \
    wrongCloseOutcome=wrongOwner wrongClosePhase=open wrongCloseCancelled=0 \
    wrongCancelOutcome=wrongOwner wrongCancelPhase=open wrongCancelCancelled=0 \
    wrongTakeOutcome=wrongOwner wrongDrainOutcome=wrongOwner wrongArmOutcome=wrongOwner \
    wrongDrainWakeOutcome=wrongOwner wrongDeliverOutcome=wrongOwner \
    wrongDeliverOwnerCount=0 wrongDeliverFallbackCount=0 correctDrainWakeOutcome=woke \
    afterCloseAttachOutcome=closed afterClosePhase=closing \
    afterCancelAttachOutcome=closed afterCancelCancelled=1 done=1
  assert_add "$rec" wrongOfferFinalizedAfter wrongOfferFinalizedBefore 1 \
    "wrong-owner offer payload was not finalized exactly once when the caller dropped it"
  printf '%s\n' "$rec"
}

# =====================================================================================================
# H2 — Capacity validation, bounded fullness, and refill preservation
# =====================================================================================================

h2_source() {
  cat >"$tmp/SpscH2.lean" <<'LEAN'
module

import Std
import LeanIn.Runtime.LaneHandoff.Spsc

open LeanIn.Runtime.LaneHandoff

namespace SpscH2
LEAN
  probe_lean_decls >>"$tmp/SpscH2.lean"
  lean_common_decls >>"$tmp/SpscH2.lean"
  cat >>"$tmp/SpscH2.lean" <<'LEAN'

private def offerLoose (p : SpscProducer) (owner : UInt64) (tag : UInt64) : IO String := do
  let payload ← probeNew tag
  let out ← SpscProducer.tryOffer p owner payload
  pure (offerText out)

private def fullProbe (p : SpscProducer) (r : SpscRing) (owner : UInt64) (tag : UInt64) :
    IO (String × UInt64 × UInt64 × UInt64 × UInt64 × UInt64 × UInt64) := do
  let payload ← probeNew tag
  let mtBefore ← probeMt payload
  let rcBefore ← probeRc payload
  let out ← SpscProducer.tryOffer p owner payload
  let mtAfter ← probeMt payload
  let rcAfter ← probeRc payload
  let tagOut ← probeTag payload
  let queued ← SpscRing.queuedCount r
  pure (offerText out, mtBefore, mtAfter, rcBefore, rcAfter, tagOut, queued)

private def takeCheckTag (c : SpscConsumer) (owner : UInt64) : IO UInt64 := do
  match (← SpscConsumer.tryTake (α := Probe) c owner) with
  | .item taken =>
    let tag ← probeTag taken
    let mt ← probeMt taken
    let rc ← probeRc taken
    pure (if mt == 1 && rc == 1 then tag else 0)
  | _ => pure 0

def runH2 : IO UInt32 := do
  let zeroError ← newRingError 0
  let nonPow2Error ← newRingError 3
  let atLimitError ← newRingError ((1 : UInt64) <<< 62)
  let aboveLimitError ← newRingError (((1 : UInt64) <<< 62) + 5)

  let ringOne ← SpscRing.new 1
  let pOne ← requireProducer ringOne 11
  let cOne ← requireConsumer ringOne 22
  let capOneOffer1 ← offerLoose pOne 11 400
  let capOneFinalizedBefore ← probeFinalized
  let (capOneFullOutcome, capOneFullMtBefore, capOneFullMtAfter,
      capOneFullRcBefore, capOneFullRcAfter, capOneFullTag,
      capOneQueuedAtFull) ← fullProbe pOne ringOne 11 401
  let capOneFinalizedAfter ← probeFinalized
  let capOneTake1Tag ← takeCheckTag cOne 22
  let capOneRefillOutcome ← offerLoose pOne 11 402
  let capOneTake2Tag ← takeCheckTag cOne 22

  let ringFour ← SpscRing.new 4
  let pFour ← requireProducer ringFour 11
  let cFour ← requireConsumer ringFour 22
  let f1 ← SpscProducer.tryOffer pFour 11 (1 : Nat)
  let f2 ← SpscProducer.tryOffer pFour 11 (2 : Nat)
  let f3 ← SpscProducer.tryOffer pFour 11 (3 : Nat)
  let f4 ← SpscProducer.tryOffer pFour 11 (4 : Nat)
  let capFourFillCount := countAccepted [offerText f1, offerText f2, offerText f3, offerText f4]
  let capFourFinalizedBefore ← probeFinalized
  let (capFourFullOutcome, capFourFullMtBefore, capFourFullMtAfter,
      capFourFullRcBefore, capFourFullRcAfter, capFourFullTag,
      capFourQueuedAtFull) ← fullProbe pFour ringFour 11 405
  let capFourFinalizedAfter ← probeFinalized
  let first ← SpscConsumer.tryTake (α := Nat) cFour 22
  let firstValue : Nat := match first with
    | .item v => v
    | _ => 0
  let refill5 ← SpscProducer.tryOffer pFour 11 (5 : Nat)
  let drained ← SpscConsumer.drain (α := Nat) cFour 22
  let remaining : List Nat := match drained with
    | .drained xs => xs
    | .wrongOwner => []
  let capFourSequence := seqNatText (firstValue :: remaining)

  say (s!"spsc|scenario=H2|zeroError={zeroError}|nonPow2Error={nonPow2Error}" ++
    s!"|atLimitError={atLimitError}|aboveLimitError={aboveLimitError}" ++
    s!"|capOneOffer1={capOneOffer1}|capOneFullOutcome={capOneFullOutcome}" ++
    s!"|capOneFullMtBefore={u capOneFullMtBefore}|capOneFullMtAfter={u capOneFullMtAfter}" ++
    s!"|capOneFullRcBefore={u capOneFullRcBefore}|capOneFullRcAfter={u capOneFullRcAfter}" ++
    s!"|capOneFullTag={u capOneFullTag}" ++
    s!"|capOneFullFinalizedBefore={u capOneFinalizedBefore}|capOneFullFinalizedAfter={u capOneFinalizedAfter}" ++
    s!"|capOneFullQueued={u capOneQueuedAtFull}|capOneTake1Tag={u capOneTake1Tag}" ++
    s!"|capOneRefillOutcome={capOneRefillOutcome}|capOneTake2Tag={u capOneTake2Tag}" ++
    s!"|capFourFillCount={capFourFillCount}|capFourFullOutcome={capFourFullOutcome}" ++
    s!"|capFourFullMtBefore={u capFourFullMtBefore}|capFourFullMtAfter={u capFourFullMtAfter}" ++
    s!"|capFourFullRcBefore={u capFourFullRcBefore}|capFourFullRcAfter={u capFourFullRcAfter}" ++
    s!"|capFourFullTag={u capFourFullTag}" ++
    s!"|capFourFullFinalizedBefore={u capFourFinalizedBefore}|capFourFullFinalizedAfter={u capFourFinalizedAfter}" ++
    s!"|capFourQueuedAtFull={u capFourQueuedAtFull}|capFourSequence={capFourSequence}" ++
    s!"|done=1")
  let _ := refill5
  return 0

end SpscH2

public def main (_args : List String) : IO UInt32 := SpscH2.runH2
LEAN
}

check_h2() {
  local rec="$1"
  require_spsc_fields "$rec" \
    "scenario zeroError nonPow2Error atLimitError aboveLimitError capOneOffer1 capOneFullOutcome capOneFullMtBefore capOneFullMtAfter capOneFullRcBefore capOneFullRcAfter capOneFullTag capOneFullFinalizedBefore capOneFullFinalizedAfter capOneFullQueued capOneTake1Tag capOneRefillOutcome capOneTake2Tag capFourFillCount capFourFullOutcome capFourFullMtBefore capFourFullMtAfter capFourFullRcBefore capFourFullRcAfter capFourFullTag capFourFullFinalizedBefore capFourFullFinalizedAfter capFourQueuedAtFull capFourSequence done"
  require_numeric_fields_except "$rec" \
    scenario done zeroError nonPow2Error atLimitError aboveLimitError \
    capOneOffer1 capOneFullOutcome capOneRefillOutcome capFourFullOutcome capFourSequence
  check_fields "$rec" assert \
    scenario=H2 \
    zeroError="LaneHandoff.Spsc: capacity must be positive (got 0)" \
    nonPow2Error="LaneHandoff.Spsc: capacity must be a power of two (got 3)" \
    atLimitError="LaneHandoff.Spsc: capacity must be less than 2^62 (got 4611686018427387904)" \
    aboveLimitError="LaneHandoff.Spsc: capacity must be less than 2^62 (got 4611686018427387909)" \
    capOneOffer1=accepted capOneFullOutcome=full \
    capOneFullMtBefore=0 capOneFullMtAfter=0 capOneFullRcBefore=1 capOneFullRcAfter=1 \
    capOneFullTag=401 capOneFullQueued=1 capOneTake1Tag=400 \
    capOneRefillOutcome=accepted capOneTake2Tag=402 \
    capFourFillCount=4 capFourFullOutcome=full \
    capFourFullMtBefore=0 capFourFullMtAfter=0 capFourFullRcBefore=1 capFourFullRcAfter=1 \
    capFourFullTag=405 capFourQueuedAtFull=4 done=1
  assert_add "$rec" capOneFullFinalizedAfter capOneFullFinalizedBefore 1 \
    "full-refusal payload on the capacity-one ring was not finalized once when dropped"
  assert_add "$rec" capFourFullFinalizedAfter capFourFullFinalizedBefore 1 \
    "full-refusal payload on the capacity-four ring was not finalized once when dropped"
  seq_is "$rec" capFourSequence "1 2 3 4 5"
  printf '%s\n' "$rec"
}

# =====================================================================================================
# H3 — Borrowed publication marking, reference ownership, and take movement
# =====================================================================================================

h3_source() {
  cat >"$tmp/SpscH3.lean" <<'LEAN'
module

import Std
import LeanIn.Runtime.LaneHandoff.Spsc

open LeanIn.Runtime.LaneHandoff

namespace SpscH3
LEAN
  probe_lean_decls >>"$tmp/SpscH3.lean"
  lean_common_decls >>"$tmp/SpscH3.lean"
  cat >>"$tmp/SpscH3.lean" <<'LEAN'

private def controlDrop : IO (UInt64 × UInt64) := do
  let payload ← probeNew 900
  let tag ← probeTag payload
  let mt ← probeMt payload
  pure (tag, mt)

private def acceptedOfferProbe (p : SpscProducer) (tag : UInt64) :
    IO (String × UInt64 × UInt64 × UInt64 × UInt64 × UInt64) := do
  let payload ← probeNew tag
  let mtBefore ← probeMt payload
  let rcBefore ← probeRc payload
  let out ← SpscProducer.tryOffer p 11 payload
  let mtAfter ← probeMt payload
  let rcAfter ← probeRc payload
  let tagOut ← probeTag payload
  pure (offerText out, mtBefore, mtAfter, rcBefore, rcAfter, tagOut)

private def refusalProbe (p : SpscProducer) (tag : UInt64) :
    IO (String × UInt64 × UInt64 × UInt64 × UInt64 × UInt64) := do
  let payload ← probeNew tag
  let mtBefore ← probeMt payload
  let rcBefore ← probeRc payload
  let out ← SpscProducer.tryOffer p 11 payload
  let mtAfter ← probeMt payload
  let rcAfter ← probeRc payload
  let tagOut ← probeTag payload
  pure (offerText out, mtBefore, mtAfter, rcBefore, rcAfter, tagOut)

private def takeProbe (c : SpscConsumer) :
    IO (String × UInt64 × UInt64 × UInt64) := do
  match (← SpscConsumer.tryTake (α := Probe) c 22) with
  | .item taken =>
    let tag ← probeTag taken
    let mt ← probeMt taken
    let rc ← probeRc taken
    pure ("item", tag, mt, rc)
  | .empty => pure ("empty", 0, 0, 0)
  | .closed => pure ("closed", 0, 0, 0)
  | .wrongOwner => pure ("wrongOwner", 0, 0, 0)

private def offerLoose (p : SpscProducer) (tag : UInt64) : IO String := do
  let payload ← probeNew tag
  let out ← SpscProducer.tryOffer p 11 payload
  pure (offerText out)

private def takeCheck (c : SpscConsumer) :
    IO (String × UInt64 × UInt64 × UInt64) := do
  match (← SpscConsumer.tryTake (α := Probe) c 22) with
  | .item taken =>
    let tag ← probeTag taken
    let mt ← probeMt taken
    let rc ← probeRc taken
    pure ("item", tag, mt, rc)
  | .empty => pure ("empty", 0, 0, 0)
  | .closed => pure ("closed", 0, 0, 0)
  | .wrongOwner => pure ("wrongOwner", 0, 0, 0)

private partial def reuseLoop (p : SpscProducer) (c : SpscConsumer) (tags : List UInt64)
    (offers : List String) (taken : List String) (mts : List String)
    (rcs : List String) (deltas : List String) :
    IO (List String × List String × List String × List String × List String) := do
  match tags with
  | [] => pure (offers.reverse, taken.reverse, mts.reverse, rcs.reverse, deltas.reverse)
  | tag :: rest =>
    let before ← probeFinalized
    let out ← offerLoose p tag
    let (_, ttag, tmt, trc) ← takeCheck c
    let after ← probeFinalized
    let delta := after - before
    reuseLoop p c rest (out :: offers) (u ttag :: taken) (u tmt :: mts) (u trc :: rcs) (u delta :: deltas)

def runH3 : IO UInt32 := do
  let _ ← probeReset
  let finalizedBeforeControl ← probeFinalized
  let (controlTag, controlMt) ← controlDrop
  let finalizedAfterControl ← probeFinalized

  let ring ← SpscRing.new 2
  let producer ← requireProducer ring 11
  let consumer ← requireConsumer ring 22
  let finalizedBeforeCallerDrop ← probeFinalized
  let (offerOutcome, offerMtBefore, offerMtAfter, offerRcBefore, offerRcAfter,
      offerTag) ← acceptedOfferProbe producer 300
  let finalizedAfterCallerDrop ← probeFinalized
  let queuedAfterOffer ← SpscRing.queuedCount ring
  let finalizedBeforeTakeDrop ← probeFinalized
  let (takeOutcome, takeTag, takeMt, takeRc) ← takeProbe consumer
  let finalizedAfterTakeDrop ← probeFinalized
  let queuedAfterTake ← SpscRing.queuedCount ring
  let _ ← SpscProducer.close producer 11
  let finalizedBeforeClosedOffer ← probeFinalized
  let (closedOfferOutcome, closedOfferMtBefore, closedOfferMtAfter,
      closedOfferRcBefore, closedOfferRcAfter, closedOfferTag) ← refusalProbe producer 301
  let finalizedAfterClosedOffer ← probeFinalized

  let ringReuse ← SpscRing.new 1
  let pReuse ← requireProducer ringReuse 11
  let cReuse ← requireConsumer ringReuse 22
  let (reuseOffersList, reuseTakenList, reuseMtList, reuseRcList, reuseDeltaList) ←
    reuseLoop pReuse cReuse [310, 311, 312, 313, 314] [] [] [] [] []

  say (s!"spsc|scenario=H3|controlTag={u controlTag}|controlMt={u controlMt}" ++
    s!"|finalizedBeforeControl={u finalizedBeforeControl}|finalizedAfterControl={u finalizedAfterControl}" ++
    s!"|offerOutcome={offerOutcome}|offerMtBefore={u offerMtBefore}|offerMtAfter={u offerMtAfter}" ++
    s!"|offerRcBefore={u offerRcBefore}|offerRcAfter={u offerRcAfter}|offerTag={u offerTag}" ++
    s!"|finalizedBeforeCallerDrop={u finalizedBeforeCallerDrop}|finalizedAfterCallerDrop={u finalizedAfterCallerDrop}" ++
    s!"|queuedAfterOffer={u queuedAfterOffer}" ++
    s!"|takeOutcome={takeOutcome}|takeTag={u takeTag}|takeMt={u takeMt}|takeRc={u takeRc}" ++
    s!"|finalizedBeforeTakeDrop={u finalizedBeforeTakeDrop}|finalizedAfterTakeDrop={u finalizedAfterTakeDrop}" ++
    s!"|queuedAfterTake={u queuedAfterTake}" ++
    s!"|closedOfferOutcome={closedOfferOutcome}|closedOfferMtBefore={u closedOfferMtBefore}|closedOfferMtAfter={u closedOfferMtAfter}" ++
    s!"|closedOfferRcBefore={u closedOfferRcBefore}|closedOfferRcAfter={u closedOfferRcAfter}|closedOfferTag={u closedOfferTag}" ++
    s!"|finalizedBeforeClosedOffer={u finalizedBeforeClosedOffer}|finalizedAfterClosedOffer={u finalizedAfterClosedOffer}" ++
    s!"|reuseOffers={seqText reuseOffersList}|reuseTakenTags={seqText reuseTakenList}" ++
    s!"|reuseMt={seqText reuseMtList}|reuseRc={seqText reuseRcList}|reuseFinalizedDelta={seqText reuseDeltaList}" ++
    s!"|done=1")
  return 0

end SpscH3

public def main (_args : List String) : IO UInt32 := SpscH3.runH3
LEAN
}

check_h3() {
  local rec="$1"
  require_spsc_fields "$rec" \
    "scenario controlTag controlMt finalizedBeforeControl finalizedAfterControl offerOutcome offerMtBefore offerMtAfter offerRcBefore offerRcAfter offerTag finalizedBeforeCallerDrop finalizedAfterCallerDrop queuedAfterOffer takeOutcome takeTag takeMt takeRc finalizedBeforeTakeDrop finalizedAfterTakeDrop queuedAfterTake closedOfferOutcome closedOfferMtBefore closedOfferMtAfter closedOfferRcBefore closedOfferRcAfter closedOfferTag finalizedBeforeClosedOffer finalizedAfterClosedOffer reuseOffers reuseTakenTags reuseMt reuseRc reuseFinalizedDelta done"
  require_numeric_fields_except "$rec" \
    scenario done offerOutcome takeOutcome closedOfferOutcome \
    reuseOffers reuseTakenTags reuseMt reuseRc reuseFinalizedDelta
  check_fields "$rec" premise \
    controlTag=900 controlMt=0 finalizedBeforeControl=0 \
    offerMtBefore=0 offerRcBefore=1 \
    closedOfferMtBefore=0 closedOfferRcBefore=1
  premise_add "$rec" finalizedAfterControl finalizedBeforeControl 1 \
    "the finalizer reader did not count the control payload's drop"
  check_fields "$rec" assert \
    scenario=H3 \
    offerOutcome=accepted offerMtAfter=1 offerRcAfter=2 offerTag=300 \
    queuedAfterOffer=1 takeOutcome=item takeTag=300 takeMt=1 takeRc=1 queuedAfterTake=0 \
    closedOfferOutcome=closed closedOfferMtAfter=0 closedOfferRcAfter=1 closedOfferTag=301 done=1
  assert_add "$rec" offerRcAfter offerRcBefore 1 "borrowed offer did not retain exactly one reference"
  assert_eq_fields "$rec" finalizedBeforeCallerDrop finalizedAfterControl \
    "caller reference was dropped before the offer reported its finalizer reading"
  assert_add "$rec" finalizedAfterCallerDrop finalizedBeforeCallerDrop 0 \
    "dropping the caller reference finalized the payload while the ring held it"
  assert_eq_fields "$rec" finalizedBeforeTakeDrop finalizedAfterCallerDrop \
    "ring reference changed finalization before take"
  assert_add "$rec" finalizedAfterTakeDrop finalizedBeforeTakeDrop 1 \
    "taken payload was not finalized once when the caller dropped it"
  assert_add "$rec" closedOfferRcAfter closedOfferRcBefore 0 \
    "closed-ring refusal changed the borrow's reference count"
  assert_eq_fields "$rec" finalizedBeforeClosedOffer finalizedAfterTakeDrop \
    "closed-ring refusal altered the finalizer count before the caller drop"
  assert_add "$rec" finalizedAfterClosedOffer finalizedBeforeClosedOffer 1 \
    "closed-ring refused payload was not finalized once when the caller dropped it"
  str_seq_is "$rec" reuseOffers "accepted,accepted,accepted,accepted,accepted"
  str_seq_is "$rec" reuseTakenTags "310,311,312,313,314"
  str_seq_is "$rec" reuseMt "1,1,1,1,1"
  str_seq_is "$rec" reuseRc "1,1,1,1,1"
  str_seq_is "$rec" reuseFinalizedDelta "1,1,1,1,1"
  printf '%s\n' "$rec"
}

# =====================================================================================================
# H4 — Packed arm/publish and durable doorbell
# =====================================================================================================

h4_source() {
  cat >"$tmp/SpscH4.lean" <<'LEAN'
module

import Std
import LeanIn.Runtime.LaneHandoff.Spsc

open LeanIn.Runtime.LaneHandoff

namespace SpscH4
LEAN
  lean_common_decls >>"$tmp/SpscH4.lean"
  cat >>"$tmp/SpscH4.lean" <<'LEAN'

private def takeNat (c : SpscConsumer) : IO Nat := do
  match (← SpscConsumer.tryTake (α := Nat) c 22) with
  | .item v => pure v
  | _ => pure 0

def runH4 : IO UInt32 := do
  let ring ← SpscRing.new 4
  let producer ← requireProducer ring 11
  let consumer ← requireConsumer ring 22

  let initialDrain ← SpscConsumer.tryDrainWake consumer 22
  let armInitial ← SpscConsumer.arm consumer 22
  let armAgainAlreadyArmed ← SpscConsumer.arm consumer 22
  let offerWhileArmed ← SpscProducer.tryOffer producer 11 (410 : Nat)
  let armWithVisibleWork ← SpscConsumer.arm consumer 22
  let drainAfterArmedOffer ← SpscConsumer.tryDrainWake consumer 22
  let drainAgainAfterWoke ← SpscConsumer.tryDrainWake consumer 22
  let takeAfterWakeTag ← takeNat consumer
  let offerWhenUnarmed ← SpscProducer.tryOffer producer 11 (411 : Nat)
  let armAfterUnarmedOffer ← SpscConsumer.arm consumer 22
  let drainAfterUnarmedOffer ← SpscConsumer.tryDrainWake consumer 22
  let takeAfterUnarmedTag ← takeNat consumer
  let armBeforePair ← SpscConsumer.arm consumer 22
  let coalesceOffer1 ← SpscProducer.tryOffer producer 11 (412 : Nat)
  let coalesceOffer2 ← SpscProducer.tryOffer producer 11 (413 : Nat)
  let coalesceDrain ← SpscConsumer.tryDrainWake consumer 22
  let coalesceDrainAgain ← SpscConsumer.tryDrainWake consumer 22
  let coalesceTake1 ← takeNat consumer
  let coalesceTake2 ← takeNat consumer
  let queuedAfterDrain ← SpscRing.queuedCount ring

  say (s!"spsc|scenario=H4|initialDrain={wakeDrainText initialDrain}|armInitial={armText armInitial}" ++
    s!"|armAgainAlreadyArmed={armText armAgainAlreadyArmed}" ++
    s!"|offerWhileArmed={offerText offerWhileArmed}|armWithVisibleWork={armText armWithVisibleWork}" ++
    s!"|drainAfterArmedOffer={wakeDrainText drainAfterArmedOffer}|drainAgainAfterWoke={wakeDrainText drainAgainAfterWoke}" ++
    s!"|takeAfterWakeTag={takeAfterWakeTag}|offerWhenUnarmed={offerText offerWhenUnarmed}" ++
    s!"|armAfterUnarmedOffer={armText armAfterUnarmedOffer}|drainAfterUnarmedOffer={wakeDrainText drainAfterUnarmedOffer}" ++
    s!"|takeAfterUnarmedTag={takeAfterUnarmedTag}|armBeforePair={armText armBeforePair}" ++
    s!"|coalesceOffer1={offerText coalesceOffer1}|coalesceOffer2={offerText coalesceOffer2}" ++
    s!"|coalesceDrain={wakeDrainText coalesceDrain}|coalesceDrainAgain={wakeDrainText coalesceDrainAgain}" ++
    s!"|coalesceTake1={coalesceTake1}|coalesceTake2={coalesceTake2}" ++
    s!"|queuedAfterDrain={u queuedAfterDrain}|done=1")
  return 0

end SpscH4

public def main (_args : List String) : IO UInt32 := SpscH4.runH4
LEAN
}

check_h4() {
  local rec="$1"
  require_spsc_fields "$rec" \
    "scenario initialDrain armInitial armAgainAlreadyArmed offerWhileArmed armWithVisibleWork drainAfterArmedOffer drainAgainAfterWoke takeAfterWakeTag offerWhenUnarmed armAfterUnarmedOffer drainAfterUnarmedOffer takeAfterUnarmedTag armBeforePair coalesceOffer1 coalesceOffer2 coalesceDrain coalesceDrainAgain coalesceTake1 coalesceTake2 queuedAfterDrain done"
  require_numeric_fields_except "$rec" \
    scenario done initialDrain armInitial armAgainAlreadyArmed offerWhileArmed armWithVisibleWork \
    drainAfterArmedOffer drainAgainAfterWoke offerWhenUnarmed armAfterUnarmedOffer \
    drainAfterUnarmedOffer armBeforePair coalesceOffer1 coalesceOffer2 coalesceDrain \
    coalesceDrainAgain
  check_fields "$rec" assert \
    scenario=H4 initialDrain=noWake armInitial=armed armAgainAlreadyArmed=armed \
    offerWhileArmed=accepted armWithVisibleWork=drain \
    drainAfterArmedOffer=woke drainAgainAfterWoke=noWake takeAfterWakeTag=410 \
    offerWhenUnarmed=accepted armAfterUnarmedOffer=drain drainAfterUnarmedOffer=noWake \
    takeAfterUnarmedTag=411 armBeforePair=armed coalesceOffer1=accepted coalesceOffer2=accepted \
    coalesceDrain=woke coalesceDrainAgain=noWake coalesceTake1=412 coalesceTake2=413 \
    queuedAfterDrain=0 done=1
  printf '%s\n' "$rec"
}

# =====================================================================================================
# H5 — Wake-target owner routing without shared fallback
# =====================================================================================================

h5_source() {
  cat >"$tmp/SpscH5.lean" <<'LEAN'
module

import Std
import LeanIn.Runtime.LaneHandoff.Spsc

open LeanIn.Runtime.LaneHandoff

namespace SpscH5
LEAN
  lean_common_decls >>"$tmp/SpscH5.lean"
  cat >>"$tmp/SpscH5.lean" <<'LEAN'

def runH5 : IO UInt32 := do
  let ringA ← SpscRing.new 4
  let producerA ← requireProducer ringA 11
  let consumerA ← requireConsumer ringA 22
  let healthyWakeFailed ← SpscRing.wakeFailed ringA
  let _ ← SpscConsumer.arm consumerA 22
  let _ ← SpscProducer.tryOffer producerA 11 (501 : Nat)
  let logA ← newRouteLog
  let observedA ← Std.Mutex.new ([] : List Nat)
  let targetA := WakeTarget.owner (acceptingOwner logA) (loggingFallback logA)
  let itemA := markedItem observedA 501
  let ownerAcceptedOutcome ← SpscConsumer.deliverWake consumerA 22 targetA itemA
  let ownersA ← readItems logA.ownerItems
  let fallbacksA ← readItems logA.fallbackItems
  let ownerFiredA ← fireItems ownersA observedA
  let fallbackFiredA ← fireItems fallbacksA observedA
  let noWakeOutcome ← SpscConsumer.deliverWake consumerA 22 targetA itemA
  let ownersNoWake ← readItems logA.ownerItems
  let fallbacksNoWake ← readItems logA.fallbackItems

  let ringR ← SpscRing.new 4
  let producerR ← requireProducer ringR 11
  let consumerR ← requireConsumer ringR 22
  let _ ← SpscConsumer.arm consumerR 22
  let _ ← SpscProducer.tryOffer producerR 11 (502 : Nat)
  let logR ← newRouteLog
  let observedR ← Std.Mutex.new ([] : List Nat)
  let targetR := WakeTarget.owner (refusingOwner logR) (loggingFallback logR)
  let itemR := markedItem observedR 502
  let ownerRefusedOutcome ← SpscConsumer.deliverWake consumerR 22 targetR itemR
  let ownersR ← readItems logR.ownerItems
  let fallbacksR ← readItems logR.fallbackItems
  let ownerFiredR ← fireItems ownersR observedR
  let _ ← fireItems fallbacksR observedR

  let ringS ← SpscRing.new 4
  let producerS ← requireProducer ringS 11
  let consumerS ← requireConsumer ringS 22
  let _ ← SpscConsumer.arm consumerS 22
  let _ ← SpscProducer.tryOffer producerS 11 (503 : Nat)
  let logS ← newRouteLog
  let observedS ← Std.Mutex.new ([] : List Nat)
  let targetS := WakeTarget.shared (loggingFallback logS)
  let itemS := markedItem observedS 503
  let noOwnerRouteOutcome ← SpscConsumer.deliverWake consumerS 22 targetS itemS
  let ownersS ← readItems logS.ownerItems
  let fallbacksS ← readItems logS.fallbackItems

  say (s!"spsc|scenario=H5|healthyWakeFailed={boolText healthyWakeFailed}" ++
    s!"|ownerAcceptedOutcome={wakeDispatchText ownerAcceptedOutcome}" ++
    s!"|ownerAcceptedOwnerCount={ownersA.length}|ownerAcceptedFallbackCount={fallbacksA.length}" ++
    s!"|ownerAcceptedDeliveredId=501|ownerAcceptedOwnerFired={seqNatText ownerFiredA}" ++
    s!"|ownerAcceptedFallbackFired={seqNatText fallbackFiredA}" ++
    s!"|noWakeOutcome={wakeDispatchText noWakeOutcome}" ++
    s!"|noWakeOwnerCount={ownersNoWake.length}|noWakeFallbackCount={fallbacksNoWake.length}" ++
    s!"|ownerRefusedOutcome={wakeDispatchText ownerRefusedOutcome}" ++
    s!"|ownerRefusedOwnerCount={ownersR.length}|ownerRefusedFallbackCount={fallbacksR.length}" ++
    s!"|ownerRefusedDeliveredId=502|ownerRefusedOwnerFired={seqNatText ownerFiredR}" ++
    s!"|noOwnerRouteOutcome={wakeDispatchText noOwnerRouteOutcome}" ++
    s!"|noOwnerRouteOwnerCount={ownersS.length}|noOwnerRouteFallbackCount={fallbacksS.length}|done=1")
  return 0

end SpscH5

public def main (_args : List String) : IO UInt32 := SpscH5.runH5
LEAN
}

check_h5() {
  local rec="$1"
  require_spsc_fields "$rec" \
    "scenario healthyWakeFailed ownerAcceptedOutcome ownerAcceptedOwnerCount ownerAcceptedFallbackCount ownerAcceptedDeliveredId ownerAcceptedOwnerFired ownerAcceptedFallbackFired noWakeOutcome noWakeOwnerCount noWakeFallbackCount ownerRefusedOutcome ownerRefusedOwnerCount ownerRefusedFallbackCount ownerRefusedDeliveredId ownerRefusedOwnerFired noOwnerRouteOutcome noOwnerRouteOwnerCount noOwnerRouteFallbackCount done"
  require_numeric_fields_except "$rec" \
    scenario done healthyWakeFailed ownerAcceptedOutcome ownerAcceptedOwnerFired ownerAcceptedFallbackFired \
    noWakeOutcome ownerRefusedOutcome ownerRefusedOwnerFired noOwnerRouteOutcome
  check_fields "$rec" assert \
    scenario=H5 healthyWakeFailed=0 \
    ownerAcceptedOutcome=ownerAccepted ownerAcceptedOwnerCount=1 ownerAcceptedFallbackCount=0 \
    ownerAcceptedDeliveredId=501 ownerAcceptedOwnerFired=501 ownerAcceptedFallbackFired=none \
    noWakeOutcome=noWake noWakeOwnerCount=1 noWakeFallbackCount=0 \
    ownerRefusedOutcome=ownerRefused ownerRefusedOwnerCount=1 ownerRefusedFallbackCount=0 \
    ownerRefusedDeliveredId=502 ownerRefusedOwnerFired=502 \
    noOwnerRouteOutcome=noOwnerRoute noOwnerRouteOwnerCount=0 noOwnerRouteFallbackCount=0 done=1
  seq_is "$rec" ownerAcceptedOwnerFired "$(field "$rec" ownerAcceptedDeliveredId)"
  seq_is "$rec" ownerAcceptedFallbackFired ""
  seq_is "$rec" ownerRefusedOwnerFired "$(field "$rec" ownerRefusedDeliveredId)"
  printf '%s\n' "$rec"
}

# =====================================================================================================
# H6 — Close, cancel, drain, phase monotonicity, and armed-empty wake
# =====================================================================================================

h6_source() {
  cat >"$tmp/SpscH6.lean" <<'LEAN'
module

import Std
import LeanIn.Runtime.LaneHandoff.Spsc

open LeanIn.Runtime.LaneHandoff

namespace SpscH6
LEAN
  lean_common_decls >>"$tmp/SpscH6.lean"
  cat >>"$tmp/SpscH6.lean" <<'LEAN'

private def takeNat (c : SpscConsumer) : IO (String × Nat) := do
  match (← SpscConsumer.tryTake (α := Nat) c 22) with
  | .item v => pure ("item", v)
  | .empty => pure ("empty", 0)
  | .closed => pure ("closed", 0)
  | .wrongOwner => pure ("wrongOwner", 0)

private def drainNatItems (c : SpscConsumer) : IO String := do
  match (← SpscConsumer.drain (α := Nat) c 22) with
  | .drained items => pure (seqNatText items)
  | .wrongOwner => pure "wrongOwner"

def runH6 : IO UInt32 := do
  -- (a) close while armed on an empty ring
  let ringA ← SpscRing.new 2
  let prodA ← requireProducer ringA 11
  let consA ← requireConsumer ringA 22
  let closeInitPhase ← SpscRing.closePhase ringA
  let closeInitCancelled ← SpscRing.isCancelled ringA
  let closeArm ← SpscConsumer.arm consA 22
  let closeCut ← SpscProducer.close prodA 11
  let closePhase ← SpscRing.closePhase ringA
  let closeCancelled ← SpscRing.isCancelled ringA
  let closeDrainWake ← SpscConsumer.tryDrainWake consA 22
  let closeDrainWakeAgain ← SpscConsumer.tryDrainWake consA 22
  let closeArmClosed ← SpscConsumer.arm consA 22
  let closePhaseAfterArm ← SpscRing.closePhase ringA
  let closeTakeClosed ← SpscConsumer.tryTake (α := Nat) consA 22
  let closeSecond ← SpscProducer.close prodA 11
  let closeCancelSecond ← SpscProducer.cancel prodA 11
  let closeCancelledAfter ← SpscRing.isCancelled ringA

  -- (b) close with a backlog and drain it
  let ringB ← SpscRing.new 2
  let prodB ← requireProducer ringB 11
  let consB ← requireConsumer ringB 22
  let backlogOffer ← SpscProducer.tryOffer prodB 11 (600 : Nat)
  let backlogClose ← SpscProducer.close prodB 11
  let backlogPhase ← SpscRing.closePhase ringB
  let backlogQueued ← SpscRing.queuedCount ringB
  let backlogSecondClose ← SpscProducer.close prodB 11
  let backlogSecondCancel ← SpscProducer.cancel prodB 11
  let backlogCancelled ← SpscRing.isCancelled ringB
  let backlogDrainItems ← drainNatItems consB
  let backlogPhaseAfterDrain ← SpscRing.closePhase ringB

  -- (c) cancel with a backlog, FIFO take, and phase release
  let ringC ← SpscRing.new 4
  let prodC ← requireProducer ringC 11
  let consC ← requireConsumer ringC 22
  let cancelOffer1 ← SpscProducer.tryOffer prodC 11 (601 : Nat)
  let cancelOffer2 ← SpscProducer.tryOffer prodC 11 (602 : Nat)
  let cancelCut ← SpscProducer.cancel prodC 11
  let cancelPhase ← SpscRing.closePhase ringC
  let cancelFlag ← SpscRing.isCancelled ringC
  let cancelSecond ← SpscProducer.cancel prodC 11
  let cancelCloseSecond ← SpscProducer.close prodC 11
  let cancelFlagAfterSecond ← SpscRing.isCancelled ringC
  let cancelOfferAfter ← SpscProducer.tryOffer prodC 11 (603 : Nat)
  let cancelQueuedAfter ← SpscRing.queuedCount ringC
  let (_, cancelTake1) ← takeNat consC
  let (_, cancelTake2) ← takeNat consC
  let cancelPhaseAfterTake2 ← SpscRing.closePhase ringC
  let cancelTakeClosed ← SpscConsumer.tryTake (α := Nat) consC 22
  let cancelPhaseAfterClosed ← SpscRing.closePhase ringC
  let cancelDrainItems ← drainNatItems consC

  -- (d) nonblocking drain while open
  let ringD ← SpscRing.new 4
  let prodD ← requireProducer ringD 11
  let consD ← requireConsumer ringD 22
  let od1 ← SpscProducer.tryOffer prodD 11 (701 : Nat)
  let od2 ← SpscProducer.tryOffer prodD 11 (702 : Nat)
  let od3 ← SpscProducer.tryOffer prodD 11 (703 : Nat)
  let openDrainOfferCount := countAccepted [offerText od1, offerText od2, offerText od3]
  let openDrainItems ← drainNatItems consD
  let openDrainPhase ← SpscRing.closePhase ringD
  let openDrainAgainItems ← drainNatItems consD
  let openClose ← SpscProducer.close prodD 11
  let openCloseDrainItems ← drainNatItems consD
  let openClosePhaseClosed ← SpscRing.closePhase ringD

  say (s!"spsc|scenario=H6|closeInitPhase={closePhaseText closeInitPhase}|closeInitCancelled={boolText closeInitCancelled}" ++
    s!"|closeArm={armText closeArm}|closeCut={cutText closeCut}" ++
    s!"|closePhase={closePhaseText closePhase}|closeCancelled={boolText closeCancelled}" ++
    s!"|closeDrainWake={wakeDrainText closeDrainWake}|closeDrainWakeAgain={wakeDrainText closeDrainWakeAgain}" ++
    s!"|closeArmClosed={armText closeArmClosed}|closePhaseAfterArm={closePhaseText closePhaseAfterArm}" ++
    s!"|closeTakeClosed={takeText closeTakeClosed}|closeSecond={cutText closeSecond}" ++
    s!"|closeCancelSecond={cutText closeCancelSecond}|closeCancelledAfter={boolText closeCancelledAfter}" ++
    s!"|backlogOffer={offerText backlogOffer}|backlogClose={cutText backlogClose}" ++
    s!"|backlogPhase={closePhaseText backlogPhase}|backlogQueued={u backlogQueued}" ++
    s!"|backlogSecondClose={cutText backlogSecondClose}|backlogSecondCancel={cutText backlogSecondCancel}" ++
    s!"|backlogCancelled={boolText backlogCancelled}|backlogDrainItems={backlogDrainItems}" ++
    s!"|backlogPhaseAfterDrain={closePhaseText backlogPhaseAfterDrain}" ++
    s!"|cancelOffer1={offerText cancelOffer1}|cancelOffer2={offerText cancelOffer2}" ++
    s!"|cancelCut={cutText cancelCut}|cancelPhase={closePhaseText cancelPhase}|cancelFlag={boolText cancelFlag}" ++
    s!"|cancelSecond={cutText cancelSecond}|cancelCloseSecond={cutText cancelCloseSecond}" ++
    s!"|cancelFlagAfterSecond={boolText cancelFlagAfterSecond}|cancelOfferAfter={offerText cancelOfferAfter}" ++
    s!"|cancelQueuedAfter={u cancelQueuedAfter}|cancelTake1={cancelTake1}|cancelTake2={cancelTake2}" ++
    s!"|cancelPhaseAfterTake2={closePhaseText cancelPhaseAfterTake2}" ++
    s!"|cancelTakeClosed={takeText cancelTakeClosed}|cancelPhaseAfterClosed={closePhaseText cancelPhaseAfterClosed}" ++
    s!"|cancelDrainItems={cancelDrainItems}" ++
    s!"|openDrainOfferCount={openDrainOfferCount}|openDrainItems={openDrainItems}" ++
    s!"|openDrainPhase={closePhaseText openDrainPhase}|openDrainAgainItems={openDrainAgainItems}" ++
    s!"|openClose={cutText openClose}|openCloseDrainItems={openCloseDrainItems}" ++
    s!"|openClosePhaseClosed={closePhaseText openClosePhaseClosed}|done=1")
  return 0

end SpscH6

public def main (_args : List String) : IO UInt32 := SpscH6.runH6
LEAN
}

check_h6() {
  local rec="$1"
  require_spsc_fields "$rec" \
    "scenario closeInitPhase closeInitCancelled closeArm closeCut closePhase closeCancelled closeDrainWake closeDrainWakeAgain closeArmClosed closePhaseAfterArm closeTakeClosed closeSecond closeCancelSecond closeCancelledAfter backlogOffer backlogClose backlogPhase backlogQueued backlogSecondClose backlogSecondCancel backlogCancelled backlogDrainItems backlogPhaseAfterDrain cancelOffer1 cancelOffer2 cancelCut cancelPhase cancelFlag cancelSecond cancelCloseSecond cancelFlagAfterSecond cancelOfferAfter cancelQueuedAfter cancelTake1 cancelTake2 cancelPhaseAfterTake2 cancelTakeClosed cancelPhaseAfterClosed cancelDrainItems openDrainOfferCount openDrainItems openDrainPhase openDrainAgainItems openClose openCloseDrainItems openClosePhaseClosed done"
  require_numeric_fields_except "$rec" \
    scenario done closeInitPhase closeArm closeCut closePhase closeDrainWake closeDrainWakeAgain \
    closeArmClosed closePhaseAfterArm closeTakeClosed closeSecond closeCancelSecond \
    backlogOffer backlogClose backlogPhase backlogSecondClose backlogSecondCancel \
    backlogDrainItems backlogPhaseAfterDrain cancelOffer1 cancelOffer2 cancelCut cancelPhase \
    cancelSecond cancelCloseSecond cancelOfferAfter cancelPhaseAfterTake2 cancelTakeClosed \
    cancelPhaseAfterClosed cancelDrainItems openDrainItems openDrainPhase openDrainAgainItems \
    openClose openCloseDrainItems openClosePhaseClosed
  check_fields "$rec" assert \
    scenario=H6 closeInitPhase=open closeInitCancelled=0 closeArm=armed closeCut=cut \
    closePhase=closing closeCancelled=0 closeDrainWake=woke closeDrainWakeAgain=noWake \
    closeArmClosed=closed closePhaseAfterArm=closed closeTakeClosed=closed closeSecond=alreadyCut \
    closeCancelSecond=alreadyCut closeCancelledAfter=0 \
    backlogOffer=accepted backlogClose=cut backlogPhase=closing backlogQueued=1 \
    backlogSecondClose=alreadyCut backlogSecondCancel=alreadyCut backlogCancelled=0 \
    backlogDrainItems=600 backlogPhaseAfterDrain=closed \
    cancelOffer1=accepted cancelOffer2=accepted cancelCut=cut cancelPhase=closing cancelFlag=1 \
    cancelSecond=alreadyCut cancelCloseSecond=alreadyCut cancelFlagAfterSecond=1 \
    cancelOfferAfter=closed cancelQueuedAfter=2 cancelTake1=601 cancelTake2=602 \
    cancelPhaseAfterTake2=closing cancelTakeClosed=closed cancelPhaseAfterClosed=closed \
    cancelDrainItems=none openDrainOfferCount=3 openDrainItems=701,702,703 openDrainPhase=open \
    openDrainAgainItems=none openClose=cut openCloseDrainItems=none openClosePhaseClosed=closed \
    done=1
  printf '%s\n' "$rec"
}

# =====================================================================================================
# H7 — Module import and Spsc operation alongside ParkedLane.Home and Task.Sync.Channel
# =====================================================================================================

h7_source() {
  cat >"$tmp/SpscH7.lean" <<'LEAN'
module

import Std
import LeanIn.Runtime.LaneHandoff.Spsc
import LeanIn.Runtime.Net

open LeanIn
open LeanIn.Runtime.LaneHandoff

namespace SpscH7
LEAN
  lean_common_decls >>"$tmp/SpscH7.lean"
  cat >>"$tmp/SpscH7.lean" <<'LEAN'

private def homeOfferText {β : Type} : LeanIn.Runtime.ParkedLane.OfferResult β → String
  | .offered _ => "offered"
  | .full => "full"
  | .closed => "closed"

private def sendText : LeanIn.Task.Sync.SendResult → String
  | .sent => "sent"
  | .full => "full"
  | .closed => "closed"

private def recvText {α : Type} : LeanIn.Task.Sync.RecvResult α → String
  | .value _ => "value"
  | .empty => "empty"
  | .closed => "closed"

private def noPush : LeanIn.Task.Item → BaseIO Unit :=
  fun _ => pure ()

def runH7 : IO UInt32 := do
  let ring ← SpscRing.new 1
  let producer ← requireProducer ring 11
  let consumer ← requireConsumer ring 22
  let spscOffer ← SpscProducer.tryOffer producer 11 (9 : Nat)
  let spscTake ← SpscConsumer.tryTake (α := Nat) consumer 22
  let spscTakeValue := match spscTake with
    | .item v => v
    | _ => 0

  let home : LeanIn.Runtime.ParkedLane.Home Nat Nat ← LeanIn.Runtime.ParkedLane.Home.new 2
  let homeOffer1 ← home.tryOffer 5
  let _ ← home.close
  let homeOffer2 ← home.tryOffer 6

  let ch ← LeanIn.Task.Sync.Channel.new Nat 1
  let send1 ← LeanIn.Task.Sync.Channel.trySend ch 5 noPush
  let recv1 ← LeanIn.Task.Sync.Channel.tryRecv ch noPush
  let recvValue := match recv1 with
    | .value v => v
    | _ => 0
  let recvEmpty ← LeanIn.Task.Sync.Channel.tryRecv ch noPush
  let _ ← LeanIn.Task.Sync.Channel.close ch
  let sendClosed ← LeanIn.Task.Sync.Channel.trySend ch 6 noPush
  let recvClosed ← LeanIn.Task.Sync.Channel.tryRecv ch noPush

  say (s!"spsc|scenario=H7|spscOffer={offerText spscOffer}|spscTake={takeText spscTake}|spscTakeValue={spscTakeValue}" ++
    s!"|homeOffer1={homeOfferText homeOffer1}|homeOffer2={homeOfferText homeOffer2}" ++
    s!"|channelSend={sendText send1}|channelRecvClass={recvText recv1}|channelRecvValue={recvValue}" ++
    s!"|channelRecvEmpty={recvText recvEmpty}|channelSendClosed={sendText sendClosed}" ++
    s!"|channelRecvClosed={recvText recvClosed}|done=1")
  return 0

end SpscH7

public def main (_args : List String) : IO UInt32 := SpscH7.runH7
LEAN
}

check_h7() {
  local rec="$1"
  require_spsc_fields "$rec" \
    "scenario spscOffer spscTake spscTakeValue homeOffer1 homeOffer2 channelSend channelRecvClass channelRecvValue channelRecvEmpty channelSendClosed channelRecvClosed done"
  require_numeric_fields_except "$rec" \
    scenario done spscOffer spscTake homeOffer1 homeOffer2 channelSend channelRecvClass \
    channelRecvEmpty channelSendClosed channelRecvClosed
  check_fields "$rec" assert \
    scenario=H7 spscOffer=accepted spscTake=item spscTakeValue=9 \
    homeOffer1=offered homeOffer2=closed channelSend=sent channelRecvClass=value \
    channelRecvValue=5 channelRecvEmpty=empty channelSendClosed=closed channelRecvClosed=closed done=1
  printf '%s\n' "$rec"
}

# =====================================================================================================
# H8 — Ticketless result shape and absence of wasFull/producer-parking surface
# =====================================================================================================

h8_source() {
  cat >"$tmp/SpscH8.lean" <<'LEAN'
module

import Std
import LeanIn.Runtime.LaneHandoff.Spsc

open LeanIn.Runtime.LaneHandoff

namespace SpscH8
LEAN
  lean_common_decls >>"$tmp/SpscH8.lean"
  cat >>"$tmp/SpscH8.lean" <<'LEAN'

private def offerResultClassName (_ : SpscOffer) : String := "SpscOffer"

private def drainNatItems (c : SpscConsumer) : IO (String × List Nat) := do
  match (← SpscConsumer.drain (α := Nat) c 22) with
  | .drained items => pure ("drained", items)
  | .wrongOwner => pure ("wrongOwner", [])

def runH8 : IO UInt32 := do
  let offerClasses := seqText [
    offerText (.accepted : SpscOffer), offerText (.full : SpscOffer),
    offerText (.closed : SpscOffer), offerText (.wrongOwner : SpscOffer),
    offerText (.wakeFailed : SpscOffer)]
  let cutClasses := seqText [
    cutText (.cut : SpscCut), cutText (.alreadyCut : SpscCut),
    cutText (.wrongOwner : SpscCut), cutText (.wakeFailed : SpscCut)]
  let armClasses := seqText [
    armText (.armed : SpscArm), armText (.drain : SpscArm),
    armText (.closed : SpscArm), armText (.wrongOwner : SpscArm),
    armText (.wakeFailed : SpscArm)]
  let wakeDrainClasses := seqText [
    wakeDrainText (.noWake : SpscWakeDrain), wakeDrainText (.woke : SpscWakeDrain),
    wakeDrainText (.wrongOwner : SpscWakeDrain), wakeDrainText (.wakeFailed : SpscWakeDrain)]
  let wakeDispatchClasses := seqText [
    wakeDispatchText (.noWake : SpscWakeDispatch), wakeDispatchText (.ownerAccepted : SpscWakeDispatch),
    wakeDispatchText (.ownerRefused : SpscWakeDispatch), wakeDispatchText (.noOwnerRoute : SpscWakeDispatch),
    wakeDispatchText (.wrongOwner : SpscWakeDispatch), wakeDispatchText (.wakeFailed : SpscWakeDispatch)]
  let drainClasses := seqText [
    drainOutcomeText (.drained [7] : SpscDrain Nat), drainOutcomeText (.wrongOwner : SpscDrain Nat)]
  let attachClasses := seqText [
    attachText (.attached (0 : Nat) : SpscAttach Nat), attachText (.alreadyAttached : SpscAttach Nat),
    attachText (.closed : SpscAttach Nat)]
  let takeClasses := seqText [
    takeText (.item (7 : Nat) : SpscTake Nat), takeText (.empty : SpscTake Nat),
    takeText (.closed : SpscTake Nat), takeText (.wrongOwner : SpscTake Nat)]
  let closePhaseClasses := seqText [
    closePhaseText (.open : ClosePhase), closePhaseText (.closing : ClosePhase),
    closePhaseText (.closed : ClosePhase)]

  let ringA ← SpscRing.new 2
  let prodA ← requireProducer ringA 11
  let consA ← requireConsumer ringA 22
  let actualAccepted ← SpscProducer.tryOffer prodA 11 (7 : Nat)
  let _ ← SpscProducer.tryOffer prodA 11 (8 : Nat)
  let actualFull ← SpscProducer.tryOffer prodA 11 (9 : Nat)
  let actualWrong ← SpscProducer.tryOffer prodA 0 (10 : Nat)
  let takeRes ← SpscConsumer.tryTake (α := Nat) consA 22
  let takeItemValue := match takeRes with
    | .item v => v
    | _ => 0
  let offerResultClass :=
    if actualAccepted == SpscOffer.accepted && actualFull == SpscOffer.full &&
       actualWrong == SpscOffer.wrongOwner then
      offerResultClassName actualAccepted
    else "unexpected"

  let ringC ← SpscRing.new 2
  let prodC ← requireProducer ringC 11
  let _ ← requireConsumer ringC 22
  let _ ← SpscProducer.close prodC 11
  let actualClosed ← SpscProducer.tryOffer prodC 11 (11 : Nat)
  let closedOfferOk := actualClosed == SpscOffer.closed

  let ringB ← SpscRing.new 4
  let prodB ← requireProducer ringB 11
  let consB ← requireConsumer ringB 22
  let _ ← SpscProducer.tryOffer prodB 11 (7 : Nat)
  let _ ← SpscProducer.tryOffer prodB 11 (8 : Nat)
  let (drainClass, drainList) ← drainNatItems consB
  let drainValues := if drainClass == "drained" then seqNatText drainList else "wrongOwner"
  let _ := closedOfferOk

  say (s!"spsc|scenario=H8|offerClasses={offerClasses}|cutClasses={cutClasses}" ++
    s!"|armClasses={armClasses}|wakeDrainClasses={wakeDrainClasses}" ++
    s!"|wakeDispatchClasses={wakeDispatchClasses}|drainClasses={drainClasses}" ++
    s!"|attachClasses={attachClasses}|takeClasses={takeClasses}|closePhaseClasses={closePhaseClasses}" ++
    s!"|offerResultClass={offerResultClass}|takeItemValue={takeItemValue}|drainValues={drainValues}" ++
    s!"|done=1")
  return 0

end SpscH8

public def main (_args : List String) : IO UInt32 := SpscH8.runH8
LEAN
}

h8_compose_and_check() {
  local partial="$1"
  require_spsc_fields "$partial" \
    "scenario offerClasses cutClasses armClasses wakeDrainClasses wakeDispatchClasses drainClasses attachClasses takeClasses closePhaseClasses offerResultClass takeItemValue drainValues done"
  local obj=".lake/build/c/lane_handoff_spsc.o"
  [ -f "$obj" ] || setup_error "the built lane_handoff_spsc object is absent"
  local defined_symbols sorted_symbols ticket_symbols
  sorted_symbols="$(nm -g --defined-only "$obj" 2>/dev/null | awk '{print $3}' | grep '^np_spsc_' | sort | paste -sd, -)"
  [ -n "$sorted_symbols" ] || setup_error "the lane_handoff_spsc object defines no np_spsc_ symbol"
  ticket_symbols="$(nm -g --defined-only "$obj" 2>/dev/null | awk '{print $3}' | grep -Eic 'ticket|join|promise|result_cell|resultCell' || true)"
  defined_symbols="$sorted_symbols"

  cat >"$tmp/absentWasFull.lean" <<'LEAN'
module

import LeanIn.Runtime.LaneHandoff.Spsc

#check LeanIn.Runtime.LaneHandoff.SpscRing.wasFull
LEAN
  cat >"$tmp/absentPark.lean" <<'LEAN'
module

import LeanIn.Runtime.LaneHandoff.Spsc

#check LeanIn.Runtime.LaneHandoff.SpscProducer.park
LEAN
  cat >"$tmp/apiControl.lean" <<'LEAN'
module

import LeanIn.Runtime.LaneHandoff.Spsc

#check LeanIn.Runtime.LaneHandoff.SpscRing.closePhase
#check LeanIn.Runtime.LaneHandoff.SpscProducer.close
LEAN
  local was_rc=0 park_rc=0 control_rc=0
  if compile_detector "$tmp/absentWasFull.lean" "$tmp/absentWasFull.c" "$tmp/absentWasFull.log"; then
    was_rc=0
  else
    was_rc=$?
  fi
  [ "$was_rc" -ne 124 ] || setup_error "the absent-wasFull compile detector did not finish before the build watchdog"
  local was_absent="refused"
  [ "$was_rc" -ne 0 ] || was_absent="accepted"

  if compile_detector "$tmp/absentPark.lean" "$tmp/absentPark.c" "$tmp/absentPark.log"; then
    park_rc=0
  else
    park_rc=$?
  fi
  [ "$park_rc" -ne 124 ] || setup_error "the absent-park compile detector did not finish before the build watchdog"
  local park_absent="refused"
  [ "$park_rc" -ne 0 ] || park_absent="accepted"

  if compile_detector "$tmp/apiControl.lean" "$tmp/apiControl.c" "$tmp/apiControl.log"; then
    control_rc=0
  else
    control_rc=$?
  fi
  [ "$control_rc" -ne 124 ] || setup_error "the API-control compile detector did not finish before the build watchdog"
  [ "$control_rc" -eq 0 ] || setup_error "the API-control compile did not accept SpscRing.closePhase and SpscProducer.close" \
    "$(tail -n 30 "$tmp/apiControl.log")"
  [ -s "$tmp/apiControl.c" ] || setup_error "the API-control compile produced no C output"
  local api_control="accepted"

  local base_rec="${partial%|done=1}"
  local rec="${base_rec}|definedSpscSymbols=${defined_symbols}|ticketSymbols=${ticket_symbols}|wasFullAbsent=${was_absent}|parkAbsent=${park_absent}|apiControlPresent=${api_control}|done=1"
  require_spsc_fields "$rec" \
    "scenario offerClasses cutClasses armClasses wakeDrainClasses wakeDispatchClasses drainClasses attachClasses takeClasses closePhaseClasses offerResultClass takeItemValue drainValues definedSpscSymbols ticketSymbols wasFullAbsent parkAbsent apiControlPresent done"
  require_numeric_fields_except "$rec" \
    scenario done offerClasses cutClasses armClasses wakeDrainClasses wakeDispatchClasses \
    drainClasses attachClasses takeClasses closePhaseClasses offerResultClass drainValues \
    definedSpscSymbols wasFullAbsent parkAbsent apiControlPresent
  check_fields "$rec" assert \
    scenario=H8 \
    offerClasses=accepted,full,closed,wrongOwner,wakeFailed \
    cutClasses=cut,alreadyCut,wrongOwner,wakeFailed \
    armClasses=armed,drain,closed,wrongOwner,wakeFailed \
    wakeDrainClasses=noWake,woke,wrongOwner,wakeFailed \
    wakeDispatchClasses=noWake,ownerAccepted,ownerRefused,noOwnerRoute,wrongOwner,wakeFailed \
    drainClasses=drained,wrongOwner \
    attachClasses=attached,alreadyAttached,closed \
    takeClasses=item,empty,closed,wrongOwner \
    closePhaseClasses=open,closing,closed \
    offerResultClass=SpscOffer takeItemValue=7 drainValues=7,8 \
    definedSpscSymbols=np_spsc_arm,np_spsc_attach_consumer,np_spsc_attach_producer,np_spsc_cancel,np_spsc_cancelled,np_spsc_close,np_spsc_new,np_spsc_phase,np_spsc_queued,np_spsc_try_drain_wake,np_spsc_try_offer,np_spsc_try_take,np_spsc_wake_failed \
    ticketSymbols=0 wasFullAbsent=refused parkAbsent=refused apiControlPresent=accepted done=1
  printf '%s\n' "$rec"
}

# =====================================================================================================
# H9 — No-mutex/lock check on the compiled hot-path object with same-run control
# =====================================================================================================

check_h9() {
  build_library
  local spsc_obj=".lake/build/c/lane_handoff_spsc.o"
  local pinned_obj=".lake/build/c/pinned_cell.o"
  [ -f "$spsc_obj" ] || setup_error "the built lane_handoff_spsc object is absent"
  [ -f "$pinned_obj" ] || setup_error "the built pinned_cell object is absent"
  local lock_pattern='pthread_mutex_|pthread_cond_|pthread_rwlock_|pthread_spin_|uv_mutex_|uv_cond_|sem_|futex|__lll_|lean_mutex'

  local spsc_defined_offer=0 spsc_defined_take=0
  nm -g --defined-only "$spsc_obj" 2>/dev/null | grep -qE ' T np_spsc_try_offer$' && spsc_defined_offer=1
  nm -g --defined-only "$spsc_obj" 2>/dev/null | grep -qE ' T np_spsc_try_take$' && spsc_defined_take=1
  [ "$spsc_defined_offer" -eq 1 ] || setup_error "np_spsc_try_offer is not a defined symbol in the lane_handoff_spsc object"
  [ "$spsc_defined_take" -eq 1 ] || setup_error "np_spsc_try_take is not a defined symbol in the lane_handoff_spsc object"

  local spsc_lock_symbols spsc_hot_lock_calls
  spsc_lock_symbols="$(nm -u "$spsc_obj" 2>/dev/null | grep -Ec "$lock_pattern" || true)"

  objdump -dr --no-show-raw-insn "$spsc_obj" >"$tmp/spsc-h9.dis" 2>/dev/null ||
    setup_error "objdump could not disassemble the lane_handoff_spsc object"
  awk '
    /^[0-9a-f]+ <[^>]+>:/ {
      name = $2
      gsub(/[<>:]/, "", name)
      in_hot = (name == "np_spsc_try_offer" || name == "np_spsc_try_take" || name == "spsc_kick" || name == "spsc_fail_wake")
      if (in_hot) print
      next
    }
    in_hot { print }
  ' "$tmp/spsc-h9.dis" >"$tmp/spsc-h9-hot.dis"
  [ -s "$tmp/spsc-h9-hot.dis" ] || setup_error "the hot-function disassembly was not produced"
  grep -q '<np_spsc_try_offer>:' "$tmp/spsc-h9-hot.dis" ||
    setup_error "the disassembly did not include np_spsc_try_offer"
  grep -q '<np_spsc_try_take>:' "$tmp/spsc-h9-hot.dis" ||
    setup_error "the disassembly did not include np_spsc_try_take"
  spsc_hot_lock_calls="$(grep -Ec "$lock_pattern" "$tmp/spsc-h9-hot.dis" || true)"

  local pinned_lock_symbol_count pinned_lock_symbols=0 pinned_lock_call_hit=0
  pinned_lock_symbol_count="$(nm -u "$pinned_obj" 2>/dev/null | grep -Ec "$lock_pattern" || true)"
  [ "$pinned_lock_symbol_count" -gt 0 ] || setup_error "the affirmative control found no lock symbol in the pinned_cell object"
  pinned_lock_symbols=1
  nm -u "$pinned_obj" 2>/dev/null | grep -qE 'uv_mutex_lock$' ||
    setup_error "the affirmative control object does not reference uv_mutex_lock"
  nm -u "$pinned_obj" 2>/dev/null | grep -qE 'uv_mutex_unlock$' ||
    setup_error "the affirmative control object does not reference uv_mutex_unlock"
  objdump -dr --no-show-raw-insn "$pinned_obj" >"$tmp/pinned-h9.dis" 2>/dev/null ||
    setup_error "objdump could not disassemble the pinned_cell object"
  local pinned_lock_call_count
  pinned_lock_call_count="$(grep -Ec "$lock_pattern" "$tmp/pinned-h9.dis" || true)"
  [ "$pinned_lock_call_count" -gt 0 ] || setup_error "the affirmative control found no lock call target in the pinned_cell object"
  grep -q 'uv_mutex_lock' "$tmp/pinned-h9.dis" ||
    setup_error "the affirmative control disassembly does not show uv_mutex_lock"
  grep -q 'uv_mutex_unlock' "$tmp/pinned-h9.dis" ||
    setup_error "the affirmative control disassembly does not show uv_mutex_unlock"
  pinned_lock_call_hit=1

  local rec
  rec="spsc|scenario=H9|spscDefinedOffer=${spsc_defined_offer}|spscDefinedTake=${spsc_defined_take}|spscLockSymbols=${spsc_lock_symbols}|spscHotLockCalls=${spsc_hot_lock_calls}|pinnedLockSymbols=${pinned_lock_symbols}|pinnedLockCallHit=${pinned_lock_call_hit}|detector=nm-objdump-symbol-call-target|limit=static-object-current-build-no-inline-or-linked-liburly|done=1"
  require_spsc_fields "$rec" \
    "scenario spscDefinedOffer spscDefinedTake spscLockSymbols spscHotLockCalls pinnedLockSymbols pinnedLockCallHit detector limit done"
  require_numeric_fields_except "$rec" scenario done detector limit
  check_fields "$rec" assert \
    scenario=H9 spscDefinedOffer=1 spscDefinedTake=1 spscLockSymbols=0 spscHotLockCalls=0 \
    pinnedLockSymbols=1 pinnedLockCallHit=1 detector=nm-objdump-symbol-call-target \
    limit=static-object-current-build-no-inline-or-linked-liburly done=1
  printf '%s\n' "$rec"
}

# =====================================================================================================
# H10 — Owned-path scope, lakefile block, and shared-file preservation check
# =====================================================================================================

check_h10() {
  git cat-file -e "$base_commit^{commit}" 2>/dev/null ||
    setup_error "base commit $base_commit is not available in this checkout"
  local owned_lean_present=0 owned_native_present=0 control_core_present=0 control_common_present=0
  [ -f LeanIn/Runtime/LaneHandoff/Spsc.lean ] && owned_lean_present=1
  [ -f c/lane_handoff_spsc.c ] && owned_native_present=1
  [ -f LeanIn/Runtime/LaneHandoff/Core.lean ] && control_core_present=1
  [ -f c/lane_handoff_common.c ] && control_common_present=1

  local changed_file="$tmp/h10-changed.txt"
  : >"$changed_file"
  git diff --name-only "$base_commit" >>"$changed_file" 2>/dev/null ||
    setup_error "git diff against $base_commit failed"
  git ls-files --others --exclude-standard >>"$changed_file" 2>/dev/null ||
    setup_error "git ls-files for untracked paths failed"
  git status --porcelain=v1 2>/dev/null | sed -e 's/^...//' -e 's/ -> .*//' >>"$changed_file" ||
    setup_error "git status failed"
  sort -u "$changed_file" | sed '/^$/d' >"$tmp/h10-changed-sorted.txt"

  local out_of_scope=()
  local changed_paths=()
  local p
  while IFS= read -r p; do
    [ -n "$p" ] || continue
    changed_paths+=("$p")
    case "$p" in
    LeanIn/Runtime/LaneHandoff/Spsc.lean | c/lane_handoff_spsc.c | lakefile.lean | \
      tests/spsc-handoff-contract.md | tests/spsc-handoff-contract.sh | tests/spsc-handoff/*)
      ;;
    *)
      out_of_scope+=("$p")
      ;;
    esac
  done <"$tmp/h10-changed-sorted.txt"
  local changed_join="none"
  if [ "${#changed_paths[@]}" -gt 0 ]; then
    changed_join="$(printf '%s\n' "${changed_paths[@]}" | paste -sd, -)"
  fi
  local out_of_scope_join="none"
  if [ "${#out_of_scope[@]}" -gt 0 ]; then
    out_of_scope_join="$(printf '%s\n' "${out_of_scope[@]}" | sort -u | paste -sd, -)"
  fi

  git diff "$base_commit" -- lakefile.lean >"$tmp/h10-lakefile.diff" 2>/dev/null ||
    setup_error "git diff on lakefile.lean failed"
  local lakefile_removed
  lakefile_removed="$(grep -v '^---' "$tmp/h10-lakefile.diff" | grep -c '^-' || true)"
  git diff -U0 "$base_commit" -- lakefile.lean >"$tmp/h10-lakefile-u0.diff" 2>/dev/null ||
    setup_error "git diff -U0 on lakefile.lean failed"
  local added_hunks
  added_hunks="$(grep -c '^@@' "$tmp/h10-lakefile-u0.diff" || true)"
  local spsc_block_lines
  spsc_block_lines="$(grep -c '^+[^+]' "$tmp/h10-lakefile-u0.diff" || true)"
  local lakefile_spsc_block=0
  if [ "$lakefile_removed" -eq 0 ] && [ "$added_hunks" -eq 1 ] && [ "$spsc_block_lines" -gt 0 ]; then
    if grep -qxF '+extern_lib lane_handoff_spsc pkg := do' "$tmp/h10-lakefile-u0.diff" &&
      [ "$(grep -c '^+extern_lib ' "$tmp/h10-lakefile-u0.diff" || true)" -eq 1 ]; then
      lakefile_spsc_block=1
    fi
  fi

  local protected=(
    LeanIn/Runtime/LaneHandoff/Core.lean
    c/lane_handoff_common.c
    LeanIn/Runtime/Net.lean
    LeanIn/Runtime/PinnedCell.lean
    LeanIn/Task/Sync.lean
  )
  local protected_diff_empty=1
  if ! git diff --quiet "$base_commit" -- "${protected[@]}" 2>/dev/null; then
    protected_diff_empty=0
  fi

  local rec
  rec="spsc|scenario=H10|ownedLeanPresent=${owned_lean_present}|ownedNativePresent=${owned_native_present}|controlCorePresent=${control_core_present}|controlCommonPresent=${control_common_present}|outOfScopePaths=${out_of_scope_join}|changedPaths=${changed_join}|lakefileRemovedLines=${lakefile_removed}|lakefileSpscBlock=${lakefile_spsc_block}|protectedDiffEmpty=${protected_diff_empty}|done=1"
  require_spsc_fields "$rec" \
    "scenario ownedLeanPresent ownedNativePresent controlCorePresent controlCommonPresent outOfScopePaths changedPaths lakefileRemovedLines lakefileSpscBlock protectedDiffEmpty done"
  require_numeric_fields_except "$rec" scenario done outOfScopePaths changedPaths
  check_fields "$rec" assert \
    scenario=H10 ownedLeanPresent=1 ownedNativePresent=1 controlCorePresent=1 controlCommonPresent=1 \
    outOfScopePaths=none lakefileRemovedLines=0 lakefileSpscBlock=1 protectedDiffEmpty=1 done=1
  [ "$changed_join" != "none" ] || assertion_failed "changedPaths is none" "record: [$rec]"
  local expected_path
  for expected_path in \
    LeanIn/Runtime/LaneHandoff/Spsc.lean \
    c/lane_handoff_spsc.c \
    lakefile.lean \
    tests/spsc-handoff-contract.md \
    tests/spsc-handoff-contract.sh; do
    printf '%s\n' "${changed_paths[@]}" | grep -qxF "$expected_path" ||
      assertion_failed "changedPaths does not name $expected_path" "changedPaths=$changed_join" "record: [$rec]"
  done
  printf '%s\n' "$rec"
}

# =====================================================================================================
# H11 — Paired interleaved Spsc hot/full versus Channel/Home benchmark records
# =====================================================================================================

check_h11() {
  git cat-file -e "$base_commit^{commit}" 2>/dev/null ||
    setup_error "base commit $base_commit is not available in this checkout"
  [ -f tests/spsc-handoff/SpscBench.lean ] ||
    setup_error "tests/spsc-handoff/SpscBench.lean is absent"
  [ -f tests/spsc-handoff/run-bench.sh ] ||
    setup_error "tests/spsc-handoff/run-bench.sh is absent"
  [ -f lakefile.lean ] || setup_error "lakefile.lean is absent"

  local before_snapshot="$tmp/h11-before.txt"
  local after_snapshot="$tmp/h11-after.txt"
  repo_path_snapshot "$before_snapshot" ||
    setup_error "the repository path snapshot before the benchmark invocation could not be taken"

  local bench_workspace bench_tmpdir
  bench_workspace="$(mktemp -d "$tmp/h11-workspace.XXXXXX")" ||
    setup_error "the isolated benchmark workspace could not be created"
  bench_tmpdir="$bench_workspace/tmpdir"
  mkdir -p "$bench_tmpdir" ||
    setup_error "the isolated benchmark TMPDIR could not be created"

  local runner_rc=0
  TMPDIR="$bench_tmpdir" timeout "$build_watchdog" \
    bash tests/spsc-handoff/run-bench.sh --capacities 1,64 --iterations 2 --repeats 2 \
    >"$tmp/h11-runner.out" 2>"$tmp/h11-runner.err"
  runner_rc=$?
  [ "$runner_rc" -ne 124 ] ||
    setup_error "the benchmark runner did not finish before the build watchdog" \
      "$(tail -n 40 "$tmp/h11-runner.err")"
  [ "$runner_rc" -eq 0 ] ||
    setup_error "the benchmark runner exited $runner_rc" \
      "$(tail -n 40 "$tmp/h11-runner.err")"

  repo_path_snapshot "$after_snapshot" ||
    setup_error "the repository path snapshot after the benchmark invocation could not be taken"

  local -a raw_lines=()
  mapfile -t raw_lines <"$tmp/h11-runner.out" || true

  local -a expected_keys=(shape variant path capacity iterations repeats minNsPerOp medianNsPerOp maxNsPerOp commit date command host loadavg limits)
  local -a numeric_keys=(capacity iterations repeats minNsPerOp medianNsPerOp maxNsPerOp)
  : >"$tmp/h11-rows.tsv"
  local line
  for line in "${raw_lines[@]}"; do
    local -a parts=()
    IFS='|' read -r -a parts <<<"$line"
    [ "${#parts[@]}" -eq 16 ] ||
      setup_error "malformed benchmark record: expected 16 pipe-separated fields, found ${#parts[@]}" \
        "record: [$line]"
    [ "${parts[0]}" = "spsc-bench" ] ||
      setup_error "malformed benchmark record: prefix is '${parts[0]}', expected 'spsc-bench'" \
        "record: [$line]"
    local -a vals=()
    local idx key_token key val expected_key numeric nk
    for ((idx = 1; idx < 16; idx++)); do
      key_token="${parts[$idx]}"
      [[ "$key_token" == *=* ]] ||
        setup_error "malformed benchmark record field at position $idx" "record: [$line]"
      key="${key_token%%=*}"
      val="${key_token#*=}"
      expected_key="${expected_keys[$((idx - 1))]}"
      [ "$key" = "$expected_key" ] ||
        setup_error "benchmark record field order has '$key' at position $idx, expected '$expected_key'" \
          "record: [$line]"
      [ -n "$val" ] ||
        setup_error "benchmark record field '$key' is empty" "record: [$line]"
      numeric=0
      for nk in "${numeric_keys[@]}"; do
        if [ "$key" = "$nk" ]; then numeric=1; break; fi
      done
      if [ "$numeric" -eq 1 ]; then
        is_nat "$val" ||
          setup_error "benchmark record field '$key' is not decimal: '$val'" "record: [$line]"
      fi
      vals+=("$val")
    done
    local row_line=""
    local v
    for v in "${vals[@]}"; do
      if [ -z "$row_line" ]; then
        row_line="$v"
      else
        row_line="$row_line"$'\t'"$v"
      fi
    done
    printf '%s\n' "$row_line" >>"$tmp/h11-rows.tsv"
  done

  local -a row_shape=() row_variant=() row_path=() row_capacity=()
  local -a row_iterations=() row_repeats=() row_min=() row_median=() row_max=()
  local -a row_commit=() row_date=() row_command=() row_host=() row_loadavg=() row_limits=()
  local s_shape s_variant s_path s_capacity s_iterations s_repeats s_min s_median s_max
  local s_commit s_date s_command s_host s_loadavg s_limits
  while IFS=$'\t' read -r s_shape s_variant s_path s_capacity s_iterations s_repeats \
    s_min s_median s_max s_commit s_date s_command s_host s_loadavg s_limits; do
    row_shape+=("$s_shape")
    row_variant+=("$s_variant")
    row_path+=("$s_path")
    row_capacity+=("$s_capacity")
    row_iterations+=("$s_iterations")
    row_repeats+=("$s_repeats")
    row_min+=("$s_min")
    row_median+=("$s_median")
    row_max+=("$s_max")
    row_commit+=("$s_commit")
    row_date+=("$s_date")
    row_command+=("$s_command")
    row_host+=("$s_host")
    row_loadavg+=("$s_loadavg")
    row_limits+=("$s_limits")
  done <"$tmp/h11-rows.tsv"
  local row_count="${#row_shape[@]}"

  [ "$row_count" -eq 12 ] ||
    assertion_failed "rowCount=$row_count, expected 12" "stdout benchmark records: $row_count"

  local observed_rows_file="$tmp/h11-observed-rows.txt"
  local expected_rows_file="$tmp/h11-expected-rows.txt"
  : >"$observed_rows_file"
  local i j
  for ((i = 0; i < row_count; i++)); do
    printf '%s|%s|%s|%s\n' "${row_shape[$i]}" "${row_variant[$i]}" "${row_path[$i]}" "${row_capacity[$i]}" >>"$observed_rows_file"
  done
  cat >"$expected_rows_file" <<'EOF'
stream|spsc-hot|hot-path|1
stream|spsc-full|full-handoff|1
stream|channel|baseline|1
mailbox|home|baseline|1
mailbox|spsc-full|full-handoff|1
mailbox|channel|baseline|1
stream|spsc-hot|hot-path|64
stream|spsc-full|full-handoff|64
stream|channel|baseline|64
mailbox|home|baseline|64
mailbox|spsc-full|full-handoff|64
mailbox|channel|baseline|64
EOF
  sort "$observed_rows_file" -o "$tmp/h11-observed-rows-sorted.txt"
  sort "$expected_rows_file" -o "$tmp/h11-expected-rows-sorted.txt"
  cmp -s "$tmp/h11-expected-rows-sorted.txt" "$tmp/h11-observed-rows-sorted.txt" ||
    assertion_failed "parsed benchmark row set does not match the expected 12 (shape, variant, path, capacity) rows" \
      "$(diff -u "$tmp/h11-expected-rows-sorted.txt" "$tmp/h11-observed-rows-sorted.txt" | head -n 60)"

  local rmin rmed rmax
  for ((i = 0; i < row_count; i++)); do
    [ "${row_iterations[$i]}" = "2" ] ||
      assertion_failed "row $i iterations=${row_iterations[$i]}, expected 2" \
        "row: ${row_shape[$i]}/${row_variant[$i]}/${row_path[$i]}/${row_capacity[$i]}"
    [ "${row_repeats[$i]}" = "2" ] ||
      assertion_failed "row $i repeats=${row_repeats[$i]}, expected 2" \
        "row: ${row_shape[$i]}/${row_variant[$i]}/${row_path[$i]}/${row_capacity[$i]}"
    rmin="${row_min[$i]}"
    rmed="${row_median[$i]}"
    rmax="${row_max[$i]}"
    if [ $((10#$rmin)) -gt $((10#$rmed)) ] || [ $((10#$rmed)) -gt $((10#$rmax)) ]; then
      assertion_failed "row $i min/median/max nsPerOp are not monotone: $rmin/$rmed/$rmax" \
        "row: ${row_shape[$i]}/${row_variant[$i]}/${row_path[$i]}/${row_capacity[$i]}"
    fi
  done

  local meta_commit="${row_commit[0]}" meta_date="${row_date[0]}" meta_command="${row_command[0]}"
  local meta_host="${row_host[0]}" meta_loadavg="${row_loadavg[0]}"
  for ((i = 0; i < row_count; i++)); do
    [ "${row_commit[$i]}" = "$meta_commit" ] ||
      assertion_failed "row $i commit=${row_commit[$i]} differs from row 0 commit=$meta_commit"
    [ "${row_date[$i]}" = "$meta_date" ] ||
      assertion_failed "row $i date=${row_date[$i]} differs from row 0 date=$meta_date"
    [ "${row_command[$i]}" = "$meta_command" ] ||
      assertion_failed "row $i command=${row_command[$i]} differs from row 0 command=$meta_command"
    [ "${row_host[$i]}" = "$meta_host" ] ||
      assertion_failed "row $i host=${row_host[$i]} differs from row 0 host=$meta_host"
    [ "${row_loadavg[$i]}" = "$meta_loadavg" ] ||
      assertion_failed "row $i loadavg=${row_loadavg[$i]} differs from row 0 loadavg=$meta_loadavg"
    [ -n "${row_limits[$i]}" ] ||
      assertion_failed "row $i limits is empty"
  done

  local expected_commit="unknown"
  if expected_commit="$(git rev-parse HEAD 2>/dev/null)" && [ -n "$expected_commit" ]; then
    expected_commit="${expected_commit//|//}"
  else
    expected_commit="unknown"
  fi
  [ "$meta_commit" = "$expected_commit" ] ||
    assertion_failed "commit=$meta_commit, expected repository HEAD $expected_commit"

  local expected_command="bash tests/spsc-handoff/run-bench.sh --capacities 1,64 --iterations 2 --repeats 2"
  [ "$meta_command" = "$expected_command" ] ||
    assertion_failed "command=$meta_command, expected $expected_command"

  [[ "$meta_date" =~ ^(unknown|[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z)$ ]] ||
    assertion_failed "date=$meta_date is neither a UTC RFC3339 ...Z timestamp nor unknown"

  local loadavg_re='^(unknown|[0-9]+(\.[0-9]+)?/[0-9]+(\.[0-9]+)?/[0-9]+(\.[0-9]+)?)$'
  [[ "$meta_loadavg" =~ $loadavg_re ]] ||
    assertion_failed "loadavg=$meta_loadavg is neither unknown nor three slash-separated numeric load components"

  local stream_rows=0 mailbox_rows=0 hot_rows=0 full_rows=0 baseline_rows=0
  local hot_path_value="none" full_path_value="none"
  local hot_stream_rows=0 full_spsc_rows=0 home_rows=0
  for ((i = 0; i < row_count; i++)); do
    case "${row_shape[$i]}" in
    stream) stream_rows=$((stream_rows + 1)) ;;
    mailbox) mailbox_rows=$((mailbox_rows + 1)) ;;
    esac
    case "${row_variant[$i]}" in
    spsc-hot) hot_rows=$((hot_rows + 1)) ;;
    spsc-full) full_rows=$((full_rows + 1)) ;;
    esac
    case "${row_path[$i]}" in
    baseline) baseline_rows=$((baseline_rows + 1)) ;;
    esac
    if [ "${row_shape[$i]}" = "stream" ] && [ "${row_variant[$i]}" = "spsc-hot" ]; then
      hot_stream_rows=$((hot_stream_rows + 1))
      [ "${row_path[$i]}" = "hot-path" ] ||
        assertion_failed "stream spsc-hot row at index $i has path=${row_path[$i]}, expected hot-path"
      hot_path_value="${row_path[$i]}"
    fi
    if [ "${row_variant[$i]}" = "spsc-full" ]; then
      full_spsc_rows=$((full_spsc_rows + 1))
      [ "${row_path[$i]}" = "full-handoff" ] ||
        assertion_failed "${row_shape[$i]} spsc-full row at index $i has path=${row_path[$i]}, expected full-handoff"
      full_path_value="${row_path[$i]}"
    fi
    if [ "${row_shape[$i]}" = "mailbox" ] && [ "${row_variant[$i]}" = "home" ]; then
      home_rows=$((home_rows + 1))
      [ "${row_path[$i]}" = "baseline" ] ||
        assertion_failed "mailbox home row at index $i has path=${row_path[$i]}, expected baseline"
      case "${row_limits[$i]}" in
      *"producer-only"*) ;;
      *)
        assertion_failed "mailbox home row at capacity ${row_capacity[$i]} limits do not state the producer-only limit" \
          "limits: [${row_limits[$i]}]"
        ;;
      esac
      case "${row_limits[$i]}" in
      *"not a separate row"*) ;;
      *)
        assertion_failed "mailbox home row at capacity ${row_capacity[$i]} limits do not state that producer-only tryOffer is not a separate row" \
          "limits: [${row_limits[$i]}]"
        ;;
      esac
    fi
  done

  [ "$hot_stream_rows" -gt 0 ] ||
    assertion_failed "no stream spsc-hot row was parsed for the hot-path/full-handoff separation control"
  [ "$full_spsc_rows" -gt 0 ] ||
    assertion_failed "no spsc-full row was parsed for the hot-path/full-handoff separation control"
  [ "$home_rows" -eq 2 ] ||
    assertion_failed "mailbox home row count is $home_rows, expected 2"
  [ "$hot_path_value" != "$full_path_value" ] ||
    assertion_failed "hot-path=$hot_path_value and full-handoff path labels are not distinct"

  local hot_limit_match_found=0
  for ((i = 0; i < row_count; i++)); do
    if [ "${row_shape[$i]}" = "stream" ] && [ "${row_variant[$i]}" = "spsc-hot" ]; then
      hot_limit_match_found=0
      for ((j = 0; j < row_count; j++)); do
        if [ "${row_shape[$j]}" = "stream" ] && [ "${row_variant[$j]}" = "spsc-full" ] &&
          [ "${row_capacity[$j]}" = "${row_capacity[$i]}" ]; then
          hot_limit_match_found=1
          [ "${row_limits[$i]}" != "${row_limits[$j]}" ] ||
            assertion_failed "stream spsc-hot and spsc-full limits are identical at capacity ${row_capacity[$i]}" \
              "limits: [${row_limits[$i]}]"
        fi
      done
      [ "$hot_limit_match_found" -eq 1 ] ||
        assertion_failed "no matching stream spsc-full row at capacity ${row_capacity[$i]}"
    fi
  done

  local capacities_join="none"
  if [ "$row_count" -gt 0 ]; then
    capacities_join="$(printf '%s\n' "${row_capacity[@]}" | sort -n -u | paste -sd, -)"
  fi
  local variants_join="none"
  local v present
  for v in spsc-hot spsc-full channel home; do
    present=0
    for ((i = 0; i < row_count; i++)); do
      if [ "${row_variant[$i]}" = "$v" ]; then present=1; break; fi
    done
    if [ "$present" -eq 1 ]; then
      if [ "$variants_join" = "none" ]; then
        variants_join="$v"
      else
        variants_join="$variants_join,$v"
      fi
    fi
  done

  local repo_paths_unchanged=1
  if ! cmp -s "$before_snapshot" "$after_snapshot"; then
    repo_paths_unchanged=0
    assertion_failed "the repository path set changed during the benchmark invocation" \
      "$(diff -u "$before_snapshot" "$after_snapshot" | head -n 40)"
  fi

  local temp_dir_empty=1
  local residual
  residual="$(find "$bench_tmpdir" -mindepth 1 -print -quit 2>/dev/null || true)"
  if [ -n "$residual" ]; then
    temp_dir_empty=0
    assertion_failed "the isolated benchmark TMPDIR is not empty after the invocation" \
      "$(find "$bench_tmpdir" -mindepth 1 -maxdepth 3 | sort | head -n 20)"
  fi

  local handoff_listing
  handoff_listing="$(find tests/spsc-handoff -mindepth 1 -maxdepth 1 -printf '%y %f\n' 2>/dev/null | sort | paste -sd, -)"
  [ "$handoff_listing" = "f SpscBench.lean,f run-bench.sh" ] ||
    assertion_failed "tests/spsc-handoff contains [$handoff_listing], expected only [f SpscBench.lean,f run-bench.sh]"

  grep -qE 'mktemp[[:space:]]+-d' tests/spsc-handoff/run-bench.sh ||
    assertion_failed "the benchmark runner script has no mktemp -d allocation"
  grep -qE 'trap[[:space:]]+.+rm[[:space:]]+-rf' tests/spsc-handoff/run-bench.sh ||
    assertion_failed "the benchmark runner script has no rm -rf cleanup trap"

  local lake_spsc_bench_matches
  lake_spsc_bench_matches="$(count_in_file 'SpscBench' lakefile.lean)"
  [ "$lake_spsc_bench_matches" -eq 0 ] ||
    assertion_failed "lakefile.lean references SpscBench $lake_spsc_bench_matches time(s), expected 0"

  git diff "$base_commit" -- lakefile.lean >"$tmp/h11-lakefile.diff" 2>/dev/null ||
    setup_error "git diff on lakefile.lean failed"
  local lakefile_bench_targets
  lakefile_bench_targets="$(grep -E '^\+[^+]' "$tmp/h11-lakefile.diff" | grep -Ec 'lean_(exe|lib)' || true)"
  [ "$lakefile_bench_targets" -eq 0 ] ||
    assertion_failed "lakefile.lean diff from base adds $lakefile_bench_targets lean_exe/lean_lib line(s), expected 0" \
      "$(grep -E '^\+[^+]' "$tmp/h11-lakefile.diff" | grep -E 'lean_(exe|lib)' | head -n 10)"

  local home_limit_value="producer-only"
  local rec
  rec="spsc|scenario=H11|runnerExit=${runner_rc}|rowCount=${row_count}|streamRows=${stream_rows}|mailboxRows=${mailbox_rows}|hotRows=${hot_rows}|fullRows=${full_rows}|baselineRows=${baseline_rows}|capacities=${capacities_join}|variants=${variants_join}|iterations=${row_iterations[0]}|repeats=${row_repeats[0]}|hotPath=${hot_path_value}|fullPath=${full_path_value}|homeLimit=${home_limit_value}|repoPathsUnchanged=${repo_paths_unchanged}|tempDirEmpty=${temp_dir_empty}|lakefileBenchTargets=${lakefile_bench_targets}|done=1"
  require_spsc_fields "$rec" \
    "scenario runnerExit rowCount streamRows mailboxRows hotRows fullRows baselineRows capacities variants iterations repeats hotPath fullPath homeLimit repoPathsUnchanged tempDirEmpty lakefileBenchTargets done"
  require_numeric_fields_except "$rec" \
    scenario capacities variants hotPath fullPath homeLimit
  check_fields "$rec" assert \
    scenario=H11 runnerExit=0 rowCount=12 streamRows=6 mailboxRows=6 hotRows=2 fullRows=4 \
    baselineRows=6 capacities=1,64 variants=spsc-hot,spsc-full,channel,home \
    iterations=2 repeats=2 hotPath=hot-path fullPath=full-handoff homeLimit=producer-only \
    repoPathsUnchanged=1 tempDirEmpty=1 lakefileBenchTargets=0 done=1
  printf '%s\n' "$rec"
}

case "$scenario" in
H1)
  h1_source
  build_caller SpscH1 "$tmp/spscH1" yes
  rec="$(run_caller "$tmp/spscH1" H1)"
  check_h1 "$rec"
  ;;
H2)
  h2_source
  build_caller SpscH2 "$tmp/spscH2" yes
  rec="$(run_caller "$tmp/spscH2" H2)"
  check_h2 "$rec"
  ;;
H3)
  h3_source
  build_caller SpscH3 "$tmp/spscH3" yes
  rec="$(run_caller "$tmp/spscH3" H3)"
  check_h3 "$rec"
  ;;
H4)
  h4_source
  build_caller SpscH4 "$tmp/spscH4" no
  rec="$(run_caller "$tmp/spscH4" H4)"
  check_h4 "$rec"
  ;;
H5)
  h5_source
  build_caller SpscH5 "$tmp/spscH5" no
  rec="$(run_caller "$tmp/spscH5" H5)"
  check_h5 "$rec"
  ;;
H6)
  h6_source
  build_caller SpscH6 "$tmp/spscH6" no
  rec="$(run_caller "$tmp/spscH6" H6)"
  check_h6 "$rec"
  ;;
H7)
  h7_source
  build_caller SpscH7 "$tmp/spscH7" no
  rec="$(run_caller "$tmp/spscH7" H7)"
  check_h7 "$rec"
  ;;
H8)
  h8_source
  build_caller SpscH8 "$tmp/spscH8" no
  partial="$(run_caller "$tmp/spscH8" H8)"
  h8_compose_and_check "$partial"
  ;;
H9)
  check_h9
  ;;
H10)
  check_h10
  ;;
H11)
  check_h11
  ;;
esac

exit 0
