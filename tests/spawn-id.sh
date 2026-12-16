#!/usr/bin/env bash
#
# The task/token id allocator: one checked 64-bit atomic increment, refusing at exhaustion.
#
# `LeanIn.Task.Cancel.new` mints a token id from one Lean-owned `Runtime.AtomicUInt64` cell created during module
# initialization. `LeanIn/Task/Basic.lean` binds `np_atomic_u64_increment_checked` privately; the compare-exchange
# loop is C-side. The operation returns the word's prior value, or `UInt64.max` as an exhaustion sentinel when the
# word already holds `UInt64.max`, leaving the word unchanged in that case. The sentinel is never a prior value a
# successful call returns, and `mint` refuses loudly on it instead of wrapping.
#
# Two checks:
#
#   1. The exported checked increment, through a test-only FFI declaration in the compiled caller, on a cell
#      created at `2^64 - 2` (`UInt64.max - 1`): the first call returns that prior value and advances the cell to
#      `2^64 - 1`; every later call returns the sentinel and leaves the cell there. This establishes the
#      prior-value result, the exhaustion refusal and the absence of wrap for the compare-exchange the allocator
#      calls.
#
#   2. Real spawns across three LeanIn carriers: 64 shared-spawned computations each mint a token and hold it,
#      and the ids read from those still-live tokens must be exactly 64 distinct values. The tokens stay alive
#      until the records are printed, so the ids compared are ids of tokens alive at one moment. The sequential
#      control for the same operation is `tests/executor-contract.sh SC17`, whose token-id reading this check
#      does not replace.
#
# Usage, from the repository root:
#
#   nix develop -c bash tests/spawn-id.sh
#
# Exit 2 is a setup failure: the target did not build, the caller did not compile or link, a record is absent,
# repeated or malformed, or a watchdog expired. Exit 1 is one of the checks' assertions not holding. Exit 0 is
# every assertion holding.

set -uo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)" || {
  printf 'spawn-id: SETUP ERROR: cannot locate the repository root\n' >&2
  exit 2
}
cd "$repo_root" || {
  printf 'spawn-id: SETUP ERROR: cannot enter %s\n' "$repo_root" >&2
  exit 2
}

readonly watchdog="${LEANIN_SPAWN_ID_WATCHDOG:-300}"
readonly build_watchdog="${LEANIN_SPAWN_ID_BUILD_WATCHDOG:-1800}"
readonly spawn_count=64
readonly u64_max=18446744073709551615
readonly u64_max_minus_one=18446744073709551614

setup_error() {
  printf 'spawn-id: SETUP ERROR: %s\n' "$1" >&2
  shift
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 2
}

assertion_failed() {
  printf 'spawn-id: assertion failed: %s\n' "$1" >&2
  shift
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 1
}

bounded_build() {
  timeout "$build_watchdog" "$@"
}

mkdir -p "$repo_root/.lake" || setup_error "cannot create the package build directory"
tmp="$(mktemp -d "$repo_root/.lake/spawn-id.XXXXXX")" ||
  setup_error "cannot create a scratch directory under the package root"
cleanup() { rm -rf "$tmp"; }
trap cleanup EXIT

# field <key> <record>: the record's `key=` value, without asserting how many times the key occurs. Callers
# that need a single occurrence check the count separately, so a value is never bound from a repeated key.
field() {
  printf '%s\n' "$2" | tr '|' '\n' | sed -n "s/^$1=//p" | head -1
}

count_field() {
  printf '%s\n' "$2" | tr '|' '\n' | grep -c "^$1=" || true
}

is_nat() {
  case "$1" in
    '' | *[!0-9]*) return 1 ;;
    *) return 0 ;;
  esac
}

# --- the caller -------------------------------------------------------------------------------------
caller_source() {
  cat >"$tmp/SpawnId.lean" <<'LEAN'
import LeanIn.Task.Basic
import LeanIn.Runtime.Net

open LeanIn

namespace SpawnIdTest

/-- The checked increment on a caller-owned cell. `LeanIn/Task/Basic.lean` binds the same C symbol privately; this
declaration exists only in the fixture so the operation can be driven on a seeded word. -/
@[extern "np_atomic_u64_increment_checked"]
private opaque incrementChecked (cell : @& LeanIn.Runtime.AtomicUInt64) : BaseIO UInt64

/-- `2^64 - 1` (`UINT64_MAX`): the C operation's exhaustion sentinel, the same value production compares to. -/
private def u64Max : UInt64 := (2^64 - 1 : UInt64)

def checked : IO UInt32 := do
  let cell ← LeanIn.Runtime.AtomicUInt64.new (u64Max - 1)
  let first ← incrementChecked cell
  let second ← incrementChecked cell
  let third ← incrementChecked cell
  let final ← LeanIn.Runtime.AtomicUInt64.loadAcquire cell
  IO.println s!"spawnid|phase=checked|initial={u64Max - 1}|first={first}|second={second}|third={third}|final={final}|sentinel={u64Max}"
  return 0

/-- An `IO` action as an `EAsync` step: the fixture's children mint and record through plain `IO`. -/
private def liftIO {α : Type} (act : IO α) : LeanIn.Task.EAsync IO.Error α := monadLift act

/-- A `BaseIO` action as an `EAsync` step; the runtime's primitives are `BaseIO`. -/
private def liftBase {α : Type} (act : BaseIO α) : LeanIn.Task.EAsync IO.Error α := monadLift act

/-- A one-shot readiness signal and a root-held release for the spawn check. Each child records the carrier
thread id it minted on; the arrival that first observes two distinct carrier thread ids resolves `ready`.
The root awaits `ready` and then resolves `release`, which every child awaits. Both waits are cooperative
`EAsync` awaits (`Runtime.Leaf.awaitPromiseE`), so a waiting computation leaves its carrier free for the rest of
the cohort instead of blocking the carrier's OS thread. -/
private structure Barrier where
  readyTids : Std.Mutex (List UInt64)
  ready     : IO.Promise (Except IO.Error Unit)
  release   : IO.Promise (Except IO.Error Unit)

private def Barrier.new : IO Barrier := do
  return { readyTids := ← Std.Mutex.new [],
           ready := ← (IO.Promise.new : IO (IO.Promise (Except IO.Error Unit))),
           release := ← (IO.Promise.new : IO (IO.Promise (Except IO.Error Unit))) }

/-- Record `tid` as a ready carrier; the arrival that first observes two distinct carrier thread ids resolves
the readiness signal, and a repeated id does not. -/
private def Barrier.arrive (b : Barrier) (tid : UInt64) : IO Unit := do
  let reached : Bool ← b.readyTids.atomically do
    let tids ← get
    if tids.contains tid then
      return false
    let tids := tid :: tids
    set tids
    return decide (tids.length >= 2)
  if reached then
    b.ready.resolve (Except.ok ())

/-- One spawned computation: mint a token, record the carrier that ran it, then await the root's release, so
tokens minted on at least two carriers are held together. The token is the result, so the awaiting root keeps
the handle alive. -/
private def child (hooks : LeanIn.Runtime.Hooks) (barrier : Barrier) :
    LeanIn.Task.EAsync IO.Error (LeanIn.Task.Cancel × UInt64) := do
  let token ← liftIO (LeanIn.Task.Cancel.new : IO LeanIn.Task.Cancel)
  let tid ← liftBase (IO.getTID : BaseIO UInt64)
  liftIO (barrier.arrive tid)
  let _ ← LeanIn.Runtime.Leaf.awaitPromiseE hooks barrier.release
  return (token, tid)

def spawns (n : Nat) : IO UInt32 := do
  let e ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 3
  let hooks ← LeanIn.Runtime.Hooks.new
  let barrier ← Barrier.new
  let root : LeanIn.Task.EAsync IO.Error (List (LeanIn.Task.Cancel × UInt64)) := do
    let mut handles := []
    for _ in [0:n] do
      handles := (← monadLift (LeanIn.Runtime.spawnShared e (child hooks barrier))) :: handles
    -- At least two distinct carrier threads have minted and recorded before the cohort is released. The
    -- threshold is readiness, not completion: no child waits for all 64 arrivals.
    let _ ← LeanIn.Runtime.Leaf.awaitPromiseE hooks barrier.ready
    liftBase (barrier.release.resolve (Except.ok ()))
    let mut out := []
    for h in handles do
      -- `EAsync`'s `await` propagates the handle's `Except` and yields the value.
      out := (← LeanIn.Task.Async.await h) :: out
    return out
  let (_, result) ← LeanIn.Runtime.runCarriersWait e 3 root
  let tokens ← match result with
    | .ok tokens => pure tokens
    | .error err => throw err
  let ids := tokens.map (fun p => LeanIn.Task.Cancel.id p.1)
  let tids := tokens.map (fun p => p.2)
  -- Every token in `tokens` is still alive here: the ids printed are ids of simultaneously live tokens.
  for id in ids do
    IO.println s!"spawnid|phase=token|id={id}"
  IO.println s!"spawnid|phase=spawns|count={ids.length}|distinct={ids.eraseDups.length}|carriers={tids.eraseDups.length}"
  return 0

end SpawnIdTest

public def main (args : List String) : IO UInt32 :=
  try
    match args with
    | ["checked"] => SpawnIdTest.checked
    | ["spawns"] => SpawnIdTest.spawns 64
    | _ =>
        IO.eprintln "spawnid|usage=checked|spawns"
        return 2
  catch err => do
    IO.eprintln s!"spawnid|error={err}"
    return 2
LEAN
}

build_caller() {
  caller_source
  bounded_build lake build tcpClient >"$tmp/build.log" 2>&1 ||
    setup_error "the tcpClient target did not build" "$(tail -n 40 "$tmp/build.log")"
  local rsp="$repo_root/.lake/build/bin/tcpClient.rsp"
  [ -f "$rsp" ] ||
    setup_error "missing link response: $rsp" "run: nix develop -c lake build tcpClient"
  grep -v 'LeanIn/Exe/TcpClient\.c\.o\.export' "$rsp" >"$tmp/link.rsp" ||
    setup_error "could not read the link response: $rsp"
  [ -s "$tmp/link.rsp" ] ||
    setup_error "the link response is empty after removing the executable root"
  # The interpreter that elaborates the caller runs the imported module initializers. `Task.Basic`'s initializer
  # creates the atomic cell through a native extern, so the fixture loads the built interpreter implementations
  # of `AtomicUInt64` (plus the shim that provides their C symbols) for the compile step only. The linked caller
  # uses the ordinary target response, not this library.
  local atomic_obj="$repo_root/.lake/build/ir/LeanIn/Runtime/AtomicUInt64.c.o.export"
  local netuv_lib="$repo_root/.lake/build/lib/libnetuv.a"
  [ -f "$atomic_obj" ] ||
    setup_error "missing interpreter object: $atomic_obj" "run: nix develop -c lake build tcpClient"
  [ -f "$netuv_lib" ] ||
    setup_error "missing socket shim archive: $netuv_lib" "run: nix develop -c lake build tcpClient"
  bounded_build "${CC:-cc}" -shared -fPIC -o "$tmp/lp-atomic.so" "$atomic_obj" "$netuv_lib" -luv \
    >"$tmp/dynlib.log" 2>&1 ||
    setup_error "the fixture's interpreter library did not build" "$(tail -n 20 "$tmp/dynlib.log")"
  bounded_build lake env lean --load-dynlib="$tmp/lp-atomic.so" --stdin -c "$tmp/SpawnId.c" \
    <"$tmp/SpawnId.lean" >"$tmp/caller.log" 2>&1 ||
    setup_error "the caller did not compile" "$(tail -n 40 "$tmp/caller.log")"
  [ -s "$tmp/SpawnId.c" ] ||
    setup_error "the caller produced no C output" "expected a nonempty $tmp/SpawnId.c"
  bounded_build lake env leanc -o "$tmp/spawn-id" "$tmp/SpawnId.c" "@$tmp/link.rsp" \
    >"$tmp/link.log" 2>&1 ||
    setup_error "the caller did not link" "$(tail -n 40 "$tmp/link.log")"
  [ -x "$tmp/spawn-id" ] ||
    setup_error "the caller was not produced" "expected $tmp/spawn-id to be executable"
}

run_mode() {
  local mode="$1"
  timeout "$watchdog" "$tmp/spawn-id" "$mode" >"$tmp/$mode.out" 2>"$tmp/$mode.err"
  local status=$?
  if [ "$status" -eq 124 ]; then
    setup_error "the $mode invocation did not finish within ${watchdog}s" \
      "a bounded wait produced no record, so nothing was asserted"
  fi
  [ "$status" -eq 0 ] ||
    setup_error "the $mode invocation exited $status" "$(tail -n 20 "$tmp/$mode.err")"
}

# --- check 1: the native checked increment at the top of the word -----------------------------------
# The same cell is read before and after, so a call that returned a prior value without advancing the word,
# and a call that advanced the word past the sentinel, fail different readings.

check_checked() {
  local rec key value occurrences
  local -a rows
  run_mode checked
  mapfile -t rows < <(grep '^spawnid|phase=checked|' "$tmp/checked.out" || true)
  [ "${#rows[@]}" -eq 1 ] ||
    setup_error "the checked mode did not print exactly one record" "rows: ${#rows[@]}"
  rec="${rows[0]#spawnid|}"
  for key in initial first second third final sentinel; do
    occurrences="$(count_field "$key" "$rec")"
    [ "$occurrences" -eq 1 ] ||
      setup_error "the checked record does not carry exactly one $key field" "record: [$rec]"
  done
  for key in initial first second third final sentinel; do
    value="$(field "$key" "$rec")"
    is_nat "$value" ||
      setup_error "the checked record's $key is not a canonical natural" "value: [$value]"
  done

  [ "$(field initial "$rec")" = "$u64_max_minus_one" ] ||
    assertion_failed "the cell did not start at UInt64.max - 1" \
      "initial=$(field initial "$rec")"
  [ "$(field sentinel "$rec")" = "$u64_max" ] ||
    assertion_failed "the sentinel is not UInt64.max" "sentinel=$(field sentinel "$rec")"
  [ "$(field first "$rec")" = "$u64_max_minus_one" ] ||
    assertion_failed "the first call did not return the cell's prior value UInt64.max - 1" \
      "first=$(field first "$rec")"
  [ "$(field second "$rec")" = "$u64_max" ] ||
    assertion_failed "the second call on an exhausted cell did not report the sentinel" \
      "second=$(field second "$rec") sentinel=$(field sentinel "$rec")"
  [ "$(field third "$rec")" = "$u64_max" ] ||
    assertion_failed "the third call on an exhausted cell did not report the sentinel" \
      "third=$(field third "$rec") sentinel=$(field sentinel "$rec")"
  [ "$(field final "$rec")" = "$u64_max" ] ||
    assertion_failed "the exhausted cell did not remain at UInt64.max" \
      "final=$(field final "$rec")"

  printf 'spawn-id checked ok: initial=%s, first return=%s, then sentinel=%s twice, final cell=%s\n' \
    "$(field initial "$rec")" "$(field first "$rec")" "$(field second "$rec")" "$(field final "$rec")"
}

# --- check 2: real spawns across carriers, ids distinct while the tokens are alive -------------------
# The count is exact in both directions: one token record per spawned computation, and the summary's count is
# the same number. Uniqueness is over the ids of the retained handles, so a repeated id is a repeated identity
# among tokens alive together.

check_spawns() {
  local rec key value occurrences token_rows distinct carriers
  local -a rows ids
  run_mode spawns

  mapfile -t ids < <(sed -n 's/^spawnid|phase=token|id=//p' "$tmp/spawns.out")
  token_rows="$(grep -c '^spawnid|phase=token|id=' "$tmp/spawns.out" || true)"
  [ "$token_rows" -eq "$spawn_count" ] ||
    assertion_failed "the number of minted tokens does not match the spawn count" \
      "spawned=$spawn_count tokens=$token_rows"
  [ "${#ids[@]}" -eq "$token_rows" ] ||
    setup_error "a token record is not exactly the id field" \
      "token rows: $token_rows, id fields: ${#ids[@]}"
  for value in "${ids[@]}"; do
    is_nat "$value" ||
      setup_error "a token id is not a canonical natural" "id: [$value]"
  done
  distinct="$(printf '%s\n' "${ids[@]}" | sort -u | wc -l | tr -d ' ')"
  [ "$distinct" -eq "$token_rows" ] ||
    assertion_failed "two tokens alive at the same moment share an id" \
      "tokens=$token_rows distinct=$distinct"

  mapfile -t rows < <(grep '^spawnid|phase=spawns|' "$tmp/spawns.out" || true)
  [ "${#rows[@]}" -eq 1 ] ||
    setup_error "the spawns mode did not print exactly one summary record" "rows: ${#rows[@]}"
  rec="${rows[0]#spawnid|}"
  for key in count distinct carriers; do
    occurrences="$(count_field "$key" "$rec")"
    [ "$occurrences" -eq 1 ] ||
      setup_error "the spawns summary does not carry exactly one $key field" "record: [$rec]"
    value="$(field "$key" "$rec")"
    is_nat "$value" ||
      setup_error "the spawns summary's $key is not a canonical natural" "value: [$value]"
  done
  [ "$(field count "$rec")" -eq "$spawn_count" ] ||
    assertion_failed "the summary count does not match the spawn count" \
      "spawned=$spawn_count count=$(field count "$rec")"
  [ "$(field count "$rec")" -eq "$token_rows" ] ||
    assertion_failed "the summary count does not match the number of token records" \
      "count=$(field count "$rec") tokens=$token_rows"
  [ "$(field distinct "$rec")" -eq "$token_rows" ] ||
    assertion_failed "the summary's distinct count does not match the retained tokens" \
      "distinct=$(field distinct "$rec") tokens=$token_rows"
  carriers="$(field carriers "$rec")"
  [ "$carriers" -ge 2 ] ||
    assertion_failed "the spawns did not run on more than one carrier" "carriers=$carriers"

  printf 'spawn-id spawns ok: %s spawned, %s token records, %s distinct ids, %s carrier threads\n' \
    "$spawn_count" "$token_rows" "$distinct" "$carriers"
}

build_caller
check_checked
check_spawns

printf 'spawn-id ok: the checked increment refuses at UInt64.max without wrapping, and %s live spawns hold %s distinct ids\n' \
  "$spawn_count" "$spawn_count"
