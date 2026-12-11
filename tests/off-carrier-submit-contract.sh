#!/usr/bin/env bash
#
# Independent off-carrier submissions through one shared Handle. See
# tests/off-carrier-submit-contract.md.
#
#   nix develop -c bash tests/off-carrier-submit-contract.sh OS1
#
# OS1 compiles a public caller into the fixture's temporary directory. The caller creates one shared
# `Sched.Executor`, starts two carriers on it, wraps it in `Runtime.handle`, and starts two dedicated OS
# threads. Each thread submits one result-bearing computation through `Handle.submit`, with its own
# per-submission stop task, and records the outcome the call returns. The two computations wait at a local
# two-party gate, so both submissions are outstanding before either computes its result; the callers are not
# carriers and never drive the executor.
#
# The `Then` is the correlation the caller's own output makes observable: exactly one parsed success record
# per caller identity, whose `input` field is the staged input for that identity and whose `value` field is
# the result derived from that same staged input, with the caller exiting 0. A missing, repeated, swapped,
# misattributed, malformed or failed record fails the `Then`.
#
# The same detector is exercised before the run on a well-formed synthetic output and on a swapped-result
# negative control derived from it. A control that does not hold is a fixture defect, reported as a setup
# error.
#
# Exit: 0 when the controls and the `Then` hold; 1 when OS1's `Then` fails; 2 on a setup error (the build,
# the caller's compile or link, a missing start line, a watchdog expiry, or a false detector control). A
# watchdog bounds a hang; elapsed time is not an outcome.

set -uo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root" || {
  printf 'setup error: cannot enter %s\n' "$repo_root" >&2
  exit 2
}

readonly scenario="${1:-OS1}"
build_watchdog="${LEANIN_OS1_BUILD_WATCHDOG:-1800}"
run_watchdog="${LEANIN_OS1_RUN_WATCHDOG:-60}"

case "$scenario" in
OS1) ;;
*)
  printf 'setup error: unknown scenario %s (expected OS1)\n' "$scenario" >&2
  exit 2
  ;;
esac

setup_error() {
  printf 'off-carrier-submit-contract: SETUP ERROR: %s\n' "$1" >&2
  shift
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 2
}

then_failed() {
  printf 'off-carrier-submit-contract: OS1 Then failed: %s\n' "$1" >&2
  shift
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 1
}

mkdir -p "$repo_root/.lake" || setup_error "cannot create the package build directory"
tmp="$(mktemp -d "$repo_root/.lake/off-carrier.XXXXXX")" || {
  printf 'setup error: cannot create a scratch directory under the package root\n' >&2
  exit 2
}
cleanup() { rm -rf "$tmp"; }
trap cleanup EXIT

# Test-only import support: the interpreter runs imported module initializers while it elaborates the caller,
# and `Task.Basic` creates its atomic cell through a native extern. Load the built interpreter implementation
# of `AtomicUInt64` (plus the shim providing its C symbol) for the compile step; the linked caller uses the
# ordinary target response.
a4_loader_so="$tmp/lp-atomic.so"
a4_atomic_obj="$repo_root/.lake/build/ir/LeanIn/Runtime/AtomicUInt64.c.o.export"
a4_netuv_lib="$repo_root/.lake/build/lib/libnetuv.a"
if ! timeout 1800 lake build LeanIn.Runtime.AtomicUInt64:c.o.export netuv >"$tmp/a4-loader-build.log" 2>&1; then
  setup_error "the loader's native dependencies did not build" "$(tail -n 20 "$tmp/a4-loader-build.log")"
fi
[ -f "$a4_atomic_obj" ] ||
  setup_error "missing interpreter object: $a4_atomic_obj" "run: lake build LeanIn.Runtime.AtomicUInt64"
[ -f "$a4_netuv_lib" ] ||
  setup_error "missing socket shim archive: $a4_netuv_lib" "run: lake build netuv"
if ! timeout 300 "${CC:-cc}" -shared -fPIC -o "$a4_loader_so" "$a4_atomic_obj" "$a4_netuv_lib" -luv \
    >"$tmp/a4-loader.log" 2>&1; then
  setup_error "the fixture's interpreter library did not build" "$(tail -n 20 "$tmp/a4-loader.log")"
fi

# --- the correlation detector ————————————————————————————————————————————————————————————————
#
# field <key> <body> — the value of the body's single `key=` field. Exits nonzero when the key is absent,
# repeated, or empty, so a value is never bound from a neighbouring field or the tail of a longer one.
os1_field() {
  local key="$1" body="$2" tok count=0 val=""
  while IFS= read -r tok; do
    case "$tok" in
    "$key="*) count=$((count + 1)); val="${tok#"$key="}" ;;
    esac
  done < <(printf '%s\n' "$body" | tr '|' '\n')
  [ "$count" -eq 1 ] || return 1
  [ -n "$val" ] || return 1
  printf '%s' "$val"
}

# os1_correlate <caller output> <staged input A> <staged input B> — 0 when the output holds OS1's relation,
# 1 with a diagnosis otherwise. The relation is: exactly two success records, one per identity; each record's
# single `input` field is the staged input for that identity; and its single `value` field is the result
# derived from that same staged input. A failed record has no `value` field and is rejected.
os1_correlate() {
  local out_file="$1" staged_a="$2" staged_b="$3"
  local line body id input value expected
  local -a run_lines=() tokens=()
  local -A staged=() seen=()
  staged[A]="$staged_a"
  staged[B]="$staged_b"

  while IFS= read -r line; do
    case "$line" in
    'os1Run|'*) run_lines+=("$line") ;;
    esac
  done <"$out_file"

  if [ "${#run_lines[@]}" -ne 2 ]; then
    printf 'the caller printed %d result records, not exactly two\n' "${#run_lines[@]}"
    return 1
  fi

  for line in "${run_lines[@]}"; do
    body="${line#os1Run|}"
    mapfile -t tokens < <(printf '%s\n' "$body" | tr '|' '\n')
    if [ "${#tokens[@]}" -ne 3 ]; then
      printf 'a result record is not three fields: [%s]\n' "$line"
      return 1
    fi
    if ! id="$(os1_field id "$body")"; then
      printf 'a result record has no single id field: [%s]\n' "$line"
      return 1
    fi
    if ! input="$(os1_field input "$body")"; then
      printf 'a result record has no single input field: [%s]\n' "$line"
      return 1
    fi
    if ! value="$(os1_field value "$body")"; then
      printf 'a result record has no single value field (a failed or malformed record): [%s]\n' "$line"
      return 1
    fi
    case "$id" in
    A | B) ;;
    *)
      printf 'a result record names an identity other than A or B: [%s]\n' "$line"
      return 1
      ;;
    esac
    if [ -n "${seen[$id]+set}" ]; then
      printf 'the caller printed more than one result record for identity %s\n' "$id"
      return 1
    fi
    seen[$id]=1
    expected="${staged[$id]}"
    if [ "$input" != "$expected" ]; then
      printf 'the record for identity %s carries input [%s], not the staged input [%s]\n' \
        "$id" "$input" "$expected"
      return 1
    fi
    if [ "$value" != "resolved:$expected" ]; then
      printf 'the record for identity %s carries value [%s], not the result derived from its staged input [%s]\n' \
        "$id" "$value" "resolved:$expected"
      return 1
    fi
  done

  if [ "${seen[A]-}" != 1 ] || [ "${seen[B]-}" != 1 ]; then
    printf 'the caller did not print one result record for each of A and B\n'
    return 1
  fi
  return 0
}

# --- the controls, in this invocation ——————————————————————————————————————————————————————————
#
# The detector is exercised on a well-formed output built from the record syntax alone and on a
# swapped-result control derived from it. A control that does not hold is a fixture defect, reported as a
# setup error separately from the scenario's Then.
staged_a="os1-alpha-7"
staged_b="os1-beta-9"

cat >"$tmp/control.out" <<'EOF'
os1Driver|started
os1Gate|closed|arrivals=2
os1Run|id=A|input=os1-alpha-7|value=resolved:os1-alpha-7
os1Run|id=B|input=os1-beta-9|value=resolved:os1-beta-9
os1Driver|done
EOF

if ! control_diag="$(os1_correlate "$tmp/control.out" "$staged_a" "$staged_b")"; then
  setup_error "OS1: the detector rejected a well-formed caller output" "$control_diag"
fi

cat >"$tmp/swap.out" <<'EOF'
os1Run|id=A|input=os1-alpha-7|value=resolved:os1-beta-9
os1Run|id=B|input=os1-beta-9|value=resolved:os1-alpha-7
EOF
if swap_diag="$(os1_correlate "$tmp/swap.out" "$staged_a" "$staged_b")"; then
  setup_error "OS1: the detector accepted results swapped between the two identities"
fi

printf 'OS1 control: the detector accepted a well-formed output and rejected swapped results (%s)\n' \
  "$swap_diag"

# --- the caller, under the fixture's temporary directory ————————————————————————————————————————
[[ -f lakefile.lean ]] || setup_error "lakefile.lean is absent in $repo_root"
[[ -f lake-manifest.json ]] || setup_error "lake-manifest.json is absent in $repo_root"

cat >"$tmp/OS1Caller.lean" <<'LEAN'
import LeanIn

open LeanIn

private def say (line : String) : IO Unit := do
  IO.println line
  (← IO.getStdout).flush

/-- A local two-party gate. Each submitted computation records its arrival and waits on a join cell that the
second arrival resolves; neither continues until both submissions have reached it. -/
private structure Gate where
  cell : LeanIn.Task.Join Unit
  count : Std.Mutex Nat

private def Gate.new : IO Gate := do
  return { cell := ← LeanIn.Task.Join.new, count := ← Std.Mutex.new 0 }

private def Gate.wait (g : Gate) : LeanIn.Task.EAsync IO.Error Unit :=
  ⟨fun k ctx => do
    let last ← g.count.atomically do
      let n ← get
      set (n + 1)
      return n + 1 == 2
    LeanIn.Task.Join.onReady g.cell ctx (fun _ ctx' => k (.ok ()) ctx')
    if last then
      say "os1Gate|closed|arrivals=2"
      LeanIn.Task.Join.resolveFirst g.cell ctx.resume ()⟩

/-- The deterministic result of a staged input. -/
private def resolvedValue (input : String) : String :=
  s!"resolved:{input}"

/-- The computation one caller submits: wait until both submissions are outstanding, then return the result
derived from this caller's own staged input. -/
private def computation (gate : Gate) (input : String) : LeanIn.Task.EAsync IO.Error String := do
  Gate.wait gate
  return resolvedValue input

/-- One off-carrier caller: submit through the shared handle with a dedicated per-submission stop task, and
record the outcome the call returns under this caller's identity. OS1 never signals the stop handle. -/
private def runCaller (h : LeanIn.Runtime.Handle LeanIn.Task.Item 256) (gate : Gate)
    (id input : String) : IO Unit := do
  let cell ← LeanIn.Task.Join.new
  let token ← LeanIn.Task.Cancel.new
  let stop : LeanIn.Task.Task Unit := ⟨cell, token⟩
  let result : Except IO.Error String ←
    try
      h.submit stop (computation gate input)
    catch err =>
      pure (.error err)
  match result with
  | .ok value  => say s!"os1Run|id={id}|input={input}|value={value}"
  | .error err => say s!"os1Run|id={id}|input={input}|failed={err}"

def main (args : List String) : IO UInt32 := do
  let (inputA, inputB) ←
    match args with
    | ia :: ib :: _ => pure (ia, ib)
    | _ =>
        IO.eprintln "os1Driver: two staged inputs are required"
        return 2
  say "os1Driver|started"
  let e ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 2
  let carriers ← LeanIn.Runtime.startCarriers e 2
  let h : LeanIn.Runtime.Handle LeanIn.Task.Item 256 := LeanIn.Runtime.handle e
  let gate ← Gate.new
  let ta ← IO.asTask (runCaller h gate "A" inputA) _root_.Task.Priority.dedicated
  let tb ← IO.asTask (runCaller h gate "B" inputB) _root_.Task.Priority.dedicated
  let ra ← IO.wait ta
  let rb ← IO.wait tb
  carriers.stop
  carriers.join
  let callerOk :=
    match ra, rb with
    | .ok _, .ok _ => true
    | _, _         => false
  say "os1Driver|done"
  return (if callerOk then 0 else 1)
LEAN

# Build the tree the fixture is run in. `tcpClient` imports the public client and runtime modules, so its
# link response carries every object the compiled caller needs.
timeout "$build_watchdog" lake build tcpClient >"$tmp/build.log" 2>&1
build_status=$?
if [ "$build_status" -eq 124 ]; then
  setup_error "the build did not finish within ${build_watchdog}s" "invocation: lake build tcpClient"
fi
if [ "$build_status" -ne 0 ]; then
  setup_error "the tcpClient target did not build" \
    "invocation: lake build tcpClient" \
    "log tail: $(tail -n 20 "$tmp/build.log" | tr '\n' ' ')"
fi

rsp="$repo_root/.lake/build/bin/tcpClient.rsp"
[ -f "$rsp" ] ||
  setup_error "missing link response file: $rsp" "run: nix develop -c lake build tcpClient"
grep -v 'LeanIn/Exe/TcpClient\.c\.o\.export' "$rsp" >"$tmp/link.rsp" ||
  setup_error "could not read the link response file: $rsp"

timeout "$build_watchdog" lake env lean --load-dynlib="$a4_loader_so" --stdin -c "$tmp/OS1Caller.c" \
  <"$tmp/OS1Caller.lean" >"$tmp/lean.log" 2>&1
lean_status=$?
if [ "$lean_status" -eq 124 ]; then
  setup_error "the caller compile did not finish within ${build_watchdog}s"
fi
if [ "$lean_status" -ne 0 ]; then
  setup_error "the scenario caller did not compile" \
    "log tail: $(tail -n 40 "$tmp/lean.log" | tr '\n' ' ')"
fi
[ -s "$tmp/OS1Caller.c" ] || setup_error "the scenario caller produced no C output"

timeout "$build_watchdog" lake env leanc -o "$tmp/os1Driver" "$tmp/OS1Caller.c" "@$tmp/link.rsp" \
  >"$tmp/link.log" 2>&1
link_status=$?
if [ "$link_status" -eq 124 ]; then
  setup_error "the caller link did not finish within ${build_watchdog}s"
fi
if [ "$link_status" -ne 0 ]; then
  setup_error "the scenario caller did not link" \
    "log tail: $(tail -n 30 "$tmp/link.log" | tr '\n' ' ')"
fi
[ -x "$tmp/os1Driver" ] || setup_error "the scenario caller was not produced"

# --- the scenario, once ——————————————————————————————————————————————————————————————————————
timeout "$run_watchdog" "$tmp/os1Driver" "$staged_a" "$staged_b" \
  >"$tmp/caller.out" 2>"$tmp/caller.err"
caller_status=$?

if [ "$caller_status" -eq 124 ]; then
  setup_error "OS1: the invocation did not finish within ${run_watchdog}s; a bounded wait is not the assertion" \
    "caller stdout: $(tail -n 10 "$tmp/caller.out" | tr '\n' ' ')" \
    "caller stderr: $(tail -n 10 "$tmp/caller.err" | tr '\n' ' ')"
fi

if ! grep -qx 'os1Driver|started' "$tmp/caller.out"; then
  setup_error "the caller did not reach its start line" \
    "caller exit status: $caller_status" \
    "caller stdout: $(tail -n 10 "$tmp/caller.out" | tr '\n' ' ')" \
    "caller stderr: $(tail -n 10 "$tmp/caller.err" | tr '\n' ' ')"
fi

if ! correlation="$(os1_correlate "$tmp/caller.out" "$staged_a" "$staged_b")"; then
  then_failed "the two off-carrier submissions did not each return the result derived from their own staged input" \
    "$correlation" \
    "caller exit status: $caller_status" \
    "caller stdout:" "$(sed 's/^/  /' "$tmp/caller.out")" \
    "caller stderr tail:" "$(tail -n 8 "$tmp/caller.err" | sed 's/^/  /')"
fi

if [ "$caller_status" -ne 0 ]; then
  then_failed "the caller exited $caller_status after the two submissions" \
    "caller stderr tail:" "$(tail -n 8 "$tmp/caller.err" | sed 's/^/  /')"
fi

printf 'off-carrier-submit-contract|OS1|ok|ids=A,B|caller-exit=0\n'
