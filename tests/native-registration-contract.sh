#!/usr/bin/env bash
#
# Native registration, stale-handle and owner-safety contract for the socket shim. See
# tests/native-registration-contract.md.
#
# Each scenario drives one external action at the shim's exported C ABI (or, for the owner-safety
# selectors, at the public Lean `CarrierLoop`/`npUvRunNowait` boundary; NR29 acts at the public
# `Runtime.Io.recvStallRaw` API on a carrier loop plus the public `Runtime.HarnessClock`; NR30 and
# NR31 act at the public `Runtime.Leaf.awaitSignal` task), then
# parses the record stream the client printed. A failure before the scenario's own Then — the
# build, the temporary client's compile or link, a missing or malformed record, a failed same-slot
# predicate — is a setup error with exit 2. A scenario's Then that does not hold exits 1. The
# watchdog only bounds the invocation; it reads no clock towards any relation.
#
# Usage, from the repository root:
#   nix develop -c bash tests/native-registration-contract.sh NR4a
#
set -uo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root" || { printf 'setup error: cannot enter %s\n' "$repo_root" >&2; exit 2; }

readonly RSP=".lake/build/bin/controls.rsp"
readonly WATCHDOG="${LEANIN_WATCHDOG:-180}"
readonly BUILD_TIMEOUT="${LEANIN_BUILD_TIMEOUT:-1800}"

setup_error() {
  printf 'setup error: %s\n' "$1" >&2
  shift
  for d in "$@"; do printf '  %s\n' "$d" >&2; done
  exit 2
}

fail() {
  printf '%s\n' "$1" >&2
  shift
  for d in "$@"; do printf '  %s\n' "$d" >&2; done
  exit 1
}

bounded() { timeout "$WATCHDOG" "$@"; }
bounded_build() { timeout "$BUILD_TIMEOUT" "$@"; }

[ "$#" -eq 1 ] || setup_error "expected one selector" \
  "usage: nix develop -c bash tests/native-registration-contract.sh <selector>"
sel="$1"

mkdir -p "$repo_root/.lake" || setup_error "cannot create the package build directory"
tmp="$(mktemp -d "$repo_root/.lake/native-registration.XXXXXX")"
cleanup() { if [ "${NR_KEEP:-0}" = "1" ]; then printf 'kept: %s\n' "$tmp" >&2; else rm -rf "$tmp"; fi; }
trap cleanup EXIT
records="$tmp/records.log"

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

# --- record reading ------------------------------------------------------------------------------
tokens() { printf '%s\n' "$1" | tr '|' '\n'; }

field() {
  local key="$1" rec="$2" tok n=0 val=""
  while IFS= read -r tok; do
    case "$tok" in
    "$key="*) n=$((n + 1)); val="${tok#"$key="}";;
    esac
  done < <(tokens "$rec")
  [ "$n" -eq 1 ] && [ -n "$val" ] || return 1
  printf '%s' "$val"
}

record_is() {
  local rec="$1"; shift
  local -a want=("$@"); local tok k n=0
  case "$rec" in "NR|$sel|"*) : ;; *) return 1 ;; esac
  while IFS= read -r tok; do
    k="${want[$n]:-}"; [ -n "$k" ] || return 1
    case "$tok" in "$k="?*) : ;; *) return 1 ;; esac
    n=$((n + 1))
  done < <(tokens "${rec#NR|$sel|}")
  [ "$n" -eq "${#want[@]}" ]
}

count_of() { grep -cF "$1" "$records" || true; }

only() {
  local prefix="$1" what="$2" n
  n="$(count_of "NR|$sel|$prefix")"
  [ "$n" -eq 1 ] || setup_error "$what: expected exactly one record, found $n" "prefix: $prefix" \
    "$(grep -F "NR|$sel|$prefix" "$records" || true)"
  grep -F "NR|$sel|$prefix" "$records"
}

# only_raw <fixed prefix> <what> — the exactly one raw record line with that prefix (control modes
# print their own `nr5lease|`/`nr11|` lines rather than the `NR|selector|` shape).
only_raw() {
  local prefix="$1" what="$2" n found
  n="$(grep -cF "$prefix" "$records" || true)"
  [ "$n" -eq 1 ] || setup_error "$what: expected exactly one record, found $n" "prefix: $prefix" \
    "$(grep -F "$prefix" "$records" || true)"
  found="$(grep -F "$prefix" "$records")"
  printf '%s' "$found"
}

# get <key> <prefix> <what> — the single record with the prefix, and its field.
get_rec() {
  local prefix="$1" what="$2"
  only "$prefix" "$what"
}

# need <var> <key> <record> <what> — bind a field or report a setup error.
need() {
  local var="$1" key="$2" rec="$3" what="$4" val
  val="$(field "$key" "$rec")" || setup_error "$what: no single nonempty $key field" "record: $rec"
  printf -v "$var" '%s' "$val"
}

eq() { # eq <what> <got> <want>
  [ "$2" = "$3" ] || fail "$then_text" "$1: got [$2], want [$3]"
}

nat() { case "$2" in '' | *[!0-9]*) setup_error "$1 is not a natural number: [$2]";; esac; }
int_num() {
  case "$2" in
    ''|-|*[!0-9-]*) setup_error "$1 is not a decimal integer: [$2]";;
    -*) case "${2#-}" in '' | *[!0-9]*) setup_error "$1 is not a decimal integer: [$2]";; esac;;
    *[!0-9]*) setup_error "$1 is not a decimal integer: [$2]";;
  esac
}
gt0() { nat "$1" "$2"; [ "$2" -gt 0 ] || fail "$then_text" "$1=$2, expected positive"; }
neq() { [ "$2" != "$3" ] || fail "$then_text" "$1: got [$2], unexpected [$3]"; }
setup_eq() { [ "$2" = "$3" ] || setup_error "$1: got [$2], want [$3]"; }
setup_positive() {
  local what="$1" value="$2"
  case "$value" in '' | *[!0-9]*) setup_error "$what is not a natural number: [$value]";; esac
  [ "$value" -gt 0 ] || setup_error "$what is zero"
}
setup_neq() { [ "$2" != "$3" ] || setup_error "$1: got [$2], unexpected [$3]"; }

# The n-th gate-held record for a slot. A slot may carry a cleared control record before the scenario
# record that the Then depends on, so the ordinal is part of the query rather than "the only one".
gate_held_nth() {
  grep -F "NR|$sel|event=gate-held|slot=$1|" "$records" | sed -n "${2}p"
}
low12() { printf '%s' "$(( $1 & 4095 ))"; }
line_of() { grep -nF "$1" "$records" | head -n1 | cut -d: -f1; }

then_text="the scenario's Then"

# --- build ---------------------------------------------------------------------------------------
build_native_client() {
  bounded_build lake build controls >"$tmp/build.log" 2>&1 ||
    setup_error "lake build controls failed" "$(tail -n 20 "$tmp/build.log")"
  [ -f "$RSP" ] || setup_error "missing link response file: $RSP" "run: nix develop -c lake build controls"
  bounded_build cc -c -O2 -I"$(lean --print-prefix)/include" -o "$tmp/fixture.o" \
    tests/native-registration-driver.c >"$tmp/fixture.log" 2>&1 ||
    setup_error "the fixture object did not compile" "$(tail -n 40 "$tmp/fixture.log")"
  cat >"$tmp/NR.lean" <<'LEAN'
import LeanIn

open LeanIn
open LeanIn.Runtime

private def liftIO {α : Type} (act : IO α) : LeanIn.Task.EAsync IO.Error α := monadLift act

@[extern "nrRunNative"] opaque nrRunNative (sel : @& String) : IO UInt32
@[extern "nr_set_selector"] opaque nrSetSelector (sel : @& String) : IO UInt32
@[extern "nr_peer_start"] opaque nrPeerStart : IO UInt32
@[extern "nr_peer_write"] opaque nrPeerWrite (pair release : UInt32) (s : String) : IO UInt32
@[extern "nr_peer_drain"] opaque nrPeerDrain (pair : UInt32) : IO UInt32
@[extern "nr_gate_arm"] opaque nrGateArm (kind releaseOnWrite : UInt32) : IO UInt32
@[extern "nr_gate_release"] opaque nrGateRelease : IO UInt32
@[extern "nr_gate_arm2"] opaque nrGateArm2 (slot kind : UInt32) : IO UInt32
@[extern "nr_gate_release2"] opaque nrGateRelease2 (slot : UInt32) : IO UInt32
@[extern "nr_gate_held"] opaque nrGateHeld (slot : UInt32) : IO UInt32
@[extern "nr_gate_capture_observe"] opaque nrGateCaptureObserve (slot : UInt32) (wantLen : UInt32) (wantHex : @& String) : IO UInt32
@[extern "nr_gate_arm_opaque"] opaque nrGateArmOpaque (slot kind : UInt32) : IO UInt32
@[extern "nr_gate_arm_take"] opaque nrGateArmTake (slot : UInt32) : IO UInt32
@[extern "nr_nr9_arm"] opaque nrNr9Arm (resume : Except IO.Error (Option ByteArray) → IO Unit) : IO UInt32
@[extern "nr_nr9_wait_staged"] opaque nrNr9WaitStaged : IO UInt32
@[extern "nr_nr9_release"] opaque nrNr9Release : IO UInt32
@[extern "np_ctx_raw_register_t"] opaque nrRawCtxRegisterT (ctx : UInt64) (conn : UInt32) (op : UInt32) (ticket : UInt64) (k : Except IO.Error Result → IO Unit) : IO UInt32
@[extern "np_ctx_raw_take_t"] opaque nrRawCtxTakeT (ctx : UInt64) (conn : UInt32) (op : UInt32) (ticket : UInt64) : IO (Option (Except IO.Error Result → IO Unit))
@[extern "np_ctx_raw_live_t"] opaque nrRawCtxLiveT (ctx : UInt64) : IO Bool
@[extern "nr_sig_arm_control"] opaque nrSigArmControl : IO UInt32
@[extern "nr_sig_arm_target"] opaque nrSigArmTarget : IO UInt32
@[extern "nr_sig_state"] opaque nrSigState : IO UInt32
@[extern "nr_sig_cleanup"] opaque nrSigCleanup : IO UInt32
@[extern "nr_sig_peer_start"] opaque nrSigPeerStart : IO UInt32
@[extern "nr_sig_peer_write"] opaque nrSigPeerWrite (pair : UInt32) (s : String) : IO UInt32

private def payloadText : Except IO.Error Result → String
  | .ok (.read (some b)) =>
    match String.fromUTF8? b with
    | some s => if s.isEmpty then "<empty>" else s
    | none   => "invalid"
  | .ok (.read none) => "eof"
  | .ok _            => "other"
  | .error _         => "error"

private def recText : Except IO.Error (Option ByteArray) → String
  | .ok (some b) =>
    match String.fromUTF8? b with
    | some s => if s.isEmpty then "<empty>" else s
    | none   => "invalid"
  | .ok none  => "eof"
  | .error _  => "error"

private def startPeer : IO (Option UInt16) := do
  let port ← nrPeerStart
  if port == 0 then return none
  return some port.toUInt16

private def startDefaultPeer : IO (Option UInt16) := do
  let port ← nrPeerStart
  if port == 0 then return none
  -- A default-context listener makes Runtime.run use the default context (ctx 0) with blockOnIo.
  let _ ← Runtime.Listener.bind (Runtime.loopback 0)
  return some port.toUInt16

private def startSigPeer : IO (Option UInt16) := do
  let port ← nrSigPeerStart
  if port == 0 then return none
  return some port.toUInt16

private partial def driveGateOpaque (slot : UInt32) (fuel : Nat) : IO Bool := do
  if (← nrGateHeld slot) != 0 then pure true
  else if fuel == 0 then pure false
  else
    let _ ← Runtime.Io.driveOnce false
    driveGateOpaque slot (fuel - 1)

private partial def driveLogOpaque (log : IO.Ref (List String)) (needle : String) (fuel : Nat) :
    IO Bool := do
  let xs ← log.get
  if xs.contains needle then pure true
  else if fuel == 0 then pure false
  else
    let _ ← Runtime.Io.driveOnce false
    driveLogOpaque log needle (fuel - 1)

private partial def driveRef (r : IO.Ref String) (want : String) (fuel : Nat) : IO Bool := do
  if (← r.get) == want then pure true
  else if fuel == 0 then pure false
  else
    let _ ← Runtime.Io.driveOnce false
    driveRef r want (fuel - 1)

private def countLog (xs : List String) (needle : String) : Nat :=
  (xs.filter (fun l => l == needle)).length

private def countPrefix (xs : List String) (pfx : String) : Nat :=
  (xs.filter (fun l => l.startsWith pfx)).length

private def nr1 : IO UInt32 := do
  match ← startPeer with
  | none => IO.println "NR|NR1|setup|peer=0"; return 2
  | some port =>
    let log ← IO.mkRef ([] : List String)
    let mk (ticket : String) : Except IO.Error (Option ByteArray) → IO Unit :=
      fun r => log.modify (fun xs => xs ++ [s!"delivery|ticket={ticket}|payload={recText r}"])
    let e ← Sched.Executor.new LeanIn.Task.Item 256 1
    let prog : LeanIn.Task.EAsync IO.Error Unit := do
      -- Given: A registers; its complete event record and exact payload are held before B registers.
      let cA ← Runtime.Io.connect (Runtime.loopback port) 5000
      liftIO (Runtime.Io.recvRaw cA 64 (mk "A"))
      let _ ← liftIO (nrGateArmOpaque 0 2)
      let _ ← liftIO (nrPeerWrite 0 0 "A1")
      let heldA ← liftIO (driveGateOpaque 0 64)
      if !heldA then
        liftIO (IO.println "NR|NR1|setup|gate-a=0")
      else
        -- Given: a disposable C read through the same gate and detector.
        let cC ← Runtime.Io.connect (Runtime.loopback port) 5000
        liftIO (Runtime.Io.recvRaw cC 64 (mk "C"))
        let _ ← liftIO (nrGateArmOpaque 1 2)
        let _ ← liftIO (nrPeerWrite 1 0 "C1")
        let heldC ← liftIO (driveGateOpaque 1 64)
        let _ ← liftIO (nrGateRelease2 1)
        let _ ← liftIO (nrGateArmTake 1)
        let ctlOk ← liftIO (driveLogOpaque log "delivery|ticket=C|payload=C1" 64)
        if !heldC || !ctlOk then
          liftIO (IO.println s!"NR|NR1|setup|gate-c={if heldC then "1" else "0"}|control={if ctlOk then "1" else "0"}")
        else
          -- Given: B registers on the same connection, context, slot and operation; its event is held.
          liftIO (Runtime.Io.recvRaw cA 64 (mk "B"))
          let _ ← liftIO (nrGateArmOpaque 1 2)
          let _ ← liftIO (nrPeerWrite 0 0 "B1")
          let heldB ← liftIO (driveGateOpaque 1 64)
          if !heldB then
            liftIO (IO.println "NR|NR1|setup|gate-b=0")
          else
            -- The sole When: replay A's complete event record unchanged.
            let _ ← liftIO (nrGateRelease2 0)
            let _ ← liftIO (nrGateArmTake 0)
            for _ in List.range 4 do
              let _ ← liftIO (Runtime.Io.driveOnce false)
              pure ()
            let xs ← liftIO log.get
            let aExact := countLog xs "delivery|ticket=A|payload=A1"
            let bAny := countPrefix xs "delivery|ticket=B|"
            liftIO (IO.println s!"NR|NR1|event=then|a-exact={aExact}|b-delivery={if bAny == 0 then "none" else toString bAny}")
            -- Choreography after the Then: replay B's held record unchanged.
            let _ ← liftIO (nrGateRelease2 1)
            let _ ← liftIO (nrGateArmTake 1)
            let _ ← liftIO (driveLogOpaque log "delivery|ticket=B|payload=B1" 64)
            let ys ← liftIO log.get
            liftIO (IO.println s!"NR|NR1|event=post|b-exact={countLog ys "delivery|ticket=B|payload=B1"}|b-a={countLog ys "delivery|ticket=B|payload=A1"}")
    let _ ← Runtime.run e prog
    for l in (← log.get) do IO.println s!"NR|NR1|{l}"
    Runtime.Io.stop
    return 0

private def nr5 : IO UInt32 := do
  match ← startDefaultPeer with
  | none => IO.println "NR|NR5|setup|peer=0"; return 2
  | some port =>
    let log ← IO.mkRef ([] : List String)
    let mk (ticket : String) : Except IO.Error (Option ByteArray) → IO Unit :=
      fun r => log.modify (fun xs => xs ++ [s!"delivery|ticket={ticket}|payload={recText r}"])
    let e ← Sched.Executor.new LeanIn.Task.Item 256 1
    let prog : LeanIn.Task.EAsync IO.Error Unit := do
      -- Given: A registers on the default context; its event record and payload are held.
      let cA ← Runtime.Io.connect (Runtime.loopback port) 5000
      liftIO (Runtime.Io.recvRaw cA 64 (mk "A"))
      let _ ← liftIO (nrGateArmOpaque 0 2)
      let _ ← liftIO (nrPeerWrite 0 0 "A5")
      let heldA ← liftIO (driveGateOpaque 0 64)
      if !heldA then
        liftIO (IO.println "NR|NR5|setup|gate-a=0")
      else
        -- Given: a disposable C read through the same gate and detector.
        let cC ← Runtime.Io.connect (Runtime.loopback port) 5000
        liftIO (Runtime.Io.recvRaw cC 64 (mk "C"))
        let _ ← liftIO (nrGateArmOpaque 1 2)
        let _ ← liftIO (nrPeerWrite 1 0 "C5")
        let heldC ← liftIO (driveGateOpaque 1 64)
        let _ ← liftIO (nrGateRelease2 1)
        let _ ← liftIO (nrGateArmTake 1)
        let ctlOk ← liftIO (driveLogOpaque log "delivery|ticket=C|payload=C5" 64)
        if !heldC || !ctlOk then
          liftIO (IO.println s!"NR|NR5|setup|gate-c={if heldC then "1" else "0"}|control={if ctlOk then "1" else "0"}")
        else
          -- The default loop is stopped and restarted; B registers on the reused low-12 slot.
          liftIO Runtime.Io.releaseDriver
          liftIO Runtime.Io.stop
          let restart ← liftIO npUvRunNowait
          liftIO Runtime.Io.takeover
          let cB ← Runtime.Io.connect (Runtime.loopback port) 5000
          liftIO (Runtime.Io.recvRaw cB 64 (mk "B"))
          let _ ← liftIO (nrGateArmOpaque 1 2)
          let _ ← liftIO (nrPeerWrite 2 0 "B5")
          let heldB ← liftIO (driveGateOpaque 1 64)
          if !heldB then
            liftIO (IO.println s!"NR|NR5|setup|restart={restart}|gate-b=0")
          else
            liftIO (IO.println s!"NR|NR5|event=restart|value={restart}")
            -- The sole When: replay A's complete event record unchanged.
            let _ ← liftIO (nrGateRelease2 0)
            let _ ← liftIO (nrGateArmTake 0)
            for _ in List.range 4 do
              let _ ← liftIO (Runtime.Io.driveOnce false)
              pure ()
            let xs ← liftIO log.get
            let bAny := countPrefix xs "delivery|ticket=B|"
            let bA := countLog xs "delivery|ticket=B|payload=A5"
            liftIO (IO.println s!"NR|NR5|event=then|b-delivery={if bAny == 0 then "none" else toString bAny}|b-a={bA}")
            -- Choreography after the Then: replay B's held record unchanged.
            let _ ← liftIO (nrGateRelease2 1)
            let _ ← liftIO (nrGateArmTake 1)
            let _ ← liftIO (driveLogOpaque log "delivery|ticket=B|payload=B5" 64)
            let ys ← liftIO log.get
            liftIO (IO.println s!"NR|NR5|event=post|b-exact={countLog ys "delivery|ticket=B|payload=B5"}|b-a={countLog ys "delivery|ticket=B|payload=A5"}")
    let _ ← Runtime.run e prog
    for l in (← log.get) do IO.println s!"NR|NR5|{l}"
    Runtime.Io.stop
    return 0

private def nr8Timeout : IO UInt32 := do
  match ← startDefaultPeer with
  | none => IO.println "NR|NR8-timeout|setup|peer=0"; return 2
  | some port =>
    let held ← IO.mkRef (none : Option (IO Unit))
    let aHits ← IO.mkRef (0 : Nat)
    let bRef ← IO.mkRef "none"
    let ctlRef ← IO.mkRef "none"
    let e ← Sched.Executor.new LeanIn.Task.Item 256 1
    let prog : LeanIn.Task.EAsync IO.Error Unit := do
      let c ← Runtime.Io.connect (Runtime.loopback port) 5000
      let aResume : Option (Except IO.Error (Option ByteArray)) → IO Unit :=
        fun _ => aHits.modify (· + 1)
      let bResume : Except IO.Error (Option ByteArray) → IO Unit :=
        fun r => bRef.set (recText r)
      liftIO (Runtime.Io.recvTimeoutRaw c
        (fun _d _cancel fire => held.set (some fire))
        (0 : Std.Time.Millisecond.Offset) 64 aResume)
      liftIO (Runtime.Io.recvRaw c 64 bResume)
      -- Given: a disposable C read delivers its exact control payload through the same gate and
      -- callback detector.
      let cc ← Runtime.Io.connect (Runtime.loopback port) 5000
      liftIO (Runtime.Io.recvRaw cc 64 (fun r => ctlRef.set (recText r)))
      let _ ← liftIO (nrGateArmOpaque 0 2)
      let _ ← liftIO (nrPeerWrite 1 0 "NR8-control")
      let heldC ← liftIO (driveGateOpaque 0 64)
      let _ ← liftIO (nrGateRelease2 0)
      let _ ← liftIO (nrGateArmTake 0)
      let ctlOk ← liftIO (driveRef ctlRef "NR8-control" 64)
      if !heldC || !ctlOk then
        liftIO (IO.println s!"NR|NR8-timeout|setup|gate-c={if heldC then "1" else "0"}|control={if ctlOk then "1" else "0"}")
      else
        -- Given: B's exact payload is staged on the default-context connection, and the gate holds
        -- B's complete original record while capturing its exact payload, before the deadline.
        let _ ← liftIO (nrGateArmOpaque 1 2)
        let _ ← liftIO (nrPeerWrite 0 0 "B8")
        let heldB ← liftIO (driveGateOpaque 1 64)
        if !heldB then
          liftIO (IO.println "NR|NR8-timeout|setup|gate-b=0")
        else
          -- Given: the gate's saved capture holds B's exact payload before the deadline. The observer
          -- records it only after validating saved-valid, the exact length and the exact bytes; a
          -- failed capture is setup and the deadline When is withheld.
          let capOk ← liftIO (nrGateCaptureObserve 1 2 "4238")
          if capOk == 0 then
            liftIO (IO.println "NR|NR8-timeout|setup|b-capture=0")
          else
            -- Given: the default context still holds a live ticketed registration after B's record is held.
            let liveIO : IO (Except IO.Error Bool) :=
              try pure (.ok (← nrRawCtxLiveT 0)) catch e => pure (.error e)
            let live ← liftIO liveIO
            match live with
            | .ok true =>
              liftIO (IO.println "NR|NR8-timeout|event=given|live-kind=ok|live-value=true")
              -- The sole When: fire A's retained deadline callback once.
              match ← liftIO held.get with
              | some fire =>
                liftIO (IO.println "NR|NR8-timeout|event=when|action=fire-deadline|count=1")
                liftIO fire
                for _ in List.range 4 do
                  let _ ← liftIO (Runtime.Io.driveOnce false)
                  pure ()
                let hits ← liftIO aHits.get
                let liveNow ← liftIO (nrRawCtxLiveT 0)
                let b ← liftIO bRef.get
                let ctl ← liftIO ctlRef.get
                liftIO (IO.println s!"NR|NR8-timeout|timeouts={hits}|b-live={liveNow}|b-delivery={b}|control={ctl}")
                -- Choreography after the Then: release B's held original record unchanged.
                let _ ← liftIO (nrGateRelease2 1)
                let _ ← liftIO (nrGateArmTake 1)
                let bExact ← liftIO (driveRef bRef "B8" 64)
                liftIO (IO.println s!"NR|NR8-timeout|event=post|b-exact={if bExact then "1" else "0"}")
              | none => liftIO (IO.println "NR|NR8-timeout|setup|deadline=0")
            | .ok false =>
              liftIO (IO.println "NR|NR8-timeout|setup|live-kind=ok|live-value=false")
            | .error _ =>
              liftIO (IO.println "NR|NR8-timeout|setup|live-kind=error|live-value=absent")
    let _ ← Runtime.run e prog
    Runtime.Io.stop
    return 0

private def nr6 : IO UInt32 := do
  match ← startPeer with
  | none => IO.println "NR|NR6|setup|peer=0"; return 2
  | some port =>
    let log ← IO.mkRef ([] : List String)
    let mk (ticket : String) : Except IO.Error (Option ByteArray) → IO Unit :=
      fun r => log.modify (fun xs => xs ++ [s!"delivery|ticket={ticket}|payload={recText r}"])
    let e ← Sched.Executor.new LeanIn.Task.Item 256 1
    let prog : LeanIn.Task.EAsync IO.Error Unit := do
      -- Given: A registers; its complete event record and exact A6 payload are held before B registers.
      let cA ← Runtime.Io.connect (Runtime.loopback port) 5000
      liftIO (Runtime.Io.recvRaw cA 64 (mk "A"))
      let _ ← liftIO (nrGateArmOpaque 0 2)
      let _ ← liftIO (nrPeerWrite 0 0 "A6")
      let heldA ← liftIO (driveGateOpaque 0 64)
      if !heldA then
        liftIO (IO.println "NR|NR6|setup|gate-a=0")
      else
        -- Given: a disposable C read through the same gate and detector.
        let cC ← Runtime.Io.connect (Runtime.loopback port) 5000
        liftIO (Runtime.Io.recvRaw cC 64 (mk "C"))
        let _ ← liftIO (nrGateArmOpaque 1 2)
        let _ ← liftIO (nrPeerWrite 1 0 "C6")
        let heldC ← liftIO (driveGateOpaque 1 64)
        let _ ← liftIO (nrGateRelease2 1)
        let _ ← liftIO (nrGateArmTake 1)
        let ctlOk ← liftIO (driveLogOpaque log "delivery|ticket=C|payload=C6" 64)
        if !heldC || !ctlOk then
          liftIO (IO.println s!"NR|NR6|setup|gate-c={if heldC then "1" else "0"}|control={if ctlOk then "1" else "0"}")
        else
          -- Given: B registers on the same connection, context, slot and operation; its event is held.
          liftIO (Runtime.Io.recvRaw cA 64 (mk "B"))
          let _ ← liftIO (nrGateArmOpaque 1 2)
          let _ ← liftIO (nrPeerWrite 0 0 "B6")
          let heldB ← liftIO (driveGateOpaque 1 64)
          if !heldB then
            liftIO (IO.println "NR|NR6|setup|gate-b=0")
          else
            -- The sole When: replay A's complete event record unchanged.
            let _ ← liftIO (nrGateRelease2 0)
            let _ ← liftIO (nrGateArmTake 0)
            for _ in List.range 4 do
              let _ ← liftIO (Runtime.Io.driveOnce false)
              pure ()
            let xs ← liftIO log.get
            let aExact := countLog xs "delivery|ticket=A|payload=A6"
            let bAny := countPrefix xs "delivery|ticket=B|"
            liftIO (IO.println s!"NR|NR6|event=then|a-exact={aExact}|b-delivery={if bAny == 0 then "none" else toString bAny}")
            -- Choreography after the Then: replay B's held record unchanged.
            let _ ← liftIO (nrGateRelease2 1)
            let _ ← liftIO (nrGateArmTake 1)
            let _ ← liftIO (driveLogOpaque log "delivery|ticket=B|payload=B6" 64)
            let ys ← liftIO log.get
            liftIO (IO.println s!"NR|NR6|event=post|b-exact={countLog ys "delivery|ticket=B|payload=B6"}|b-joined={countLog ys "delivery|ticket=B|payload=A6B6"}|b-a6={countLog ys "delivery|ticket=B|payload=A6"}")
    let _ ← Runtime.run e prog
    for l in (← log.get) do IO.println s!"NR|NR6|{l}"
    Runtime.Io.stop
    return 0

private partial def driveUntilGateHeld (slot : UInt32) (fuel : Nat) : IO Bool := do
  if (← nrGateHeld slot) != 0 then pure true
  else if fuel == 0 then pure false
  else
    let _ ← Runtime.Io.driveOnce false
    driveUntilGateHeld slot (fuel - 1)

private partial def driveUntilLogged (log : IO.Ref (List String)) (needle : String) (fuel : Nat) :
    IO Bool := do
  let xs ← log.get
  if xs.contains needle then pure true
  else if fuel == 0 then pure false
  else
    let _ ← Runtime.Io.driveOnce false
    driveUntilLogged log needle (fuel - 1)

private def nr7 : IO UInt32 := do
  match ← startDefaultPeer with
  | none => IO.println "NR|NR7|setup|peer=0"; return 2
  | some port =>
    let log ← IO.mkRef ([] : List String)
    let setupFailed ← IO.mkRef false
    let mk (ticket : String) : Except IO.Error Unit → IO Unit :=
      fun r => log.modify (fun xs => xs ++
        [s!"delivery|ticket={ticket}|result={match r with | .ok () => "ok" | .error _ => "error"}"])
    let e ← Sched.Executor.new LeanIn.Task.Item 256 1
    let prog : LeanIn.Task.EAsync IO.Error Unit := do
      -- Given: stage A's write on the target connection and hold its completion.
      let c ← Runtime.Io.connect (Runtime.loopback port) 5000
      liftIO (Runtime.Io.sendRaw c "A7".toUTF8 (mk "A"))
      let _ ← liftIO (nrGateArm2 0 3)
      let heldA ← liftIO (driveUntilGateHeld 0 12)
      -- Given: submit B's write on that same connection and hold B's own completion.
      liftIO (Runtime.Io.sendRaw c "B7".toUTF8 (mk "B"))
      let _ ← liftIO (nrGateArm2 1 3)
      let heldB ← liftIO (driveUntilGateHeld 1 12)
      if !heldA || !heldB then
        -- Both completion gates must be observed held before the control or the When.
        liftIO (setupFailed.set true)
        liftIO (IO.println s!"NR|NR7|setup|gate-a={if heldA then "1" else "0"}|gate-b={if heldB then "1" else "0"}")
      else
        -- Given: a disposable write on its own connection and peer completes and is observed.
        let c2 ← Runtime.Io.connect (Runtime.loopback port) 5000
        liftIO (Runtime.Io.sendRaw c2 "C7".toUTF8 (mk "Ctrl"))
        let controlObserved ← liftIO (driveUntilLogged log "delivery|ticket=Ctrl|result=ok" 12)
        if !controlObserved then
          -- The affirmative control never completed within the setup bound: no When, no red.
          liftIO (setupFailed.set true)
          liftIO (IO.println "NR|NR7|setup|control=missing")
        else
          -- The sole When: release A's held completion exactly once.
          let _ ← liftIO (nrGateRelease2 0)
          let _ ← liftIO (Runtime.Io.driveOnce false)
          -- Then, first: B must still be pending.
          let xs ← liftIO log.get
          let pending := (xs.filter (fun l => l == "delivery|ticket=B|result=ok")).length
          liftIO (IO.println s!"NR|NR7|event=b-pending|count={pending}")
          -- Fixture choreography: release B's own completion.
          let _ ← liftIO (nrGateRelease2 1)
          for _ in List.range 4 do
            let _ ← liftIO (Runtime.Io.driveOnce false)
            pure ()
          let _ ← liftIO (nrPeerDrain 0)
          pure ()
    let _ ← Runtime.run e prog
    for l in (← log.get) do IO.println s!"NR|NR7|{l}"
    let failed ← setupFailed.get
    Runtime.Io.stop
    return (if failed then (2 : UInt32) else 0)

private def nr9 : IO UInt32 := do
  match ← startDefaultPeer with
  | none => IO.println "NR|NR9|setup|peer=0"; return 2
  | some port =>
    let log ← IO.mkRef ([] : List String)
    let aRef ← IO.mkRef false
    let e ← Sched.Executor.new LeanIn.Task.Item 256 1
    let prog : LeanIn.Task.EAsync IO.Error Unit := do
      let _ ← liftIO (npUvCtxRunNowait 0)  -- create the default loop and its raw registry
      -- Given: a one-registration live-state ticketed control proves the detector reads true.
      let _ ← liftIO (nrRawCtxRegisterT 0 3000 1 0x51A7 (fun _ => pure ()))
      let ctlLive ← liftIO (nrRawCtxLiveT 0)
      let _ ← liftIO (nrRawCtxTakeT 0 3000 1 0x51A7)
      -- Given: the scenario connection; A's submission is refused and B is the sole replacement.
      let c ← Runtime.Io.connect (Runtime.loopback port) 5000
      let _ ← liftIO (nrNr9Arm (fun r =>
        log.modify (fun xs => xs ++ [s!"delivery|ticket=B|payload={recText r}"])))
      let aResume : Except IO.Error (Option ByteArray) → IO Unit := fun r => do
        aRef.set (match r with | .error _ => true | _ => false)
        log.modify (fun xs => xs ++ [s!"delivery|ticket=A|payload={recText r}"])
      -- A's submission is staged and held by the wrapper on its own thread.
      let aTask ← liftIO (IO.asTask (Runtime.Io.recvRaw c 64 aResume) _root_.Task.Priority.dedicated)
      let _ ← liftIO nrNr9WaitStaged
      -- The sole When: release A's refused submission; its normal caller path performs the rollback.
      let _ ← liftIO nrNr9Release
      let _ ← liftIO (IO.wait aTask)
      let aRefused ← liftIO aRef.get
      let live ← liftIO (nrRawCtxLiveT 0)
      liftIO (IO.println s!"NR|NR9|event=result|a-refused={if aRefused then "1" else "0"}|b-live={if live then "true" else "false"}|control-live={if ctlLive then "true" else "false"}")
      pure ()
    let _ ← Runtime.run e prog
    for l in (← log.get) do IO.println s!"NR|NR9|{l}"
    Runtime.Io.stop
    return 0

private def nr8Cancel : IO UInt32 := do
  match ← startDefaultPeer with
  | none => IO.println "NR|NR8-cancel|setup|peer=0"; return 2
  | some port =>
    let log ← IO.mkRef ([] : List String)
    let aCancelRef ← IO.mkRef (none : Option LeanIn.Task.Cancel)
    let aFireRef ← IO.mkRef (none : Option (IO Unit))
    let aCanceled ← IO.mkRef false
    let ctlFire ← IO.mkRef (none : Option (IO Unit))
    let e ← Sched.Executor.new LeanIn.Task.Item 256 1
    let prog : LeanIn.Task.EAsync IO.Error Unit := do
      -- Given: A's deadline read is registered and its scheduled callback retained, not run.
      let ca ← Runtime.Io.connect (Runtime.loopback port) 5000
      let aResume : Option (Except IO.Error (Option ByteArray)) → IO Unit := fun r => do
        let text := match r with
          | none => "timeout"
          | some (.ok (some b)) =>
            (match String.fromUTF8? b with
             | some s => if s.isEmpty then "<empty>" else s
             | none => "invalid")
          | some (.ok none) => "eof"
          | some (.error _) => "error"
        log.modify (fun xs => xs ++ [s!"delivery|ticket=A|payload={text}"])
      liftIO (Runtime.Io.recvTimeoutRaw ca
        (fun _d cancel fire => do
          aCancelRef.set (some cancel)
          aFireRef.set (some fire))
        (600000 : Std.Time.Millisecond.Offset) 64 aResume)
      -- Given: deliver A's matching read result first, so A wins and only its timer is canceled.
      let _ ← liftIO (nrPeerWrite 0 0 "A-cancel")
      for _ in List.range 6 do
        let _ ← liftIO (Runtime.Io.driveOnce false)
        pure ()
      match ← liftIO aCancelRef.get with
      | some cancel =>
          let set ← liftIO (BaseIO.toIO cancel.isSet)
          liftIO (aCanceled.set set)
      | none => pure ()
      -- Given: B registers afterwards under the same context/key.
      let bResume : Except IO.Error (Option ByteArray) → IO Unit := fun r =>
        log.modify (fun xs => xs ++ [s!"delivery|ticket=B|payload={recText r}"])
      liftIO (Runtime.Io.recvRaw ca 64 bResume)
      -- Given: a disposable uncanceled timer proves the timer detector observes one fired callback.
      let ct ← Runtime.Io.connect (Runtime.loopback port) 5000
      liftIO (Runtime.Io.recvTimeoutRaw ct
        (fun _d _cancel fire => ctlFire.set (some fire))
        (0 : Std.Time.Millisecond.Offset) 64 (fun r => do
          let text := match r with
            | none => "timeout"
            | some _ => "read"
          log.modify (fun xs => xs ++ [s!"delivery|ticket=CTL-timer|payload={text}"])))
      match ← liftIO ctlFire.get with
      | some fire => liftIO fire
      | none => pure ()
      -- Given: a separate matching completion proves the ticket/payload detector records one result.
      let cm ← Runtime.Io.connect (Runtime.loopback port) 5000
      liftIO (Runtime.Io.recvRaw cm 64 (fun r =>
        log.modify (fun xs => xs ++ [s!"delivery|ticket=CTL-match|payload={recText r}"])))
      let _ ← liftIO (nrPeerWrite 2 0 "C-match")
      for _ in List.range 4 do
        let _ ← liftIO (Runtime.Io.driveOnce false)
        pure ()
      -- The sole When: deliver B's matching completion once.
      let _ ← liftIO (nrPeerWrite 0 0 "B-cancel")
      for _ in List.range 6 do
        let _ ← liftIO (Runtime.Io.driveOnce false)
        pure ()
      let aC ← liftIO aCanceled.get
      liftIO (IO.println s!"NR|NR8-cancel|event=result|a-cancel-set={if aC then "1" else "0"}")
      pure ()
    let _ ← Runtime.run e prog
    for l in (← log.get) do IO.println s!"NR|NR8-cancel|{l}"
    Runtime.Io.stop
    return 0

private structure NR29Obs where
  failed       : Bool := false
  controlArmed : Bool := false
  staged       : Bool := false
  thenReady    : Bool := false
  closed       : Bool := false
  ctlTimeouts  : Nat := 0
  ctlOther     : Nat := 0
  ctlAt        : Option Nat := none
  ctlMarkerAt  : Option Nat := none
  aTimeouts    : Nat := 0
  aOther       : Nat := 0
  aAt          : Option Nat := none
  aMarkerAt    : Option Nat := none
  bTimeouts    : Nat := 0
  bOther       : Nat := 0
  bAt          : Option Nat := none
  bMarkerAt    : Option Nat := none
deriving Inhabited

-- The detector shared by the control, A and B. It records the public result label and the virtual instant read
-- through the public harness clock; only the `resume-none` result, the raw API's timeout sentinel, is the
-- observation, and any other result is setup evidence. Once the post-Then control has been recorded, teardown
-- callbacks are ignored.
private def nr29Detector (hc : Runtime.HarnessClock) (st : Std.Mutex NR29Obs) (cv : Std.Condvar)
    (who : String) : Option (Except IO.Error (Option ByteArray)) → IO Unit :=
  fun r => do
    let now ← Runtime.HarnessClock.now hc
    let result := match r with
      | none                => "resume-none"
      | some (.ok (some _)) => "resume-read"
      | some (.ok none)     => "resume-eof"
      | some (.error _)     => "resume-error"
    let timeout := result == "resume-none"
    let keep ← st.atomically do
      let s ← get
      if s.closed then
        return false
      else
        let s :=
          if who == "CTL" then
            { s with
                ctlTimeouts := s.ctlTimeouts + (if timeout then 1 else 0),
                ctlOther := s.ctlOther + (if timeout then 0 else 1),
                ctlAt := if timeout then some now else s.ctlAt }
          else if who == "A" then
            { s with
                aTimeouts := s.aTimeouts + (if timeout then 1 else 0),
                aOther := s.aOther + (if timeout then 0 else 1),
                aAt := if timeout then some now else s.aAt }
          else
            { s with
                bTimeouts := s.bTimeouts + (if timeout then 1 else 0),
                bOther := s.bOther + (if timeout then 0 else 1),
                bAt := if timeout then some now else s.bAt }
        set s
        cv.notifyAll
        return true
    if keep then IO.println s!"NR|NR29|cb|who={who}|result={result}|at={now}" else pure ()

private def nr29Fail (st : Std.Mutex NR29Obs) (cv : Std.Condvar) (why : String) : IO Unit := do
  st.atomically do
    let s ← get
    set { s with failed := true }
    cv.notifyAll
  IO.println s!"NR|NR29|setup|{why}"

-- The separate client actor's park: a mutex-guarded predicate under the same condvar the carrier notifies.
private def nr29Await (st : Std.Mutex NR29Obs) (cv : Std.Condvar) (want : NR29Obs → Bool) : IO Unit :=
  st.atomicallyOnce cv
    (pred := do return want (← get))
    (k := do pure ())

-- The carrier root: one ordinary, unpinned Conn carries both bounded reads, a second same-carrier Conn carries
-- the single-stall control, and the peer stays open and silent throughout.
private def nr29Prog (hc : Runtime.HarnessClock) (st : Std.Mutex NR29Obs) (cv : Std.Condvar)
    (port : UInt16) : LeanIn.Task.EAsync IO.Error Unit := do
  let clock := Runtime.HarnessClock.clock hc
  let push ← LeanIn.Task.EAsync.ofAsync (ε := IO.Error) LeanIn.Task.Async.resumeShared
  let c ← try
      Runtime.Io.connect (Runtime.loopback port) 5000
    catch _ => do
      liftIO (nr29Fail st cv "connect|client")
      throw (IO.userError "NR29 setup: client connect")
  let cc ← try
      Runtime.Io.connect (Runtime.loopback port) 5000
    catch _ => do
      liftIO (nr29Fail st cv "connect|control")
      throw (IO.userError "NR29 setup: control connect")
  -- Given: the control marker installs the harness reading on this carrier's wheel before the bounded-stall
  -- insertion reads it; both deadlines are the same relative offset from the same virtual instant.
  let controlCell ← liftIO (LeanIn.Task.Join.new : IO (LeanIn.Task.Join Unit))
  let controlWaitCancel ← liftIO LeanIn.Task.Cancel.new
  let controlTimerCancel ← liftIO LeanIn.Task.Cancel.new
  let controlFire : IO Unit := do
    let now ← Runtime.HarnessClock.now hc
    st.atomically do
      let s ← get
      set { s with ctlMarkerAt := some now }
      cv.notifyAll
    IO.println s!"NR|NR29|marker|phase=control|at={now}"
    LeanIn.Task.Join.resolveFirst controlCell push ()
  liftIO (clock.schedule (100 : Std.Time.Millisecond.Offset) controlTimerCancel controlFire)
  liftIO (Runtime.Io.recvStallRaw cc (100 : Std.Time.Millisecond.Offset) 64
    (nr29Detector hc st cv "CTL"))
  liftIO (st.atomically do modify (fun s => { s with controlArmed := true }); cv.notifyAll)
  let _ ← LeanIn.Task.EAsync.ofAsync (ε := IO.Error)
    (LeanIn.Task.Async.await (show LeanIn.Task.Task Unit from ⟨controlCell, controlWaitCancel⟩))
  let s1 ← liftIO (st.atomically do pure (← get))
  let tC ← liftIO (Runtime.HarnessClock.now hc)
  unless s1.ctlTimeouts == 1 && s1.ctlOther == 0 && s1.ctlAt == some tC
      && s1.ctlMarkerAt == some tC do
    liftIO (nr29Fail st cv s!"control|timeouts={s1.ctlTimeouts}|other={s1.ctlOther}")
    throw (IO.userError "NR29 setup: the single-stall control did not time out once at tC")
  liftIO (IO.println s!"NR|NR29|event=given|phase=control|at={tC}")
  -- Given: A and B submit sequentially on the exact same Conn while the peer stays silent. Each public call
  -- must return with its callback still unset; an inline refusal is an error callback and therefore setup.
  liftIO (Runtime.Io.recvStallRaw c (10 : Std.Time.Millisecond.Offset) 64
    (nr29Detector hc st cv "A"))
  let sa ← liftIO (st.atomically do pure (← get))
  unless sa.aTimeouts == 0 && sa.aOther == 0 do
    liftIO (nr29Fail st cv s!"a-before|timeouts={sa.aTimeouts}|other={sa.aOther}")
    throw (IO.userError "NR29 setup: A callback fired before its deadline")
  liftIO (Runtime.Io.recvStallRaw c (20 : Std.Time.Millisecond.Offset) 64
    (nr29Detector hc st cv "B"))
  let sb ← liftIO (st.atomically do pure (← get))
  unless sb.bTimeouts == 0 && sb.bOther == 0 do
    liftIO (nr29Fail st cv s!"b-before|timeouts={sb.bTimeouts}|other={sb.bOther}")
    throw (IO.userError "NR29 setup: B callback fired before its deadline")
  -- Given: public owner-wheel markers at +10ms and +20ms from the held instant. They are phase barriers, not
  -- assertions about any ticket or map state.
  let aCell ← liftIO (LeanIn.Task.Join.new : IO (LeanIn.Task.Join Unit))
  let aWaitCancel ← liftIO LeanIn.Task.Cancel.new
  let aTimerCancel ← liftIO LeanIn.Task.Cancel.new
  let aFire : IO Unit := do
    let now ← Runtime.HarnessClock.now hc
    st.atomically do
      let s ← get
      set { s with aMarkerAt := some now }
      cv.notifyAll
    IO.println s!"NR|NR29|marker|phase=tA|at={now}"
    LeanIn.Task.Join.resolveFirst aCell push ()
  let bCell ← liftIO (LeanIn.Task.Join.new : IO (LeanIn.Task.Join Unit))
  let bWaitCancel ← liftIO LeanIn.Task.Cancel.new
  let bTimerCancel ← liftIO LeanIn.Task.Cancel.new
  let bFire : IO Unit := do
    let now ← Runtime.HarnessClock.now hc
    st.atomically do
      let s ← get
      set { s with bMarkerAt := some now }
      cv.notifyAll
    IO.println s!"NR|NR29|marker|phase=tB|at={now}"
    LeanIn.Task.Join.resolveFirst bCell push ()
  liftIO (clock.schedule (10 : Std.Time.Millisecond.Offset) aTimerCancel aFire)
  liftIO (clock.schedule (20 : Std.Time.Millisecond.Offset) bTimerCancel bFire)
  liftIO (IO.println s!"NR|NR29|event=given|phase=staged|a-unset=1|b-unset=1|at={tC}")
  liftIO (st.atomically do modify (fun s => { s with staged := true }); cv.notifyAll)
  -- When: the separate actor's one advance to tA finished the owner sweep; its marker is the phase barrier.
  let _ ← LeanIn.Task.EAsync.ofAsync (ε := IO.Error)
    (LeanIn.Task.Async.await (show LeanIn.Task.Task Unit from ⟨aCell, aWaitCancel⟩))
  let s2 ← liftIO (st.atomically do pure (← get))
  let aAt := match s2.aAt with | some n => toString n | none => "none"
  let bAt := match s2.bAt with | some n => toString n | none => "none"
  let mkA := match s2.aMarkerAt with | some n => toString n | none => "none"
  liftIO (IO.println s!"NR|NR29|event=then|a-timeouts={s2.aTimeouts}|b-timeouts={s2.bTimeouts}|a-at={aAt}|b-at={bAt}|t-a={mkA}|t-c={tC}")
  liftIO (st.atomically do modify (fun s => { s with thenReady := true }); cv.notifyAll)
  -- Post-Then same-run control: advance to tB and require B's own timeout once through the same detector.
  let _ ← LeanIn.Task.EAsync.ofAsync (ε := IO.Error)
    (LeanIn.Task.Async.await (show LeanIn.Task.Task Unit from ⟨bCell, bWaitCancel⟩))
  let s3 ← liftIO (st.atomically do pure (← get))
  let bAt2 := match s3.bAt with | some n => toString n | none => "none"
  let mkB := match s3.bMarkerAt with | some n => toString n | none => "none"
  liftIO (st.atomically do modify (fun s => { s with closed := true }); cv.notifyAll)
  liftIO (IO.println s!"NR|NR29|event=post|b-timeouts={s3.bTimeouts}|b-at={bAt2}|t-b={mkB}")
  -- Cleanup: close both connections best-effort; the carrier's own teardown then stops and frees the loop,
  -- releasing any registration the slot-keyed map left unresolved.
  liftIO (try Runtime.Io.close c catch _ => pure ())
  liftIO (try Runtime.Io.close cc catch _ => pure ())
  pure ()

private def nr29 : IO UInt32 := do
  match ← startPeer with
  | none => IO.println "NR|NR29|setup|peer=0"; return 2
  | some port =>
    let hc ← Runtime.HarnessClock.new
    let st ← Std.Mutex.new ({} : NR29Obs)
    let cv ← Std.Condvar.new
    let e ← Sched.Executor.new LeanIn.Task.Item 256 1
    let carrier ← IO.asTask (do
      let out ← try
          let r ← Runtime.runCarriersWait e 1 (nr29Prog hc st cv port)
          pure (some r.2)
        catch _ => do
          st.atomically do modify (fun s => { s with failed := true }); cv.notifyAll
          IO.println "NR|NR29|setup|carrier"
          pure (none : Option (Except IO.Error Unit))
      return out) _root_.Task.Priority.dedicated
    -- Setup: the control marker advance.
    nr29Await st cv (fun s => s.controlArmed || s.failed)
    let s1 ← st.atomically do pure (← get)
    if s1.failed then
      let _ ← IO.wait carrier
      return 2
    let adv1 ← Runtime.HarnessClock.advance hc
    IO.println s!"NR|NR29|event=advance|phase=control|ok={if adv1 then 1 else 0}"
    if !adv1 then
      IO.println "NR|NR29|setup|advance|phase=control|ok=0"
      return 2
    -- The sole When: one public advance from tC to the earliest pending marker, exactly tA.
    nr29Await st cv (fun s => s.staged || s.failed)
    let s2 ← st.atomically do pure (← get)
    if s2.failed then
      let _ ← IO.wait carrier
      return 2
    IO.println "NR|NR29|event=when|action=advance|to=tA|count=1"
    let adv2 ← Runtime.HarnessClock.advance hc
    if !adv2 then
      IO.println "NR|NR29|setup|advance|phase=tA|ok=0"
      return 2
    -- Post-Then control: one more public advance to tB.
    nr29Await st cv (fun s => s.thenReady || s.failed)
    let s3 ← st.atomically do pure (← get)
    if s3.failed then
      let _ ← IO.wait carrier
      return 2
    let adv3 ← Runtime.HarnessClock.advance hc
    IO.println s!"NR|NR29|event=advance|phase=tB|ok={if adv3 then 1 else 0}"
    if !adv3 then
      IO.println "NR|NR29|setup|advance|phase=tB|ok=0"
      return 2
    let out ← IO.wait carrier
    match out with
    | Except.ok (some (Except.ok ())) => return 0
    | _ => return 2

/-- How the awaited signal result prints: the untyped source resolves `Int` as `legacy:<signum>`;
the typed source resolves `Except IO.Error Int` as `ok:<signum>` or `error:<message>`. The same
viewer is used for the successful control and the target cell, so neither rewrites the other's
result shape. -/
private class SignalResultText (α : Type) where
  signalText : α → String

private instance : SignalResultText Int where
  signalText n := s!"legacy:{n}"

private instance : SignalResultText (Except IO.Error Int) where
  signalText
    | .ok n => s!"ok:{n}"
    | .error e => s!"error:{toString e}"
private def nrSigDiag (target : Bool) (event : String) : IO Unit := do
  let phase := if target then "T" else "C"
  let out ← IO.getStdout
  out.putStrLn s!"NRDIAG|phase={phase}|event={event}"
  out.flush



private def signalStateParts (v : UInt32) : Nat × Nat × Nat :=
  let n := v.toNat
  (n % 256, (n / 256) % 256, (n / 65536) % 2)

/-- The NR30 target's setup counts: the two legacy fields plus the loop-init bracket counters and
unexpected-init counter packed as 3-bit saturating fields above bit 16. -/
private structure Nr30State where
  initCalls : Nat
  startCalls : Nat
  initReal : Nat
  loopInitCalls : Nat
  loopInitReal : Nat
  loopChildInitCalls : Nat
  loopChildInitReal : Nat
  unexpectedInitCalls : Nat

private def nr30Field (n shift : Nat) : Nat := (n / (2 ^ shift)) % 8

private def nr30StateParts (v : UInt32) : Nr30State :=
  let n := v.toNat
  { initCalls := n % 256,
    startCalls := (n / 256) % 256,
    initReal := (n / 65536) % 2,
    loopInitCalls := nr30Field n 17,
    loopInitReal := nr30Field n 20,
    loopChildInitCalls := nr30Field n 23,
    loopChildInitReal := nr30Field n 26,
    unexpectedInitCalls := nr30Field n 29 }

/-- The public task-cell value one phase captured after its read barrier and before teardown. -/
private structure SigCapture where
  /-- `none/pending` when the cell was still unresolved at capture, otherwise the formatted value. -/
  signal : String
  /-- The local read completion that served as the phase's non-clock dispatch barrier. -/
  barrier : String

/-- One phase's captured value, kept apart from its loop setup and cleanup status so a setup or
teardown failure is never read as a signal result. -/
private structure SigPhase where
  captured : Option SigCapture
  setup : String
  cleanup : String

/-- One phase's program: connect on the phase's registered loop, spawn one public
`Runtime.Leaf.awaitSignal` through `Task.Async.spawn`, register the read through
`Runtime.Io.recvOnRegistered`, and send the fixture's one dispatch byte from that registration
callback. The write is synchronous on this thread, so the peer byte is queued before the signal
task is taken and without reading any clock. The program captures the task cell through
`Task.Join.value?` once, before returning. Assertion is the shell's; this program only captures. -/
private def sigProbe (hooks : Runtime.Hooks) (port : UInt16) (pair : UInt32) (target : Bool) :
    LeanIn.Task.EAsync IO.Error SigCapture := do
  liftIO (nrSigDiag target "sigProbe-enter")
  let c ← Runtime.Io.connect (Runtime.loopback port) 5000
  let t ← LeanIn.Task.EAsync.ofAsync
    (LeanIn.Task.Async.spawn (Runtime.Leaf.awaitSignal hooks .sigterm false))
  let onRegistered : IO Unit := do
    nrSigDiag target "read-registered"
    let sent ← nrSigPeerWrite pair "X"
    nrSigDiag target s!"peer-write|sent={sent}"
    unless sent == 1 do
      throw (IO.userError "signal setup: the synchronous fixture peer write did not send the full payload")
  liftIO (nrSigDiag target "recv-enter")
  let r ← Runtime.Io.recvOnRegistered c 64 onRegistered
  let recvResult := match r with
    | some _ => "some"
    | none => "none"
  liftIO (nrSigDiag target s!"recv-exit|result={recvResult}")
  match r with
  | some _ => liftIO (nrSigDiag target "recv-barrier-ok")
  | none => throw (.userError "signal setup: the local read barrier completed without data")
  liftIO (nrSigDiag target "snapshot-enter")
  let v ← liftIO (LeanIn.Task.Join.value? t.cell)
  let snapshotPresent := match v with
    | some _ => "yes"
    | none => "no"
  liftIO (nrSigDiag target s!"snapshot-exit|present={snapshotPresent}")
  if target then do
    liftIO (nrSigDiag target "signal-cleanup-enter")
    let cleanupResult : Except IO.Error Unit ← liftIO do
      try
        let _ ← nrSigCleanup
        pure (.ok ())
      catch e =>
        pure (.error e)
    match cleanupResult with
    | .ok _ => liftIO (nrSigDiag target "signal-cleanup-exit")
    | .error e => do
        liftIO (nrSigDiag target "signal-cleanup-error")
        throw e
  else pure ()
  let signal := match v with
    | none => "none/pending"
    | some x => SignalResultText.signalText x
  liftIO (nrSigDiag target "sigProbe-return")
  pure { signal := signal, barrier := "ok" }

/-- Run one NR30/NR31 phase on the calling thread: create a fresh public loop, owner-bind, bootstrap
and register it, run the public signal task on that registered loop, capture its cell before teardown,
and always release the same loop on this thread afterwards. -/
private def sigPhase (port : UInt16) (pair : UInt32) (target : Bool) : IO SigPhase := do
  let hc ← Runtime.HarnessClock.new
  let created ← try
      let lp ← Runtime.Io.CarrierLoop.newUnbound
      pure (some lp)
    catch _ => pure (none : Option Runtime.Io.CarrierLoop)
  match created with
  | none => do
      nrSigDiag target "phase-return"
      return { captured := none, setup := "newUnbound refused", cleanup := "none" }
  | some lp =>
    let out : Except String SigCapture ← try
        lp.bindOwner
        lp.bootstrap
        Runtime.Io.registerCarrierLoop lp
        let clock := Runtime.HarnessClock.clock hc
        let armCancel ← LeanIn.Task.Cancel.new
        clock.schedule (0 : Std.Time.Millisecond.Offset) armCancel (pure ())
        let e ← Sched.Executor.new LeanIn.Task.Item 256 1
        let hooks ← Runtime.Hooks.new
        let idle : IO Bool := do
          let advanced ← Runtime.HarnessClock.advance hc
          let drove ← Runtime.Io.driveOnce true
          pure (advanced || drove)
        nrSigDiag target "runWith-enter"
        let runResult ← Runtime.runWith e (Runtime.HarnessClock.now hc) idle
            (sigProbe hooks port pair target)
        nrSigDiag target "runWith-return"
        match runResult with
        | .ok c => pure (.ok c)
        | .error e => pure (.error (toString e))
      catch e => do
        nrSigDiag target "runWith-error"
        pure (.error (toString e))
    nrSigDiag target "phase-shutdown-enter"
    let cleanup ← try
        lp.shutdownAndFree
        nrSigDiag target "phase-shutdown-exit"
        pure "ok"
      catch e => do
        nrSigDiag target "phase-shutdown-error"
        pure (toString e)
    let captured := match out with
      | .ok c => some c
      | .error _ => none
    let setup := match out with
      | .ok _ => "ok"
      | .error m => m
    let result : SigPhase := { captured := captured, setup := setup, cleanup := cleanup }
    nrSigDiag target "phase-return"
    return result

/-- Run exactly one shell-selected NR30/NR31 child. The generated `main` passes the selector and
the internal `control` or `target` phase word; the C driver never receives the phase word, so each
child arms the existing mode it names and runs one public signal phase in its own fresh process.
Every record is labelled with the selector the shell passed. -/
private def nrSigPhaseCase (selName : String) (phase : String) : IO UInt32 := do
  match phase with
  | "control" => do
    match ← startSigPeer with
    | none => IO.println s!"NR|{selName}|setup|peer=0"; return 2
    | some port =>
      let _ ← nrSigArmControl
      let control ← sigPhase port 0 false
      let cState ← nrSigState
      let (ci, cs, cir) := signalStateParts cState
      match control.captured with
      | none =>
          IO.println s!"NR|{selName}|setup|control|setup={control.setup}|cleanup={control.cleanup}"
          return 2
      | some c =>
          if control.cleanup != "ok" then
            IO.println s!"NR|{selName}|setup|control|cleanup={control.cleanup}|result={c.signal}"
            return 2
          IO.println s!"NR|{selName}|control|result={c.signal}|barrier={c.barrier}|setup={control.setup}|cleanup={control.cleanup}|init={ci}|start={cs}|init-real={cir}"
          return 0
  | "target" => do
    match ← startSigPeer with
    | none => IO.println s!"NR|{selName}|setup|peer=0"; return 2
    | some port =>
      let _ ← nrSigArmTarget
      let target ← sigPhase port 1 true
      let tState ← nrSigState
      let (ti, ts, tir) := signalStateParts tState
      match target.captured with
      | none =>
          IO.println s!"NR|{selName}|setup|target|setup={target.setup}|cleanup={target.cleanup}"
          return 2
      | some t =>
          if target.cleanup != "ok" then
            IO.println s!"NR|{selName}|setup|target|cleanup={target.cleanup}|result={t.signal}"
            return 2
          IO.println s!"NR|{selName}|target|result={t.signal}|barrier={t.barrier}|setup={target.setup}|cleanup={target.cleanup}|init={ti}|start={ts}|init-real={tir}"
          return 0
  | _ =>
    IO.println s!"NR|{selName}|setup|phase={phase}"
    return 2

/-- The NR30 target: spawn one public `Runtime.Leaf.awaitSignal` waiter, take two ordered zero-offset
`Runtime.Time.sleep` continuations on the harness clock as cooperative barriers, and snapshot the outer
`Task.Join` exactly once. It connects to no peer and reads no barrier byte. -/
private def nr30SignalProbe (hooks : Runtime.Hooks) (clock : Runtime.Clock) :
    LeanIn.Task.EAsync IO.Error SigCapture := do
  let t ← LeanIn.Task.EAsync.ofAsync
    (LeanIn.Task.Async.spawn (Runtime.Leaf.awaitSignal hooks .sigterm false))
  let _ ← LeanIn.Task.EAsync.ofAsync
    (Runtime.Time.sleep clock (0 : Std.Time.Millisecond.Offset))
  let _ ← LeanIn.Task.EAsync.ofAsync
    (Runtime.Time.sleep clock (0 : Std.Time.Millisecond.Offset))
  let v ← liftIO (LeanIn.Task.Join.value? t.cell)
  -- The snapshot above is the authoritative result. nrSigCleanup closes the fixture-owned handle
  -- here, after the one snapshot and before the owner thread's shutdownAndFree, or delegates that
  -- closure when the runtime-ownership marker says the runtime reached the target start. The guard
  -- is the established init-real setup count only; start stays under test.
  let preState ← liftIO nrSigState
  let preParts := nr30StateParts preState
  if preParts.initReal == 1 then do
    let cleanupStatus ← liftIO nrSigCleanup
    if cleanupStatus != 1 then
      throw (IO.userError s!"signal fixture cleanup: nrSigCleanup returned status {cleanupStatus}, expected 1")
  else pure ()
  let signal := match v with
    | none => "none/pending"
    | some x => SignalResultText.signalText x
  pure { signal := signal, barrier := "ok" }

/-- Run the NR30 target phase on the calling thread: create a loop already bound to this carrier,
bootstrap and register it, drive the public waiter through the two-sleep cooperative sequence, capture
the outer Join once, and then release the same loop on this thread. -/
private def nr30TargetPhase : IO SigPhase := do
  let hc ← Runtime.HarnessClock.new
  let created ← try
      let lp ← Runtime.Io.CarrierLoop.new
      pure (some lp)
    catch _ => pure (none : Option Runtime.Io.CarrierLoop)
  match created with
  | none => do
      nrSigDiag true "phase-return"
      return { captured := none, setup := "CarrierLoop.new refused", cleanup := "none" }
  | some lp =>
    let out : Except String SigCapture ← try
        lp.bootstrap
        Runtime.Io.registerCarrierLoop lp
        let clock := Runtime.HarnessClock.clock hc
        let e ← Sched.Executor.new LeanIn.Task.Item 256 1
        let hooks ← Runtime.Hooks.new
        let idle : IO Bool := do
          let advanced ← Runtime.HarnessClock.advance hc
          let drove ← Runtime.Io.driveOnce true
          pure (advanced || drove)
        nrSigDiag true "runWith-enter"
        let runResult ← Runtime.runWith e (Runtime.HarnessClock.now hc) idle
            (nr30SignalProbe hooks clock)
        nrSigDiag true "runWith-return"
        match runResult with
        | .ok c => pure (.ok c)
        | .error e => pure (.error (toString e))
      catch e => do
        nrSigDiag true "runWith-error"
        pure (.error (toString e))
    nrSigDiag true "phase-shutdown-enter"
    let cleanup ← try
        lp.shutdownAndFree
        nrSigDiag true "phase-shutdown-exit"
        pure "ok"
      catch e => do
        nrSigDiag true "phase-shutdown-error"
        pure (toString e)
    let captured := match out with
      | .ok c => some c
      | .error _ => none
    let setup := match out with
      | .ok _ => "ok"
      | .error m => m
    let result : SigPhase := { captured := captured, setup := setup, cleanup := cleanup }
    nrSigDiag true "phase-return"
    return result

/-- Run the NR30 target child: arm the target fake, run one owner-bound carrier phase, and print the
single target record with the saved public result and the init-call setup counts. -/
private def nr30TargetCase (selName : String) : IO UInt32 := do
  let _ ← nrSigArmTarget
  let target ← nr30TargetPhase
  let tState ← nrSigState
  let st := nr30StateParts tState
  match target.captured with
  | none =>
      IO.println s!"NR|{selName}|setup|target|setup={target.setup}|cleanup={target.cleanup}"
      return 2
  | some t =>
      if target.cleanup != "ok" then
        IO.println s!"NR|{selName}|setup|target|cleanup={target.cleanup}|result={t.signal}"
        return 2
      IO.println s!"NR|{selName}|target|result={t.signal}|barrier={t.barrier}|setup={target.setup}|cleanup={target.cleanup}|init={st.initCalls}|start={st.startCalls}|init-real={st.initReal}|loop-init-calls={st.loopInitCalls}|loop-init-real={st.loopInitReal}|loop-child-init-calls={st.loopChildInitCalls}|loop-child-init-real={st.loopChildInitReal}|unexpected-init-calls={st.unexpectedInitCalls}"
      return 0

private def scenario (sel : String) : IO UInt32 :=
  match sel with
  | "NR1" => nr1
  | "NR5" => nr5
  | "NR6" => nr6
  | "NR7" => nr7
  | "NR8-timeout" => nr8Timeout
  | "NR8-cancel" => nr8Cancel
  | "NR9" => nr9
  | "NR29" => nr29
  | _ => nrRunNative sel

def main (args : List String) : IO UInt32 :=
  match args with
  | [s] => do
    let _ ← nrSetSelector s
    scenario s
  | [s, phase] =>
    match s with
    | "NR30" => do
      let _ ← nrSetSelector s
      match phase with
      | "target" => nr30TargetCase s
      | _ => nrSigPhaseCase s phase
    | "NR31" => do
      let _ ← nrSetSelector s
      nrSigPhaseCase s phase
    | _ => return 2
  | _ => return 2
LEAN
  bounded lake env lean --load-dynlib="$a4_loader_so" --stdin -c "$tmp/NR.c" <"$tmp/NR.lean" >"$tmp/lean.log" 2>&1 ||
    setup_error "the temporary client did not compile" "$(tail -n 40 "$tmp/lean.log")"
  [ -s "$tmp/NR.c" ] || setup_error "the temporary client produced no C output"
  grep -v 'LeanIn/Exe/Controls\.c\.o\.export' "$RSP" >"$tmp/link.rsp" ||
    setup_error "could not read the link response file: $RSP"
  bounded leanc -o "$tmp/client" "$tmp/NR.c" "$tmp/fixture.o" "@$tmp/link.rsp" \
    -Wl,--wrap=malloc -Wl,--wrap=calloc -Wl,--wrap=free \
    -Wl,--wrap=uv_async_init -Wl,--wrap=uv_async_send -Wl,--wrap=uv_loop_init \
    -Wl,--wrap=uv_signal_init -Wl,--wrap=uv_signal_start \
    -Wl,--wrap=uv_accept -Wl,--wrap=uv_run -Wl,--wrap=uv_mutex_unlock \
    -Wl,--wrap=uv_getaddrinfo -Wl,--wrap=uv_cancel \
    -Wl,--wrap=uv_freeaddrinfo -Wl,--wrap=np_uv_ctx_events -Wl,--wrap=np_uv_read_t \
    -Wl,--wrap=np_uv_ctx_events_ticketed -Wl,--wrap=np_uv_ctx_take_t \
    -Wl,--wrap=np_uv_ctx_take -Wl,--wrap=np_uv_events -Wl,--wrap=np_uv_take -Wl,--wrap=dup \
    -Wl,--wrap=pthread_cond_wait -Wl,--wrap=uv_cond_wait \
    >"$tmp/link.log" 2>&1 ||
    setup_error "the temporary client did not link" "$(tail -n 40 "$tmp/link.log")"
  [ -x "$tmp/client" ] || setup_error "the temporary client was not produced"
}

# run_native_client <selector> [internal phase...] — run the built client once and append its records.
# The record file accumulates so a shell-orchestrated scenario can validate one child before it
# launches the next one.
run_native_client() {
  local run_sel="$1"; shift
  bounded "$tmp/client" "$run_sel" "$@" >"$tmp/phase.records" 2>"$tmp/run.log"
  local code
  code=$?
  cat "$tmp/phase.records" >>"$records"
  if [ "$code" -eq 2 ]; then
    printf 'setup error: the client reported a setup failure for %s\n' "$run_sel" >&2
    {
      grep -F "NR|$run_sel|setup|" "$tmp/phase.records" || true
      grep -F "NRDIAG|" "$tmp/phase.records" || true
      tail -n 50 "$tmp/phase.records"
      tail -n 20 "$tmp/run.log"
    } >&2
    exit 2
  fi
  [ "$code" -eq 0 ] || setup_error "the client did not complete" "exit: $code" \
    "$(grep -F "NRDIAG|" "$tmp/phase.records" || true)" \
    "$(tail -n 20 "$tmp/run.log")" "$(tail -n 20 "$tmp/phase.records")"
}

# --- common record checks ------------------------------------------------------------------------
slot_ab_check() {
  local a b c r
  a="$(only 'event=lend|ctx=A|' 'context A lend')"
  r="$(only 'event=release|ctx=A|' 'context A release')"
  b="$(only 'event=lend|ctx=B|' 'context B lend')"
  need sa slot "$a" 'A lend'
  need sr slot "$r" 'A release'
  need sb slot "$b" 'B lend'
  eq 'the successor did not reuse A exact backing slot' "$sa" "$sb"
  eq 'A release was not on the slot it was lent' "$sa" "$sr"
  need afree value "$(only 'event=free-result|ctx=A|' 'A free result')" 'A free'
  eq 'A did not release completely' "$afree" "1"
}

check_nr_ctx_identity() {
  local c1 c2 c3 c4
  need c1 ctx "$1" 'run Given ctx'
  setup_positive 'run Given ctx' "$c1"
  need c2 ctx "$2" 'control ctx'
  setup_positive 'control ctx' "$c2"
  need c3 ctx "$3" 'stop Given ctx'
  setup_positive 'stop Given ctx' "$c3"
  need c4 ctx "$4" 'stale ctx'
  setup_positive 'stale ctx' "$c4"
  [ "$c1" = "$c2" ] && [ "$c1" = "$c3" ] && [ "$c1" = "$c4" ] ||
    setup_error "$sel: the run, control, stop, and stale records do not name the same ctx" \
      "run=$c1 control=$c2 stop=$c3 stale=$c4"
}

assert_native() {
  local rec v w x y z run_rec control_rec stop_rec stale_rec
  case "$sel" in
    NR2)
      then_text='NR2 Then: distinct raw key pairs keep distinct registrations'
      rec="$(only 'event=take|ctx=A|idx=1|op=0|' 'first pair take')"
      need v fun "$rec" 'first take'; need w first-fun "$(only 'event=expect|' 'expectation')" 'first-fun'
      eq 'the (1,0) registration was not returned under its own key' "$v" "$w"
      rec="$(only 'event=take|ctx=A|idx=0|op=4|' 'second pair take')"
      need v fun "$rec" 'second take'; need w second-fun "$(only 'event=expect|' 'expectation')" 'second-fun'
      eq 'the (0,4) registration was not returned under its own key' "$v" "$w"
      rec="$(only 'event=take|ctx=C|idx=2|op=0|' 'control take')"
      need v fun "$rec" 'control take'; need w control-fun "$(only 'event=expect|' 'expectation')" 'control-fun'
      eq 'the control registration was not returned' "$v" "$w"
      ;;
    NR3)
      then_text='NR3 Then: context identities are nonzero, monotone and not reused'
      rec="$(only 'event=ids|' 'identity record')"
      need v a-handle "$rec" 'A handle'; need w b-handle "$rec" 'B handle'
      need x a-slot "$rec" 'A slot'; need y b-slot "$rec" 'B slot'
      nat 'A handle' "$v"; nat 'B handle' "$w"
      gt0 'A handle' "$v"; gt0 'B handle' "$w"
      [ "$w" -gt "$v" ] || fail "$then_text" "B identity is not strictly greater: A=$v B=$w"
      eq 'the successor did not reuse the same backing slot' "$x" "$y"
      need v free "$rec" 'release'; eq 'A did not release completely' "$v" "1"
      ;;
    NR4a)
      then_text='NR4a Then: a stale ID cannot register raw state in its successor'
      v="$(only 'event=control|' 'control')"
      need w register "$v" 'control register'; eq 'the control registration was refused' "$w" "1"
      need w take-some "$v" 'control take'; eq 'the control take did not observe the registration' "$w" "1"
      rec="$(only 'event=b-after|' 'B after')"
      need w count "$rec" 'B count'; eq 'B raw count changed' "$w" "1"
      need w take-some "$rec" 'B take'; eq 'a stale registration was added to B' "$w" "0"
      ;;
    NR4b)
      then_text='NR4b Then: a stale ID cannot observe its successor raw count'
      rec="$(only 'event=counts|' 'counts')"
      need v b "$rec" 'B count'; need w control "$rec" 'control count'; need x stale "$rec" 'stale'
      eq 'the control count is not nonzero' "$w" "1"
      neq 'the stale query exposed B count' "$x" "$v"
      ;;
    NR4c)
      then_text='NR4c Then: a stale ID cannot take its successor raw result'
      v="$(only 'event=control|' 'control')"
      need w take-some "$v" 'control take'; eq 'the control take did not observe a result' "$w" "1"
      rec="$(only 'event=b-after|' 'B after')"
      need w stale-some "$rec" 'stale take'; eq 'the stale take returned a result' "$w" "0"
      need w some "$rec" 'B take'; eq 'B original registration was consumed' "$w" "1"
      need x fun "$rec" 'B fun'; need y fun "$(only 'event=b-original|' 'B original')" 'original fun'
      eq 'B readout did not return B original closure' "$x" "$y"
      ;;
    NR4d)
      then_text='NR4d Then: a stale ID cannot report its successor live'
      rec="$(only 'event=live|' 'live')"
      need v b "$rec" 'B live'; need w control "$rec" 'control live'; need x stale "$rec" 'stale'
      eq 'the control live reading is not true' "$w" "1"
      eq 'the stale query reported B live' "$x" "0"
      ;;
    NR10)
      then_text='NR10 Then: an off-owner native free of a nonzero first-driven context refuses'
      rec="$(only 'event=nr10|' 'nr10')"
      need v free-result "$rec" 'free result'; need w owner-tid "$rec" 'owner tid'; need x free-tid "$rec" 'free tid'
      neq 'the free was attempted by the same thread' "$w" "$x"
      eq 'the off-owner free did not refuse' "$v" "0"
      ;;
    NR12)
      then_text='NR12 Then: owner teardown waits for one admitted resolver use'
      # The disposable control free and the target owner free both return through one shared tagged
      # return-observer state keyed by (handle, tag). The control's recorded return is the positive
      # control for the target-key absence that the held-drain barrier reads from that same state.
      rec="$(only 'event=nr12-given|' 'given')"
      need v control-free "$rec" 'control free'
      eq 'the disposable control free did not return success' "$v" "1"
      need v control-release "$rec" 'control release'
      eq 'the control storage was not released exactly once' "$v" "1"
      need v control-return "$rec" 'control return'
      eq 'the shared tagged observer did not record the control return' "$v" "1"
      need v control-result "$rec" 'control result'
      eq 'the shared tagged observer recorded the wrong control result' "$v" "1"
      need v target-return-before "$rec" 'target return before'
      eq 'the shared tagged observer held a target return before the target free' "$v" "0"
      need v target-store "$rec" 'target store'
      need w control-store "$rec" 'control store'
      neq 'the target and disposable control share one storage identity' "$v" "$w"
      v="$(only 'event=nr12-wait|' 'wait')"
      need w drain-wait "$v" 'drain wait'
      eq 'owner free did not reach its sealed drain wait' "$w" "1"
      need w resolver-held-before "$v" 'resolver held'
      eq 'the admitted resolver was not still held at the barrier' "$w" "1"
      need w target-return-before "$v" 'target return before'
      eq 'the shared tagged observer recorded the target return before the drain' "$w" "0"
      need w target-release-before "$v" 'target release before'
      eq 'the target storage was released before the admitted use retired' "$w" "0"
      v="$(only 'event=nr12-result|' 'result')"
      need w free-result "$v" 'free result'
      eq 'the owner free did not complete after the drain' "$w" "1"
      need w target-release "$v" 'target release'
      eq 'the target storage was not released exactly once' "$w" "1"
      need w target-return "$v" 'target return'
      eq 'the shared tagged observer did not record the target return' "$w" "1"
      need w target-result "$v" 'target result'
      eq 'the shared tagged observer recorded the wrong target result' "$w" "1"
      v="$(only 'event=nr12-free|who=target|' 'target free record')"
      need w result "$v" 'target free result'
      eq 'the target owner free did not return success' "$w" "1"
      ;;
    NR13)
      then_text='NR13 Then: an active acceptors stale target ID routes no descriptor to the same-slot successor'
      v="$(only 'event=control-delivery|' 'control delivery')"
      need w evaccept "$v" 'control delivery'; eq 'the A to B control delivery was not observed' "$w" "1"
      rec="$(only 'event=successor|' 'successor')"
      need v b-slot "$rec" 'B slot'; need w c-slot "$rec" 'C slot'; need x free "$rec" 'B free'
      eq 'B and C did not reuse the exact same backing slot' "$v" "$w"
      eq 'B did not release completely' "$x" "1"
      rec="$(only 'event=sentinel|' 'sentinel')"
      need v evaccept "$rec" 'sentinel'; eq 'the stale target ID routed a descriptor to C' "$v" "0"
      ;;
    NR14a|NR14b)
      then_text="$sel Then: a stale ID cannot run a loop iteration on its successor"
      v="$(only 'event=control|' 'control')"
      need w read-events "$v" 'control read events'; eq 'the control detector saw no callback' "$w" "1"
      rec="$(only 'event=stale|' 'stale')"
      need w b-read-events "$rec" 'B read events'; eq 'the stale drive delivered B callback' "$w" "0"
      ;;
    NR14c)
      then_text='NR14c Then: a stale ID cannot wake its successor'
      v="$(only 'event=control|' 'control')"
      need w sends "$v" 'control sends'; eq 'the control wake was not observed' "$w" "1"
      rec="$(only 'event=stale|' 'stale')"
      need w sends "$rec" 'stale sends'; eq 'the stale wake reached B' "$w" "0"
      ;;
    NR14d)
      then_text='NR14d Then: a stale ID cannot install a signal watcher on its successor'
      v="$(only 'event=control|' 'control')"
      need w signals "$v" 'control signals'; eq 'the control watcher registration was not observed' "$w" "1"
      rec="$(only 'event=stale|' 'stale')"
      need w signals "$rec" 'stale signals'; eq 'the stale watcher was registered on B' "$w" "0"
      ;;
    NR14e)
      then_text='NR14e Then: a stale ID cannot consume its successor events'
      v="$(only 'event=readout|who=control|' 'control readout')"
      need w found "$v" 'control found'; eq 'the control event was not observed' "$w" "1"
      rec="$(only 'event=stale|' 'stale')"
      need w events "$rec" 'stale events'; eq 'the stale query drained B events' "$w" "0"
      rec="$(only 'event=readout|who=b|' 'B readout')"
      need w found "$rec" 'B found'; eq 'B sentinel event was not retained' "$w" "1"
      ;;
    NR14f)
      then_text='NR14f Then: a stale ID cannot stop its successor'
      v="$(only 'event=control|' 'control')"
      need w stop-drive "$v" 'control stop drive'; eq 'the control stop was not observed' "$w" "2"
      rec="$(only 'event=b-after|' 'B after')"
      need w run "$rec" 'B run'; need x read-events "$rec" 'B read events'
      gt0 'B callback count' "$x"
      neq 'B was stopped by the stale call' "$w" "2"
      ;;
    NR14g)
      then_text='NR14g Then: a stale ID cannot free its same-slot successor'
      v="$(only 'event=control|' 'control')"
      need w free-result "$v" 'control free'; eq 'the control free was not observed' "$w" "1"
      rec="$(only 'event=stale|' 'stale')"
      need w free-result "$rec" 'stale free'; eq 'the stale free released B instead of refusing' "$w" "0"
      ;;
    NR15a)
      then_text='NR15a Then: a stale acceptor ID cannot start a listener'
      v="$(only 'event=control|' 'control')"; need w port "$v" 'control port'; gt0 'control port' "$w"
      rec="$(only 'event=stale|' 'stale')"; need w port "$rec" 'stale port'; eq 'the stale call reported a bound port' "$w" "0"
      rec="$(only 'event=b-probe|' 'B probe')"; need w port "$rec" 'B probe'; gt0 'B probe port' "$w"
      ;;
    NR15b)
      then_text='NR15b Then: a stale acceptor ID cannot start an explicit-address listener'
      v="$(only 'event=control|' 'control')"; need w packed-len "$v" 'control packed'; eq 'the control bind was not observed' "$w" "7"
      rec="$(only 'event=stale|' 'stale')"; need w packed-len "$rec" 'stale packed'; eq 'the stale call returned a bound address' "$w" "0"
      rec="$(only 'event=b-probe|' 'B probe')"; need w port "$rec" 'B probe'; gt0 'B probe port' "$w"
      ;;
    NR15c)
      then_text='NR15c Then: a stale acceptor ID cannot start a grouped listener'
      v="$(only 'event=control|' 'control')"; need w port "$v" 'control port'; gt0 'control port' "$w"
      rec="$(only 'event=stale|' 'stale')"; need w port "$rec" 'stale port'; eq 'the stale call reported a bound group port' "$w" "0"
      rec="$(only 'event=b-probe|' 'B probe')"; need w port "$rec" 'B probe'; gt0 'B probe port' "$w"
      ;;
    NR15d)
      then_text='NR15d Then: a stale ID cannot expose its successor listener mode'
      v="$(only 'event=control|' 'control')"; need w mode "$v" 'control mode'; eq 'the control mode was not observed' "$w" "2"
      rec="$(only 'event=stale|' 'stale')"
      need w mode "$rec" 'stale mode'; need x b-mode "$rec" 'B mode'; need y b-port "$rec" 'B port'
      eq 'the stale query reported B listener mode' "$w" "0"
      eq 'B listener mode changed' "$x" "2"
      gt0 'B port' "$y"
      ;;
    NR15e)
      then_text='NR15e Then: a stale acceptor operand cannot register an accept target'
      v="$(only 'event=control|' 'control')"
      need w add "$v" 'control add'; need x arm "$v" 'control arm'
      eq 'the control registration was not observed' "$w" "1"
      eq 'the control relation observer did not confirm registration' "$x" "1"
      rec="$(only 'event=stale|' 'stale')"
      need w result "$rec" 'stale result'; need x b-arm "$rec" 'B arm'
      eq 'the stale call registered a target' "$w" "0"
      eq 'B target relation changed' "$x" "0"
      ;;
    NR15f)
      then_text='NR15f Then: a stale target operand cannot be added to a live acceptor'
      v="$(only 'event=control|' 'control')"
      need w add "$v" 'control add'; need x arm "$v" 'control arm'
      eq 'the control registration was not observed' "$w" "1"
      eq 'the control relation observer did not confirm registration' "$x" "1"
      rec="$(only 'event=stale|' 'stale')"
      need w result "$rec" 'stale result'; need x x-arm "$rec" 'X arm'
      eq 'the stale target was registered' "$w" "0"
      eq 'X target relation changed' "$x" "0"
      ;;
    NR15g)
      then_text='NR15g Then: a stale ID cannot arm its successor fallback acceptor'
      v="$(only 'event=control|' 'control')"
      need w add "$v" 'control add'; need x arm "$v" 'control arm'
      eq 'the control registration was not observed' "$w" "1"
      eq 'the control arm was not observed' "$x" "1"
      rec="$(only 'event=stale|' 'stale')"
      need w result "$rec" 'stale result'; need x b-arm-after "$rec" 'B arm after'
      eq 'the stale call armed B' "$w" "0"
      eq 'B was not left unarmed' "$x" "1"
      ;;
    NR15h)
      then_text='NR15h Then: a stale target ID cannot stop its successor accepting a queued descriptor'
      v="$(only 'event=control-stop|' 'control stop')"
      need w evaccept "$v" 'control stop'; eq 'the control stop did not prevent adoption' "$w" "0"
      v="$(only 'event=control-delivery|' 'control delivery')"
      need w evaccept "$v" 'control delivery'; eq 'the control A to B delivery was not observed' "$w" "1"
      v="$(only 'event=sentinel|' 'sentinel')"
      need w evaccept "$v" 'sentinel'; eq 'B did not accept the queued sentinel descriptor' "$w" "1"
      ;;
    NR15i)
      then_text='NR15i Then: a stale ID cannot stop its successor listener'
      v="$(only 'event=control|' 'control')"
      need w first "$v" 'control first'; need x second "$v" 'control second'
      eq 'the control first acceptance was not observed' "$w" "1"
      eq 'the control stop did not prevent the second acceptance' "$x" "0"
      v="$(only 'event=b-first|' 'B first')"; need w evaccept "$v" 'B first'; eq 'B first acceptance was not observed' "$w" "1"
      v="$(only 'event=stale|' 'stale')"; need w second-evaccept "$v" 'stale'; eq 'the sentinel was not accepted' "$w" "1"
      ;;
    NR16a|NR16b)
      then_text="$sel Then: a stale ID cannot connect through its successor"
      v="$(only 'event=control|' 'control')"; need w connected "$v" 'control connected'; eq 'the control connection was not observed' "$w" "1"
      v="$(only 'event=stale|' 'stale')"; need w accepted "$v" 'stale accepted'; eq 'the stale connect was accepted' "$w" "0"
      ;;
    NR16c)
      then_text='NR16c Then: a stale ID cannot take its successor queued bytes'
      v="$(only 'event=control|' 'control')"; need w len "$v" 'control len'; eq 'the control take detector did not fire' "$w" "4"
      v="$(only 'event=stale|' 'stale')"; need w len "$v" 'stale len'; eq 'the stale take consumed B bytes' "$w" "0"
      v="$(only 'event=b-after|' 'B after')"; need w len "$v" 'B len'; need x text "$v" 'B text'
      eq 'B sentinel bytes were not retained' "$w" "10"
      eq 'B readout returned the wrong payload' "$x" "SENTINEL-C"
      ;;
    NR16d)
      then_text='NR16d Then: a stale ID cannot read its successor bytes'
      v="$(only 'event=control|' 'control')"; need w len "$v" 'control len'; eq 'the control read detector did not fire' "$w" "6"
      v="$(only 'event=stale|' 'stale')"; need w len "$v" 'stale len'; eq 'the stale read delivered B bytes' "$w" "0"
      v="$(only 'event=later|' 'later')"; need w len "$v" 'later len'; need x text "$v" 'later text'
      eq 'a later valid B read did not receive the sentinel' "$w" "10"
      eq 'the later B read returned the wrong payload' "$x" "SENTINEL-D"
      ;;
    NR16e)
      then_text='NR16e Then: a stale ID cannot write through its successor'
      v="$(only 'event=control|' 'control')"; need w text "$v" 'control text'; eq 'the control write detector did not fire' "$w" "CTRL-W"
      v="$(only 'event=stale|' 'stale')"; need w len "$v" 'stale len'; eq 'the peer received bytes from the stale write' "$w" "0"
      ;;
    NR16f)
      then_text='NR16f Then: a stale ID cannot write a vector through its successor'
      v="$(only 'event=control|' 'control')"; need w text "$v" 'control text'; eq 'the control vector write detector did not fire' "$w" "CTRL-V"
      v="$(only 'event=stale|' 'stale')"; need w len "$v" 'stale len'; eq 'the peer received vector bytes from the stale write' "$w" "0"
      ;;
    NR16g)
      then_text='NR16g Then: a stale ID cannot shut down its successor connection'
      v="$(only 'event=control|' 'control')"; need w eof "$v" 'control eof'; eq 'the control shutdown detector did not fire' "$w" "1"
      v="$(only 'event=stale|' 'stale')"; need w eof "$v" 'stale eof'; eq 'the peer observed EOF from the stale shutdown' "$w" "0"
      ;;
    NR16h)
      then_text='NR16h Then: a stale ID cannot close its successor connection'
      v="$(only 'event=control|' 'control')"; need w closed "$v" 'control closed'; eq 'the control close detector did not fire' "$w" "1"
      v="$(only 'event=stale|' 'stale')"
      need w closed "$v" 'stale closed'; need x b-usable "$v" 'B usable'; need y b-text "$v" 'B text'
      eq 'the peer observed the stale close' "$w" "0"
      eq 'B connection was not usable after the stale close' "$x" "2"
      eq 'B did not receive the post-stale sentinel' "$y" "OK"
      ;;
    NR16i)
      then_text='NR16i Then: a stale ID cannot report its successor peer family'
      v="$(only 'event=control|' 'control')"; need w value "$v" 'control family'; eq 'the control family wasn not observed' "$w" "4"
      v="$(only 'event=stale|' 'stale')"
      need w value "$v" 'stale family'; need x b-value "$v" 'B family'
      eq 'the stale query reported B family' "$w" "0"
      eq 'B family is not 4' "$x" "4"
      ;;
    NR16j)
      then_text='NR16j Then: a stale ID cannot report its successor peer IPv4 address'
      v="$(only 'event=control|' 'control')"; need w value "$v" 'control address'; eq 'the control address detector did not fire' "$w" "2130706433"
      v="$(only 'event=stale|' 'stale')"
      need w value "$v" 'stale address'; need x b-value "$v" 'B address'
      eq 'the stale query reported B address' "$w" "0"
      eq 'B address is not loopback' "$x" "2130706433"
      ;;
    NR16k)
      then_text='NR16k Then: a stale ID cannot report its successor peer IPv6 address'
      v="$(only 'event=stale|' 'stale')"
      need w len "$v" 'stale len'; need x b-len "$v" 'B len'; need y b-hex "$v" 'B hex'
      eq 'the stale query returned an IPv6 address' "$w" "0"
      eq 'B IPv6 address was not observed' "$x" "16"
      eq 'B IPv6 address is not ::1' "$y" "00000000000000000000000000000001"
      ;;
    NR16l)
      then_text='NR16l Then: a stale ID cannot report its successor peer port'
      v="$(only 'event=control|' 'control')"; need w value "$v" 'control port'; gt0 'control peer port' "$w"
      v="$(only 'event=stale|' 'stale')"
      need w value "$v" 'stale port'; need x b-value "$v" 'B port'
      eq 'the stale query reported B peer port' "$w" "0"
      gt0 'B peer port' "$x"
      ;;
    NR17a)
      then_text='NR17a Then: a stale ID cannot launch a resolver query in its successor'
      eq 'the control resolver start was not observed' \
        "$(count_of "NR|$sel|event=res-start|host=n1.control.invalid")" "1"
      eq 'the stale resolver query started in B' \
        "$(count_of "NR|$sel|event=res-start|host=n1.invalid")" "0"
      ;;
    NR17b)
      then_text='NR17b Then: a stale ID cannot cancel its successor resolver query'
      v="$(only 'event=control|' 'control')"
      need w cancel "$v" 'control cancel'; need x fail "$v" 'control fail'
      eq 'the control cancellation was not accepted' "$w" "2"
      eq 'the control cancellation detector did not fire' "$x" "1"
      v="$(only 'event=b-after|' 'B after')"
      need w kind "$v" 'B event kind'; need x resolved-len "$v" 'B resolved len'
      eq 'B did not receive its eventual resolution' "$w" "11"
      eq 'B resolution payload was not retained' "$x" "17"
      ;;
    NR17c)
      then_text='NR17c Then: a stale ID cannot expose its successor resolver result'
      v="$(only 'event=control|' 'control')"; need w resolved-len "$v" 'control len'; eq 'the control result detector did not fire' "$w" "17"
      v="$(only 'event=stale|' 'stale')"; need w resolved-len "$v" 'stale len'; eq 'the stale query exposed B result' "$w" "0"
      v="$(only 'event=b-after|' 'B after')"; need w resolved-len "$v" 'B len'; eq 'B result was consumed' "$w" "17"
      ;;
    NR17d)
      then_text='NR17d Then: a stale ID cannot report its successor resolver-start count'
      v="$(only 'event=control|' 'control')"
      need w started "$v" 'control started'; need x b-started "$v" 'B started'
      eq 'the control started count is not nonzero' "$w" "1"
      eq 'B started count is not nonzero' "$x" "1"
      v="$(only 'event=stale|' 'stale')"; need w started "$v" 'stale started'; eq 'the stale query reported B count' "$w" "0"
      ;;
    NR17e)
      then_text='NR17e Then: a stale ID cannot report its successor resolver liveness'
      v="$(only 'event=control|' 'control')"
      need w live "$v" 'control live'; need x b-live "$v" 'B live'
      eq 'the control live count is not nonzero' "$w" "1"
      eq 'B live count is not nonzero' "$x" "1"
      v="$(only 'event=stale|' 'stale')"; need w live "$v" 'stale live'; eq 'the stale query reported B liveness' "$w" "0"
      ;;
    NR17f)
      then_text='NR17f Then: a stale ID cannot report its successor late resolver count'
      v="$(only 'event=control|' 'control')"
      need w cancel "$v" 'control cancel'; need x late "$v" 'control late'; need y b-late "$v" 'B late'
      eq 'the control cancellation was not accepted' "$w" "2"
      eq 'the control late count is not nonzero' "$x" "1"
      eq 'B late count is not nonzero' "$y" "1"
      v="$(only 'event=stale|' 'stale')"; need w late "$v" 'stale late'; eq 'the stale query reported B late count' "$w" "0"
      ;;
    NR24)
      then_text='NR24 Then: a stopped context refuses a later signal-watch submission'
      run_rec="$(only 'event=given|phase=run|' 'run Given')"
      control_rec="$(only 'event=control|' 'control')"
      stop_rec="$(only 'event=given|phase=stop|' 'stop Given')"
      stale_rec="$(only 'event=stale|' 'stale')"
      check_nr_ctx_identity "$run_rec" "$control_rec" "$stop_rec" "$stale_rec"
      need w kind "$run_rec" 'run Given kind'
      setup_eq 'the run Given did not report an ok result' "$w" "ok"
      need w result "$run_rec" 'run Given result'
      setup_eq 'the run Given did not return 0' "$w" "0"
      need w kind "$control_rec" 'control kind'
      setup_eq 'the pre-stop signal-watch control did not report an ok result' "$w" "ok"
      need w result "$control_rec" 'control result'
      setup_eq 'the pre-stop signal-watch control did not return 1' "$w" "1"
      need w kind "$stop_rec" 'stop Given kind'
      setup_eq 'the stop Given did not report an ok result' "$w" "ok"
      need w result "$stop_rec" 'stop Given result'
      setup_eq 'the stop Given did not return 0' "$w" "0"
      need w kind "$stale_rec" 'stale kind'
      eq 'the stopped context returned an IO error for the signal-watch submission' "$w" "ok"
      need w result "$stale_rec" 'stale result'
      eq 'the stopped context accepted the signal-watch submission' "$w" "0"
      ;;
    NR25)
      then_text='NR25 Then: a stopped context refuses a later IPv4 connect submission'
      run_rec="$(only 'event=given|phase=run|' 'run Given')"
      control_rec="$(only 'event=control|' 'control')"
      stop_rec="$(only 'event=given|phase=stop|' 'stop Given')"
      stale_rec="$(only 'event=stale|' 'stale')"
      check_nr_ctx_identity "$run_rec" "$control_rec" "$stop_rec" "$stale_rec"
      need w kind "$run_rec" 'run Given kind'
      setup_eq 'the run Given did not report an ok result' "$w" "ok"
      need w result "$run_rec" 'run Given result'
      setup_eq 'the run Given did not return 0' "$w" "0"
      need w kind "$control_rec" 'control kind'
      setup_eq 'the pre-stop IPv4 connect control did not report an ok result' "$w" "ok"
      need w result "$control_rec" 'control result'
      setup_eq 'the pre-stop IPv4 connect control did not return 1' "$w" "1"
      need w kind "$stop_rec" 'stop Given kind'
      setup_eq 'the stop Given did not report an ok result' "$w" "ok"
      need w result "$stop_rec" 'stop Given result'
      setup_eq 'the stop Given did not return 0' "$w" "0"
      need w kind "$stale_rec" 'stale kind'
      eq 'the stopped context returned an IO error for the IPv4 connect submission' "$w" "ok"
      need w result "$stale_rec" 'stale result'
      eq 'the stopped context accepted the IPv4 connect submission' "$w" "0"
      ;;
    NR26)
      then_text='NR26 Then: a stopped context refuses a later IPv6 connect submission'
      run_rec="$(only 'event=given|phase=run|' 'run Given')"
      control_rec="$(only 'event=control|' 'control')"
      stop_rec="$(only 'event=given|phase=stop|' 'stop Given')"
      stale_rec="$(only 'event=stale|' 'stale')"
      check_nr_ctx_identity "$run_rec" "$control_rec" "$stop_rec" "$stale_rec"
      need w kind "$run_rec" 'run Given kind'
      setup_eq 'the run Given did not report an ok result' "$w" "ok"
      need w result "$run_rec" 'run Given result'
      setup_eq 'the run Given did not return 0' "$w" "0"
      need w kind "$control_rec" 'control kind'
      setup_eq 'the pre-stop IPv6 connect control did not report an ok result' "$w" "ok"
      need w result "$control_rec" 'control result'
      setup_eq 'the pre-stop IPv6 connect control did not return 1' "$w" "1"
      need w kind "$stop_rec" 'stop Given kind'
      setup_eq 'the stop Given did not report an ok result' "$w" "ok"
      need w result "$stop_rec" 'stop Given result'
      setup_eq 'the stop Given did not return 0' "$w" "0"
      need w kind "$stale_rec" 'stale kind'
      eq 'the stopped context returned an IO error for the IPv6 connect submission' "$w" "ok"
      need w result "$stale_rec" 'stale result'
      eq 'the stopped context accepted the IPv6 connect submission' "$w" "0"
      ;;
    NR27)
      then_text='NR27 Then: a wrong-owner accept-target registration returns the owner-affinity IO.Error'
      rec="$(only 'event=given|' 'given')"
      need v a "$rec" 'A handle'; need w b "$rec" 'B handle'; need x c "$rec" 'C handle'
      setup_positive 'A handle' "$v"; setup_positive 'B handle' "$w"; setup_positive 'C handle' "$x"
      setup_neq 'A and B share a handle' "$v" "$w"
      setup_neq 'A and C share a handle' "$v" "$x"
      setup_neq 'B and C share a handle' "$w" "$x"
      need y tid-t "$rec" 'caller TID'; need z tid-u "$rec" 'target-owner TID'
      setup_positive 'caller TID' "$y"; setup_positive 'target-owner TID' "$z"
      setup_neq 'the caller and target owner are one thread' "$y" "$z"
      need w a-run "$rec" 'A drive kind'; setup_eq 'A was not live and drained' "$w" "ok"
      need w a-value "$rec" 'A drive value'; setup_eq 'A drive value' "$w" "0"
      need w c-run "$rec" 'C drive kind'; setup_eq 'C was not live and drained' "$w" "ok"
      need w c-value "$rec" 'C drive value'; setup_eq 'C drive value' "$w" "0"
      need w b-run "$rec" 'B drive kind'; setup_eq 'B was not live and drained' "$w" "ok"
      need w b-value "$rec" 'B drive value'; setup_eq 'B drive value' "$w" "0"
      rec="$(only 'event=control|' 'control')"
      need w kind "$rec" 'control kind'
      setup_eq 'the same-A control did not report an ok result' "$w" "ok"
      need w value "$rec" 'control value'
      setup_eq 'the same-A control did not return 1' "$w" "1"
      rec="$(only 'event=when|' 'when')"
      need w kind "$rec" 'When kind'
      if [ "$w" != "error" ]; then
        fail "$then_text" "the registration returned an ok result with value $(field value "$rec") instead of the owner-affinity IO.Error"
      fi
      need w user-error "$rec" 'When constructor'
      eq 'the error is not IO.Error.userError' "$w" "1"
      need w message "$rec" 'When message'
      eq 'the error message is not the owner-affinity message' "$w" \
        'Io.CarrierLoop: a loop is driven only by its owning carrier thread'
      ;;
    NR28)
      then_text='NR28 Then: a stopping target refuses the descriptor and the acceptor reports the failure'
      rec="$(only 'event=given|' 'given')"
      need v a "$rec" 'A handle'; need w b "$rec" 'B handle'
      need x actl "$rec" 'Actl handle'; need y c "$rec" 'C handle'
      setup_positive 'A handle' "$v"; setup_positive 'B handle' "$w"
      setup_positive 'Actl handle' "$x"; setup_positive 'C handle' "$y"
      need w a-add "$rec" 'A registration'; setup_eq 'A did not register B' "$w" "1"
      need w a-arm "$rec" 'A arm'; setup_eq 'A did not arm' "$w" "1"
      need w c-add "$rec" 'Actl registration'; setup_eq 'Actl did not register C' "$w" "1"
      need w c-arm "$rec" 'Actl arm'; setup_eq 'Actl did not arm' "$w" "1"
      rec="$(only 'event=a-control|' 'A control')"
      need w delivery "$rec" 'A control delivery'
      setup_eq 'the live A to B delivery was not observed' "$w" "1"
      need w kind "$rec" 'A control kind'; setup_eq 'the A control event kind' "$w" "1"
      rec="$(only 'event=control|' 'control')"
      need w a-ctl "$rec" 'A control marker'; setup_eq 'the A control marker' "$w" "1"
      need w c-stop "$rec" 'C stop'; setup_eq 'C stop did not return ok' "$w" "0"
      need w c-run "$rec" 'C run'; setup_eq 'the stopped C loop did not retire' "$w" "2"
      need w ctl-accept "$rec" 'control accept'
      setup_eq 'the control accept was not exactly one' "$w" "1"
      need w ctl-dup "$rec" 'control dup'; setup_eq 'the control dup was not exactly one' "$w" "1"
      need w ctl-fail "$rec" 'control fail'
      setup_eq 'the control EV_ACCEPT_FAIL was not exactly one' "$w" "1"
      need w ctl-kind "$rec" 'control fail kind'; setup_eq 'the control fail kind' "$w" "13"
      need w ctl-conn "$rec" 'control fail conn'; setup_eq 'the control fail conn' "$w" "0"
      need w ctl-arg "$rec" 'control fail status'; setup_eq 'the control fail status' "$w" "-12"
      rec="$(only 'event=given-b|' 'B given')"
      need w b-run-kind "$rec" 'B run kind'
      setup_eq 'the B owner-binding drive did not return ok' "$w" "ok"
      need w b-run-value "$rec" 'B run value'
      setup_eq 'the B owner-binding drive did not return 0' "$w" "0"
      need w b-stop-kind "$rec" 'B stop kind'
      setup_eq 'the B stop did not return ok' "$w" "ok"
      need w b-stop-value "$rec" 'B stop value'
      setup_eq 'the B stop did not return 0' "$w" "0"
      rec="$(only 'event=when|' 'when')"
      need w b-stop "$rec" 'B stop'; setup_eq 'B stop did not return ok' "$w" "0"
      need w accept "$rec" 'When accept'; setup_eq 'the When accept was not exactly one' "$w" "1"
      need w dup "$rec" 'When dup'; setup_eq 'the When dup was not exactly one' "$w" "1"
      need w fail "$rec" 'When fail'
      if [ "$w" = "0" ]; then
        fail "$then_text" "the acceptor reported no EV_ACCEPT_FAIL after the valid control and the single client"
      fi
      need w kind "$rec" 'When fail kind'; eq 'the When fail kind' "$w" "13"
      need w conn "$rec" 'When fail conn'; eq 'the When fail conn' "$w" "0"
      need w arg "$rec" 'When fail status'; eq 'the When fail status' "$w" "-12"
      ;;
    NR32)
      then_text='NR32 Then: accepted raw callbacks are marked multi-threaded and refused controls stay single-threaded'
      rec="$(only 'event=given|' 'given')"
      record_is "$rec" event zeroMtBefore duplicateMtBefore primaryMtBefore overflowMtBefore legacyMtBefore ||
        setup_error "NR32 given record is not the declared field list" "record: [$rec]"
      need v zeroMtBefore "$rec" 'zero MT before'
      need w duplicateMtBefore "$rec" 'duplicate MT before'
      need x primaryMtBefore "$rec" 'primary MT before'
      need y overflowMtBefore "$rec" 'overflow MT before'
      need z legacyMtBefore "$rec" 'legacy MT before'
      nat 'zero MT before' "$v"; nat 'duplicate MT before' "$w"; nat 'primary MT before' "$x"
      nat 'overflow MT before' "$y"; nat 'legacy MT before' "$z"
      setup_eq 'the ticket-0 control was not ST before the refused call' "$v" "0"
      setup_eq 'the duplicate control was not ST before the refused call' "$w" "0"
      setup_eq 'the primary callback was not ST before registration' "$x" "0"
      setup_eq 'the overflow callback was not ST before registration' "$y" "0"
      setup_eq 'the legacy callback was not ST before registration' "$z" "0"
      rec="$(only 'event=then|' 'then')"
      record_is "$rec" event zeroReg zeroMtAfter duplicateReg duplicateMtAfter \
        primaryReg primaryTake primaryMtAfter primaryFunBefore primaryFunAfter \
        overflowReg overflowTake overflowMtAfter overflowFunBefore overflowFunAfter \
        legacyReg legacyTake legacyMtAfter legacyFunBefore legacyFunAfter ||
        setup_error "NR32 then record is not the declared field list" "record: [$rec]"
      need zreg zeroReg "$rec" 'zeroReg'
      need zmt zeroMtAfter "$rec" 'zeroMtAfter'
      need dreg duplicateReg "$rec" 'duplicateReg'
      need dmt duplicateMtAfter "$rec" 'duplicateMtAfter'
      need preg primaryReg "$rec" 'primaryReg'
      need ptake primaryTake "$rec" 'primaryTake'
      need pmt primaryMtAfter "$rec" 'primaryMtAfter'
      need pfb primaryFunBefore "$rec" 'primaryFunBefore'
      need pfa primaryFunAfter "$rec" 'primaryFunAfter'
      need oreg overflowReg "$rec" 'overflowReg'
      need otake overflowTake "$rec" 'overflowTake'
      need omt overflowMtAfter "$rec" 'overflowMtAfter'
      need ofb overflowFunBefore "$rec" 'overflowFunBefore'
      need ofa overflowFunAfter "$rec" 'overflowFunAfter'
      need lreg legacyReg "$rec" 'legacyReg'
      need ltake legacyTake "$rec" 'legacyTake'
      need lmt legacyMtAfter "$rec" 'legacyMtAfter'
      need lfb legacyFunBefore "$rec" 'legacyFunBefore'
      need lfa legacyFunAfter "$rec" 'legacyFunAfter'
      nat 'zeroReg' "$zreg"; nat 'zeroMtAfter' "$zmt"
      nat 'duplicateReg' "$dreg"; nat 'duplicateMtAfter' "$dmt"
      nat 'primaryReg' "$preg"; nat 'primaryTake' "$ptake"; nat 'primaryMtAfter' "$pmt"
      int_num 'primaryFunBefore' "$pfb"; int_num 'primaryFunAfter' "$pfa"
      nat 'overflowReg' "$oreg"; nat 'overflowTake' "$otake"; nat 'overflowMtAfter' "$omt"
      int_num 'overflowFunBefore' "$ofb"; int_num 'overflowFunAfter' "$ofa"
      nat 'legacyReg' "$lreg"; nat 'legacyTake' "$ltake"; nat 'legacyMtAfter' "$lmt"
      int_num 'legacyFunBefore' "$lfb"; int_num 'legacyFunAfter' "$lfa"
      setup_neq 'primaryFunBefore' "$pfb" "0"
      setup_neq 'primaryFunAfter' "$pfa" "0"
      setup_neq 'overflowFunBefore' "$ofb" "0"
      setup_neq 'overflowFunAfter' "$ofa" "0"
      setup_neq 'legacyFunBefore' "$lfb" "0"
      setup_neq 'legacyFunAfter' "$lfa" "0"
      setup_eq 'the accepted ticketed primary did not register' "$preg" "1"
      setup_eq 'the accepted ticketed overflow did not register' "$oreg" "1"
      setup_eq 'the accepted legacy callback did not register' "$lreg" "1"
      setup_eq 'the accepted ticketed primary was not taken' "$ptake" "1"
      setup_eq 'the accepted ticketed overflow was not taken' "$otake" "1"
      setup_eq 'the accepted legacy callback was not taken' "$ltake" "1"
      eq 'the ticket-0 ticketed registration was not refused' "$zreg" "0"
      eq 'the ticket-0 refusal object was marked MT' "$zmt" "0"
      eq 'the duplicate ticketed registration was not refused' "$dreg" "0"
      eq 'the duplicate refusal object was marked MT' "$dmt" "0"
      eq 'the accepted ticketed primary was not marked MT' "$pmt" "1"
      eq 'the accepted ticketed primary took a different callback' "$pfb" "$pfa"
      eq 'the accepted ticketed overflow was not marked MT' "$omt" "1"
      eq 'the accepted ticketed overflow took a different callback' "$ofb" "$ofa"
      eq 'the accepted legacy callback was not marked MT' "$lmt" "1"
      eq 'the accepted legacy take returned a different callback' "$lfb" "$lfa"
      ;;
    *) setup_error "no assertion for $sel" ;;
  esac

  # The shared SLOT-AB predicate is required by every stale-handle selector except NR13.
  case "$sel" in
    NR4a|NR4b|NR4c|NR4d|NR14a|NR14b|NR14c|NR14d|NR14e|NR14f|NR14g|NR15a|NR15b|NR15c|NR15d|NR15e|NR15f|NR15g|NR15h|NR15i|NR16a|NR16b|NR16c|NR16d|NR16e|NR16f|NR16g|NR16h|NR16i|NR16j|NR16k|NR16l|NR17a|NR17b|NR17c|NR17d|NR17e|NR17f)
      slot_ab_check ;;
  esac
}

# --- Lean scenarios -----------------------------------------------------------------------------
# assert_nr6_claim_result — the NR6 Then. The single When has released A's original completion, so
# the public record stream must show A's callback arriving with the exact A6 payload exactly once,
# while B has no callback and stays pending. A wrong count, a wrong payload, or any B delivery is
# this Then's own failure rather than a setup error.
assert_nr6_claim_result() {
  local rec a_exact b_delivery a_total
  rec="$(only 'event=then|' 'then')"
  need a_exact a-exact "$rec" 'A exact deliveries'
  need b_delivery b-delivery "$rec" 'B delivery'
  [ "$a_exact" -eq 1 ] || fail "$then_text" \
    "A's callback did not receive the exact A6 payload exactly once: a-exact=$a_exact"
  a_total="$(count_of "NR|NR6|delivery|ticket=A|")"
  [ "$a_total" -eq "$a_exact" ] || fail "$then_text" \
    "A's callback recorded a wrong or extra payload: exact=$a_exact, total=$a_total" \
    "$(grep -F "NR|NR6|delivery|ticket=A|" "$records" || true)"
  [ "$b_delivery" = "none" ] || fail "$then_text" \
    "B received a callback while its own completion was held: b-delivery=$b_delivery"
}

assert_signal_control() {
  local v ctl_rec
  ctl_rec="$(only 'control|' 'successful signal control')"
  need v result "$ctl_rec" 'control result'
  case "$v" in
    ok:15|legacy:15) : ;;
    *) setup_error "the successful awaitSignal control did not resolve with SIGTERM: [$v]" ;;
  esac
  need v init "$ctl_rec" 'control init calls'
  nat 'control init calls' "$v"
  [ "$v" -ge 1 ] || setup_error 'the control did not reach uv_signal_init'
  need v start "$ctl_rec" 'control start calls'
  nat 'control start calls' "$v"
  [ "$v" -ge 1 ] || setup_error 'the control did not reach uv_signal_start'
  need v init-real "$ctl_rec" 'control init real'
  [ "$v" -eq 1 ] || setup_error 'the control did not forward a real uv_signal_init'
}

assert_lean() {
  local v w x y z ctl rec
  case "$sel" in
    NR1|NR5|NR6|NR8-timeout|NR30|NR31)
      if grep -qF "NR|$sel|setup|" "$records"; then
        setup_error "the client reported a setup failure for $sel" \
          "$(grep -F "NR|$sel|setup|" "$records")"
      fi ;;
  esac
  case "$sel" in
    NR1)
      then_text='NR1 Then: A receives its exact payload and B stays pending after the stale record is replayed'
      rec="$(gate_held_nth 0 1)"
      need v conn "$rec" 'A record conn'; need w arg "$rec" 'A record arg'
      nat 'A record conn' "$v"; setup_eq 'A record kind' "$(field kind "$rec")" "2"
      setup_eq 'A record payload length' "$w" "2"
      rec="$(gate_held_nth 1 2)"
      need x conn "$rec" 'B record conn'; need y arg "$rec" 'B record arg'
      nat 'B record conn' "$x"; setup_eq 'B record kind' "$(field kind "$rec")" "2"
      setup_eq 'B record payload length' "$y" "2"
      setup_eq 'A and B do not share a full connection id' "$v" "$x"
      ctl="$(gate_held_nth 1 1)"
      need z conn "$ctl" 'C record conn'; nat 'C record conn' "$z"
      setup_neq 'the control and A share a connection id' "$z" "$v"
      [ "$(line_of "$(gate_held_nth 0 1)")" -lt "$(line_of "$(gate_held_nth 1 2)")" ] ||
        setup_error 'the A record was not held before the B record'
      eq 'the C control did not deliver its exact payload once' \
        "$(count_of "NR|NR1|delivery|ticket=C|payload=C1")" "1"
      rec="$(only 'event=then|' 'then')"
      need v a-exact "$rec" 'A exact deliveries'
      eq 'A did not receive its exact payload exactly once' "$v" "1"
      need v b-delivery "$rec" 'B delivery'
      eq 'B did not remain pending' "$v" "none"
      rec="$(only 'event=post|' 'post')"
      need v b-exact "$rec" 'B exact deliveries'
      eq 'B did not receive its exact payload exactly once after the When' "$v" "1"
      need v b-a "$rec" 'B A-payload deliveries'
      eq 'B received A payload' "$v" "0"
      ;;
    NR5)
      then_text='NR5 Then: a stale context-zero record leaves the restarted replacement pending'
      rec="$(gate_held_nth 0 1)"
      need v conn "$rec" 'A record conn'; need w arg "$rec" 'A record arg'
      nat 'A record conn' "$v"; setup_eq 'A record kind' "$(field kind "$rec")" "2"
      setup_eq 'A record payload length' "$w" "2"
      rec="$(gate_held_nth 1 2)"
      need x conn "$rec" 'B record conn'; need y arg "$rec" 'B record arg'
      nat 'B record conn' "$x"; setup_eq 'B record kind' "$(field kind "$rec")" "2"
      setup_eq 'B record payload length' "$y" "2"
      setup_eq 'A and B do not share the low-12 connection slot' "$(low12 "$v")" "$(low12 "$x")"
      setup_neq 'A and B do not have distinct full connection ids' "$v" "$x"
      ctl="$(gate_held_nth 1 1)"
      need z conn "$ctl" 'C record conn'; nat 'C record conn' "$z"
      rec="$(only 'event=restart|' 'restart')"
      need v value "$rec" 'restart value'
      setup_eq 'the restarted default loop is not fresh' "$v" "0"
      [ "$(line_of "$(gate_held_nth 0 1)")" -lt "$(line_of "$(gate_held_nth 1 2)")" ] ||
        setup_error 'the A record was not held before the B record'
      eq 'the C control did not deliver its exact payload once' \
        "$(count_of "NR|NR5|delivery|ticket=C|payload=C5")" "1"
      rec="$(only 'event=then|' 'then')"
      need v b-delivery "$rec" 'B delivery'
      eq 'B did not remain pending' "$v" "none"
      need v b-a "$rec" 'B A-payload deliveries'
      eq 'B received A payload' "$v" "0"
      rec="$(only 'event=post|' 'post')"
      need v b-exact "$rec" 'B exact deliveries'
      eq 'B did not receive its exact payload exactly once after the When' "$v" "1"
      ;;
    NR6)
      then_text='NR6 Then: A receives its exact bytes and B stays pending; B later receives only B6'
      rec="$(gate_held_nth 0 1)"
      need v conn "$rec" 'A record conn'; need w arg "$rec" 'A record arg'
      nat 'A record conn' "$v"; setup_eq 'A record kind' "$(field kind "$rec")" "2"
      setup_eq 'A record payload length' "$w" "2"
      rec="$(gate_held_nth 1 2)"
      need x conn "$rec" 'B record conn'; need y arg "$rec" 'B record arg'
      nat 'B record conn' "$x"; setup_eq 'B record kind' "$(field kind "$rec")" "2"
      setup_eq 'B record payload length' "$y" "2"
      setup_eq 'A and B do not share a full connection id' "$v" "$x"
      ctl="$(gate_held_nth 1 1)"
      need z conn "$ctl" 'C record conn'; nat 'C record conn' "$z"
      setup_neq 'the control and A share a connection id' "$z" "$v"
      [ "$(line_of "$(gate_held_nth 0 1)")" -lt "$(line_of "$(gate_held_nth 1 2)")" ] ||
        setup_error 'the A record was not held before the B record'
      eq 'the C control did not deliver its exact payload once' \
        "$(count_of "NR|NR6|delivery|ticket=C|payload=C6")" "1"
      assert_nr6_claim_result
      rec="$(only 'event=post|' 'post')"
      need v b-exact "$rec" 'B exact deliveries'
      eq 'B did not receive its exact payload exactly once after the When' "$v" "1"
      need v b-joined "$rec" 'B joined deliveries'
      eq 'B received a joined payload' "$v" "0"
      need v b-a6 "$rec" 'B A6 deliveries'
      eq 'B received A6' "$v" "0"
      ;;
    NR7)
      then_text='NR7 Then: a pending write completion stays with its submission ticket'
      eq 'the affirmative completed-write control was not observed' \
        "$(count_of "NR|NR7|delivery|ticket=Ctrl|result=ok")" "1"
      v="$(only 'event=b-pending|' 'B pending')"
      need w count "$v" 'B pending count'
      eq 'B completed while its own completion was held' "$w" "0"
      eq 'B did not complete exactly once for its own ticket' \
        "$(count_of "NR|NR7|delivery|ticket=B|result=ok")" "1"
      eq 'the peer byte stream was not A7 then B7' \
        "$(count_of "NR|NR7|event=peer-bytes|len=4|text=A7B7")" "1"
      ;;
    NR8-cancel)
      then_text='NR8-cancel Then: read wins and cancels its deadline timer'
      eq 'A did not deliver its exact payload once' \
        "$(count_of "NR|NR8-cancel|delivery|ticket=A|payload=A-cancel")" "1"
      v="$(only 'event=result|' 'result')"
      need w a-cancel-set "$v" 'timer cancel'
      eq 'the read-win did not cancel A deadline timer' "$w" "1"
      eq 'B did not deliver its exact payload once' \
        "$(count_of "NR|NR8-cancel|delivery|ticket=B|payload=B-cancel")" "1"
      eq 'the uncanceled timer control did not fire once' \
        "$(count_of "NR|NR8-cancel|delivery|ticket=CTL-timer|payload=timeout")" "1"
      eq 'the matching-completion control did not record once' \
        "$(count_of "NR|NR8-cancel|delivery|ticket=CTL-match|payload=C-match")" "1"
      ;;
    NR8-timeout)
      then_text='NR8-timeout Then: a deadline withdrawal leaves B exact registration live'
      rec="$(gate_held_nth 0 1)"
      need v conn "$rec" 'C record conn'; need w arg "$rec" 'C record arg'
      nat 'C record conn' "$v"; setup_eq 'C record kind' "$(field kind "$rec")" "2"
      setup_eq 'C record payload length' "$w" "11"
      rec="$(gate_held_nth 1 1)"
      need x conn "$rec" 'B record conn'; need y arg "$rec" 'B record arg'
      nat 'B record conn' "$x"; setup_eq 'B record kind' "$(field kind "$rec")" "2"
      setup_eq 'B record payload length' "$y" "2"
      need y words "$rec" 'B record words'; nat 'B record words' "$y"
      [ "$y" -ge 3 ] || setup_error "the held B record is not a complete base event: words=$y"
      setup_neq 'the C control and B share a connection id' "$x" "$v"
      [ "$(line_of "$(gate_held_nth 0 1)")" -lt "$(line_of "$(gate_held_nth 1 1)")" ] ||
        setup_error 'the C record was not held before the B record'
      [ "$(count_of "NR|$sel|event=gate-held|slot=0|")" -eq 1 ] ||
        setup_error 'the gate did not hold the C control record exactly once'
      [ "$(count_of "NR|$sel|event=gate-held|slot=1|")" -eq 1 ] ||
        setup_error 'the gate did not hold the B record exactly once'
      [ "$(count_of "NR|$sel|event=gate-take|slot=0|len=11")" -eq 1 ] ||
        setup_error 'the gate did not capture the C control payload exactly once'
      rec="$(only 'event=given|phase=b-capture|' 'Given B capture')"
      setup_eq 'the pre-When B capture observer did not record the exact saved payload' \
        "$rec" "NR|$sel|event=given|phase=b-capture|saved-valid=true|length=2|payload-hex=4238"
      rec="$(only 'event=when|action=fire-deadline|' 'When deadline fire')"
      setup_eq 'the deadline When was not recorded exactly once' \
        "$rec" "NR|$sel|event=when|action=fire-deadline|count=1"
      [ "$(line_of "NR|$sel|event=given|phase=b-capture|saved-valid=true|length=2|payload-hex=4238")" \
        -lt "$(line_of "NR|$sel|event=when|action=fire-deadline|count=1")" ] ||
        setup_error 'the B capture was not recorded before the deadline When'
      rec="$(only 'event=given|live-kind=' 'Given live control')"
      need w live-kind "$rec" 'Given live kind'
      setup_eq 'the pre-When raw live control did not return ok' "$w" "ok"
      need w live-value "$rec" 'Given live value'
      setup_eq 'the pre-When raw live control did not read true' "$w" "true"
      [ "$(line_of "NR|$sel|event=given|live-kind=ok|live-value=true")" \
        -lt "$(line_of "NR|$sel|event=when|action=fire-deadline|count=1")" ] ||
        setup_error 'the live control was not recorded before the deadline When'
      v="$(only 'timeouts=' 'timeout record')"
      need w timeouts "$v" 'timeouts'; eq 'A timeout did not occur exactly once' "$w" "1"
      need w b-live "$v" 'B live'; eq 'B registration was withdrawn by A deadline' "$w" "true"
      need w b-delivery "$v" 'B delivery'; eq 'B completed without a delivery' "$w" "none"
      need w control "$v" 'control'
      eq 'the disposable C control did not deliver its exact payload' "$w" "NR8-control"
      [ "$(count_of "NR|$sel|event=gate-take|slot=1|len=2")" -eq 1 ] ||
        setup_error 'the gate did not capture B exact payload exactly once'
      rec="$(only 'event=post|' 'post')"
      need v b-exact "$rec" 'B exact delivery'
      eq 'B did not receive its exact payload after the When' "$v" "1"
      ;;
    NR9)
      then_text='NR9 Then: a refused-submission rollback preserves B live registration'
      rec="$(only 'event=nr9-b-admitted|' 'B admission')"
      need w admitted "$rec" 'B admission'
      setup_eq 'the ticketed B registration was not admitted' "$w" "1"
      need v a-ticket "$rec" 'A ticket'
      setup_positive 'A ticket' "$v"
      need x b-ticket "$rec" 'B ticket'
      setup_positive 'B ticket' "$x"
      setup_neq 'A and B share a ticket' "$x" "$v"
      v="$(only 'event=result|' 'live result')"
      need w a-refused "$v" 'A refusal'
      eq 'the refused read did not resume with an error' "$w" "1"
      need w control-live "$v" 'control live'
      eq 'the one-registration control did not read true' "$w" "true"
      need w b-live "$v" 'B live'
      eq 'the rollback withdrew B registration' "$w" "true"
      ;;
    NR29)
      then_text='NR29 Then: a bounded stall times out at tA while B remains pending'
      if grep -qF "NR|$sel|setup|" "$records"; then
        setup_error "the client reported a setup failure for $sel" \
          "$(grep -F "NR|$sel|setup|" "$records")"
      fi
      # Given: the single-stall control recorded exactly one public timeout result at tC through the shared
      # detector, before either A or B was submitted; the control callback is required exactly once over the
      # full observation window, not only before the control Given.
      tc_rec="$(only 'event=given|phase=control|' 'control Given')"
      need tc at "$tc_rec" 'control instant'
      nat 'control instant' "$tc"
      ctl_all="$(count_of "NR|$sel|cb|who=CTL|")"
      ctl_none="$(count_of "NR|$sel|cb|who=CTL|result=resume-none|")"
      setup_eq 'the single-stall control did not record exactly one timeout result' "$ctl_none" "1"
      setup_eq 'the single-stall control recorded a callback that was not a timeout' "$ctl_all" "1"
      ctl_rec="$(only 'cb|who=CTL|result=resume-none|' 'control callback')"
      need ctl_at at "$ctl_rec" 'control callback instant'
      setup_eq 'the control timeout result is at an instant other than tC' "$ctl_at" "$tc"
      ctl_mk="$(only 'marker|phase=control|' 'control marker')"
      need ctl_mk_at at "$ctl_mk" 'control marker instant'
      setup_eq 'the control marker fired at an instant other than tC' "$ctl_mk_at" "$tc"
      [ "$(line_of "$ctl_rec")" -lt "$(line_of "$ctl_mk")" ] ||
        setup_error 'the control timeout result was not recorded before the control marker'
      [ "$(line_of "$ctl_mk")" -lt "$(line_of "$tc_rec")" ] ||
        setup_error 'the control marker was not recorded before the control Given'
      # Given: both public submissions returned with their callbacks unset before the deadline.
      st_rec="$(only 'event=given|phase=staged|' 'staged Given')"
      need st_at at "$st_rec" 'staged instant'
      setup_eq 'the staged Given is not at the control instant' "$st_at" "$tc"
      need au a-unset "$st_rec" 'A unset'
      need bu b-unset "$st_rec" 'B unset'
      setup_eq 'A callback was set before the deadline' "$au" "1"
      setup_eq 'B callback was set before the deadline' "$bu" "1"
      # When: exactly one public advance, and no A or B callback may precede it.
      when_rec="$(only 'event=when|action=advance|to=tA|' 'When')"
      need when_count count "$when_rec" 'When count'
      setup_eq 'the When advance did not fire exactly once' "$when_count" "1"
      for who in A B; do
        first="$(grep -nF "NR|$sel|cb|who=$who|" "$records" | head -n1 | cut -d: -f1)"
        if [ -n "$first" ] && [ "$first" -lt "$(line_of "$when_rec")" ]; then
          setup_error "a $who callback was recorded before the When advance"
        fi
      done
      # Then phase barrier: the owner swept tA, then fired the public tA marker, then the Then was recorded.
      mk_a="$(only 'marker|phase=tA|' 'tA marker')"
      need ta at "$mk_a" 'tA marker instant'
      nat 'tA marker instant' "$ta"
      setup_eq 'the tA marker is not 10ms after the control instant' "$((ta - tc))" "10000000"
      then_rec="$(only 'event=then|' 'then')"
      [ "$(line_of "$mk_a")" -lt "$(line_of "$then_rec")" ] ||
        setup_error 'the tA marker was not recorded before the Then'
      need then_ta t-a "$then_rec" 'Then tA instant'
      setup_eq 'the Then does not name the tA marker instant' "$then_ta" "$ta"
      need a_timeouts a-timeouts "$then_rec" 'Then A timeouts'
      need b_timeouts b-timeouts "$then_rec" 'Then B timeouts'
      nat 'Then A timeouts' "$a_timeouts"
      nat 'Then B timeouts' "$b_timeouts"
      # The Then observes callbacks only up to the Then record; the post-Then B callback belongs to its own
      # affirmative control, which is counted separately below.
      then_line="$(line_of "$then_rec")"
      a_then_all="$(head -n "$((then_line - 1))" "$records" | grep -cF "NR|$sel|cb|who=A|" || true)"
      a_then_none="$(head -n "$((then_line - 1))" "$records" | grep -cF "NR|$sel|cb|who=A|result=resume-none|" || true)"
      b_then_all="$(head -n "$((then_line - 1))" "$records" | grep -cF "NR|$sel|cb|who=B|" || true)"
      b_then_none="$(head -n "$((then_line - 1))" "$records" | grep -cF "NR|$sel|cb|who=B|result=resume-none|" || true)"
      setup_eq 'the Then A count does not match the A callbacks recorded before the Then' \
        "$a_timeouts" "$a_then_all"
      setup_eq 'the Then B count does not match the B callbacks recorded before the Then' \
        "$b_timeouts" "$b_then_all"
      setup_eq 'A reported a callback that was not a timeout result before the Then' \
        "$a_timeouts" "$a_then_none"
      setup_eq 'B reported a callback that was not a timeout result before the Then' \
        "$b_timeouts" "$b_then_none"
      setup_eq 'the A callback records before the Then include a non-timeout result' \
        "$a_then_all" "$a_then_none"
      setup_eq 'the B callback records before the Then include a non-timeout result' \
        "$b_then_all" "$b_then_none"
      setup_eq 'a B callback was recorded before the Then' "$b_then_all" "0"
      # Post-Then affirmative control, outside the Then: exactly one B callback in total, its timeout result
      # at tB, recorded before the tB marker. Its failure or ambiguity is setup, never the Then.
      mk_b="$(only 'marker|phase=tB|' 'tB marker')"
      need tb at "$mk_b" 'tB marker instant'
      nat 'tB marker instant' "$tb"
      setup_eq 'the tB marker is not 20ms after the control instant' "$((tb - tc))" "20000000"
      post_rec="$(only 'event=post|' 'post')"
      [ "$(line_of "$then_rec")" -lt "$(line_of "$post_rec")" ] ||
        setup_error 'the post-Then control was not recorded after the Then'
      [ "$(line_of "$mk_b")" -lt "$(line_of "$post_rec")" ] ||
        setup_error 'the tB marker was not recorded before the post-Then control'
      need post_b b-timeouts "$post_rec" 'post B timeouts'
      setup_eq 'the post-Then record did not name exactly one B timeout result' "$post_b" "1"
      need post_b_at b-at "$post_rec" 'post B instant'
      setup_eq 'the post-Then record is at an instant other than the tB marker' "$post_b_at" "$tb"
      post_line="$(line_of "$post_rec")"
      b_post_all="$(sed -n "$((then_line + 1)),$((post_line - 1))p" "$records" | grep -cF "NR|$sel|cb|who=B|" || true)"
      b_post_none="$(sed -n "$((then_line + 1)),$((post_line - 1))p" "$records" | grep -cF "NR|$sel|cb|who=B|result=resume-none|" || true)"
      setup_eq 'the post-Then control did not record exactly one B callback' "$b_post_all" "1"
      setup_eq 'the post-Then control did not record exactly one B timeout result' "$b_post_none" "1"
      setup_eq 'the post-Then record does not name the B timeout result' "$post_b" "$b_post_none"
      b_rec="$(sed -n "$((then_line + 1)),$((post_line - 1))p" "$records" | grep -F "NR|$sel|cb|who=B|result=resume-none|" | head -n1)"
      [ -n "$b_rec" ] || setup_error 'the B timeout result was not recorded after the Then'
      need b_at at "$b_rec" 'B timeout instant'
      setup_eq 'the B timeout result is at an instant other than the tB marker' "$b_at" "$tb"
      [ "$(line_of "$b_rec")" -lt "$(line_of "$mk_b")" ] ||
        setup_error 'the B timeout result was not recorded before the tB marker'
      # Then: A's exact timeout result was recorded at tA and no B callback of any result exists through the
      # tA marker. The matching record's absence while B is also absent is the Then failure.
      if [ "$a_then_none" -eq 0 ] && [ "$b_then_all" -eq 0 ]; then
        fail "$then_text" \
          "A did not record its timeout result at tA while B remained pending (A records=0, B records=0)"
      fi
      setup_eq 'the Then evidence is ambiguous: A did not record exactly one timeout result at tA' \
        "$a_then_none" "1"
      setup_eq 'the Then evidence is ambiguous: B recorded a callback before the tA marker' "$b_then_all" "0"
      a_rec="$(head -n "$((then_line - 1))" "$records" | grep -F "NR|$sel|cb|who=A|result=resume-none|" | head -n1)"
      [ -n "$a_rec" ] || setup_error 'the A timeout result was not recorded before the Then'
      need a_at at "$a_rec" 'A timeout instant'
      setup_eq 'A timed out at an instant other than the tA marker' "$a_at" "$ta"
      [ "$(line_of "$a_rec")" -lt "$(line_of "$mk_a")" ] ||
        setup_error 'the A timeout result was not recorded before the tA marker'
      ;;
    NR30|NR31)
      case "$sel" in
        NR30)
          then_text='NR30 Then: a failed uv_signal_init reaches the public signal waiter as one typed error binding the operation and status'
          op_name='uv_signal_init' ;;
        NR31)
          then_text='NR31 Then: a failed uv_signal_start reaches the public signal waiter as one typed error binding the operation and status'
          op_name='uv_signal_start' ;;
      esac
      # Given: the same task-cell observer resolved a successful SIGTERM wait through the registered
      # callback before the target phase.
      assert_signal_control
      # When: each target child printed exactly one target record after its public waiter
      # observation. NR31's sequence uses the local read dispatch barrier; NR30's uses the two
      # ordered zero-offset sleep continuations.
      tgt_rec="$(only 'target|' 'target')"
      need v result "$tgt_rec" 'target result'
      need w barrier "$tgt_rec" 'target barrier'
      if [ "$sel" = "NR30" ]; then
        [ "$w" = ok ] || setup_error "the target cooperative sequence did not complete: [$w]"
      else
        [ "$w" = ok ] || setup_error "the local read dispatch barrier did not complete: [$w]"
      fi
      need w init "$tgt_rec" 'target init calls'
      nat 'target init calls' "$w"
      if [ "$sel" = "NR30" ]; then
        [ "$w" -eq 1 ] || setup_error 'the target did not reach uv_signal_init exactly once'
      else
        [ "$w" -ge 1 ] || setup_error 'the target did not reach uv_signal_init'
      fi
      need w init-real "$tgt_rec" 'target init real'
      [ "$w" -eq 1 ] || setup_error 'the target did not forward a real uv_signal_init'
      if [ "$sel" = "NR30" ]; then
        need w loop-init-calls "$tgt_rec" 'target loop init calls'
        nat 'target loop init calls' "$w"
        [ "$w" -eq 1 ] || setup_error 'the target did not enter uv_loop_init exactly once'
        need w loop-init-real "$tgt_rec" 'target loop init real'
        nat 'target loop init real' "$w"
        [ "$w" -eq 1 ] || setup_error 'the target loop init did not forward a real uv_loop_init'
        need w loop-child-init-calls "$tgt_rec" 'target loop child init calls'
        nat 'target loop child init calls' "$w"
        [ "$w" -eq 1 ] || setup_error 'the loop-init bracket did not forward exactly one child uv_signal_init'
        need w loop-child-init-real "$tgt_rec" 'target loop child init real'
        nat 'target loop child init real' "$w"
        [ "$w" -eq 1 ] || setup_error 'the loop-init bracket did not forward a real child uv_signal_init'
        need w unexpected-init-calls "$tgt_rec" 'target unexpected init calls'
        nat 'target unexpected init calls' "$w"
        [ "$w" -eq 0 ] || setup_error 'the target recorded an unexpected uv_signal_init call'
      fi
      need w start "$tgt_rec" 'target start calls'
      nat 'target start calls' "$w"
      if [ "$sel" = "NR31" ]; then
        [ "$w" -ge 1 ] || setup_error 'the target did not reach uv_signal_start'
      fi
      # Then: the entire parsed target result is exactly the one typed error for the selected
      # operation and the exact signed status; no wildcard or substring match is accepted.
      [ "$v" = "error:${op_name}: EINVAL (-22)" ] ||
        fail "$then_text" \
          "the target task cell was not exactly [error:${op_name}: EINVAL (-22)]: [$v]" \
          "a success, integer sentinel, none/pending, duplicate, prefix, substring or another error is the own-Then failure"
      ;;
    *) setup_error "no assertion for $sel" ;;
  esac
}

# --- dispatch ------------------------------------------------------------------------------------
case "$sel" in
  NR2|NR3|NR4a|NR4b|NR4c|NR4d|NR10|NR12|NR13|NR14a|NR14b|NR14c|NR14d|NR14e|NR14f|NR14g|NR15a|NR15b|NR15c|NR15d|NR15e|NR15f|NR15g|NR15h|NR15i|NR16a|NR16b|NR16c|NR16d|NR16e|NR16f|NR16g|NR16h|NR16i|NR16j|NR16k|NR16l|NR17a|NR17b|NR17c|NR17d|NR17e|NR17f|NR24|NR25|NR26|NR27|NR28|NR32)
    build_native_client
    run_native_client "$sel"
    assert_native
    printf '%s: then held\n' "$sel"
    exit 0
    ;;
  NR30)
    build_native_client
    run_native_client NR30 control
    assert_signal_control
    run_native_client NR30 target
    assert_lean
    printf '%s: then held\n' "$sel"
    exit 0
    ;;
  NR31)
    build_native_client
    run_native_client NR31 control
    assert_signal_control
    run_native_client NR31 target
    assert_lean
    printf '%s: then held\n' "$sel"
    exit 0
    ;;
  NR1|NR5|NR6|NR7|NR8-cancel|NR8-timeout|NR9|NR29)
    build_native_client
    run_native_client "$sel"
    assert_lean
    printf '%s: then held\n' "$sel"
    exit 0
    ;;
  NR5-lease|NR11|NR18|NR19|NR20)
    bounded_build lake build controls >"$tmp/build.log" 2>&1 ||
      setup_error "lake build controls failed" "$(tail -n 20 "$tmp/build.log")"
    bounded lake exe controls --native-owner-safety "$sel" >"$records" 2>"$tmp/run.log"
    code=$?
    [ "$code" -eq 0 ] || setup_error "the controls invocation did not complete" "exit: $code" \
      "$(tail -n 20 "$tmp/run.log")" "$(tail -n 20 "$records")"
    case "$sel" in
      NR5-lease)
        then_text='NR5-lease Then: two distinct TIDs each obtain a successful context-zero drive'
        v="$(only_raw 'nr5lease|' 'lease record')"
        need w tid1 "$v" 'tid1'; need x tid2 "$v" 'tid2'
        neq 'the two drives ran on one thread' "$w" "$x"
        need w result1 "$v" 'result1'; need x result2 "$v" 'result2'
        eq 'the first context-zero drive did not succeed' "$w" "0"
        eq 'the second context-zero drive did not succeed' "$x" "0"
        need w ctx1 "$v" 'ctx1'; eq 'the first drive was not on context zero' "$w" "0"
        need w ctx2 "$v" 'ctx2'; eq 'the second drive was not on context zero' "$w" "0"
        ;;
      NR11)
        then_text='NR11 Then: an off-owner shutdown refuses before bookkeeping mutation'
        v="$(only_raw 'nr11|' 'shutdown record')"
        need w tid-owner "$v" 'owner tid'; need x tid-off "$v" 'off-owner tid'
        neq 'the off-owner call ran on the owner thread' "$w" "$x"
        need w refused "$v" 'refused'; eq 'the off-owner shutdown was not refused' "$w" "1"
        need w prefix "$v" 'prefix'; eq 'the refusal is not the owner-affinity error' "$w" \
          'Io.CarrierLoop: a loop is driven only by its owning carrier thread'
        need w read-ok "$v" 'read result'
        eq 'the owner pending recvRaw did not receive the released payload' "$w" "1"
        need w payload "$v" 'read payload'
        eq 'the owner pending recvRaw received the wrong bytes' "$w" "PAYLOAD"
        ;;
      NR18)
        then_text='NR18 Then: public owner binding fails on a loop freed while unbound'
        v="$(only_raw 'nr18|' 'bind record')"
        need w free "$v" 'free'; eq 'the unbound free did not succeed' "$w" "1"
        need w bind-error "$v" 'bind-error'; eq 'public bindOwner succeeded on the freed loop' "$w" "1"
        ;;
      NR19)
        then_text='NR19 Then: a post-bind pre-drive off-owner native free refuses'
        v="$(only_raw 'nr19|' 'free record')"
        need w tid-owner "$v" 'tid-owner'; need x tid-free "$v" 'tid-free'
        neq 'the free was attempted by the owner' "$w" "$x"
        need w phase "$v" 'phase'; eq 'a drive preceded the free' "$w" "pre-drive"
        need w free "$v" 'free'; eq 'the off-owner native free succeeded' "$w" "0"
        need w owner-run "$v" 'owner run'
        eq 'the owner drained run did not return zero' "$w" "0"
        need w owner-free "$v" 'owner free'
        eq 'the owner did not free the bound context' "$w" "1"
        ;;
      NR20)
        then_text='NR20 Then: a nonzero wrong-owner run_nowait reports IO.Error'
        v="$(only_raw 'nr20|' 'run record')"
        need w tid-owner "$v" 'tid-owner'; need x tid-off "$v" 'tid-off'
        neq 'the off-owner call ran on the owner thread' "$w" "$x"
        need w owner-error "$v" 'owner-error'; eq 'the off-owner call did not report an owner error' "$w" "1"
        need w owner-run "$v" 'owner run'
        eq 'the owner drained run did not remain zero' "$w" "0"
        need w owner-free "$v" 'owner free'
        eq 'the owner did not free the context after the error' "$w" "1"
        ;;
    esac
    printf '%s: then held\n' "$sel"
    exit 0
    ;;
  *)
    setup_error "unknown selector: $sel"
    ;;
esac
