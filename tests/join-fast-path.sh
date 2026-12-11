#!/usr/bin/env bash
#
# A3: a resolved join value is published atomically and read without the waiter mutex.
#
# The subject is the public `LeanIn.Task.Join` surface and `LeanIn.Task.Async.await`. A temporary Lean caller is
# compiled against this checkout's own build output and linked with the `tcpClient` response file after its root
# object is removed, the route `tests/channel-mailbox-contract.sh` and
# `tests/group-listener-lifetime-contract.sh` already use; nothing here reads a join cell's waiter mutex, its
# value cell, or any other representation it owns.
#
#   JP1  publication and the writer laws, with no concurrency. An empty cell reports `none`. The waiter's context
#        names its own route, distinct from the resolver's `push`: registering a waiter enqueues nothing on
#        either route; the resolution's delivery is exactly one item on the resolver's route and none on the
#        waiter's; firing the resolver's route invokes the continuation exactly once with the expected value,
#        and firing the waiter's route changes nothing. A resolved cell reports `some` and runs a late
#        registration in-step without enqueuing; a second `resolve` is refused loudly, pushes nothing and
#        leaves the first value; `resolveFirst?` is first-wins on a fresh cell and its loser leaves the winner
#        intact; `Join.resolved` starts resolved; `Async.await` on a pending cell repeats the waiter/resolver
#        distinction (nothing on the waiter's route, one item on the resolver's, one callback when that item is
#        fired), and it finishes in-step on a resolved one.
#   JP2  publication across a thread boundary, on a deterministic handshake. Per round the reader stock task
#        records the cell's initial `none`, signals readiness and waits on a release gate; the resolving thread
#        waits for that readiness, publishes, then opens the gate; only then does the reader read the cell. The
#        initial `none` is the absence control for the same public operation that then reports `some`: the
#        recorded value must be the one its publisher built, and the reader must observe it on that read. The
#        finite retry budget after the gate is a loud defect watchdog, not the synchronization, and no actor's
#        scheduling decides the outcome.
#   JP3  the paired measurement. The same already-resolved cell, the same context and the same continuation are
#        driven through `(Async.await task).step k ctx` and through `Join.onReady cell ctx k`, in alternating
#        order over three rounds of 200000 calls, after a discarded warm-up. The recorded result is an
#        end-to-end read-route comparison, not the old `Async.await` implementation and not an isolated mutex
#        cost, and it cannot establish a guaranteed speedup. The arm checks confirm each batch advanced the
#        shared continuation by exactly the expected sum, so a batch that skipped the continuation is reported
#        rather than timed.
#
# Two static controls stand beside the runtime ones, and their limit is stated rather than hidden: they read
# the written source, not the compiled object, and match literal text rather than paraphrases. They assert that
# `Join.value?` calls the acquire extern and names no waiter-mutex path (with the registration path's own
# `waiters.atomically` as the affirmative control for that detector in the same run), that `Join.onReady` both
# acquire-loads and registers in its one critical section, that `Join.resolve` publishes before it takes the
# waiter list, and that the C cell marks the cell and the payload multi-threaded, publishes with a release
# compare-exchange, acquire-loads with a caller-owned reference, and drops both references exactly once.
#
# The opacity control compiles two generated clients with the same skeleton: a supported one whose closure-name
# read is a public operation, and one that reads `j.lock`. The supported client compiling establishes the
# scaffolding; the closed one must then fail with Lean's field-projection error (`invalidField`), which a typo,
# a missing import or another error class does not produce. A closed-client failure outside that class, or a
# closed client that typechecks, is not a pass: a closed client that typechecks is this control's assertion
# failing, and any other failure is a setup error.
#
# Usage, from the repository root:
#
#   nix develop -c bash tests/join-fast-path.sh
#
# Exit 2 is a setup failure: the target did not build, the caller did not compile or link, a record is missing,
# repeated or malformed, a static control's own scaffolding is absent (the acquire extern, the registration
# lock, a C function body), the commit or host load is unreadable, the supported-access control did not
# typecheck, or a watchdog expired. Exit 1 is one of this check's own assertions not holding. Exit 0 is every
# assertion holding with the measurement recorded. No socket, model or live clock participates; the only clock
# read is the monotonic span around each measured batch.

set -uo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)" || {
  printf 'join-fast-path: SETUP ERROR: cannot locate the repository root\n' >&2
  exit 2
}
cd "$repo_root" || {
  printf 'join-fast-path: SETUP ERROR: cannot enter %s\n' "$repo_root" >&2
  exit 2
}

readonly watchdog="${LEANIN_JOIN_FAST_PATH_WATCHDOG:-600}"
readonly build_watchdog="${LEANIN_JOIN_FAST_PATH_BUILD_WATCHDOG:-1800}"

setup_error() {
  printf 'join-fast-path: SETUP ERROR: %s\n' "$1" >&2
  shift
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 2
}

assertion_failed() {
  printf 'join-fast-path: assertion failed: %s\n' "$1" >&2
  shift
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 1
}

bounded_build() {
  timeout "$build_watchdog" "$@"
}

# field <record> <key> - the `key=value` member of a `|`-separated record, or empty.
field() {
  printf '%s\n' "$1" | tr '|' '\n' | sed -n "s/^$2=//p" | head -1
}

is_nat() {
  case "$1" in
    '' | *[!0-9]*) return 1 ;;
    *) return 0 ;;
  esac
}

is_commit() {
  printf '%s' "$1" | grep -Eq '^[0-9a-f]{40}([0-9a-f]{24})?$'
}

count_rows() {
  if [ -z "$1" ]; then printf '0'; else printf '%s\n' "$1" | grep -c '^'; fi
}

# The caller's pipe-delimited records, whatever their fields.
records() {
  grep '^jfp|' "$1" || true
}

# The records whose field <key> equals <value>.
rows_field() {
  local file="$1" key="$2" value="$3" row
  while IFS= read -r row; do
    [ -n "$row" ] || continue
    [ "$(field "$row" "$key")" = "$value" ] && printf '%s\n' "$row"
  done < <(records "$file")
}

# Exactly one record with this field, or a setup error: an absent or duplicated record is not an observation.
one_row() {
  local file="$1" key="$2" value="$3" found n
  found="$(rows_field "$file" "$key" "$value")"
  n="$(count_rows "$found")"
  [ "$n" -eq 1 ] ||
    setup_error "expected exactly one record with $key=$value (found $n)" "file: $file"
  printf '%s' "$found"
}

# expect_field <label> <record> <key> <expected> - bind the named field, not token presence.
expect_field() {
  local label="$1" line="$2" key="$3" want="$4" got
  got="$(field "$line" "$key")"
  [ "$got" = "$want" ] ||
    assertion_failed "$label: $key=$got, expected $want" "record: $line"
}

# expect_nat_field <label> <record> <key> - a decimal observation, or a malformed record (setup, not a result).
expect_nat_field() {
  local label="$1" line="$2" key="$3" got
  got="$(field "$line" "$key")"
  is_nat "$got" ||
    setup_error "$label: field '$key' is not a decimal observation" "record: $line"
}

# expect_positive_nat_field <label> <record> <key> - a decimal observation that a timed batch actually spanned
# a nonzero monotonic interval.
expect_positive_nat_field() {
  local label="$1" line="$2" key="$3" got
  got="$(field "$line" "$key")"
  is_nat "$got" ||
    setup_error "$label: field '$key' is not a decimal observation" "record: $line"
  [ "$got" -ne 0 ] ||
    assertion_failed "$label: $key=0, so the timed batch was not observed" "record: $line"
}

# loadavg_read - the first line of /proc/loadavg, required around the measurement.
loadavg_read() {
  local raw
  raw="$(cat /proc/loadavg 2>/dev/null)" ||
    setup_error "host load is unavailable: /proc/loadavg is missing or unreadable"
  printf '%s' "$raw" | grep -Eq '^[0-9]+\.[0-9]+ [0-9]+\.[0-9]+ [0-9]+\.[0-9]+' ||
    setup_error "host load is malformed: expected three numeric fields at the start of '${raw}'"
  printf '%s' "$raw"
}

# def_block <prefix> - the Lean definition starting at that exact prefix, through the blank line that ends it.
def_block() {
  awk -v start="$1" 'index($0, start) == 1 {f=1} f {print} f && /^$/ {exit}' LeanIn/Task/Basic.lean
}

# c_fn_block <symbol> - the C function definition for that symbol, through its closing brace. Lines naming the
# symbol in a comment or a forward declaration are excluded: a match needs the call/definition form `symbol(`
# and must not be a declaration ending in `;`.
c_fn_block() {
  awk -v sym="$1" 'index($0, sym "(") > 0 && $0 !~ /;[[:space:]]*$/ {f=1} f {print} f && /^}/ {exit}' c/netuv.c
}

caller_source() {
  cat >"$tmp/JoinFastPath.lean" <<'LEAN'
import LeanIn.Task.Basic

/-!
# A3 focused check: a resolved join value is published and read without the waiter mutex

See the shell fixture's header for the scenarios and their limits. This caller prints pipe-delimited
`jfp|` records and exits 0 whenever it produced them; the shell binds the fields and decides.
-/

namespace JoinFastPath

private abbrev Join (α : Type) := LeanIn.Task.Join α
private abbrev Item := LeanIn.Task.Item
private abbrev Task (α : Type) := LeanIn.Task.Task α

private def say (line : String) : IO Unit := do
  IO.println line
  (← IO.getStdout).flush

private def boolText (b : Bool) : String := if b then "true" else "false"

private def optText : Option Nat → String
  | none => "none"
  | some v => s!"some:{v}"

private def oneNatText (xs : List Nat) : String :=
  match xs with
  | v :: [] => toString v
  | _ => s!"count:{xs.length}"

/-- Items a delivery route is handed, recorded rather than run: a push is `BaseIO`, so it cannot fire an item
itself, and the caller fires what it collected outside the cell. -/
private structure Sink where
  items : Std.Mutex (List Item)

private def Sink.new : IO Sink := do
  return { items := ← Std.Mutex.new ([] : List Item) }

private def Sink.push (s : Sink) (it : Item) : BaseIO Unit :=
  s.items.atomically do set (it :: (← get))

private def Sink.length (s : Sink) : IO Nat :=
  s.items.atomically do return (← get).length

private def Sink.take (s : Sink) : IO (List Item) :=
  s.items.atomically do
    let xs ← get
    set ([] : List Item)
    return xs

private def Sink.fireAll (s : Sink) : IO Unit := do
  let its ← s.take
  for it in its do
    LeanIn.Task.Item.fireWith it 0

/-- `JP1`: publication, delivery and the writer laws, with no concurrency. A waiter's context names its own
route, distinct from the resolver's `push`, so each delivery observation says which route the item reached. -/
private def runPublication : IO UInt32 := do
  let resolverSink ← Sink.new
  let waiterSink ← Sink.new
  let ctx := LeanIn.Task.Ctx.unbound (← LeanIn.Task.Cancel.new) (Sink.push waiterSink)
  let seen ← IO.mkRef ([] : List Nat)
  let j ← (LeanIn.Task.Join.new : IO (Join Nat))
  let before ← LeanIn.Task.Join.value? j
  LeanIn.Task.Join.onReady j ctx (fun v _ => do seen.set (v :: (← seen.get)))
  let waiterBeforeResolve ← Sink.length waiterSink
  let resolverBeforeResolve ← Sink.length resolverSink
  LeanIn.Task.Join.resolve j (Sink.push resolverSink) 41
  let waiterAfterResolve ← Sink.length waiterSink
  let resolverAfterResolve ← Sink.length resolverSink
  Sink.fireAll resolverSink
  let delivered ← seen.get
  Sink.fireAll waiterSink
  let deliveredAfterWaiter ← seen.get
  let after ← LeanIn.Task.Join.value? j
  let lateSeen ← IO.mkRef ([] : List Nat)
  LeanIn.Task.Join.onReady j ctx (fun v _ => do lateSeen.set (v :: (← lateSeen.get)))
  let waiterAfterLate ← Sink.length waiterSink
  let resolverAfterLate ← Sink.length resolverSink
  let late ← lateSeen.get
  let second ←
    try
      LeanIn.Task.Join.resolve j (Sink.push resolverSink) 99
      pure "no-error"
    catch _ => pure "error"
  let afterSecond ← LeanIn.Task.Join.value? j
  let waiterAfterSecond ← Sink.length waiterSink
  let resolverAfterSecond ← Sink.length resolverSink
  let k ← (LeanIn.Task.Join.new : IO (Join Nat))
  let winner ← LeanIn.Task.Join.resolveFirst? k (Sink.push resolverSink) 7
  let loser ← LeanIn.Task.Join.resolveFirst? k (Sink.push resolverSink) 8
  let firstWins ← LeanIn.Task.Join.value? k
  let preset ← (LeanIn.Task.Join.resolved 5 : IO (Join Nat))
  let presetValue ← LeanIn.Task.Join.value? preset
  let pending ← (LeanIn.Task.Join.new : IO (Join Nat))
  let awaitedSeen ← IO.mkRef ([] : List Nat)
  let token ← LeanIn.Task.Cancel.new
  let handle : Task Nat := ⟨pending, token⟩
  let awaitResolverSink ← Sink.new
  let awaitWaiterSink ← Sink.new
  let awaitCtx := LeanIn.Task.Ctx.unbound token (Sink.push awaitWaiterSink)
  (LeanIn.Task.Async.await handle).step
    (fun v _ => do awaitedSeen.set (v :: (← awaitedSeen.get))) awaitCtx
  let awaitWaiterBeforeResolve ← Sink.length awaitWaiterSink
  let awaitResolverBeforeResolve ← Sink.length awaitResolverSink
  LeanIn.Task.Join.resolve pending (Sink.push awaitResolverSink) 11
  let awaitWaiterAfterResolve ← Sink.length awaitWaiterSink
  let awaitResolverAfterResolve ← Sink.length awaitResolverSink
  Sink.fireAll awaitResolverSink
  let awaitedValue ← awaitedSeen.get
  Sink.fireAll awaitWaiterSink
  let awaitedAfterWaiter ← awaitedSeen.get
  let pendingAfter ← LeanIn.Task.Join.value? pending
  say (s!"jfp|case=publication|before={optText before}"
    ++ s!"|waiterBeforeResolve={waiterBeforeResolve}|resolverBeforeResolve={resolverBeforeResolve}"
    ++ s!"|waiterAfterResolve={waiterAfterResolve}|resolverAfterResolve={resolverAfterResolve}"
    ++ s!"|after={optText after}|delivered={oneNatText delivered}"
    ++ s!"|deliveredAfterWaiter={oneNatText deliveredAfterWaiter}"
    ++ s!"|late={oneNatText late}|waiterAfterLate={waiterAfterLate}"
    ++ s!"|resolverAfterLate={resolverAfterLate}|second={second}"
    ++ s!"|afterSecond={optText afterSecond}|waiterAfterSecond={waiterAfterSecond}"
    ++ s!"|resolverAfterSecond={resolverAfterSecond}"
    ++ s!"|winner={boolText winner}|loser={boolText loser}|firstWins={optText firstWins}"
    ++ s!"|preset={optText presetValue}"
    ++ s!"|awaitWaiterBeforeResolve={awaitWaiterBeforeResolve}"
    ++ s!"|awaitResolverBeforeResolve={awaitResolverBeforeResolve}"
    ++ s!"|awaitWaiterAfterResolve={awaitWaiterAfterResolve}"
    ++ s!"|awaitResolverAfterResolve={awaitResolverAfterResolve}"
    ++ s!"|awaited={oneNatText awaitedValue}|awaitedAfterWaiter={oneNatText awaitedAfterWaiter}"
    ++ s!"|pendingAfter={optText pendingAfter}")
  return 0

/-- A one-shot gate: resolved once, waited on by the other actor. The handshake carries no payload. -/
private abbrev Gate := IO.Promise Unit

private def Gate.new : IO Gate := (IO.Promise.new : IO (IO.Promise Unit))

private def Gate.signal (g : Gate) : IO Unit := do
  g.resolve ()

private def Gate.wait (g : Gate) : IO Unit := do
  let _ ← IO.wait (IO.Promise.result? g)
  pure ()

/-- A bounded acquire-load retry: `some` when the published value is observed, `none` when the budget runs out.
After the handshake the first read must already observe it; the budget is a loud defect watchdog, not the
synchronization between the actors. -/
private partial def spinForValue (j : Join Nat) (fuel : Nat) : IO (Option Nat) := do
  if fuel == 0 then
    return none
  match ← LeanIn.Task.Join.value? j with
  | some v => return some v
  | none => spinForValue j (fuel - 1)

/-- `JP2`: the gated publication handshake. The reader records the cell's initial absence before the resolver
publishes, and records the published value after it. No actor's scheduling decides either reading. -/
private def runRace : IO UInt32 := do
  let sink ← Sink.new
  let rounds := 100
  let fuel := 1000000
  let mut witnessed := 0
  let mut initialAbsent := 0
  let mut failures := 0
  let mut round := 0
  while round < rounds do
    let j ← (LeanIn.Task.Join.new : IO (Join Nat))
    let ready ← Gate.new
    let released ← Gate.new
    let payload := (List.range 64).foldl (fun a x => a * 3 + x) (round + 1)
    let reader ← IO.asTask (do
        let initial ← LeanIn.Task.Join.value? j
        Gate.signal ready
        Gate.wait released
        let got ← spinForValue j fuel
        return (initial, got)) _root_.Task.Priority.dedicated
    Gate.wait ready
    LeanIn.Task.Join.resolve j (Sink.push sink) payload
    Gate.signal released
    match ← IO.wait reader with
    | .ok (initial, got) =>
        let absent := initial.isNone
        let present := got == some payload
        if absent then initialAbsent := initialAbsent + 1
        if absent && present then witnessed := witnessed + 1 else failures := failures + 1
    | .error _ => failures := failures + 1
    round := round + 1
  say (s!"jfp|case=race|rounds={rounds}|fuel={fuel}|witnessed={witnessed}"
    ++ s!"|initialAbsent={initialAbsent}|failures={failures}")
  return 0

private def iterations : Nat := 200000
private def rounds : Nat := 3
private def warmup : Nat := 10000

/-- One timed batch: one monotonic start/end around exactly `iterations` runs, with the shared continuation's
own sum checked before and after. The check is what makes a batch that silently ran the wrong number of
continuations a reported failure rather than a fast arm. -/
private def batch (act : IO Unit) (seen : IO.Ref Nat) : IO (Nat × Bool) := do
  let before ← seen.get
  let start ← IO.monoNanosNow
  let mut i := 0
  while i < iterations do
    act
    i := i + 1
  let stop ← IO.monoNanosNow
  let after ← seen.get
  return (stop - start, after - before == 7 * iterations)

/-- Both arms of one round, in the given order. Both use the same cell, context and continuation; only the
read route differs. -/
private def runPair (fastStep slowStep : IO Unit) (seen : IO.Ref Nat) (fastFirst : Bool) :
    IO ((Nat × Nat) × Bool) := do
  if fastFirst then
    let (f, fok) ← batch fastStep seen
    let (s, sok) ← batch slowStep seen
    return ((f, s), fok && sok)
  else
    let (s, sok) ← batch slowStep seen
    let (f, fok) ← batch fastStep seen
    return ((f, s), fok && sok)

private def listMin (xs : List Nat) : Nat :=
  xs.foldl (fun a b => if b < a then b else a) 18446744073709551615

/-- `JP3`: the paired interleaved end-to-end read-route measurement. -/
private def runMeasurement : IO UInt32 := do
  let sink ← Sink.new
  let ctx := LeanIn.Task.Ctx.unbound (← LeanIn.Task.Cancel.new) (Sink.push sink)
  let cell ← (LeanIn.Task.Join.new : IO (Join Nat))
  LeanIn.Task.Join.resolve cell (Sink.push sink) 7
  let token ← LeanIn.Task.Cancel.new
  let handle : Task Nat := ⟨cell, token⟩
  let seen ← IO.mkRef (0 : Nat)
  let k : Nat → LeanIn.Task.Ctx → IO Unit := fun v _ => do seen.set ((← seen.get) + v)
  let fastStep : IO Unit := (LeanIn.Task.Async.await handle).step k ctx
  let slowStep : IO Unit := LeanIn.Task.Join.onReady cell ctx k
  for _ in List.range warmup do
    fastStep
    slowStep
  seen.set 0
  let fastTimes ← IO.mkRef ([] : List Nat)
  let slowTimes ← IO.mkRef ([] : List Nat)
  let mut round := 0
  while round < rounds do
    let fastFirst := round % 2 == 0
    let ((fastNs, slowNs), armChecks) ← runPair fastStep slowStep seen fastFirst
    fastTimes.set (fastNs :: (← fastTimes.get))
    slowTimes.set (slowNs :: (← slowTimes.get))
    let firstText := if fastFirst then "fast" else "slow"
    say (s!"jfp|case=measure|round={round}|iterations={iterations}|first={firstText}"
      ++ s!"|fastNs={fastNs}|slowNs={slowNs}|armChecks={boolText armChecks}")
    round := round + 1
  let fastList ← fastTimes.get
  let slowList ← slowTimes.get
  let fastSum := fastList.foldl (fun a b => a + b) 0
  let slowSum := slowList.foldl (fun a b => a + b) 0
  let checksum ← seen.get
  let expectedChecksum := 2 * 7 * rounds * iterations
  say (s!"jfp|case=measure-summary|iterations={iterations}|rounds={rounds}|warmup={warmup}"
    ++ s!"|kind=paired-end-to-end|claim=none"
    ++ s!"|fastNsMin={listMin fastList}|slowNsMin={listMin slowList}"
    ++ s!"|fastNsSum={fastSum}|slowNsSum={slowSum}"
    ++ s!"|checksum={checksum}|expectedChecksum={expectedChecksum}")
  return 0

public def main (args : List String) : IO UInt32 := do
  match args with
  | ["JP1"] => runPublication
  | ["JP2"] => runRace
  | ["JP3"] => runMeasurement
  | _ =>
      say "jfp|usage=JP1|JP2|JP3"
      return 2

end JoinFastPath

public def main (args : List String) : IO UInt32 :=
  try
    JoinFastPath.main args
  catch err => do
    IO.eprintln s!"jfp|case=driver|setupError={err}"
    return 2
LEAN
}

opacity_sources() {
  cat >"$tmp/JoinOpaqueClosed.lean" <<'LEAN'
import LeanIn.Task.Basic

/-- The representation probe: compiled only if the public value still exposes its waiter lock. -/
def probe (j : LeanIn.Task.Join Nat) : IO Unit := do
  let _ := j.lock
  pure ()
LEAN
  cat >"$tmp/JoinOpaqueSupported.lean" <<'LEAN'
import LeanIn.Task.Basic

/-- The supported-access control: the same skeleton with a public operation instead of a field read. -/
def probe (j : LeanIn.Task.Join Nat) : IO Unit := do
  let _ ← LeanIn.Task.Join.value? j
  pure ()
LEAN
}

build_caller() {
  local rsp="$repo_root/.lake/build/bin/tcpClient.rsp"
  local link="$tmp/link.rsp"
  caller_source
  bounded_build lake build tcpClient >"$tmp/build.log" 2>&1 ||
    setup_error "the tcpClient executable did not build" "$(tail -n 30 "$tmp/build.log")"
  [ -f "$rsp" ] ||
    setup_error "missing link response file: $rsp" "run: nix develop -c lake build tcpClient"
  grep -v 'LeanIn/Exe/TcpClient\.c\.o\.export' "$rsp" >"$link" ||
    setup_error "could not read the link response file: $rsp"
  # Test-only import support: the interpreter that elaborates the caller runs the imported module initializers,
  # and `Task.Basic` creates its atomic cell through a native extern. Load the built interpreter implementation
  # of `AtomicUInt64` (plus the shim providing its C symbol) for the compile step; the linked caller uses the
  # ordinary target response below.
  local atomic_obj="$repo_root/.lake/build/ir/LeanIn/Runtime/AtomicUInt64.c.o.export"
  local netuv_lib="$repo_root/.lake/build/lib/libnetuv.a"
  [ -f "$atomic_obj" ] ||
    setup_error "missing interpreter object: $atomic_obj" "run: nix develop -c lake build tcpClient"
  [ -f "$netuv_lib" ] ||
    setup_error "missing socket shim archive: $netuv_lib" "run: nix develop -c lake build tcpClient"
  bounded_build "${CC:-cc}" -shared -fPIC -o "$tmp/lp-atomic.so" "$atomic_obj" "$netuv_lib" -luv \
    >"$tmp/dynlib.log" 2>&1 ||
    setup_error "the fixture's interpreter library did not build" "$(tail -n 20 "$tmp/dynlib.log")"
  bounded_build lake env lean --load-dynlib="$tmp/lp-atomic.so" --stdin -c "$tmp/JoinFastPath.c" \
    <"$tmp/JoinFastPath.lean" >"$tmp/lean.log" 2>&1 ||
    setup_error "the scenario caller did not compile" "$(tail -n 40 "$tmp/lean.log")"
  [ -s "$tmp/JoinFastPath.c" ] ||
    setup_error "the scenario caller produced no C output" "expected a nonempty $tmp/JoinFastPath.c"
  bounded_build lake env leanc -o "$tmp/joinFastPath" "$tmp/JoinFastPath.c" "@$link" \
    >"$tmp/link.log" 2>&1 ||
    setup_error "the scenario caller did not link" "$(tail -n 30 "$tmp/link.log")"
  [ -x "$tmp/joinFastPath" ] ||
    setup_error "the scenario caller was not produced" "expected $tmp/joinFastPath to be executable"
}

# The closed-representation control. The supported client must typecheck first, so a failure of the closed one
# is attributable to the one differing expression; the closed failure must then be Lean's field-projection
# error, which a typo, an unresolved name or another error class does not produce.
opacity_probe() {
  local closed="$tmp/JoinOpaqueClosed.lean" supported="$tmp/JoinOpaqueSupported.lean"
  opacity_sources
  bounded_build lake env lean --load-dynlib="$tmp/lp-atomic.so" --stdin <"$supported" \
    >"$tmp/opaque-supported.log" 2>&1 ||
    setup_error "the supported-access control did not typecheck" "$(tail -n 20 "$tmp/opaque-supported.log")"
  if bounded_build lake env lean --load-dynlib="$tmp/lp-atomic.so" --stdin <"$closed" \
      >"$tmp/opaque-closed.log" 2>&1; then
    assertion_failed "the Join representation is reachable: a client read j.lock and typechecked" \
      "probe: $closed"
  fi
  grep -q 'invalidField' "$tmp/opaque-closed.log" ||
    setup_error "the closed-representation probe failed for a reason other than a closed field projection" \
      "expected Lean's lean.invalidField error; output: $(tail -n 20 "$tmp/opaque-closed.log")"
}

# The static controls: the resolved read's route, the registration critical section, the publish-before-drain
# order, and the C cell's lifetime and ordering obligations. The limit is the instrument: they read the written
# source and match literal text; they cannot observe the compiled object or a paraphrase.
check_source() {
  local value_block onready_block resolve_block
  local new_block publish_block acquire_block finalize_block foreach_block
  local publish_at drain_at mark_at cas_at

  value_block="$(def_block 'def Join.value?')"
  [ -n "$value_block" ] || setup_error "LeanIn/Task/Basic.lean has no 'def Join.value?' definition"
  printf '%s\n' "$value_block" | grep -q 'joinValueAcquire' ||
    assertion_failed "Join.value? does not call the acquire load" "definition: $value_block"
  if printf '%s\n' "$value_block" | grep -Eq 'atomically|waiters|Mutex'; then
    assertion_failed "Join.value? still names the waiter-mutex path" "definition: $value_block"
  fi
  grep -Eq 'waiters\.atomically' LeanIn/Task/Basic.lean ||
    setup_error "the lock detector matched nothing: the registration path no longer names waiters.atomically" \
      "the absence check above would be vacuous without this affirmative control"

  onready_block="$(def_block 'def Join.onReady')"
  [ -n "$onready_block" ] || setup_error "LeanIn/Task/Basic.lean has no 'def Join.onReady' definition"
  printf '%s\n' "$onready_block" | grep -q 'joinValueAcquire' ||
    assertion_failed "Join.onReady does not check the published value under the registration lock" \
      "definition: $onready_block"
  printf '%s\n' "$onready_block" | grep -q 'waiters\.atomically' ||
    assertion_failed "Join.onReady does not take the registration lock" "definition: $onready_block"

  resolve_block="$(def_block 'def Join.resolve ')"
  [ -n "$resolve_block" ] || setup_error "LeanIn/Task/Basic.lean has no 'def Join.resolve' definition"
  publish_at="$(printf '%s\n' "$resolve_block" | grep -n 'joinValuePublish' | head -1 | cut -d: -f1)"
  drain_at="$(printf '%s\n' "$resolve_block" | grep -n 'takeWaiters' | head -1 | cut -d: -f1)"
  is_nat "$publish_at" || setup_error "Join.resolve does not publish through the value cell" "definition: $resolve_block"
  is_nat "$drain_at" || setup_error "Join.resolve does not take the waiter list" "definition: $resolve_block"
  [ "$publish_at" -lt "$drain_at" ] ||
    assertion_failed "Join.resolve takes the waiter list before it publishes the value" \
      "publishAt=$publish_at drainAt=$drain_at definition: $resolve_block"

  new_block="$(c_fn_block np_join_value_cell_new)"
  [ -n "$new_block" ] || setup_error "c/netuv.c has no np_join_value_cell_new definition"
  printf '%s\n' "$new_block" | grep -q 'lean_mark_mt(o)' ||
    assertion_failed "the join value cell is not marked multi-threaded at creation" "body: $new_block"

  publish_block="$(c_fn_block np_join_value_publish)"
  [ -n "$publish_block" ] || setup_error "c/netuv.c has no np_join_value_publish definition"
  printf '%s\n' "$publish_block" | grep -q '__ATOMIC_RELEASE' ||
    assertion_failed "the join value is not published with release semantics" "body: $publish_block"
  printf '%s\n' "$publish_block" | grep -q 'lean_dec(v)' ||
    assertion_failed "a losing publication does not drop the reference it was handed" "body: $publish_block"
  mark_at="$(printf '%s\n' "$publish_block" | grep -n 'lean_mark_mt(v)' | head -1 | cut -d: -f1)"
  cas_at="$(printf '%s\n' "$publish_block" | grep -n '__atomic_compare_exchange_n' | head -1 | cut -d: -f1)"
  is_nat "$mark_at" || setup_error "the publisher does not mark the payload shared" "body: $publish_block"
  is_nat "$cas_at" || setup_error "the publisher has no release compare-exchange" "body: $publish_block"
  [ "$mark_at" -lt "$cas_at" ] ||
    assertion_failed "the payload is not marked shared before the release compare-exchange" \
      "markAt=$mark_at casAt=$cas_at body: $publish_block"

  acquire_block="$(c_fn_block np_join_value_acquire)"
  [ -n "$acquire_block" ] || setup_error "c/netuv.c has no np_join_value_acquire definition"
  printf '%s\n' "$acquire_block" | grep -q '__ATOMIC_ACQUIRE' ||
    assertion_failed "the resolved value is not read with acquire semantics" "body: $acquire_block"
  printf '%s\n' "$acquire_block" | grep -q 'lean_inc(v)' ||
    assertion_failed "the acquire load does not hand the caller its own reference" "body: $acquire_block"

  finalize_block="$(c_fn_block join_value_cell_finalize)"
  [ -n "$finalize_block" ] || setup_error "c/netuv.c has no join_value_cell_finalize definition"
  printf '%s\n' "$finalize_block" | grep -q 'lean_dec(v)' ||
    assertion_failed "the cell's finalizer does not drop its own reference" "body: $finalize_block"
  printf '%s\n' "$finalize_block" | grep -q 'free(cell)' ||
    assertion_failed "the cell's finalizer does not release the cell" "body: $finalize_block"

  foreach_block="$(c_fn_block join_value_cell_foreach)"
  [ -n "$foreach_block" ] || setup_error "c/netuv.c has no join_value_cell_foreach definition"
  printf '%s\n' "$foreach_block" | grep -q 'lean_inc(fn)' ||
    assertion_failed "the cell's traversal does not pass the callback its own reference" "body: $foreach_block"
  printf '%s\n' "$foreach_block" | grep -q 'lean_apply_1(fn, v)' ||
    assertion_failed "the cell's traversal does not report the published value" "body: $foreach_block"
}

[[ -f lakefile.lean ]] || setup_error "lakefile.lean is absent"
[[ -f lean-toolchain ]] || setup_error "lean-toolchain is absent"
[[ -f LeanIn/Task/Basic.lean ]] || setup_error "LeanIn/Task/Basic.lean is absent"
[[ -f c/netuv.c ]] || setup_error "c/netuv.c is absent"

tmp="$(mktemp -d)" || setup_error "cannot create a temporary directory"
trap 'rm -rf "$tmp"' EXIT

commit="$(git -C "$repo_root" rev-parse HEAD 2>/dev/null)" ||
  setup_error "git rev-parse HEAD failed in $repo_root"
is_commit "$commit" ||
  setup_error "git rev-parse HEAD produced an invalid commit field: $commit (expected a full hex id)"
date_utc="$(date -u +%Y-%m-%dT%H:%M:%SZ)" || setup_error "date -u failed"

build_caller
check_source
opacity_probe

load_before="$(loadavg_read)" || exit 2
out="$tmp/caller.out"

run_case() {
  local scenario="$1" status
  timeout "$watchdog" "$tmp/joinFastPath" "$scenario" >>"$out" 2>&1
  status=$?
  if [ "$status" -eq 124 ]; then
    setup_error "$scenario: the invocation did not finish within ${watchdog}s - a bounded wait, not a check result" \
      "output: $(tail -n 20 "$out")"
  fi
  if [ "$status" -ne 0 ]; then
    setup_error "$scenario: the caller exited $status" "output: $(tail -n 20 "$out")"
  fi
}

run_case JP1
run_case JP2
run_case JP3

load_after="$(loadavg_read)" || exit 2

publication="$(one_row "$out" case publication)" || exit 2
expect_field publication "$publication" before none
expect_field publication "$publication" waiterBeforeResolve 0
expect_field publication "$publication" resolverBeforeResolve 0
expect_field publication "$publication" waiterAfterResolve 0
expect_field publication "$publication" resolverAfterResolve 1
expect_field publication "$publication" after some:41
expect_field publication "$publication" delivered 41
expect_field publication "$publication" deliveredAfterWaiter 41
expect_field publication "$publication" late 41
expect_field publication "$publication" waiterAfterLate 0
expect_field publication "$publication" resolverAfterLate 0
expect_field publication "$publication" second error
expect_field publication "$publication" afterSecond some:41
expect_field publication "$publication" waiterAfterSecond 0
expect_field publication "$publication" resolverAfterSecond 0
expect_field publication "$publication" winner true
expect_field publication "$publication" loser false
expect_field publication "$publication" firstWins some:7
expect_field publication "$publication" preset some:5
expect_field publication "$publication" awaitWaiterBeforeResolve 0
expect_field publication "$publication" awaitResolverBeforeResolve 0
expect_field publication "$publication" awaitWaiterAfterResolve 0
expect_field publication "$publication" awaitResolverAfterResolve 1
expect_field publication "$publication" awaited 11
expect_field publication "$publication" awaitedAfterWaiter 11
expect_field publication "$publication" pendingAfter some:11

race="$(one_row "$out" case race)" || exit 2
expect_field race "$race" rounds 100
expect_field race "$race" witnessed 100
expect_field race "$race" initialAbsent 100
expect_field race "$race" failures 0
expect_nat_field race "$race" fuel

for round in 0 1 2; do
  row="$(one_row "$out" round "$round")" || exit 2
  expect_field "measure round $round" "$row" armChecks true
  expect_positive_nat_field "measure round $round" "$row" fastNs
  expect_positive_nat_field "measure round $round" "$row" slowNs
done
round_0="$(one_row "$out" round 0)" || exit 2
round_1="$(one_row "$out" round 1)" || exit 2
round_2="$(one_row "$out" round 2)" || exit 2
expect_field "measure round 0" "$round_0" first fast
expect_field "measure round 1" "$round_1" first slow
expect_field "measure round 2" "$round_2" first fast

summary="$(one_row "$out" case measure-summary)" || exit 2
expect_field summary "$summary" kind paired-end-to-end
expect_field summary "$summary" claim none
expect_field summary "$summary" rounds 3
expect_field summary "$summary" warmup 10000
expect_nat_field summary "$summary" iterations
expect_nat_field summary "$summary" fastNsMin
expect_nat_field summary "$summary" slowNsMin
expect_nat_field summary "$summary" fastNsSum
expect_nat_field summary "$summary" slowNsSum
expect_nat_field summary "$summary" checksum
expect_nat_field summary "$summary" expectedChecksum
iterations="$(field "$summary" iterations)"
checksum="$(field "$summary" checksum)"
expected_checksum="$(field "$summary" expectedChecksum)"
[ "$checksum" = "$expected_checksum" ] ||
  assertion_failed "the paired batches did not advance the shared continuation by the expected sum" \
    "checksum=$checksum expected=$expected_checksum record: $summary"
[ "$expected_checksum" -eq "$((2 * 7 * 3 * iterations))" ] ||
  assertion_failed "the expected checksum does not follow from the iteration count" \
    "iterations=$iterations expected=$expected_checksum record: $summary"

printf 'join-fast-path: provenance commit=%s date=%s command=nix develop -c bash %s loadavgBefore=%s loadavgAfter=%s\n' \
  "$commit" "$date_utc" "${BASH_SOURCE[0]}" "$load_before" "$load_after"
printf 'join-fast-path: measurement paired interleaved end-to-end read routes on the same resolved cell, context and continuation (%s iterations, 3 rounds, 10000 warm-up): fastNsMin=%s slowNsMin=%s fastNsSum=%s slowNsSum=%s\n' \
  "$iterations" "$(field "$summary" fastNsMin)" "$(field "$summary" slowNsMin)" \
  "$(field "$summary" fastNsSum)" "$(field "$summary" slowNsSum)"
printf 'join-fast-path: measurement limit: this is an empirical paired reading on this host at this commit; it can falsify that the acquire route costs at least as much here and cannot establish a guaranteed speedup anywhere.\n'
while IFS= read -r line; do
  if [ -n "$line" ]; then printf 'join-fast-path: record %s\n' "$line"; fi
done < <(records "$out")
printf 'join-fast-path: OK\n'
exit 0
