#!/usr/bin/env bash
# Resolve-telemetry contract checks: see tests/resolve-telemetry-contract.md.
#
#   nix develop -c lake build tcpClient
#   nix develop -c bash tests/resolve-telemetry-contract.sh RT1
#   nix develop -c bash tests/resolve-telemetry-contract.sh RT2
#   nix develop -c bash tests/resolve-telemetry-contract.sh RT3
#   nix develop -c bash tests/resolve-telemetry-contract.sh RT4
#   nix develop -c bash tests/resolve-telemetry-contract.sh RT5
#   nix develop -c bash tests/resolve-telemetry-contract.sh RT6
#   nix develop -c bash tests/resolve-telemetry-contract.sh RT7
#   nix develop -c bash tests/resolve-telemetry-contract.sh RT8
#   nix develop -c bash tests/resolve-telemetry-contract.sh RT9
#   nix develop -c bash tests/resolve-telemetry-contract.sh RT10
#   nix develop -c bash tests/resolve-telemetry-contract.sh RT11
#   nix develop -c bash tests/resolve-telemetry-contract.sh RT12
#   nix develop -c bash tests/resolve-telemetry-contract.sh RT13
#   nix develop -c bash tests/resolve-telemetry-contract.sh RT14
#   nix develop -c bash tests/resolve-telemetry-contract.sh RT15
#
# Each check drives a temporary downstream native client through the public `LeanIn.Net.Tcp.connectHost` /
# `connectHostRoot` API and reads the records it prints. The fixture builds the modules the client links, compiles
# the client to C, and links it against the link response the `tcpClient` executable build produced. Nothing here
# calls a private function: the boundary is `connectHost`/`connectHostRoot` and the executable's stdout. The only
# listener is local loopback.
#
# A failure before a scenario's own assertion — the build, the driver link, an absent or repeated record, a
# malformed field, a non-numeric reading, or a missing fixture observation — is a setup error with exit 2. A
# scenario's own Then that does not hold exits 1. The two are never confused.
set -u -o pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root" || {
  printf 'setup error: cannot enter %s\n' "$repo_root" >&2
  exit 2
}

readonly RSP=".lake/build/bin/tcpClient.rsp"
readonly WATCHDOG="${LEANIN_WATCHDOG:-300}"
DRIVER=""
SCENARIO_OUTPUT=""
RECORD_LINE=""
server_pid=""
server_pid2=""
server_pid3=""
server_pid4=""

setup_error() {
  printf 'setup error: %s\n' "$1" >&2
  shift
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 2
}

note() { printf '%s\n' "$*"; }

# bounded <command...> — run the invocation under the watchdog. It bounds a hang; it does not budget a run.
bounded() { timeout "$WATCHDOG" "$@"; }

mkdir -p "$repo_root/.lake" || setup_error "cannot create the package build directory"
tmp="$(mktemp -d "$repo_root/.lake/resolve-telemetry.XXXXXX")"
cleanup() {
  local pid
  for pid in "$server_pid" "$server_pid2" "$server_pid3" "$server_pid4"; do
    if [ -n "$pid" ]; then kill "$pid" 2>/dev/null || true; fi
  done
  rm -rf "$tmp"
}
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

# The temporary driver links the `tcpClient` target's response, so build that target here instead of assuming a
# previously warmed `.lake`.
if ! bounded lake build tcpClient >"$tmp/tcp-client-build.log" 2>&1; then
  setup_error "the tcpClient target did not build" "$(tail -n 20 "$tmp/tcp-client-build.log")"
fi

# --- record parsing ——————————————————————————————————————————————————————————————————————————————————————————

# tokens <record> — the |-separated fields of a record, one per line, newline terminated so a `read` loop
# delivers the last field instead of stopping at EOF without it.
tokens() {
  printf '%s\n' "$1" | tr '|' '\n'
}

# field <key> <record> — print the record's single `key=` value. Exits nonzero when the key is absent, repeated
# or empty, so a value is never bound from a neighbouring field, from a repeat of the key, or from the tail of a
# longer one.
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

# record_is <record> <field>... — true when <record> splits into exactly the named `key=value` fields, in that
# order, each nonempty and appearing once. An extra, missing, empty, reordered or duplicated field is rejected,
# so a near miss that keeps the expected tokens cannot pass.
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

is_nat() {
  case "$1" in '' | *[!0-9]*) return 1 ;; *) return 0 ;; esac
}

# bound_nat_field <variable> <key> <record> <what> — bind the record's single numeric `key` value, or report a
# setup error naming <what>. It writes through `printf -v` rather than stdout so a setup error exits this shell
# instead of a command-substitution subshell.
bound_nat_field() {
  local var="$1" key="$2" rec="$3" what="$4" val
  val="$(field "$key" "$rec")" ||
    setup_error "$what has no single nonempty $key field" "record: [$rec]"
  is_nat "$val" ||
    setup_error "$what's $key is not a numeric reading" "record: [$rec]" "$key=$val"
  printf -v "$var" '%s' "$val"
}

# bound_field <variable> <key> <record> <what> — bind the record's single nonempty `key` value.
bound_field() {
  local var="$1" key="$2" rec="$3" what="$4" val
  val="$(field "$key" "$rec")" ||
    setup_error "$what has no single nonempty $key field" "record: [$rec]"
  printf -v "$var" '%s' "$val"
}

# The general record every RT1–RT6 record carries, and the RT7 cancel record carries before its detector
# fields. It is one list so a driver whose shape drifts cannot pass a check.
readonly -a GENERAL_FIELDS=(
  starts startAt startInflight gaugeAtStart
  dones doneStart doneEnd doneInflight doneSource doneAddresses doneDuration doneDurationOk
  fails failStart failEnd failInflight failFailure failSource failDuration failDurationOk
  cancels cancelStart cancelEnd cancelInflight cancelReason cancelSource cancelDuration cancelDurationOk
  wins wonStart wonEnd wonAddress wonAddressMatches wonStartMatches wonDuration wonDurationOk
  connectFails connectFailAt connectFailError connectFailMessage connectFailSource
  connectCancels connectCancelAt connectCancelSource
  gauge outer outerMessage echoOk events
)

readonly -a RT7_DETECTOR_FIELDS=(
  controlStartedDelta startedDelta startedAtRegisterDelta
  parkedAtRegister parkedAtOuterResolve parkedAfterPass nativeAfterPass
  withdrawn queuedRemoved
)

readonly -a RT11_DETECTOR_FIELDS=(
  controlStartedDelta startedDelta startedAtRegisterDelta
  parkedAtRegister parkedAfterPass withdrawn queuedRemoved
)

readonly -a RT10_FIELDS=(
  rootAtCancel rootAfterGate probe probeClosed probeMessage
)

readonly -a RT10_NOSINK_FIELDS=(
  outer rootAtCancel rootAfterGate probe probeClosed probeMessage
)

# RT12's cancellation record is the general record followed by the failure case's observation: the class and
# message of the error `Task.cancel` returned, the root's value at that returned error, and the one send probe
# through the client the result-ready callback saved.
readonly -a RT12_CANCEL_FIELDS=(
  "${GENERAL_FIELDS[@]}"
  failureClass failureMessage rootAtFailure probe probeClosed probeMessage
)

# RT13's cancellation record is the general record followed by the handoff counter, the error the
# cancellation phase reported (if any), and the fixture's observation of the late IPv4 attempt: whether the
# listener accepted it and whether that accepted socket reached EOF before the fixture's bounded guard expired.
readonly -a RT13_CANCEL_FIELDS=(
  "${GENERAL_FIELDS[@]}"
  handoff cancelClass cancelMessage lateAccepted lateEof
)

# RT14's record: the same-run queue-refusal control and whether a client was staged, the parsed root cell, the
# parsed cleanup result from the public `Task.awaitCleanup` accessor, and the recorded `Task.cancel` outcome
# (not asserted).
readonly -a RT14_FIELDS=(
  queueRefused fillAttempts staged
  rootCell rootMessage
  cleanupClass cleanupMessage
  cancelClass cancelMessage
)

# check_general_shape <record> <what>
check_general_shape() {
  record_is "$1" "${GENERAL_FIELDS[@]}" ||
    setup_error "$2 is not the fixture's general record shape" "record: [$1]"
}

# --- the temporary downstream native client ————————————————————————————————————————————————————————————————

# driver_source <path> — write the temporary Lean client. It imports the narrow public modules the contract
# needs, drives `LeanIn.Net.Tcp.connectHost` with `LeanIn.Net.Resolver.withTrace`, stores typed `TraceEvent`
# values in a mutex-protected array, and prints one record per scenario request or phase.
driver_source() {
  cat >"$1" <<'LEAN'
import LeanIn.Runtime.Multi
import LeanIn.Sched.Executor
import LeanIn.Net.Tcp
import LeanIn.Net.ResolverCache
import Std.Async.TCP

namespace ResolveTelemetryContract

private abbrev Ex := LeanIn.Sched.Executor LeanIn.Task.Item 256

private def ioE {ε α : Type} (act : IO α) : LeanIn.Task.EAsync ε α :=
  LeanIn.Task.EAsync.ofAsync (LeanIn.Task.Async.ofIO act)

private def netIO {α : Type} (act : IO α) : LeanIn.Task.EAsync LeanIn.Net.Error α := ioE act

private def liftIOToNet {α : Type} (a : LeanIn.Task.EAsync IO.Error α) :
    LeanIn.Task.EAsync LeanIn.Net.Error α :=
  ⟨fun k ctx => a.step (fun r ctx' => k (match r with
    | .ok v => .ok v
    | .error e => .error (.io (toString e))) ctx') ctx⟩

private def captureNet {α : Type} (a : LeanIn.Task.EAsync LeanIn.Net.Error α) :
    LeanIn.Task.EAsync LeanIn.Net.Error (Except LeanIn.Net.Error α) :=
  ⟨fun k ctx => a.step (fun r ctx' => k (.ok r) ctx') ctx⟩

private def errorText : LeanIn.Net.Error → String
  | .connect _ => "connect"
  | .dns _     => "dns"
  | .deadline  => "deadline"
  | .cancelled => "cancelled"
  | .busy      => "busy"
  | .closed    => "closed"
  | .io _      => "io"

private def errorMessage : LeanIn.Net.Error → String
  | .connect m | .dns m | .io m => m
  | .deadline | .cancelled | .busy | .closed => ""

private def failureText : LeanIn.Runtime.Io.ResolveFailure → String
  | .failed m => s!"failed:{m}"
  | .local m  => s!"local:{m}"

private def sourceText : LeanIn.Net.ResolvedSource → String
  | .libuv  => "libuv"
  | .cache  => "cache"
  | .custom => "custom"

private def reasonText : LeanIn.Net.TraceCancelReason → String
  | .deadline => "deadline"
  | .caller   => "caller"

private def exchangeText (c : LeanIn.Net.Tcp.Client) (payload : String) :
    LeanIn.Task.EAsync LeanIn.Net.Error String := do
  liftIOToNet (LeanIn.Net.Tcp.send c payload.toUTF8)
  match ← liftIOToNet (LeanIn.Net.Tcp.recv c 4096 none) with
  | some bytes => return String.fromUTF8! bytes
  | none       => throw (.io "the fixture closed before echoing")

private def closeQuietly (c : LeanIn.Net.Tcp.Client) :
    LeanIn.Task.EAsync LeanIn.Net.Error Unit := do
  let _ ← captureNet (liftIOToNet (LeanIn.Net.Tcp.close c))
  pure ()

/-- One send on a held client. The client-closed refusal is the `IO.Error.userError` `Tcp.send` raises once
admission is closed; the probe reports it separately from every other IO failure. -/
private def sendProbe (c : LeanIn.Net.Tcp.Client) (payload : String) :
    LeanIn.Task.EAsync LeanIn.Net.Error (String × Nat × String) := do
  match ← captureNet (liftIOToNet (LeanIn.Net.Tcp.send c payload.toUTF8)) with
  | .ok () => pure ("ok", 0, "-")
  | .error err =>
      match err with
      | .io m =>
          pure ("error", if m == "Tcp.Client: the connection is closed" then 1 else 0, m)
      | _ => pure ("error", 0, errorText err)

/-- Read one echo on a client that admitted the probe, and report whether it is the exact payload. -/
private def recvEcho (c : LeanIn.Net.Tcp.Client) (payload : String) :
    LeanIn.Task.EAsync LeanIn.Net.Error Nat := do
  match ← captureNet (liftIOToNet (LeanIn.Net.Tcp.recv c 4096 none)) with
  | .ok (some bytes) => pure (if String.fromUTF8! bytes == payload then 1 else 0)
  | .ok none => pure 0
  | .error _ => pure 0

private def connectAndEcho (host : String) (port : UInt16) (resolver : LeanIn.Net.Resolver)
    (payload : String) : LeanIn.Task.EAsync LeanIn.Net.Error (String × String × Nat) := do
  let result ← captureNet (LeanIn.Net.Tcp.connectHost host port (resolver := resolver))
  match result with
  | .error err => pure (errorText err, errorMessage err, 0)
  | .ok c =>
      let exchanged ← captureNet (exchangeText c payload)
      closeQuietly c
      match exchanged with
      | .ok text => pure ("ok", "", if text == payload then 1 else 0)
      | .error err => pure (errorText err, errorMessage err, 0)

private def connectOutcome (host : String) (port : UInt16) (resolver : LeanIn.Net.Resolver) :
    LeanIn.Task.EAsync LeanIn.Net.Error (String × String) := do
  let result ← captureNet (LeanIn.Net.Tcp.connectHost host port (resolver := resolver))
  match result with
  | .ok c => do closeQuietly c; pure ("ok", "")
  | .error err => pure (errorText err, errorMessage err)

private def outcomeText (r : Except LeanIn.Net.Error LeanIn.Net.Tcp.Client) :
    LeanIn.Task.EAsync LeanIn.Net.Error (String × String) :=
  match r with
  | .ok c => do closeQuietly c; pure ("ok", "")
  | .error err => pure (errorText err, errorMessage err)

private def rootText {α : Type} (r : Except LeanIn.Net.Error α) : String :=
  match r with
  | .ok _ => "ok"
  | .error err => errorText err

private def rootMessage {α : Type} (r : Except LeanIn.Net.Error α) : String :=
  match r with
  | .ok _ => ""
  | .error err => errorMessage err

private def captureResolve {α : Type} (a : LeanIn.Task.EAsync LeanIn.Runtime.Io.ResolveFailure α) :
    LeanIn.Task.EAsync LeanIn.Net.Error (Except LeanIn.Runtime.Io.ResolveFailure α) :=
  ⟨fun k ctx => a.step (fun r ctx' => k (.ok r) ctx') ctx⟩

private def stats {ε : Type} : LeanIn.Task.EAsync ε LeanIn.Runtime.Io.ResolveStats :=
  ioE LeanIn.Runtime.Io.resolveStats

private def awaitJoin {ε α : Type} (j : LeanIn.Task.Join α) : LeanIn.Task.EAsync ε α :=
  ⟨fun k ctx => LeanIn.Task.Join.onReady j ctx (fun v ctx' => k (.ok v) ctx')⟩

private def awaitJoinPlain {α : Type} (j : LeanIn.Task.Join α) : LeanIn.Task.Async α :=
  ⟨fun k ctx => LeanIn.Task.Join.onReady j ctx (fun v ctx' => k v ctx')⟩

private def resolveJoinPlain {α : Type} (j : LeanIn.Task.Join α) (v : α) :
    LeanIn.Task.Async Unit := do
  let push ← LeanIn.Task.Async.push
  let _ ← LeanIn.Task.Async.ofIO (LeanIn.Task.Join.resolveFirst j push v)
  pure ()

private def resolveJoin {ε α : Type} (j : LeanIn.Task.Join α) (v : α) :
    LeanIn.Task.EAsync ε Unit := do
  let push ← LeanIn.Task.EAsync.ofAsync LeanIn.Task.Async.push
  LeanIn.Task.EAsync.ofAsync (LeanIn.Task.Async.ofIO (LeanIn.Task.Join.resolve j push v))

private def resolveJoinFirst {ε α : Type} (j : LeanIn.Task.Join α) (v : α) :
    LeanIn.Task.EAsync ε Unit := do
  let push ← LeanIn.Task.EAsync.ofAsync LeanIn.Task.Async.push
  LeanIn.Task.EAsync.ofAsync (LeanIn.Task.Async.ofIO (LeanIn.Task.Join.resolveFirst j push v))

private def awaitResolve {α : Type} (a : LeanIn.Task.EAsync LeanIn.Runtime.Io.ResolveFailure α) :
    LeanIn.Task.EAsync LeanIn.Net.Error (Except LeanIn.Runtime.Io.ResolveFailure α) :=
  ⟨fun k ctx => a.step (fun r ctx' => k (.ok r) ctx') ctx⟩

private def gated {ε : Type} (fills : IO.Ref Nat) (entered release : LeanIn.Task.Join Unit) :
    LeanIn.Task.EAsync ε Unit := do
  ioE (fills.modify (fun n => n + 1))
  resolveJoinFirst entered ()
  awaitJoin release

private def spawnNet {α : Type} (a : LeanIn.Task.EAsync LeanIn.Net.Error α) :
    LeanIn.Task.EAsync LeanIn.Net.Error (LeanIn.Task.Task (Except LeanIn.Net.Error α)) :=
  LeanIn.Task.MonadAsync.spawn a

private def spawnRootNet {α : Type} (a : LeanIn.Task.EAsync LeanIn.Net.Error α)
    (resultReady : Except LeanIn.Net.Error α → LeanIn.Task.Async Unit) :
    LeanIn.Task.Async (LeanIn.Task.Task (Except LeanIn.Net.Error α)) :=
  LeanIn.Task.Async.spawnRoot a resultReady

/-- Start a computation through the public `Task.Async.spawn` a task owner reaches. -/
private def spawnTask {α : Type} (a : LeanIn.Task.EAsync LeanIn.Net.Error α) :
    LeanIn.Task.EAsync LeanIn.Net.Error (LeanIn.Task.Task (Except LeanIn.Net.Error α)) :=
  LeanIn.Task.EAsync.ofAsync (LeanIn.Task.Async.spawn a)

/-- Await a raw `Except`-valued handle without letting the result's error channel short-circuit the caller. -/
private def captureTask {α : Type} (h : LeanIn.Task.Task (Except LeanIn.Net.Error α)) :
    LeanIn.Task.EAsync LeanIn.Net.Error (Except LeanIn.Net.Error α) :=
  ⟨fun k ctx => (LeanIn.Task.Async.await h).step (fun r ctx' => k (.ok r) ctx') ctx⟩

private def awaitNet {α : Type} (h : LeanIn.Task.Task (Except LeanIn.Net.Error α)) :
    LeanIn.Task.EAsync LeanIn.Net.Error α :=
  LeanIn.Task.MonadAwait.await h

private def cancelNet {α : Type} (hooks : LeanIn.Runtime.Hooks) (h : LeanIn.Task.Task α) (v : α) :
    LeanIn.Task.EAsync LeanIn.Net.Error Unit := do
  let push ← LeanIn.Task.EAsync.ofAsync LeanIn.Task.Async.push
  LeanIn.Task.EAsync.ofAsync (LeanIn.Task.Async.ofIO (LeanIn.Runtime.Leaf.cancel hooks h push v))

/-- Cancel a handle through the public task-level `Task.cancel` with the running step's own push route. -/
private def taskCancelNet {α : Type} (h : LeanIn.Task.Task α) (v : α) :
    LeanIn.Task.EAsync LeanIn.Net.Error Unit := do
  let push ← LeanIn.Task.EAsync.ofAsync LeanIn.Task.Async.push
  LeanIn.Task.EAsync.ofAsync (LeanIn.Task.Async.ofIO (LeanIn.Task.Task.cancel h push v))

private def runNowait : LeanIn.Task.EAsync LeanIn.Net.Error Unit := do
  let _ ← LeanIn.Task.EAsync.ofAsync (LeanIn.Task.Async.ofIO LeanIn.Runtime.npUvRunNowait)
  pure ()

private def eventHost : LeanIn.Net.TraceEvent → String
  | .resolveStart h _ _ _ => h
  | .resolveDone h _ _ _ _ _ _ => h
  | .resolveFailed h _ _ _ _ _ _ => h
  | .resolveCancelled h _ _ _ _ _ _ => h
  | .connectWon h _ _ _ _ => h
  | .connectFailed h _ _ _ _ => h
  | .connectCancelled h _ _ _ => h

private def eventPort : LeanIn.Net.TraceEvent → Nat
  | .resolveStart _ p _ _ => p
  | .resolveDone _ p _ _ _ _ _ => p
  | .resolveFailed _ p _ _ _ _ _ => p
  | .resolveCancelled _ p _ _ _ _ _ => p
  | .connectWon _ p _ _ _ => p
  | .connectFailed _ p _ _ _ => p
  | .connectCancelled _ p _ _ => p

private structure StartObs where
  atNanos : Nat
  inflight : Nat

private structure DoneObs where
  startNanos : Nat
  endNanos : Nat
  inflight : Nat
  source : LeanIn.Net.ResolvedSource
  addresses : Nat
  duration : Option Nat

private structure FailObs where
  startNanos : Nat
  endNanos : Nat
  inflight : Nat
  failure : LeanIn.Runtime.Io.ResolveFailure
  source : LeanIn.Net.ResolvedSource
  duration : Option Nat

private structure CancelObs where
  startNanos : Nat
  endNanos : Nat
  inflight : Nat
  reason : LeanIn.Net.TraceCancelReason
  source : LeanIn.Net.ResolvedSource
  duration : Option Nat

private structure WinObs where
  address : Std.Net.SocketAddress
  startNanos : Nat
  endNanos : Nat
  duration : Option Nat

private structure ConnectFailObs where
  atNanos : Nat
  error : LeanIn.Net.Error
  source : LeanIn.Net.ResolvedSource

private structure ConnectCancelObs where
  atNanos : Nat
  source : LeanIn.Net.ResolvedSource

private structure Obs where
  total : Nat := 0
  starts : Array StartObs := #[]
  dones : Array DoneObs := #[]
  fails : Array FailObs := #[]
  cancels : Array CancelObs := #[]
  wins : Array WinObs := #[]
  connectFails : Array ConnectFailObs := #[]
  connectCancels : Array ConnectCancelObs := #[]

private def collect (evs : Array LeanIn.Net.TraceEvent) (host : String) (port : Nat) : Obs :=
  evs.foldl (fun o ev =>
    if eventHost ev == host && eventPort ev == port then
      match ev with
      | .resolveStart _ _ atN inflight =>
          { o with total := o.total + 1,
                   starts := o.starts.push { atNanos := atN, inflight := inflight } }
      | .resolveDone _ _ startNanos endNanos inflight source addresses =>
          { o with total := o.total + 1,
                   dones := o.dones.push
                     { startNanos := startNanos, endNanos := endNanos, inflight := inflight,
                       source := source, addresses := addresses,
                       duration := LeanIn.Net.TraceEvent.durationNanos? ev } }
      | .resolveFailed _ _ startNanos endNanos inflight failure source =>
          { o with total := o.total + 1,
                   fails := o.fails.push
                     { startNanos := startNanos, endNanos := endNanos, inflight := inflight,
                       failure := failure, source := source,
                       duration := LeanIn.Net.TraceEvent.durationNanos? ev } }
      | .resolveCancelled _ _ startNanos endNanos inflight reason source =>
          { o with total := o.total + 1,
                   cancels := o.cancels.push
                     { startNanos := startNanos, endNanos := endNanos, inflight := inflight,
                       reason := reason, source := source,
                       duration := LeanIn.Net.TraceEvent.durationNanos? ev } }
      | .connectWon _ _ address startNanos endNanos =>
          { o with total := o.total + 1,
                   wins := o.wins.push
                     { address := address, startNanos := startNanos, endNanos := endNanos,
                       duration := LeanIn.Net.TraceEvent.durationNanos? ev } }
      | .connectFailed _ _ atNanos error source =>
          { o with total := o.total + 1,
                   connectFails := o.connectFails.push
                     { atNanos := atNanos, error := error, source := source } }
      | .connectCancelled _ _ atNanos source =>
          { o with total := o.total + 1,
                   connectCancels := o.connectCancels.push
                     { atNanos := atNanos, source := source } }
    else o) {}

private def after {α : Type} (evs : Array α) (n : Nat) : Array α :=
  (evs.toList.drop n).toArray

private def gaugeRead {ε : Type} (r : LeanIn.Net.Resolver) : LeanIn.Task.EAsync ε String :=
  match r.traceGauge? with
  | some gauge => do
      let n ← ioE (LeanIn.Net.TraceGauge.current gauge)
      pure (toString n)
  | none => pure "absent"

private def gaugeCurrent {ε : Type} (r : LeanIn.Net.Resolver) : LeanIn.Task.EAsync ε Nat :=
  match r.traceGauge? with
  | some gauge => ioE (LeanIn.Net.TraceGauge.current gauge)
  | none => pure 0

private def obsText (tag : String) (expectedAddress : Std.Net.SocketAddress)
    (startObs finalObs : Obs) (gaugeAtStart : Nat)
    (gauge outer outerMessage : String) (echoOk : Nat) : String :=
  let st := startObs.starts[0]?
  let dn := finalObs.dones[0]?
  let fl := finalObs.fails[0]?
  let cn := finalObs.cancels[0]?
  let wn := finalObs.wins[0]?
  let cf := finalObs.connectFails[0]?
  let cc := finalObs.connectCancels[0]?
  let startAt := match st with | some s => s.atNanos | none => 0
  let startInflight := match st with | some s => s.inflight | none => 0
  let doneStart := match dn with | some d => d.startNanos | none => 0
  let doneEnd := match dn with | some d => d.endNanos | none => 0
  let doneInflight := match dn with | some d => d.inflight | none => 0
  let doneSource := match dn with | some d => sourceText d.source | none => "-"
  let doneAddresses := match dn with | some d => d.addresses | none => 0
  let doneDuration := match dn with | some d => d.duration.getD 0 | none => 0
  let doneDurationOk := match dn with
    | some d => if d.endNanos >= d.startNanos &&
        d.duration == some (d.endNanos - d.startNanos) then 1 else 0
    | none => 0
  let failStart := match fl with | some f => f.startNanos | none => 0
  let failEnd := match fl with | some f => f.endNanos | none => 0
  let failInflight := match fl with | some f => f.inflight | none => 0
  let failFailure := match fl with | some f => failureText f.failure | none => "-"
  let failSource := match fl with | some f => sourceText f.source | none => "-"
  let failDuration := match fl with | some f => f.duration.getD 0 | none => 0
  let failDurationOk := match fl with
    | some f => if f.endNanos >= f.startNanos &&
        f.duration == some (f.endNanos - f.startNanos) then 1 else 0
    | none => 0
  let cancelStart := match cn with | some c => c.startNanos | none => 0
  let cancelEnd := match cn with | some c => c.endNanos | none => 0
  let cancelInflight := match cn with | some c => c.inflight | none => 0
  let cancelReason := match cn with | some c => reasonText c.reason | none => "-"
  let cancelSource := match cn with | some c => sourceText c.source | none => "-"
  let cancelDuration := match cn with | some c => c.duration.getD 0 | none => 0
  let cancelDurationOk := match cn with
    | some c => if c.endNanos >= c.startNanos &&
        c.duration == some (c.endNanos - c.startNanos) then 1 else 0
    | none => 0
  let wonStart := match wn with | some w => w.startNanos | none => 0
  let wonEnd := match wn with | some w => w.endNanos | none => 0
  let wonAddress := match wn with | some w => toString w.address | none => "-"
  let wonDuration := match wn with | some w => w.duration.getD 0 | none => 0
  let wonDurationOk := match wn with
    | some w => if w.endNanos >= w.startNanos &&
        w.duration == some (w.endNanos - w.startNanos) then 1 else 0
    | none => 0
  let wonStartMatches := match wn, st with
    | some w, some s => if w.startNanos == s.atNanos then 1 else 0
    | _, _ => 0
  let wonAddressMatches := match wn with
    | some w => if w.address == expectedAddress then 1 else 0
    | none => 0
  let connectFailAt := match cf with | some c => c.atNanos | none => 0
  let connectFailError := match cf with | some c => errorText c.error | none => "-"
  let connectFailMessage := match cf with | some c => errorMessage c.error | none => "-"
  let connectFailSource := match cf with | some c => sourceText c.source | none => "-"
  let connectCancelAt := match cc with | some c => c.atNanos | none => 0
  let connectCancelSource := match cc with | some c => sourceText c.source | none => "-"
  let outerMessageText := if outerMessage.isEmpty then "-" else outerMessage
  let connectFailMessageText := if connectFailMessage.isEmpty then "-" else connectFailMessage
  s!"{tag}|starts={startObs.starts.size}|startAt={startAt}|startInflight={startInflight}|gaugeAtStart={gaugeAtStart}|dones={finalObs.dones.size}|doneStart={doneStart}|doneEnd={doneEnd}|doneInflight={doneInflight}|doneSource={doneSource}|doneAddresses={doneAddresses}|doneDuration={doneDuration}|doneDurationOk={doneDurationOk}|fails={finalObs.fails.size}|failStart={failStart}|failEnd={failEnd}|failInflight={failInflight}|failFailure={failFailure}|failSource={failSource}|failDuration={failDuration}|failDurationOk={failDurationOk}|cancels={finalObs.cancels.size}|cancelStart={cancelStart}|cancelEnd={cancelEnd}|cancelInflight={cancelInflight}|cancelReason={cancelReason}|cancelSource={cancelSource}|cancelDuration={cancelDuration}|cancelDurationOk={cancelDurationOk}|wins={finalObs.wins.size}|wonStart={wonStart}|wonEnd={wonEnd}|wonAddress={wonAddress}|wonAddressMatches={wonAddressMatches}|wonStartMatches={wonStartMatches}|wonDuration={wonDuration}|wonDurationOk={wonDurationOk}|connectFails={finalObs.connectFails.size}|connectFailAt={connectFailAt}|connectFailError={connectFailError}|connectFailMessage={connectFailMessageText}|connectFailSource={connectFailSource}|connectCancels={finalObs.connectCancels.size}|connectCancelAt={connectCancelAt}|connectCancelSource={connectCancelSource}|gauge={gauge}|outer={outer}|outerMessage={outerMessageText}|echoOk={echoOk}|events={finalObs.total}"

private def sink (events : IO.Ref (Array LeanIn.Net.TraceEvent)) :
    LeanIn.Net.TraceEvent → IO Unit :=
  fun ev => events.modify (fun evs => evs.push ev)

private def traceGaugeAtStart (startObs : Obs) : Nat :=
  match startObs.starts[0]? with
  | some s => s.inflight
  | none => 0

private def runRT1 (port : UInt16) (payload : String) : LeanIn.Task.EAsync LeanIn.Net.Error Unit := do
  let events ← netIO (IO.mkRef (#[] : Array LeanIn.Net.TraceEvent))
  let custom : LeanIn.Net.Resolver :=
    { resolve := fun _ _ =>
        pure (#[LeanIn.Net.Resolved.ofAddress (LeanIn.Runtime.loopback port)] : Array LeanIn.Net.Resolved) }
  let traced ← netIO (LeanIn.Net.Resolver.withTrace custom (sink events))
  let (outer, outerMessage, echoOk) ← connectAndEcho "loopback.resolve-telemetry" port traced payload
  let gauge ← gaugeRead traced
  let evs ← netIO events.get
  let obs := collect evs "loopback.resolve-telemetry" port.toNat
  netIO (IO.println (obsText "resolveTelemetry|RT1" (LeanIn.Runtime.loopback port) obs obs (traceGaugeAtStart obs)
    gauge outer outerMessage echoOk))

private def runRT2 (port : UInt16) (payload : String) : LeanIn.Task.EAsync LeanIn.Net.Error Unit := do
  let events ← netIO (IO.mkRef (#[] : Array LeanIn.Net.TraceEvent))
  let traced ← netIO (LeanIn.Net.Resolver.withTrace LeanIn.Net.Resolver.default (sink events))
  let (outer, outerMessage, echoOk) ← connectAndEcho "127.0.0.1" port traced payload
  let gauge ← gaugeRead traced
  let evs ← netIO events.get
  let obs := collect evs "127.0.0.1" port.toNat
  netIO (IO.println (obsText "resolveTelemetry|RT2" (LeanIn.Runtime.loopback port) obs obs (traceGaugeAtStart obs)
    gauge outer outerMessage echoOk))

private def hookedClock (instant : IO.Ref Nat) : IO LeanIn.Runtime.Clock := do
  let live ← LeanIn.Runtime.Clock.live <$> LeanIn.Runtime.Hooks.new
  return { live with now := do return (← instant.get) * 1000000 }

private def cacheConfig (clock : LeanIn.Runtime.Clock) : LeanIn.Net.ResolverCache.Config :=
  { ttl := Std.Time.Millisecond.Offset.ofNat 60000
    negativeTtl := Std.Time.Millisecond.Offset.ofNat 60000
    maxEntries := 4
    clock := some clock }

private def runRT3 (port : UInt16) : LeanIn.Task.EAsync LeanIn.Net.Error Unit := do
  let instant ← netIO (IO.mkRef (0 : Nat))
  let clock ← netIO (hookedClock instant)
  let events ← netIO (IO.mkRef (#[] : Array LeanIn.Net.TraceEvent))
  let upstream : LeanIn.Net.Resolver :=
    { resolve := fun _ _ =>
        pure (#[LeanIn.Net.Resolved.ofAddress (LeanIn.Runtime.loopback port)] : Array LeanIn.Net.Resolved) }
  let traced ← netIO (LeanIn.Net.Resolver.withTrace upstream (sink events))
  let cache ← netIO (LeanIn.Net.ResolverCache.new traced (cacheConfig clock))
  let resolver := LeanIn.Net.ResolverCache.Cache.resolver cache
  let (outer1, message1, echo1) ← connectAndEcho "cache.resolve-telemetry" port resolver "rt3-miss"
  let gauge1 ← gaugeRead traced
  let evs1 ← netIO events.get
  let len1 := evs1.size
  let obs1 := collect evs1 "cache.resolve-telemetry" port.toNat
  netIO (IO.println (obsText "resolveTelemetry|RT3|first" (LeanIn.Runtime.loopback port) obs1 obs1 (traceGaugeAtStart obs1)
    gauge1 outer1 message1 echo1))
  let (outer2, message2, echo2) ← connectAndEcho "cache.resolve-telemetry" port resolver "rt3-hit"
  let gauge2 ← gaugeRead traced
  let evs2 ← netIO events.get
  let obs2 := collect (after evs2 len1) "cache.resolve-telemetry" port.toNat
  netIO (IO.println (obsText "resolveTelemetry|RT3|second" (LeanIn.Runtime.loopback port) obs2 obs2 (traceGaugeAtStart obs2)
    gauge2 outer2 message2 echo2))

private def runRT4 (port : UInt16) : LeanIn.Task.EAsync LeanIn.Net.Error Unit := do
  let instant ← netIO (IO.mkRef (0 : Nat))
  let clock ← netIO (hookedClock instant)
  let events ← netIO (IO.mkRef (#[] : Array LeanIn.Net.TraceEvent))
  let upstream : LeanIn.Net.Resolver :=
    { resolve := fun _ _ => pure (#[] : Array LeanIn.Net.Resolved) }
  let traced ← netIO (LeanIn.Net.Resolver.withTrace upstream (sink events))
  let cache ← netIO (LeanIn.Net.ResolverCache.new traced (cacheConfig clock))
  let resolver := LeanIn.Net.ResolverCache.Cache.resolver cache
  let (outer1, message1) ← connectOutcome "negative.resolve-telemetry" port resolver
  let gauge1 ← gaugeRead traced
  let evs1 ← netIO events.get
  let len1 := evs1.size
  let obs1 := collect evs1 "negative.resolve-telemetry" port.toNat
  netIO (IO.println (obsText "resolveTelemetry|RT4|first" (LeanIn.Runtime.loopback port) obs1 obs1 (traceGaugeAtStart obs1)
    gauge1 outer1 message1 0))
  let (outer2, message2) ← connectOutcome "negative.resolve-telemetry" port resolver
  let gauge2 ← gaugeRead traced
  let evs2 ← netIO events.get
  let obs2 := collect (after evs2 len1) "negative.resolve-telemetry" port.toNat
  netIO (IO.println (obsText "resolveTelemetry|RT4|second" (LeanIn.Runtime.loopback port) obs2 obs2 (traceGaugeAtStart obs2)
    gauge2 outer2 message2 0))

private def runRT5 (port : UInt16) : LeanIn.Task.EAsync LeanIn.Net.Error Unit := do
  let instant ← netIO (IO.mkRef (0 : Nat))
  let clock ← netIO (hookedClock instant)
  let events ← netIO (IO.mkRef (#[] : Array LeanIn.Net.TraceEvent))
  let upstream : LeanIn.Net.Resolver :=
    { resolve := fun _ _ => throw (.failed "fixture refusal") }
  let traced ← netIO (LeanIn.Net.Resolver.withTrace upstream (sink events))
  let cache ← netIO (LeanIn.Net.ResolverCache.new traced (cacheConfig clock))
  let resolver := LeanIn.Net.ResolverCache.Cache.resolver cache
  let (outer1, message1) ← connectOutcome "refused.resolve-telemetry" port resolver
  let gauge1 ← gaugeRead traced
  let evs1 ← netIO events.get
  let len1 := evs1.size
  let obs1 := collect evs1 "refused.resolve-telemetry" port.toNat
  netIO (IO.println (obsText "resolveTelemetry|RT5|first" (LeanIn.Runtime.loopback port) obs1 obs1 (traceGaugeAtStart obs1)
    gauge1 outer1 message1 0))
  let (outer2, message2) ← connectOutcome "refused.resolve-telemetry" port resolver
  let gauge2 ← gaugeRead traced
  let evs2 ← netIO events.get
  let obs2 := collect (after evs2 len1) "refused.resolve-telemetry" port.toNat
  netIO (IO.println (obsText "resolveTelemetry|RT5|second" (LeanIn.Runtime.loopback port) obs2 obs2 (traceGaugeAtStart obs2)
    gauge2 outer2 message2 0))

private def runRT6 (port : UInt16) : LeanIn.Task.EAsync LeanIn.Net.Error Unit := do
  let enteredA ← netIO (LeanIn.Task.Join.new : IO (LeanIn.Task.Join Unit))
  let enteredB ← netIO (LeanIn.Task.Join.new : IO (LeanIn.Task.Join Unit))
  let releaseA ← netIO (LeanIn.Task.Join.new : IO (LeanIn.Task.Join Unit))
  let releaseB ← netIO (LeanIn.Task.Join.new : IO (LeanIn.Task.Join Unit))
  let eventsA ← netIO (IO.mkRef (#[] : Array LeanIn.Net.TraceEvent))
  let eventsB ← netIO (IO.mkRef (#[] : Array LeanIn.Net.TraceEvent))
  let resolverA : LeanIn.Net.Resolver :=
    { resolve := fun _ _ => do
        resolveJoin enteredA ()
        awaitJoin releaseA
        pure (#[] : Array LeanIn.Net.Resolved) }
  let resolverB : LeanIn.Net.Resolver :=
    { resolve := fun _ _ => do
        resolveJoin enteredB ()
        awaitJoin releaseB
        pure (#[] : Array LeanIn.Net.Resolved) }
  let tracedA ← netIO (LeanIn.Net.Resolver.withTrace resolverA (sink eventsA))
  let tracedB ← netIO (LeanIn.Net.Resolver.withTrace resolverB (sink eventsB))
  let taskA ← spawnNet (captureNet (LeanIn.Net.Tcp.connectHost "alpha.resolve-telemetry" port
    (resolver := tracedA)))
  let taskB ← spawnNet (captureNet (LeanIn.Net.Tcp.connectHost "beta.resolve-telemetry" port
    (resolver := tracedB)))
  awaitJoin enteredA
  awaitJoin enteredB
  let startEventsA ← netIO eventsA.get
  let startEventsB ← netIO eventsB.get
  let startA := collect startEventsA "alpha.resolve-telemetry" port.toNat
  let startB := collect startEventsB "beta.resolve-telemetry" port.toNat
  let gaugeAstart ← gaugeCurrent tracedA
  let gaugeBstart ← gaugeCurrent tracedB
  resolveJoin releaseA ()
  resolveJoin releaseB ()
  let resultA ← awaitNet taskA
  let resultB ← awaitNet taskB
  let (outerA, messageA) ← outcomeText resultA
  let (outerB, messageB) ← outcomeText resultB
  let gaugeA ← gaugeRead tracedA
  let gaugeB ← gaugeRead tracedB
  let evsA ← netIO eventsA.get
  let evsB ← netIO eventsB.get
  let finalA := collect evsA "alpha.resolve-telemetry" port.toNat
  let finalB := collect evsB "beta.resolve-telemetry" port.toNat
  netIO (IO.println (obsText "resolveTelemetry|RT6|alpha" (LeanIn.Runtime.loopback port) startA finalA gaugeAstart gaugeA
    outerA messageA 0))
  netIO (IO.println (obsText "resolveTelemetry|RT6|beta" (LeanIn.Runtime.loopback port) startB finalB gaugeBstart gaugeB
    outerB messageB 0))

private def runRT7 (e : Ex) : LeanIn.Task.EAsync LeanIn.Net.Error Unit := do
  let beforeControl ← stats
  let _ ← captureResolve (LeanIn.Runtime.Io.resolveCheckedOnRegistered "127.0.0.1" 80 (pure ()) :
    LeanIn.Task.EAsync LeanIn.Runtime.Io.ResolveFailure (Array Std.Net.SocketAddress))
  let afterControl ← stats
  let controlDelta := afterControl.started - beforeControl.started
  let gate ← netIO (LeanIn.Task.Join.new : IO (LeanIn.Task.Join Unit))
  let parkedAtRegister ← netIO (IO.mkRef (0 : Nat))
  let startedAtRegister ← netIO (IO.mkRef (0 : Nat))
  let events ← netIO (IO.mkRef (#[] : Array LeanIn.Net.TraceEvent))
  let hooks ← netIO LeanIn.Runtime.Hooks.new
  let beforeCancel ← stats
  let adapter : LeanIn.Net.Resolver :=
    { source := .libuv
      resolve := fun host port => do
        let addrs ← LeanIn.Runtime.Io.resolveCheckedOnRegistered host port.toUInt16 (do
          parkedAtRegister.set (← LeanIn.Runtime.Io.parkedResolves)
          startedAtRegister.set (← LeanIn.Runtime.Io.resolveStats).started
          LeanIn.Task.Join.resolveFirst gate (LeanIn.Runtime.sharedPush e) ())
        return addrs.map LeanIn.Net.Resolved.ofAddress }
  let traced ← netIO (LeanIn.Net.Resolver.withTrace adapter (sink events))
  let task ← spawnNet (captureNet (LeanIn.Net.Tcp.connectHost "127.0.0.1" 80 (resolver := traced)))
  awaitJoin gate
  cancelNet hooks task (.ok (.error .cancelled))
  runNowait
  let afterCancel ← stats
  let result ← awaitNet task
  let (outerCancel, messageCancel) ← outcomeText result
  let gauge ← gaugeRead traced
  let evs ← netIO events.get
  let obs := collect evs "127.0.0.1" 80
  let startedDelta := afterCancel.started - beforeCancel.started
  let startedAt ← netIO startedAtRegister.get
  let parkedAtRegisterVal ← netIO parkedAtRegister.get
  let startedAtRegisterDelta := startedAt - beforeCancel.started
  let parkedAtOuter := afterCancel.parkedAtOuterResolve
  let parkedAfterPass := afterCancel.parked
  let nativeAfterPass := afterCancel.native
  let withdrawn := afterCancel.withdrawn - beforeCancel.withdrawn
  let queuedRemoved := afterCancel.queuedRemoved - beforeCancel.queuedRemoved
  netIO (IO.println (obsText "resolveTelemetry|RT7|cancel" (LeanIn.Runtime.loopback 80) obs obs (traceGaugeAtStart obs)
    gauge outerCancel messageCancel 0 ++
    s!"|controlStartedDelta={controlDelta}|startedDelta={startedDelta}|startedAtRegisterDelta={startedAtRegisterDelta}|parkedAtRegister={parkedAtRegisterVal}|parkedAtOuterResolve={parkedAtOuter}|parkedAfterPass={parkedAfterPass}|nativeAfterPass={nativeAfterPass}|withdrawn={withdrawn}|queuedRemoved={queuedRemoved}"))
  let deadGate ← netIO (LeanIn.Task.Join.new : IO (LeanIn.Task.Join Unit))
  let events2 ← netIO (IO.mkRef (#[] : Array LeanIn.Net.TraceEvent))
  let deadResolver : LeanIn.Net.Resolver :=
    { source := .custom
      resolve := fun _ _ => do
        awaitJoin deadGate
        pure (#[] : Array LeanIn.Net.Resolved) }
  let traced2 ← netIO (LeanIn.Net.Resolver.withTrace deadResolver (sink events2))
  let result2 ← captureNet (LeanIn.Net.Tcp.connectHost "127.0.0.1" 80
    (timeout := Std.Time.Millisecond.Offset.ofNat 0) (resolver := traced2))
  let (outerDead, messageDead) ← match result2 with
    | .ok c => do closeQuietly c; pure ("ok", "")
    | .error err => pure (errorText err, errorMessage err)
  let gauge2 ← gaugeRead traced2
  let evs2 ← netIO events2.get
  let obs2 := collect evs2 "127.0.0.1" 80
  netIO (IO.println (obsText "resolveTelemetry|RT7|deadline" (LeanIn.Runtime.loopback 80) obs2 obs2 (traceGaugeAtStart obs2)
    gauge2 outerDead messageDead 0))

private def runNested (scenario : String) (e : Ex) (portA portB : UInt16) (refuse : Bool) :
    LeanIn.Task.EAsync LeanIn.Net.Error Unit := do
  let host := "nested.resolve-telemetry"
  let instant ← netIO (IO.mkRef (0 : Nat))
  let clock ← netIO (hookedClock instant)
  let events ← netIO (IO.mkRef (#[] : Array LeanIn.Net.TraceEvent))
  let startCount ← netIO (IO.mkRef (0 : Nat))
  let bothStarted ← netIO (LeanIn.Task.Join.new : IO (LeanIn.Task.Join Unit))
  let fills ← netIO (IO.mkRef (0 : Nat))
  let entered ← netIO (LeanIn.Task.Join.new : IO (LeanIn.Task.Join Unit))
  let release ← netIO (LeanIn.Task.Join.new : IO (LeanIn.Task.Join Unit))
  let origin : LeanIn.Net.Resolver :=
    { resolve := fun _ _ =>
        if refuse then throw (.failed "nested refusal")
        else pure (#[] : Array LeanIn.Net.Resolved) }
  let innerCache ← netIO (LeanIn.Net.ResolverCache.new origin (cacheConfig clock))
  let innerResolver := LeanIn.Net.ResolverCache.Cache.resolver innerCache
  let _ ← awaitResolve (innerResolver.resolve host 9)
  let sink : LeanIn.Net.TraceEvent → IO Unit := fun ev => do
    events.modify (fun evs => evs.push ev)
    match ev with
    | .resolveStart _ _ _ _ =>
        let n ← startCount.modifyGet fun n => (n + 1, n + 1)
        if n >= 2 then
          LeanIn.Task.Join.resolveFirst bothStarted (LeanIn.Runtime.sharedPush e) ()
    | _ => pure ()
  let tracedInner ← netIO (LeanIn.Net.Resolver.withTrace innerResolver sink)
  let adapter : LeanIn.Net.Resolver :=
    { source := .custom
      trace? := tracedInner.trace?
      traceGauge? := tracedInner.traceGauge?
      resolve := fun h p => do
        gated fills entered release
        tracedInner.resolve h p
      resolveTracked? := some fun h p => do
        gated fills entered release
        match tracedInner.resolveTracked? with
        | some tracked => tracked h p
        | none => LeanIn.Net.Resolver.resolveUntracked tracedInner h p }
  let outerCache ← netIO (LeanIn.Net.ResolverCache.new adapter (cacheConfig clock))
  let resolver := LeanIn.Net.ResolverCache.Cache.resolver outerCache
  let taskA ← spawnNet (captureNet (LeanIn.Net.Tcp.connectHost host portA (resolver := resolver)))
  let taskB ← spawnNet (captureNet (LeanIn.Net.Tcp.connectHost host portB (resolver := resolver)))
  awaitJoin entered
  awaitJoin bothStarted
  resolveJoin release ()
  let resultA ← awaitNet taskA
  let resultB ← awaitNet taskB
  let (outerA, messageA) ← outcomeText resultA
  let (outerB, messageB) ← outcomeText resultB
  let gauge ← gaugeRead resolver
  let evs ← netIO events.get
  let obsA := collect evs host portA.toNat
  let obsB := collect evs host portB.toNat
  let fillCount ← netIO fills.get
  netIO (IO.println ((obsText s!"resolveTelemetry|{scenario}|alpha" (LeanIn.Runtime.loopback portA) obsA obsA
    (traceGaugeAtStart obsA) gauge outerA messageA 0) ++ s!"|fillCount={fillCount}"))
  netIO (IO.println ((obsText s!"resolveTelemetry|{scenario}|beta" (LeanIn.Runtime.loopback portB) obsB obsB
    (traceGaugeAtStart obsB) gauge outerB messageB 0) ++ s!"|fillCount={fillCount}"))

private def runRT10 (_e : Ex) (cancelPort successPort nosinkPort nestedPort : UInt16) :
    LeanIn.Task.EAsync LeanIn.Net.Error Unit := do
  let cancelHost := "rootcancel.resolve-telemetry"
  let successHost := "rootsuccess.resolve-telemetry"
  let nosinkHost := "rootnosink.resolve-telemetry"
  let nestedHost := "rootnested.resolve-telemetry"
  let payload := "rt10-probe"
  let hooks ← netIO LeanIn.Runtime.Hooks.new

  -- Affirmative control first: the same route and the same send detector, without a cancellation. Its write
  -- probe succeeds and its echo is read in full before the cancellation case begins.
  let successEvents ← netIO (IO.mkRef (#[] : Array LeanIn.Net.TraceEvent))
  let successResolver : LeanIn.Net.Resolver :=
    { resolve := fun _ _ =>
        pure (#[LeanIn.Net.Resolved.ofAddress (LeanIn.Runtime.loopback successPort)] :
          Array LeanIn.Net.Resolved) }
  let traced2 ← netIO (LeanIn.Net.Resolver.withTrace successResolver (sink successEvents))
  let ready2 ← netIO (LeanIn.Task.Join.new : IO (LeanIn.Task.Join Unit))
  let held2 ← netIO (IO.mkRef (none : Option LeanIn.Net.Tcp.Client))
  let root2 ← LeanIn.Task.EAsync.ofAsync (spawnRootNet
    (LeanIn.Net.Tcp.connectHostRoot successHost successPort (resolver := traced2))
    (fun result => do
      match result with
      | .ok c => LeanIn.Task.Async.ofIO (held2.set (some c))
      | .error _ => pure ()
      resolveJoinPlain ready2 ()))
  awaitJoin ready2
  let root2Result ← captureTask root2
  let (probe2, probeClosed2, probeMessage2, echoOk2) ←
    match ← netIO held2.get with
    | some c => do
        let (p, pc, pm) ← sendProbe c payload
        let echoOk ← if p == "ok" then recvEcho c payload else pure 0
        closeQuietly c
        pure (p, pc, pm, echoOk)
    | none => pure ("-", 0, "-", 0)
  let gauge2 ← gaugeRead traced2
  let evs2 ← netIO successEvents.get
  let obs2 := collect evs2 successHost successPort.toNat
  netIO (IO.println ((obsText "resolveTelemetry|RT10|success" (LeanIn.Runtime.loopback successPort)
    obs2 obs2 (traceGaugeAtStart obs2) gauge2 (rootText root2Result)
    (rootMessage root2Result) echoOk2) ++
    s!"|rootAtCancel=-|rootAfterGate={rootText root2Result}|probe={probe2}|probeClosed={probeClosed2}|probeMessage={probeMessage2}"))

  -- Cancellation: the result-ready continuation holds the produced client on a public gate.
  let cancelEvents ← netIO (IO.mkRef (#[] : Array LeanIn.Net.TraceEvent))
  let cancelResolver : LeanIn.Net.Resolver :=
    { resolve := fun _ _ =>
        pure (#[LeanIn.Net.Resolved.ofAddress (LeanIn.Runtime.loopback cancelPort)] :
          Array LeanIn.Net.Resolved) }
  let traced ← netIO (LeanIn.Net.Resolver.withTrace cancelResolver (sink cancelEvents))
  let gate ← netIO (LeanIn.Task.Join.new : IO (LeanIn.Task.Join Unit))
  let ready ← netIO (LeanIn.Task.Join.new : IO (LeanIn.Task.Join Unit))
  let held ← netIO (IO.mkRef (none : Option LeanIn.Net.Tcp.Client))
  let root ← LeanIn.Task.EAsync.ofAsync (spawnRootNet
    (LeanIn.Net.Tcp.connectHostRoot cancelHost cancelPort (resolver := traced))
    (fun result => do
      match result with
      | .ok c => LeanIn.Task.Async.ofIO (held.set (some c))
      | .error _ => pure ()
      resolveJoinPlain ready ()
      awaitJoinPlain gate))
  awaitJoin ready
  let evsBefore ← netIO cancelEvents.get
  let startObs := collect evsBefore cancelHost cancelPort.toNat
  cancelNet hooks root (.error .cancelled)
  let rootAtCancel ← captureTask root
  resolveJoin gate ()
  let rootAfterGate ← captureTask root
  let (probe, probeClosed, probeMessage) ←
    match ← netIO held.get with
    | some c => sendProbe c payload
    | none => pure ("-", 0, "-")
  let gauge ← gaugeRead traced
  let evs ← netIO cancelEvents.get
  let obs := collect evs cancelHost cancelPort.toNat
  netIO (IO.println ((obsText "resolveTelemetry|RT10|cancel" (LeanIn.Runtime.loopback cancelPort)
    startObs obs (traceGaugeAtStart startObs) gauge (rootText rootAfterGate)
    (rootMessage rootAfterGate) 0) ++
    s!"|rootAtCancel={rootText rootAtCancel}|rootAfterGate={rootText rootAfterGate}|probe={probe}|probeClosed={probeClosed}|probeMessage={probeMessage}"))

  -- No-sink cancellation: the same direct-root route and gate with a resolver that carries no trace sink. The
  -- driver supplies only the gate: it registers no cleanup and never closes the held client.
  let nosinkResolver : LeanIn.Net.Resolver :=
    { resolve := fun _ _ =>
        pure (#[LeanIn.Net.Resolved.ofAddress (LeanIn.Runtime.loopback nosinkPort)] :
          Array LeanIn.Net.Resolved) }
  let nosinkGate ← netIO (LeanIn.Task.Join.new : IO (LeanIn.Task.Join Unit))
  let nosinkReady ← netIO (LeanIn.Task.Join.new : IO (LeanIn.Task.Join Unit))
  let nosinkHeld ← netIO (IO.mkRef (none : Option LeanIn.Net.Tcp.Client))
  let nosinkRoot ← LeanIn.Task.EAsync.ofAsync (spawnRootNet
    (LeanIn.Net.Tcp.connectHostRoot nosinkHost nosinkPort (resolver := nosinkResolver))
    (fun result => do
      match result with
      | .ok c => LeanIn.Task.Async.ofIO (nosinkHeld.set (some c))
      | .error _ => pure ()
      resolveJoinPlain nosinkReady ()
      awaitJoinPlain nosinkGate))
  awaitJoin nosinkReady
  cancelNet hooks nosinkRoot (.error .cancelled)
  let nosinkAtCancel ← captureTask nosinkRoot
  resolveJoin nosinkGate ()
  let nosinkAfterGate ← captureTask nosinkRoot
  let (nosinkProbe, nosinkProbeClosed, nosinkProbeMessage) ←
    match ← netIO nosinkHeld.get with
    | some c => sendProbe c payload
    | none => pure ("-", 0, "-")
  netIO (IO.println (s!"resolveTelemetry|RT10|nosink|outer={rootText nosinkAfterGate}" ++
    s!"|rootAtCancel={rootText nosinkAtCancel}|rootAfterGate={rootText nosinkAfterGate}" ++
    s!"|probe={nosinkProbe}|probeClosed={nosinkProbeClosed}|probeMessage={nosinkProbeMessage}"))

  -- Nested handoff: the composition run as the direct root calls plain `connectHost`, which hands the client
  -- over at that connect boundary. Once the composition signals readiness, the driver cancels the enclosing
  -- root and then uses the same saved client from its own context; a root stage inferred from the enclosing
  -- token would close that handed-off client instead.
  let nestedEvents ← netIO (IO.mkRef (#[] : Array LeanIn.Net.TraceEvent))
  let nestedResolver : LeanIn.Net.Resolver :=
    { resolve := fun _ _ =>
        pure (#[LeanIn.Net.Resolved.ofAddress (LeanIn.Runtime.loopback nestedPort)] :
          Array LeanIn.Net.Resolved) }
  let tracedNested ← netIO (LeanIn.Net.Resolver.withTrace nestedResolver (sink nestedEvents))
  let nestedReady ← netIO (LeanIn.Task.Join.new : IO (LeanIn.Task.Join Unit))
  let nestedGate ← netIO (LeanIn.Task.Join.new : IO (LeanIn.Task.Join Unit))
  let nestedHeld ← netIO (IO.mkRef (none : Option LeanIn.Net.Tcp.Client))
  let nestedRoot ← LeanIn.Task.EAsync.ofAsync (spawnRootNet
    (do
      let result ← captureNet (LeanIn.Net.Tcp.connectHost nestedHost nestedPort (resolver := tracedNested))
      match result with
      | .ok c => do
          netIO (nestedHeld.set (some c))
          resolveJoin nestedReady ()
          awaitJoin nestedGate
      | .error _ => pure ())
    (fun _ => pure ()))
  awaitJoin nestedReady
  let nestedEvsBefore ← netIO nestedEvents.get
  let nestedStartObs := collect nestedEvsBefore nestedHost nestedPort.toNat
  cancelNet hooks nestedRoot (.error .cancelled)
  let nestedAtCancel ← captureTask nestedRoot
  resolveJoin nestedGate ()
  let nestedAfterGate ← captureTask nestedRoot
  let (nestedProbe, nestedProbeClosed, nestedProbeMessage, nestedEchoOk) ←
    match ← netIO nestedHeld.get with
    | some c => do
        let (p, pc, pm) ← sendProbe c payload
        let echoOk ← if p == "ok" then recvEcho c payload else pure 0
        closeQuietly c
        pure (p, pc, pm, echoOk)
    | none => pure ("-", 0, "-", 0)
  let nestedGauge ← gaugeRead tracedNested
  let nestedEvs ← netIO nestedEvents.get
  let nestedObs := collect nestedEvs nestedHost nestedPort.toNat
  netIO (IO.println ((obsText "resolveTelemetry|RT10|nested" (LeanIn.Runtime.loopback nestedPort)
    nestedStartObs nestedObs (traceGaugeAtStart nestedStartObs) nestedGauge
    (rootText nestedAfterGate) (rootMessage nestedAfterGate) nestedEchoOk) ++
    s!"|rootAtCancel={rootText nestedAtCancel}|rootAfterGate={rootText nestedAfterGate}" ++
    s!"|probe={nestedProbe}|probeClosed={nestedProbeClosed}|probeMessage={nestedProbeMessage}"))

private def runRT11 (e : Ex) : LeanIn.Task.EAsync LeanIn.Net.Error Unit := do
  let beforeControl ← stats
  let _ ← captureResolve (LeanIn.Runtime.Io.resolveCheckedOnRegistered "127.0.0.1" 80 (pure ()) :
    LeanIn.Task.EAsync LeanIn.Runtime.Io.ResolveFailure (Array Std.Net.SocketAddress))
  let afterControl ← stats
  let controlDelta := afterControl.started - beforeControl.started
  let gate ← netIO (LeanIn.Task.Join.new : IO (LeanIn.Task.Join Unit))
  let parkedAtRegister ← netIO (IO.mkRef (0 : Nat))
  let startedAtRegister ← netIO (IO.mkRef (0 : Nat))
  let events ← netIO (IO.mkRef (#[] : Array LeanIn.Net.TraceEvent))
  let beforeCancel ← stats
  let adapter : LeanIn.Net.Resolver :=
    { source := .libuv
      resolve := fun host port => do
        let addrs ← LeanIn.Runtime.Io.resolveCheckedOnRegistered host port.toUInt16 (do
          parkedAtRegister.set (← LeanIn.Runtime.Io.parkedResolves)
          startedAtRegister.set (← LeanIn.Runtime.Io.resolveStats).started
          LeanIn.Task.Join.resolveFirst gate (LeanIn.Runtime.sharedPush e) ())
        return addrs.map LeanIn.Net.Resolved.ofAddress }
  let traced ← netIO (LeanIn.Net.Resolver.withTrace adapter (sink events))
  let task ← spawnTask (LeanIn.Net.Tcp.connectHost "127.0.0.1" 80 (resolver := traced))
  awaitJoin gate
  taskCancelNet task (.error .cancelled)
  runNowait
  let afterCancel ← stats
  let result ← captureTask task
  let (outer, message) ← outcomeText result
  let gauge ← gaugeRead traced
  let evs ← netIO events.get
  let obs := collect evs "127.0.0.1" 80
  let startedDelta := afterCancel.started - beforeCancel.started
  let startedAt ← netIO startedAtRegister.get
  let parkedAtRegisterVal ← netIO parkedAtRegister.get
  let startedAtRegisterDelta := startedAt - beforeCancel.started
  let parkedAfterPass := afterCancel.parked
  let withdrawn := afterCancel.withdrawn - beforeCancel.withdrawn
  let queuedRemoved := afterCancel.queuedRemoved - beforeCancel.queuedRemoved
  netIO (IO.println (obsText "resolveTelemetry|RT11|cancel" (LeanIn.Runtime.loopback 80) obs obs
    (traceGaugeAtStart obs) gauge outer message 0 ++
    s!"|controlStartedDelta={controlDelta}|startedDelta={startedDelta}" ++
    s!"|startedAtRegisterDelta={startedAtRegisterDelta}|parkedAtRegister={parkedAtRegisterVal}" ++
    s!"|parkedAfterPass={parkedAfterPass}|withdrawn={withdrawn}|queuedRemoved={queuedRemoved}"))

private def runRT12 (e : Ex) (successPort racePort : UInt16) :
    LeanIn.Task.EAsync LeanIn.Net.Error Unit := do
  let payload := "rt12-probe"

  -- Affirmative control: the same direct-root route, settled `.completed` with no cancellation. Its trace
  -- establishes that the `.connectWon` detector fires on this route and that the send/echo detector works.
  let successHost := "rootracesuccess.resolve-telemetry"
  let successEvents ← netIO (IO.mkRef (#[] : Array LeanIn.Net.TraceEvent))
  let successHeld ← netIO (IO.mkRef (none : Option LeanIn.Net.Tcp.Client))
  let successResolver : LeanIn.Net.Resolver :=
    { resolve := fun _ _ =>
        pure (#[LeanIn.Net.Resolved.ofAddress (LeanIn.Runtime.loopback successPort)] :
          Array LeanIn.Net.Resolved) }
  let successTraced ← netIO (LeanIn.Net.Resolver.withTrace successResolver (sink successEvents))
  let successRoot ← LeanIn.Task.EAsync.ofAsync (spawnRootNet
    (LeanIn.Net.Tcp.connectHostRoot successHost successPort (resolver := successTraced))
    (fun result => do
      match result with
      | .ok c => LeanIn.Task.Async.ofIO (successHeld.set (some c))
      | .error _ => pure ()))
  let successResult ← captureTask successRoot
  let successEcho ←
    match ← netIO successHeld.get with
    | some c => do
        let (p, _, _) ← sendProbe c payload
        let echo ← if p == "ok" then recvEcho c payload else pure 0
        closeQuietly c
        pure echo
    | none => pure 0
  let successGauge ← gaugeRead successTraced
  let successEvs ← netIO successEvents.get
  let successObs := collect successEvs successHost successPort.toNat
  netIO (IO.println (obsText "resolveTelemetry|RT12|success" (LeanIn.Runtime.loopback successPort)
    successObs successObs (traceGaugeAtStart successObs) successGauge (rootText successResult)
    (rootMessage successResult) successEcho))

  -- The cancellation race. The result-ready callback stores the produced client, signals `clientReady`, and
  -- then blocks this already-firing root item synchronously on `allowReturn`, so the item has already passed the
  -- token check when the cancellation sets the token. The observer signals `preEntered` and blocks inside the
  -- cancellation's pre-settlement phase; the controller releases `allowReturn` only after that, and only the
  -- marker the released callback queues can prove the root item's synchronous settlement attempt returned.
  let raceHost := "rootrace.resolve-telemetry"
  let raceEvents ← netIO (IO.mkRef (#[] : Array LeanIn.Net.TraceEvent))
  let raceHeld ← netIO (IO.mkRef (none : Option LeanIn.Net.Tcp.Client))
  let clientReady ← netIO (IO.Promise.new : IO (IO.Promise Unit))
  let allowReturn ← netIO (IO.Promise.new : IO (IO.Promise Unit))
  let preEntered ← netIO (IO.Promise.new : IO (IO.Promise Unit))
  let releaseObserver ← netIO (IO.Promise.new : IO (IO.Promise Unit))
  let markerDone ← netIO (IO.Promise.new : IO (IO.Promise Unit))
  let controllerDone ← netIO (LeanIn.Task.Join.new : IO (LeanIn.Task.Join Unit))
  let cancelFailure ← netIO (IO.mkRef (none : Option (String × String)))
  let raceResolver : LeanIn.Net.Resolver :=
    { resolve := fun _ _ =>
        pure (#[LeanIn.Net.Resolved.ofAddress (LeanIn.Runtime.loopback racePort)] :
          Array LeanIn.Net.Resolved) }
  let raceTraced ← netIO (LeanIn.Net.Resolver.withTrace raceResolver (sink raceEvents))
  let root ← LeanIn.Task.EAsync.ofAsync (spawnRootNet
    (LeanIn.Net.Tcp.connectHostRoot raceHost racePort (resolver := raceTraced))
    (fun result => do
      match result with
      | .ok c => LeanIn.Task.Async.ofIO (raceHeld.set (some c))
      | .error _ => pure ()
      LeanIn.Task.Async.ofIO (do IO.Promise.resolve () clientReady; pure ())
      LeanIn.Task.Async.ofIO (do
        let _ ← IO.wait (IO.Promise.result? allowReturn)
        pure ())
      let _ ← LeanIn.Task.Async.spawn
        (LeanIn.Task.Async.ofIO (do IO.Promise.resolve () markerDone; pure ()) :
          LeanIn.Task.Async Unit)
      pure ()))
  let _ ← netIO (LeanIn.Runtime.Leaf.watchCancel root.token (do
    IO.Promise.resolve () preEntered
    let _ ← IO.wait (IO.Promise.result? releaseObserver)
    throw (IO.Error.userError "RT12 pre-settlement sentinel")))
  let _ ← netIO (IO.asTask (do
    let _ ← IO.wait (IO.Promise.result? clientReady)
    let actor ← IO.asTask (do
      try
        LeanIn.Task.Task.cancel root (LeanIn.Runtime.sharedPush e) (.error .cancelled)
      catch err =>
        match err with
        | .userError message => cancelFailure.set (some ("userError", message))
        | _ => cancelFailure.set (some ("other", toString err)))
      _root_.Task.Priority.dedicated
    let _ ← IO.wait (IO.Promise.result? preEntered)
    IO.Promise.resolve () allowReturn
    let _ ← IO.wait (IO.Promise.result? markerDone)
    IO.Promise.resolve () releaseObserver
    let _ ← IO.wait actor
    LeanIn.Task.Join.resolveFirst controllerDone (LeanIn.Runtime.sharedPush e) ()
    pure ()) _root_.Task.Priority.dedicated)
  let _ ← awaitJoin controllerDone
  let failure ← netIO cancelFailure.get
  let (failureClass, failureMessage) :=
    match failure with
    | some (kind, message) => (kind, message)
    | none => ("none", "-")
  let raceResult ← captureTask root
  let (probe, probeClosed, probeMessage) ←
    match ← netIO raceHeld.get with
    | some c => sendProbe c payload
    | none => pure ("none", 0, "-")
  let raceGauge ← gaugeRead raceTraced
  let raceEvs ← netIO raceEvents.get
  let raceObs := collect raceEvs raceHost racePort.toNat
  netIO (IO.println (obsText "resolveTelemetry|RT12|cancel" (LeanIn.Runtime.loopback racePort)
    raceObs raceObs (traceGaugeAtStart raceObs) raceGauge (rootText raceResult)
    (rootMessage raceResult) 0 ++
    s!"|failureClass={failureClass}|failureMessage={failureMessage}" ++
    s!"|rootAtFailure={rootText raceResult}|probe={probe}|probeClosed={probeClosed}" ++
    s!"|probeMessage={probeMessage}"))

/-- An IPv6 loopback address for the fixture's reserved-and-closed port. -/
private def ipv6Loopback (port : UInt16) : Std.Net.SocketAddress :=
  .v6 ⟨Std.Net.IPv6Addr.ofParts 0 0 0 0 0 0 0 1, port⟩

/-- Read the fixture's one verdict line. At most `limit` reads, so a silent peer cannot park the driver. -/
private def recvLine (c : LeanIn.Net.Tcp.Client) (limit : Nat := 8) :
    LeanIn.Task.EAsync LeanIn.Net.Error (Option String) := do
  let mut buf := ByteArray.empty
  let mut eof := false
  for _ in [:limit] do
    if !eof && !((String.fromUTF8! buf).toList.contains '\n') then
      match ← captureNet (liftIOToNet (LeanIn.Net.Tcp.recv c 256 none)) with
      | .ok (some bytes) => buf := buf ++ bytes
      | .ok none         => eof := true
      | .error e         => throw e
  if buf.isEmpty then return none
  else return some (String.fromUTF8! buf).trimAsciiEnd.toString

/-- Parse the late-attempt fixture's verdict `rt13|lateAccepted=<0|1>|lateEof=<0|1>`. -/
private def parseRt13Verdict (line : Option String) : String × String :=
  match line with
  | none => ("-", "-")
  | some l =>
      match l.splitOn "|" with
      | [tag, a, e] =>
          let accepted := (a.drop "lateAccepted=".length).toString
          let eof := (e.drop "lateEof=".length).toString
          if tag == "rt13" && a.startsWith "lateAccepted=" && e.startsWith "lateEof=" &&
              !accepted.isEmpty && !eof.isEmpty then (accepted, eof)
          else ("-", "-")
      | _ => ("-", "-")

private def runRT13 (e : Ex) (successPort v6Port v4Port ctlPort : UInt16) :
    LeanIn.Task.EAsync LeanIn.Net.Error Unit := do
  let payload := "rt13-probe"

  -- Affirmative control: the same direct-root route settled `.completed` with no cancellation. Its trace
  -- establishes the `.connectWon` and echo detectors for this scenario's success record.
  let successHost := "latefallbacksuccess.resolve-telemetry"
  let successEvents ← netIO (IO.mkRef (#[] : Array LeanIn.Net.TraceEvent))
  let successHeld ← netIO (IO.mkRef (none : Option LeanIn.Net.Tcp.Client))
  let successResolver : LeanIn.Net.Resolver :=
    { resolve := fun _ _ =>
        pure (#[LeanIn.Net.Resolved.ofAddress (LeanIn.Runtime.loopback successPort)] :
          Array LeanIn.Net.Resolved) }
  let successTraced ← netIO (LeanIn.Net.Resolver.withTrace successResolver (sink successEvents))
  let successRoot ← LeanIn.Task.EAsync.ofAsync (spawnRootNet
    (LeanIn.Net.Tcp.connectHostRoot successHost successPort (resolver := successTraced))
    (fun result => do
      match result with
      | .ok c => LeanIn.Task.Async.ofIO (successHeld.set (some c))
      | .error _ => pure ()))
  let successResult ← captureTask successRoot
  let successEcho ←
    match ← netIO successHeld.get with
    | some c => do
        let (p, _, _) ← sendProbe c payload
        let echo ← if p == "ok" then recvEcho c payload else pure 0
        closeQuietly c
        pure echo
    | none => pure 0
  let successGauge ← gaugeRead successTraced
  let successEvs ← netIO successEvents.get
  let successObs := collect successEvs successHost successPort.toNat
  netIO (IO.println (obsText "resolveTelemetry|RT13|success" (LeanIn.Runtime.loopback successPort)
    successObs successObs (traceGaugeAtStart successObs) successGauge (rootText successResult)
    (rootMessage successResult) successEcho))

  -- The fixture's control connection: opened before the cancellation case so the fixture is ready, and held
  -- until it has answered whether the late IPv6 attempt was accepted and whether that accepted socket reached
  -- EOF. It carries fixture plumbing only, never the subject request.
  let ctl? ← captureNet (LeanIn.Net.Tcp.connectAddr (LeanIn.Runtime.loopback ctlPort))

  -- The cancellation case. The resolver answers the held IPv6 listener first and an unused IPv4 port second;
  -- the first attempt's native connect stays pending behind the fixture's accept backlog. After `spawnRoot`
  -- the driver enqueues the root cancellation on the shared inject and only then awaits the root: the single
  -- carrier's `takeFor` serves the worker's slot first, then its ring, and the inject last, so the root item,
  -- its resolution and budget children, the body continuation and the first attempt all run before the
  -- injected cancellation. The first attempt has submitted its native IPv6 connect and parked by then. See the
  -- contract's ordering assumption; no separate submission event is observed.
  let cancelHost := "lateness.resolve-telemetry"
  let rootRef ← netIO (IO.mkRef
    (none : Option (LeanIn.Task.Task (Except LeanIn.Net.Error LeanIn.Net.Tcp.Client))))
  let cancelEvents ← netIO (IO.mkRef (#[] : Array LeanIn.Net.TraceEvent))
  let cancelFailure ← netIO (IO.mkRef (none : Option (String × String)))
  let handoffs ← netIO (IO.mkRef (0 : Nat))
  let cancelHeld ← netIO (IO.mkRef (none : Option LeanIn.Net.Tcp.Client))
  let resolver : LeanIn.Net.Resolver :=
    { resolve := fun _ _ =>
        pure (#[LeanIn.Net.Resolved.ofAddress (ipv6Loopback v6Port),
                LeanIn.Net.Resolved.ofAddress (LeanIn.Runtime.loopback v4Port)] :
          Array LeanIn.Net.Resolved) }
  let traced ← netIO (LeanIn.Net.Resolver.withTrace resolver (sink cancelEvents))
  let root ← LeanIn.Task.EAsync.ofAsync (spawnRootNet
    (LeanIn.Net.Tcp.connectHostRoot cancelHost v6Port
      (timeout := Std.Time.Millisecond.Offset.ofNat 5000)
      (resolver := traced)
      (happyEyeballsDelay := some (Std.Time.Millisecond.Offset.ofNat 60000)))
    (fun result => do
      match result with
      | .ok c => LeanIn.Task.Async.ofIO (do
          cancelHeld.set (some c)
          handoffs.modify (fun n => n + 1))
      | .error _ => pure ()))
  netIO (rootRef.set (some root))
  netIO (LeanIn.Runtime.sharedPush e (LeanIn.Task.Item.ofAction (do
    match ← rootRef.get with
    | some r =>
        try
          LeanIn.Task.Task.cancel r (LeanIn.Runtime.sharedPush e) (.error .cancelled)
        catch err =>
          match err with
          | .userError message => cancelFailure.set (some ("userError", message))
          | _ => cancelFailure.set (some ("other", toString err))
    | none => cancelFailure.set (some ("noRoot", "-")))))
  let rootAfter ← captureTask root
  -- The fixture releases the held backlog only after the cancelled root has been observed, so the pending
  -- IPv6 connection completes after the cancellation.
  let ctlOpen ← match ctl? with
    | .ok ctl => do
        let _ ← captureNet
          (match rootAfter with
           | .error .cancelled => liftIOToNet (LeanIn.Net.Tcp.send ctl "release\n".toUTF8)
           | _ => pure ())
        pure (some ctl)
    | .error _ => pure none
  let verdict ←
    match ctlOpen with
    | some ctl => do
        let line ← recvLine ctl
        closeQuietly ctl
        pure line
    | none => pure none
  let (lateAccepted, lateEof) := parseRt13Verdict verdict
  let (failureClass, failureMessage) ←
    match ← netIO cancelFailure.get with
    | some (kind, message) => pure (kind, if message.isEmpty then "-" else message)
    | none => pure ("none", "-")
  match ← netIO cancelHeld.get with
  | some c => closeQuietly c
  | none => pure ()
  let handoff ← netIO handoffs.get
  let gauge ← gaugeRead traced
  let evs ← netIO cancelEvents.get
  let obs := collect evs cancelHost v6Port.toNat
  netIO (IO.println ((obsText "resolveTelemetry|RT13|cancel" (LeanIn.Runtime.loopback v6Port)
    obs obs (traceGaugeAtStart obs) gauge (rootText rootAfter) (rootMessage rootAfter) 0) ++
    s!"|handoff={handoff}|cancelClass={failureClass}|cancelMessage={failureMessage}" ++
    s!"|lateAccepted={lateAccepted}|lateEof={lateEof}"))

private def ioErrorClass : IO.Error → String
  | .userError _ => "userError"
  | _            => "other"

private def ioErrorMessage : IO.Error → String
  | .userError message => message
  | e                  => toString e

private def cleanupClassText : Except IO.Error Unit → String
  | .ok ()   => "ok"
  | .error e => ioErrorClass e

private def cleanupMessageText : Except IO.Error Unit → String
  | .ok ()   => "-"
  | .error e => ioErrorMessage e

/-- The complete tagged payload of an `IO.Error`: the `userError` constructor keeps its whole message, and a
constructor this scenario never supplies is reported as `other` rather than through `toString`, so a category is
never mistaken for the payload. -/
private def ioErrorTag : IO.Error → String
  | .userError message => s!"userError:{message}"
  | _                  => "other"

/-- The complete tagged payload of a pinned outcome: `ok` for a completed unit, otherwise the error's tag. -/
private def outcomeTag : Except IO.Error Unit → String
  | .ok ()   => "ok"
  | .error e => ioErrorTag e

/-- Fill the calling carrier's native submission queue with connect submissions from one step, before the loop
can apply them, as the close-recovery fixture does. Returns whether one submission was refused and how many were
attempted; the refusal is the same-run affirmative control, not an inferred queue state. -/
private def saturateSubmissionQueue : IO (Bool × Nat) := do
  let mut refused := false
  let mut attempts := 0
  for _ in [:9000] do
    if !refused then
      attempts := attempts + 1
      let r ← LeanIn.Runtime.npUvConnect (0x7F000001 : UInt32) 9 (0xFFFFFFF0 : UInt32) 0
      if r == 0 then refused := true
  return (refused, attempts)

/-- The direct root's cleanup channel. `connectHostRoot` stages a winning client on the root token; cancelling
the root while the result-ready continuation holds that handoff runs the close on the staged client, and a full
native submission queue makes that close refuse. The root cell keeps the caller's exact cancellation value while
`Task.awaitCleanup` is the separate channel that must publish the first observer/accessor failure. -/
private def runRT14 (e : Ex) (port : UInt16) :
    LeanIn.Task.EAsync LeanIn.Net.Error Unit := do
  let host := "finalizerroot.resolve-telemetry"
  let resolver : LeanIn.Net.Resolver :=
    { resolve := fun _ _ =>
        pure (#[LeanIn.Net.Resolved.ofAddress (LeanIn.Runtime.loopback port)] :
          Array LeanIn.Net.Resolved) }
  let staged ← netIO (IO.mkRef (0 : Nat))
  let fillControl ← netIO (IO.mkRef ((false, 0) : Bool × Nat))
  let fillDone ← netIO (IO.Promise.new : IO (IO.Promise Unit))
  let allowReturn ← netIO (IO.Promise.new : IO (IO.Promise Unit))
  let cancelFailure ← netIO (IO.mkRef (none : Option (String × String)))
  let controllerDone ← netIO (LeanIn.Task.Join.new : IO (LeanIn.Task.Join Unit))

  -- The direct root. The result-ready continuation records that a client was staged, fills the carrier's
  -- native submission queue from this same step, and holds the handoff behind a gate so the root item is still
  -- firing — and the token is undecided — when the owner cancels.
  let root ← LeanIn.Task.EAsync.ofAsync (spawnRootNet
    (LeanIn.Net.Tcp.connectHostRoot host port (resolver := resolver))
    (fun result => do
      LeanIn.Task.Async.ofIO (match result with
        | .ok _    => staged.set 1
        | .error _ => staged.set 0)
      LeanIn.Task.Async.ofIO (do
        fillControl.set (← saturateSubmissionQueue)
        IO.Promise.resolve () fillDone)
      LeanIn.Task.Async.ofIO (do
        let _ ← IO.wait (IO.Promise.result? allowReturn)
        pure ())))

  -- The owner's cancellation runs off the carrier once the queue refusal is observed. The close the root's own
  -- settlement submits lands on the connection's loop context, so it contends with the same full queue.
  let _ ← netIO (IO.asTask (do
    let _ ← IO.wait (IO.Promise.result? fillDone)
    try
      LeanIn.Task.Task.cancel root (LeanIn.Runtime.sharedPush e) (.error .cancelled)
    catch err =>
      match err with
      | .userError message => cancelFailure.set (some ("userError", message))
      | _ => cancelFailure.set (some ("other", toString err))
    IO.Promise.resolve () allowReturn
    LeanIn.Task.Join.resolveFirst controllerDone (LeanIn.Runtime.sharedPush e) ()
    pure ()) _root_.Task.Priority.dedicated)
  let _ ← awaitJoin controllerDone
  let rootResult ← captureTask root

  -- The cleanup channel is read only after the root cell has reached its terminal result, so the accessor
  -- observes the already-published stable result. No waiter is registered before publication.
  let cleanupResult ← LeanIn.Task.EAsync.ofAsync (LeanIn.Task.Task.awaitCleanup root)

  let (queueRefused, fillAttempts) ← netIO fillControl.get
  let stagedCount ← netIO staged.get
  let (cancelClass, cancelMessage) ←
    match ← netIO cancelFailure.get with
    | some (kind, message) => pure (kind, if message.isEmpty then "-" else message)
    | none => pure ("ok", "-")
  let rootMessageText :=
    if (rootMessage rootResult).isEmpty then "-" else rootMessage rootResult
  netIO (IO.println (s!"resolveTelemetry|RT14|queueRefused={if queueRefused then "1" else "0"}" ++
    s!"|fillAttempts={fillAttempts}|staged={stagedCount}" ++
    s!"|rootCell={rootText rootResult}|rootMessage={rootMessageText}" ++
    s!"|cleanupClass={cleanupClassText cleanupResult}" ++
    s!"|cleanupMessage={cleanupMessageText cleanupResult}" ++
    s!"|cancelClass={cancelClass}|cancelMessage={cancelMessage}"))

/-- Run one raw IO action on the connection's owner through the public `PinnedConn.awaitLeaf` seam. -/
private def pinnedOwnerIO {α : Type} (pc : LeanIn.Runtime.PinnedConn) (act : IO α) :
    LeanIn.Runtime.Pinned α := do
  match ← LeanIn.Runtime.PinnedConn.awaitLeaf (α := α) pc (fun resume => do
      let r ←
        try
          let v ← act
          pure (Except.ok v)
        catch e =>
          pure (Except.error e)
      resume (match r with
        | .ok v    => .value v
        | .error e => .error e)) with
  | .value v => pure v
  | .error e => throw e
  | .abort e => throw e

/-- The child's first step: announce that its finalizer is now registered, and hand control back if the parent is
already parked on the start leaf. -/
private def rt15SignalStart (pc : LeanIn.Runtime.PinnedConn) (started : IO.Ref Bool)
    (startResume : IO.Ref (Option (LeanIn.Runtime.PinnedConn.LeafResult Unit → IO Unit))) :
    LeanIn.Runtime.Pinned Unit := do
  let _ ← pinnedOwnerIO pc (do
    started.set true
    match ← startResume.get with
    | some resume => resume (.value ())
    | none => pure ())
  pure ()

/-- The parent's wait for the child's start, parked on the public leaf seam. -/
private def rt15AwaitStart (pc : LeanIn.Runtime.PinnedConn) (started : IO.Ref Bool)
    (startResume : IO.Ref (Option (LeanIn.Runtime.PinnedConn.LeafResult Unit → IO Unit))) :
    LeanIn.Runtime.Pinned Unit := do
  let _ ← LeanIn.Runtime.PinnedConn.awaitLeaf (α := Unit) pc (fun resume => do
    if ← started.get then
      resume (.value ())
    else
      startResume.set (some resume))
  pure ()

/-- The child's body: announce the registered finalizer, then park on the public leaf seam without registering
anything, so only the cancellation settles it. -/
private def rt15ChildBody (pc : LeanIn.Runtime.PinnedConn) (started : IO.Ref Bool)
    (startResume : IO.Ref (Option (LeanIn.Runtime.PinnedConn.LeafResult Unit → IO Unit))) :
    LeanIn.Runtime.Pinned Unit := do
  rt15SignalStart pc started startResume
  let _ ← LeanIn.Runtime.PinnedConn.awaitLeaf (α := Unit) pc (fun _ => pure ())
  pure ()

/-- The finalizer's fill clock: an in-memory `Clock` whose `scheduleCancel` fills the calling owner's native
submission queue from `saturateSubmissionQueue`, records the refusal control, and only then runs the fire it was
given. It reads no clock and arms no live timer, and the fire is synchronous, so the finalizer's `Pinned.sleep` on
it completes on the same owner step the route was entered: the fill and the following `PinnedConn.close` then
contend for one submission queue. -/
private def rt15FillClock (fillRef : IO.Ref (Bool × Nat)) : LeanIn.Runtime.Clock :=
  { now := pure 0
  , sleep := fun _ => (default : LeanIn.Task.Async Unit)
  , schedule := fun _ _ _ => pure ()
  , scheduleCancel := fun _ _ fire _ => do
      let fill ← saturateSubmissionQueue
      fillRef.set fill
      fire
      pure (pure ())
  , swept := false }

/-- The public pinned route's handler. It spawns a child through `Pinned.finally` whose finalizer uses the public
`Clock` route to fill the connection's native submission queue on its owner step and then calls
`PinnedConn.close`; once the child has announced that its finalizer is registered, the handler cancels it with the
supplied value, runs that finalizer, and reads the child's cell and the public `PinnedTask.awaitCleanup` channel.
The fill's refusal control is published through `fillRef`. -/
private def rt15Handler (pc : LeanIn.Runtime.PinnedConn) (fillRef : IO.Ref (Bool × Nat))
    (started : IO.Ref Bool)
    (startResume : IO.Ref (Option (LeanIn.Runtime.PinnedConn.LeafResult Unit → IO Unit))) :
    LeanIn.Runtime.Pinned Unit := do
  let fin : LeanIn.Runtime.Pinned Unit := do
    LeanIn.Runtime.Pinned.sleep (rt15FillClock fillRef) 0
    LeanIn.Runtime.PinnedConn.close pc
  let child ← LeanIn.Runtime.Pinned.spawn
    (LeanIn.Runtime.Pinned.finally (rt15ChildBody pc started startResume) fin)
  rt15AwaitStart pc started startResume
  LeanIn.Runtime.Pinned.cancel child (.userError "RT15 supplied cancellation")
  let cell ← LeanIn.Runtime.Pinned.handle
    (show LeanIn.Runtime.Pinned (Except IO.Error Unit) from do
      let _ ← LeanIn.Runtime.Pinned.await child
      pure (Except.ok ()))
    (fun e => pure (Except.error e))
  let cleanup ← LeanIn.Runtime.Pinned.handle
    (show LeanIn.Runtime.Pinned (Except IO.Error Unit) from do
      let _ ← LeanIn.Runtime.Pinned.awaitShared
        (LeanIn.Runtime.Shared.ofEAsync (LeanIn.Runtime.PinnedTask.awaitCleanup child))
      pure (Except.ok ()))
    (fun e => pure (Except.error e))
  let (queueRefused, fillAttempts) ← pinnedOwnerIO pc fillRef.get
  pinnedOwnerIO pc (IO.println
    (s!"resolveTelemetry|RT15|queueRefused={if queueRefused then "1" else "0"}" ++
     s!"|fillAttempts={fillAttempts}|cell={outcomeTag cell}|cleanup={outcomeTag cleanup}"))
  -- Exactly one non-blocking pass on the owner applies the connects the finalizer queued, so the route's own
  -- close submission is not refused by the queue this scenario filled. One call, no retry or polling loop.
  let _ ← LeanIn.Runtime.PinnedConn.awaitLeaf (α := Unit) pc (fun resume => do
    let _ ← LeanIn.Runtime.npUvRunNowait
    resume (.value ()))
  pure ()

/-- RT15: the public `Runtime.serveGroupCarriers` loopback route receives one `PinnedConn`; its handler cancels a
`Pinned.finally` child whose finalizer fills the connection's native submission queue and closes the connection,
then reads the child's cell and the cleanup accessor. The route's own result is a separate line, classified only
after the scenario's own `Then` has been read. -/
private def runRT15 : IO UInt32 := do
  let e ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 1
  let hooks ← LeanIn.Runtime.Hooks.new
  let fillRef ← IO.mkRef ((false, 0) : Bool × Nat)
  let started ← IO.mkRef false
  let startResume ←
    IO.mkRef (none :
      Option (LeanIn.Runtime.PinnedConn.LeafResult Unit → IO Unit))
  let addrCell ← IO.mkRef (none : Option Std.Net.SocketAddress)
  let announced ← IO.mkRef false
  let announceM ← Std.BaseMutex.new
  let announceCv ← Std.Condvar.new
  let announce : Std.Net.SocketAddress → LeanIn.Runtime.ListenerRoute → IO Unit := fun addr _ => do
    Std.BaseMutex.lock announceM
    addrCell.set (some addr)
    announced.set true
    Std.Condvar.notifyAll announceCv
    Std.BaseMutex.unlock announceM
  let body : LeanIn.Runtime.PinnedConn → LeanIn.Runtime.Pinned Unit :=
    fun pc => rt15Handler pc fillRef started startResume
  let server ← IO.asTask (do
    try
      let (_, outcome) ← LeanIn.Runtime.serveGroupCarriers e hooks 1 (LeanIn.Runtime.loopback 0)
        (some 1) true announce body
      match outcome with
      | .ok () => IO.println "resolveTelemetry|RT15-route|ok"
      | .error err => IO.println s!"resolveTelemetry|RT15-route|error={ioErrorTag err}"
    catch err =>
      IO.println s!"resolveTelemetry|RT15-route|error={ioErrorTag err}")
    _root_.Task.Priority.dedicated
  Std.BaseMutex.lock announceM
  Std.Condvar.waitUntil announceCv announceM (do return (← announced.get))
  Std.BaseMutex.unlock announceM
  match ← addrCell.get with
  | none =>
      IO.println "resolveTelemetry|RT15-setup|no-address"
      return 2
  | some addr =>
      let client ← IO.asTask (do
        try
          Std.Async.Async.block do
            let c ← Std.Async.TCP.Socket.Client.mk
            c.connect addr
            c.shutdown
        catch _ => pure ()) _root_.Task.Priority.dedicated
      let _ ← IO.wait server
      let _ ← IO.wait client
      return 0

private def runScenario (prog : Ex → LeanIn.Task.EAsync LeanIn.Net.Error Unit) : IO UInt32 := do
  let e ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 1
  let outcome : Except LeanIn.Net.Error Unit ← LeanIn.Runtime.run e (prog e)
  LeanIn.Runtime.Io.stop
  match outcome with
  | .ok () => return 0
  | .error err =>
      IO.eprintln s!"resolveTelemetry|driver-error={errorText err}"
      return 1

public def main (args : List String) : IO UInt32 := do
  match args with
  | [scenario, portText] =>
      let port := (portText.toNat?.getD 0).toUInt16
      match scenario with
      | "RT1" => runScenario (fun _ => runRT1 port "rt1-payload")
      | "RT2" => runScenario (fun _ => runRT2 port "rt2-payload")
      | "RT3" => runScenario (fun _ => runRT3 port)
      | "RT4" => runScenario (fun _ => runRT4 port)
      | "RT5" => runScenario (fun _ => runRT5 port)
      | "RT6" => runScenario (fun _ => runRT6 port)
      | "RT7" => runScenario (fun e => runRT7 e)
      | "RT8" => runScenario (fun e => runNested "RT8" e 9 10 false)
      | "RT9" => runScenario (fun e => runNested "RT9" e 9 10 true)
      | "RT11" => runScenario (fun e => runRT11 e)
      | "RT14" => runScenario (fun e => runRT14 e port)
      | "RT15" => runRT15
      | _ =>
          IO.eprintln s!"resolve-telemetry driver: unknown scenario {scenario}"
          return 2
  | [scenario, firstText, secondText, thirdText, fourthText] =>
      let firstPort := (firstText.toNat?.getD 0).toUInt16
      let secondPort := (secondText.toNat?.getD 0).toUInt16
      let thirdPort := (thirdText.toNat?.getD 0).toUInt16
      let fourthPort := (fourthText.toNat?.getD 0).toUInt16
      match scenario with
      | "RT10" => runScenario (fun e => runRT10 e firstPort secondPort thirdPort fourthPort)
      | "RT13" => runScenario (fun e => runRT13 e firstPort secondPort thirdPort fourthPort)
      | _ =>
          IO.eprintln s!"resolve-telemetry driver: unknown scenario {scenario}"
          return 2
  | [scenario, successText, raceText] =>
      let successPort := (successText.toNat?.getD 0).toUInt16
      let racePort := (raceText.toNat?.getD 0).toUInt16
      match scenario with
      | "RT12" => runScenario (fun e => runRT12 e successPort racePort)
      | _ =>
          IO.eprintln s!"resolve-telemetry driver: unknown scenario {scenario}"
          return 2
  | _ =>
      IO.eprintln "resolve-telemetry driver: expected a scenario id and a port"
      return 2

end ResolveTelemetryContract

public def main (args : List String) : IO UInt32 :=
  ResolveTelemetryContract.main args
LEAN
}

# build_driver — refresh the modules the driver links, compile the temporary driver to C, and link it against
# the `tcpClient` link response with the executable's own main object removed and the freshly built export of
# each subject module taken from this repository's build tree in place of any response entry for that module.
# The response comes from the `tcpClient` build the documented commands run first.
build_driver() {
  local link="$tmp/link.rsp" obj name

  [ -f "$RSP" ] ||
    setup_error "missing link response file: $RSP" "run: nix develop -c lake build tcpClient"
  bounded lake build \
    LeanIn.Net.Tcp LeanIn.Net.ResolverCache \
    LeanIn.Task.Basic LeanIn.Runtime.Leaf LeanIn.Runtime.Basic LeanIn.Runtime.Multi LeanIn.Runtime.Time \
    LeanIn.Net.Error:c.o.export LeanIn.Net.Resolver:c.o.export \
    LeanIn.Net.Tcp:c.o.export LeanIn.Net.ResolverCache:c.o.export \
    LeanIn.Task.Basic:c.o.export LeanIn.Runtime.Leaf:c.o.export \
    LeanIn.Runtime.Basic:c.o.export LeanIn.Runtime.Multi:c.o.export \
    LeanIn.Runtime.Time:c.o.export \
    >"$tmp/build.log" 2>&1 ||
    setup_error "lake build of the contract's subject modules failed" "$(tail -n 20 "$tmp/build.log")"

  driver_source "$tmp/ResolveTelemetryContract.lean"
  bounded lake env lean --load-dynlib="$a4_loader_so" --stdin -c "$tmp/ResolveTelemetryContract.c" \
    <"$tmp/ResolveTelemetryContract.lean" >"$tmp/lean.log" 2>&1 ||
    setup_error "the temporary driver did not compile" "$(tail -n 120 "$tmp/lean.log")"
  [ -s "$tmp/ResolveTelemetryContract.c" ] || setup_error "the temporary driver produced no C output"

  grep -v -E 'LeanIn/(Exe/TcpClient|Net/(Error|Resolver|Tcp|ResolverCache)|Task/Basic|Runtime/(Leaf|Basic|Multi|Time))\.c\.o\.export' \
    "$RSP" >"$link" ||
    setup_error "could not read the link response file: $RSP"
  for name in Net/Error Net/Resolver Net/Tcp Net/ResolverCache \
    Task/Basic Runtime/Leaf Runtime/Basic Runtime/Multi Runtime/Time; do
    obj="$repo_root/.lake/build/ir/LeanIn/$name.c.o.export"
    [ -f "$obj" ] || setup_error "the $name object is absent from the build tree" "$obj"
    printf '"%s"\n' "$obj" >>"$link"
  done
  bounded lake env leanc -o "$tmp/resolveTelemetryDriver" "$tmp/ResolveTelemetryContract.c" "@$link" \
    >"$tmp/link.log" 2>&1 ||
    setup_error "the temporary driver did not link" "$(tail -n 30 "$tmp/link.log")"
  [ -x "$tmp/resolveTelemetryDriver" ] || setup_error "the temporary driver was not produced"
  DRIVER="$tmp/resolveTelemetryDriver"
}

# --- local loopback fixture ——————————————————————————————————————————————————————————————————————————————————

echo_port() {
  local file="$1"
  for _ in $(seq 1 200); do
    [ -s "$file" ] && head -n 1 "$file" && return 0
    sleep 0.05
  done
  return 1
}

# start_echo_server <log> <portfile> <accepts> — a 127.0.0.1 echo listener. It records every accepted payload in
# <log>, echoes it back, and accepts at most <accepts> connections. Nothing leaves the loopback interface.
start_echo_server() {
  local log="$1" portfile="$2" accepts="$3"
  : >"$log"
  python3 -u - "$log" "$accepts" >"$portfile" 2>"$tmp/echo.err" <<'PY' &
import socket, sys
log, accepts = sys.argv[1], int(sys.argv[2])
s = socket.socket()
s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(("127.0.0.1", 0))
s.listen(4)
print(s.getsockname()[1], flush=True)
s.settimeout(20)
for _ in range(accepts):
    try:
        c, _ = s.accept()
    except socket.timeout:
        break
    data = c.recv(4096)
    with open(log, "a") as f:
        f.write(data.decode("utf-8", "replace") + "\n")
        f.flush()
    c.sendall(data)
    c.close()
s.close()
PY
  server_pid=$!
}

# start_rt13_fixture <v6-portfile> <v4-portfile> <ctl-portfile> <heldfile> — the late-winner fixture. It holds an
# IPv6 loopback listener's accept backlog with marked fillers so the first staggered attempt's native connect
# parks, reserves and closes an unused IPv4 port for the second address, and listens for the driver's control
# connection. After `listen(1)` it records the completed marked filler count in <heldfile>; an empty backlog is a
# setup failure rather than a run the driver could mistake for the contract's observation. The driver opens the
# control connection before the cancellation case and sends `release` only after the root has settled cancelled;
# no filler is accepted before that release. The fixture then drains the marked fillers, accepts the late IPv6
# connection, and waits a bounded time for that connection's EOF. Nothing leaves the loopback interface, and the
# guards bound the waits rather than assert them.
start_rt13_fixture() {
  local v6file="$1" v4file="$2" ctlfile="$3" heldfile="$4"
  python3 -u - "$v6file" "$v4file" "$ctlfile" "$heldfile" 2>"$tmp/rt13.err" <<'PY' &
import select, socket, sys, time

v6file, v4file, ctlfile, heldfile = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4]


def port_file(path, port):
    with open(path, "w") as f:
        f.write(str(port) + "\n")
        f.flush()


v6 = socket.socket(socket.AF_INET6, socket.SOCK_STREAM)
v6.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
v6.bind(("::1", 0))
v6.listen(1)

# Fill the accept backlog the same way the happy-eyeballs fixture's `establish_fillers` does: each filler is
# verified by a completed connect (writable and a clear SO_ERROR) and by a successful marker send, and none of
# them is accepted before the release, so the queue stays full while the driver runs. A filler that cannot
# complete is left out. This is a genuine full backlog rather than a delayed `accept()`.
held = []
for _ in range(8):
    filler = socket.socket(socket.AF_INET6, socket.SOCK_STREAM)
    filler.setblocking(False)
    try:
        filler.connect_ex(("::1", v6.getsockname()[1]))
    except OSError:
        filler.close()
        break
    _, writable, _ = select.select([], [filler], [], 1.0)
    if not writable or filler.getsockopt(socket.SOL_SOCKET, socket.SO_ERROR) != 0:
        filler.close()
        break
    filler.setblocking(True)
    try:
        filler.sendall(b"F")
    except OSError:
        filler.close()
        break
    held.append(filler)

# The setup precondition: the backlog must hold at least one completed marked filler, so the first staggered
# attempt's native connect parks rather than completing immediately. Record the count for the shell, which reads
# it before starting the driver, and stop here with a setup failure when the queue is empty. No filler is accepted
# before the driver's release; only the control listener below is accepted.
port_file(heldfile, len(held))
if not held:
    print("rt13: no completed marked IPv6 filler is held after listen(1)", file=sys.stderr)
    sys.exit(2)

# The unused second address: a reserved-and-closed IPv4 port, so no listener can accept it.
v4probe = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
v4probe.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
v4probe.bind(("127.0.0.1", 0))
v4port = v4probe.getsockname()[1]
v4probe.close()

ctl = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
ctl.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
ctl.bind(("127.0.0.1", 0))
ctl.listen(1)
ctl.settimeout(30.0)

port_file(v6file, v6.getsockname()[1])
port_file(v4file, v4port)
port_file(ctlfile, ctl.getsockname()[1])

try:
    driver, _ = ctl.accept()
except socket.timeout:
    print("rt13: no control connection", file=sys.stderr)
    sys.exit(1)

# Wait a bounded time for the driver's release, sent only after the root has settled cancelled.
driver.settimeout(15.0)
released = False
buf = b""
try:
    while b"\n" not in buf:
        data = driver.recv(64)
        if not data:
            break
        buf += data
    released = b"release" in buf
except socket.timeout:
    pass

accepted = 0
eof = 0
# Nothing from the IPv6 backlog is accepted until the driver's post-cancellation release. Keeping the fillers
# queued is what makes the late attempt park; draining any of them earlier would let it complete before the root
# settles cancelled.
if released:
    v6.settimeout(0.5)
    # Bounded guard: how long the fixture waits for the released late attempt. It bounds the wait; it claims
    # nothing about how quickly the connection completes.
    deadline = time.time() + 8.0
    while time.time() < deadline and not accepted:
        try:
            conn, _ = v6.accept()
        except socket.timeout:
            continue
        conn.settimeout(0.4)
        try:
            data = conn.recv(16)
        except socket.timeout:
            data = None
        except OSError:
            data = b""
        if data == b"F":
            conn.close()
            continue
        accepted = 1
        if data == b"":
            eof = 1
        else:
            # Bounded guard: how long the fixture waits for the accepted late connection's close.
            try:
                conn.settimeout(2.0)
                while True:
                    more = conn.recv(4096)
                    if not more:
                        eof = 1
                        break
            except socket.timeout:
                eof = 0
            except OSError:
                eof = 0
        try:
            conn.close()
        except OSError:
            pass
        break

try:
    driver.sendall(f"rt13|lateAccepted={accepted}|lateEof={eof}\n".encode())
except OSError:
    pass
driver.close()
ctl.close()
v6.close()
for filler in held:
    try:
        filler.close()
    except OSError:
        pass
PY
  server_pid=$!
}

# run_scenario <id> — run one driver scenario and keep its complete stdout/stderr in SCENARIO_OUTPUT.
run_scenario() {
  local scenario="$1" status
  shift
  if [ "$#" -eq 0 ]; then set -- 9; fi
  SCENARIO_OUTPUT="$(bounded "$DRIVER" "$scenario" "$@" 2>&1)"
  status=$?
  [ "$status" -eq 124 ] &&
    setup_error "$scenario: the driver did not finish within ${WATCHDOG}s" \
      "output: [$SCENARIO_OUTPUT]" \
      "the invocation was bounded, not budgeted; nothing is asserted either way"
  [ "$status" -eq 0 ] ||
    setup_error "$scenario: the driver exited $status" "output: [$SCENARIO_OUTPUT]"
}

# record_for <prefix> — bind the scenario's single record whose line starts with <prefix> to RECORD_LINE.
record_for() {
  local prefix="$1" lines
  lines="$(grep -c "^$prefix" <<<"$SCENARIO_OUTPUT" || true)"
  [ "$lines" -eq 1 ] ||
    setup_error "the driver's record is missing or repeated" \
      "expected exactly one $prefix record, saw ${lines:-0}" \
      "output: [$SCENARIO_OUTPUT]"
  printf -v RECORD_LINE '%s' "$(grep "^$prefix" <<<"$SCENARIO_OUTPUT")"
}

# accepted <expected...> — the listener's accepted payload lines, in order. A missing observation is setup.
accepted() {
  local -a lines=()
  mapfile -t lines <"$tmp/echo.log"
  [ "${#lines[@]}" -eq "$#" ] ||
    setup_error "the loopback fixture recorded ${#lines[@]} accepted payload(s), expected $#" \
      "log: [$tmp/echo.log]" "stderr: [$(cat "$tmp/echo.err" 2>/dev/null)]"
  local i=0 want
  for want in "$@"; do
    [ "${lines[$i]}" = "$want" ] ||
      setup_error "the loopback fixture's accepted payload $((i + 1)) is not the request's bytes" \
        "expected: [$want]" "observed: [${lines[$i]}]"
    i=$((i + 1))
  done
}

# --- RT1 — a traced custom connect reports the answer and winning loopback address ——————————————————————————

check_rt1() {
  local port p starts startAt startInflight gaugeAtStart dones doneStart doneEnd doneInflight doneSource
  local doneAddresses doneDuration doneDurationOk wins wonStart wonEnd wonAddress wonAddressMatches
  local wonStartMatches wonDuration wonDurationOk gauge outer echoOk bad=0
  local body

  port="$(echo_port "$tmp/echo.port")" || setup_error "the loopback fixture did not report its port"
  run_scenario RT1 "$port"
  record_for "resolveTelemetry|RT1|"
  body="${RECORD_LINE#resolveTelemetry|RT1|}"
  check_general_shape "$body" "RT1"
  bound_nat_field starts starts "$body" "RT1 record"
  bound_nat_field startAt startAt "$body" "RT1 record"
  bound_nat_field startInflight startInflight "$body" "RT1 record"
  bound_nat_field gaugeAtStart gaugeAtStart "$body" "RT1 record"
  bound_nat_field dones dones "$body" "RT1 record"
  bound_nat_field doneStart doneStart "$body" "RT1 record"
  bound_nat_field doneEnd doneEnd "$body" "RT1 record"
  bound_nat_field doneInflight doneInflight "$body" "RT1 record"
  bound_field doneSource doneSource "$body" "RT1 record"
  bound_nat_field doneAddresses doneAddresses "$body" "RT1 record"
  bound_nat_field doneDuration doneDuration "$body" "RT1 record"
  bound_nat_field doneDurationOk doneDurationOk "$body" "RT1 record"
  bound_nat_field wins wins "$body" "RT1 record"
  bound_nat_field wonStart wonStart "$body" "RT1 record"
  bound_nat_field wonEnd wonEnd "$body" "RT1 record"
  bound_field wonAddress wonAddress "$body" "RT1 record"
  bound_nat_field wonAddressMatches wonAddressMatches "$body" "RT1 record"
  bound_nat_field wonStartMatches wonStartMatches "$body" "RT1 record"
  bound_nat_field wonDuration wonDuration "$body" "RT1 record"
  bound_nat_field wonDurationOk wonDurationOk "$body" "RT1 record"
  bound_field gauge gauge "$body" "RT1 record"
  bound_field outer outer "$body" "RT1 record"
  bound_nat_field echoOk echoOk "$body" "RT1 record"

  [ "$starts" -eq 1 ] || { note "RT1: expected exactly one resolveStart, saw $starts"; bad=1; }
  [ "$startInflight" -eq 1 ] || { note "RT1: resolveStart.inflight=$startInflight, expected 1"; bad=1; }
  [ "$dones" -eq 1 ] || { note "RT1: expected exactly one resolveDone, saw $dones"; bad=1; }
  [ "$doneInflight" -eq 0 ] || { note "RT1: resolveDone.inflight=$doneInflight, expected 0"; bad=1; }
  [ "$doneSource" = "custom" ] || { note "RT1: resolveDone.source=$doneSource, expected custom"; bad=1; }
  [ "$doneAddresses" -eq 1 ] || { note "RT1: resolveDone.addresses=$doneAddresses, expected 1"; bad=1; }
  [ "$doneStart" -eq "$startAt" ] ||
    { note "RT1: resolveDone.startNanos=$doneStart is not resolveStart.atNanos=$startAt"; bad=1; }
  [ "$doneDurationOk" -eq 1 ] ||
    { note "RT1: durationNanos? is not endNanos-startNanos on resolveDone"; bad=1; }
  [ "$wins" -eq 1 ] || { note "RT1: expected exactly one connectWon, saw $wins"; bad=1; }
  [ "$wonAddressMatches" -eq 1 ] ||
    { note "RT1: connectWon.address=$wonAddress is not the listener address"; bad=1; }
  [ "$wonStartMatches" -eq 1 ] ||
    { note "RT1: connectWon.startNanos=$wonStart is not resolveStart.atNanos=$startAt"; bad=1; }
  [ "$wonDurationOk" -eq 1 ] ||
    { note "RT1: durationNanos? is not endNanos-startNanos on connectWon"; bad=1; }
  [ "$gauge" = "0" ] || { note "RT1: the traced resolver's gauge is [$gauge], expected 0"; bad=1; }
  [ "$outer" = "ok" ] || { note "RT1: connectHost returned [$outer], expected ok"; bad=1; }
  [ "$echoOk" -eq 1 ] || { note "RT1: the returned client did not exchange the exact payload"; bad=1; }
  accepted "rt1-payload"

  [ "$bad" -eq 0 ] || return 1
  note "RT1|ok|source=custom|address=$wonAddress|gauge=0"
}

# --- RT2 — the default numeric loopback resolver reports libuv provenance ————————————————————————————————————

check_rt2() {
  local port starts startAt startInflight dones doneStart doneEnd doneInflight doneSource doneAddresses
  local doneDurationOk wins wonStart wonAddress wonAddressMatches wonStartMatches wonDurationOk
  local gauge outer echoOk bad=0 body

  port="$(echo_port "$tmp/echo.port")" || setup_error "the loopback fixture did not report its port"
  run_scenario RT2 "$port"
  record_for "resolveTelemetry|RT2|"
  body="${RECORD_LINE#resolveTelemetry|RT2|}"
  check_general_shape "$body" "RT2"
  bound_nat_field starts starts "$body" "RT2 record"
  bound_nat_field startAt startAt "$body" "RT2 record"
  bound_nat_field startInflight startInflight "$body" "RT2 record"
  bound_nat_field dones dones "$body" "RT2 record"
  bound_nat_field doneStart doneStart "$body" "RT2 record"
  bound_nat_field doneEnd doneEnd "$body" "RT2 record"
  bound_nat_field doneInflight doneInflight "$body" "RT2 record"
  bound_field doneSource doneSource "$body" "RT2 record"
  bound_nat_field doneAddresses doneAddresses "$body" "RT2 record"
  bound_nat_field doneDurationOk doneDurationOk "$body" "RT2 record"
  bound_nat_field wins wins "$body" "RT2 record"
  bound_nat_field wonStart wonStart "$body" "RT2 record"
  bound_field wonAddress wonAddress "$body" "RT2 record"
  bound_nat_field wonAddressMatches wonAddressMatches "$body" "RT2 record"
  bound_nat_field wonStartMatches wonStartMatches "$body" "RT2 record"
  bound_nat_field wonDurationOk wonDurationOk "$body" "RT2 record"
  bound_field gauge gauge "$body" "RT2 record"
  bound_field outer outer "$body" "RT2 record"
  bound_nat_field echoOk echoOk "$body" "RT2 record"

  [ "$starts" -eq 1 ] || { note "RT2: expected exactly one resolveStart, saw $starts"; bad=1; }
  [ "$startInflight" -eq 1 ] || { note "RT2: resolveStart.inflight=$startInflight, expected 1"; bad=1; }
  [ "$dones" -eq 1 ] || { note "RT2: expected exactly one resolveDone, saw $dones"; bad=1; }
  [ "$doneInflight" -eq 0 ] || { note "RT2: resolveDone.inflight=$doneInflight, expected 0"; bad=1; }
  [ "$doneSource" = "libuv" ] || { note "RT2: resolveDone.source=$doneSource, expected libuv"; bad=1; }
  [ "$doneSource" != "custom" ] && [ "$doneSource" != "cache" ] ||
    { note "RT2: resolveDone.source=$doneSource is not the default resolver's provenance"; bad=1; }
  [ "$doneAddresses" -ge 1 ] ||
    { note "RT2: resolveDone.addresses=$doneAddresses, expected at least one"; bad=1; }
  [ "$doneStart" -eq "$startAt" ] ||
    { note "RT2: resolveDone.startNanos=$doneStart is not resolveStart.atNanos=$startAt"; bad=1; }
  [ "$doneDurationOk" -eq 1 ] ||
    { note "RT2: durationNanos? is not endNanos-startNanos on resolveDone"; bad=1; }
  [ "$wins" -eq 1 ] || { note "RT2: expected exactly one connectWon, saw $wins"; bad=1; }
  [ "$wonAddressMatches" -eq 1 ] ||
    { note "RT2: connectWon.address=$wonAddress is not the listener address"; bad=1; }
  [ "$wonStartMatches" -eq 1 ] ||
    { note "RT2: connectWon.startNanos=$wonStart is not resolveStart.atNanos=$startAt"; bad=1; }
  [ "$wonDurationOk" -eq 1 ] ||
    { note "RT2: durationNanos? is not endNanos-startNanos on connectWon"; bad=1; }
  [ "$gauge" = "0" ] || { note "RT2: the traced resolver's gauge is [$gauge], expected 0"; bad=1; }
  [ "$outer" = "ok" ] || { note "RT2: connectHost returned [$outer], expected ok"; bad=1; }
  [ "$echoOk" -eq 1 ] || { note "RT2: the returned client did not exchange the exact payload"; bad=1; }
  accepted "rt2-payload"

  [ "$bad" -eq 0 ] || return 1
  note "RT2|ok|source=libuv|address=$wonAddress|gauge=0"
}

# --- RT3 — a completed positive cache hit reports cache provenance ——————————————————————————————————————————

check_rt3() {
  local port phase body prefix starts startAt startInflight dones doneStart doneEnd doneInflight
  local doneSource doneAddresses doneDurationOk wins wonStart wonAddressMatches wonStartMatches
  local wonDurationOk gauge outer echoOk bad=0
  local -a first=() second=()

  port="$(echo_port "$tmp/echo.port")" || setup_error "the loopback fixture did not report its port"
  run_scenario RT3 "$port"

  for phase in first second; do
    prefix="resolveTelemetry|RT3|$phase|"
    record_for "$prefix"
    body="${RECORD_LINE#"$prefix"}"
    check_general_shape "$body" "RT3 $phase"
    bound_nat_field starts starts "$body" "RT3 $phase"
    bound_nat_field startAt startAt "$body" "RT3 $phase"
    bound_nat_field startInflight startInflight "$body" "RT3 $phase"
    bound_nat_field dones dones "$body" "RT3 $phase"
    bound_nat_field doneStart doneStart "$body" "RT3 $phase"
    bound_nat_field doneEnd doneEnd "$body" "RT3 $phase"
    bound_nat_field doneInflight doneInflight "$body" "RT3 $phase"
    bound_field doneSource doneSource "$body" "RT3 $phase"
    bound_nat_field doneAddresses doneAddresses "$body" "RT3 $phase"
    bound_nat_field doneDurationOk doneDurationOk "$body" "RT3 $phase"
    bound_nat_field wins wins "$body" "RT3 $phase"
    bound_nat_field wonStart wonStart "$body" "RT3 $phase"
    bound_nat_field wonAddressMatches wonAddressMatches "$body" "RT3 $phase"
    bound_nat_field wonStartMatches wonStartMatches "$body" "RT3 $phase"
    bound_nat_field wonDurationOk wonDurationOk "$body" "RT3 $phase"
    bound_field gauge gauge "$body" "RT3 $phase"
    bound_field outer outer "$body" "RT3 $phase"
    bound_nat_field echoOk echoOk "$body" "RT3 $phase"

    [ "$starts" -eq 1 ] || { note "RT3 $phase: expected one resolveStart, saw $starts"; bad=1; }
    [ "$startInflight" -eq 1 ] || { note "RT3 $phase: resolveStart.inflight=$startInflight, expected 1"; bad=1; }
    [ "$dones" -eq 1 ] || { note "RT3 $phase: expected one resolveDone, saw $dones"; bad=1; }
    [ "$doneInflight" -eq 0 ] || { note "RT3 $phase: resolveDone.inflight=$doneInflight, expected 0"; bad=1; }
    [ "$doneAddresses" -eq 1 ] ||
      { note "RT3 $phase: resolveDone.addresses=$doneAddresses, expected 1"; bad=1; }
    [ "$doneStart" -eq "$startAt" ] ||
      { note "RT3 $phase: resolveDone.startNanos=$doneStart is not resolveStart.atNanos=$startAt"; bad=1; }
    [ "$doneDurationOk" -eq 1 ] ||
      { note "RT3 $phase: durationNanos? is not endNanos-startNanos on resolveDone"; bad=1; }
    [ "$wins" -eq 1 ] || { note "RT3 $phase: expected one connectWon, saw $wins"; bad=1; }
    [ "$wonAddressMatches" -eq 1 ] ||
      { note "RT3 $phase: connectWon.address is not the listener address"; bad=1; }
    [ "$wonStartMatches" -eq 1 ] ||
      { note "RT3 $phase: connectWon.startNanos=$wonStart is not resolveStart.atNanos=$startAt"; bad=1; }
    [ "$wonDurationOk" -eq 1 ] ||
      { note "RT3 $phase: durationNanos? is not endNanos-startNanos on connectWon"; bad=1; }
    [ "$gauge" = "0" ] || { note "RT3 $phase: the traced resolver's gauge is [$gauge], expected 0"; bad=1; }
    [ "$outer" = "ok" ] || { note "RT3 $phase: connectHost returned [$outer], expected ok"; bad=1; }
    [ "$echoOk" -eq 1 ] || { note "RT3 $phase: the client did not exchange the exact payload"; bad=1; }
    if [ "$phase" = "first" ]; then
      first=("$doneSource" "$starts" "$dones" "$wins" "$gauge" "$outer" "$echoOk")
    else
      second=("$doneSource" "$starts" "$dones" "$wins" "$gauge" "$outer" "$echoOk")
    fi
  done

  [ "${first[0]}" = "custom" ] ||
    { note "RT3 first: resolveDone.source=${first[0]}, expected custom for the miss"; bad=1; }
  [ "${second[0]}" = "cache" ] ||
    { note "RT3 second: resolveDone.source=${second[0]}, expected cache for the hit"; bad=1; }
  accepted "rt3-miss" "rt3-hit"

  [ "$bad" -eq 0 ] || return 1
  note "RT3|ok|miss=custom|hit=cache|gauge=0"
}

# --- RT4 — empty answers report custom source on miss and cache source on hit ———————————————————————————————

check_rt4() {
  local port phase body prefix starts startAt startInflight dones doneStart doneInflight
  local doneSource doneAddresses doneDurationOk connectFails connectFailAt connectFailError
  local connectFailSource gauge outer bad=0
  local -a first=() second=()

  port=9
  run_scenario RT4

  for phase in first second; do
    prefix="resolveTelemetry|RT4|$phase|"
    record_for "$prefix"
    body="${RECORD_LINE#"$prefix"}"
    check_general_shape "$body" "RT4 $phase"
    bound_nat_field starts starts "$body" "RT4 $phase"
    bound_nat_field startAt startAt "$body" "RT4 $phase"
    bound_nat_field startInflight startInflight "$body" "RT4 $phase"
    bound_nat_field dones dones "$body" "RT4 $phase"
    bound_nat_field doneStart doneStart "$body" "RT4 $phase"
    bound_nat_field doneInflight doneInflight "$body" "RT4 $phase"
    bound_field doneSource doneSource "$body" "RT4 $phase"
    bound_nat_field doneAddresses doneAddresses "$body" "RT4 $phase"
    bound_nat_field doneDurationOk doneDurationOk "$body" "RT4 $phase"
    bound_nat_field connectFails connectFails "$body" "RT4 $phase"
    bound_nat_field connectFailAt connectFailAt "$body" "RT4 $phase"
    bound_field connectFailError connectFailError "$body" "RT4 $phase"
    bound_field connectFailSource connectFailSource "$body" "RT4 $phase"
    bound_field gauge gauge "$body" "RT4 $phase"
    bound_field outer outer "$body" "RT4 $phase"

    [ "$starts" -eq 1 ] || { note "RT4 $phase: expected one resolveStart, saw $starts"; bad=1; }
    [ "$startInflight" -eq 1 ] || { note "RT4 $phase: resolveStart.inflight=$startInflight, expected 1"; bad=1; }
    [ "$dones" -eq 1 ] || { note "RT4 $phase: expected one resolveDone, saw $dones"; bad=1; }
    [ "$doneInflight" -eq 0 ] || { note "RT4 $phase: resolveDone.inflight=$doneInflight, expected 0"; bad=1; }
    [ "$doneAddresses" -eq 0 ] ||
      { note "RT4 $phase: resolveDone.addresses=$doneAddresses, expected 0"; bad=1; }
    [ "$doneStart" -eq "$startAt" ] ||
      { note "RT4 $phase: resolveDone.startNanos=$doneStart is not resolveStart.atNanos=$startAt"; bad=1; }
    [ "$doneDurationOk" -eq 1 ] ||
      { note "RT4 $phase: durationNanos? is not endNanos-startNanos on resolveDone"; bad=1; }
    [ "$connectFails" -eq 1 ] ||
      { note "RT4 $phase: expected one connectFailed, saw $connectFails"; bad=1; }
    [ "$connectFailError" = "dns" ] ||
      { note "RT4 $phase: connectFailed.error=$connectFailError, expected dns"; bad=1; }
    [ "$outer" = "dns" ] || { note "RT4 $phase: connectHost returned [$outer], expected dns"; bad=1; }
    [ "$gauge" = "0" ] || { note "RT4 $phase: the traced resolver's gauge is [$gauge], expected 0"; bad=1; }
    if [ "$phase" = "first" ]; then
      first=("$doneSource" "$connectFailSource" "$starts" "$dones" "$connectFails" "$outer" "$gauge")
    else
      second=("$doneSource" "$connectFailSource" "$starts" "$dones" "$connectFails" "$outer" "$gauge")
    fi
  done

  [ "${first[0]}" = "custom" ] ||
    { note "RT4 first: resolveDone.source=${first[0]}, expected custom for the miss"; bad=1; }
  [ "${first[1]}" = "custom" ] ||
    { note "RT4 first: connectFailed.source=${first[1]}, expected custom for the miss"; bad=1; }
  [ "${second[0]}" = "cache" ] ||
    { note "RT4 second: resolveDone.source=${second[0]}, expected cache for the negative hit"; bad=1; }
  [ "${second[1]}" = "cache" ] ||
    { note "RT4 second: connectFailed.source=${second[1]}, expected cache for the negative hit"; bad=1; }

  [ "$bad" -eq 0 ] || return 1
  note "RT4|ok|miss=custom|hit=cache|outer=dns|gauge=0"
}

# --- RT5 — resolver failures report failure and source for upstream and cached paths ————————————————————————

check_rt5() {
  local port phase body prefix starts startAt startInflight fails failStart failEnd failInflight
  local failFailure failSource failDurationOk connectFails connectFailError connectFailMessage
  local connectFailSource gauge outer bad=0
  local -a first=() second=()

  port=9
  run_scenario RT5

  for phase in first second; do
    prefix="resolveTelemetry|RT5|$phase|"
    record_for "$prefix"
    body="${RECORD_LINE#"$prefix"}"
    check_general_shape "$body" "RT5 $phase"
    bound_nat_field starts starts "$body" "RT5 $phase"
    bound_nat_field startAt startAt "$body" "RT5 $phase"
    bound_nat_field startInflight startInflight "$body" "RT5 $phase"
    bound_nat_field fails fails "$body" "RT5 $phase"
    bound_nat_field failStart failStart "$body" "RT5 $phase"
    bound_nat_field failEnd failEnd "$body" "RT5 $phase"
    bound_nat_field failInflight failInflight "$body" "RT5 $phase"
    bound_field failFailure failFailure "$body" "RT5 $phase"
    bound_field failSource failSource "$body" "RT5 $phase"
    bound_nat_field failDurationOk failDurationOk "$body" "RT5 $phase"
    bound_nat_field connectFails connectFails "$body" "RT5 $phase"
    bound_field connectFailError connectFailError "$body" "RT5 $phase"
    bound_field connectFailMessage connectFailMessage "$body" "RT5 $phase"
    bound_field connectFailSource connectFailSource "$body" "RT5 $phase"
    bound_field gauge gauge "$body" "RT5 $phase"
    bound_field outer outer "$body" "RT5 $phase"

    [ "$starts" -eq 1 ] || { note "RT5 $phase: expected one resolveStart, saw $starts"; bad=1; }
    [ "$startInflight" -eq 1 ] || { note "RT5 $phase: resolveStart.inflight=$startInflight, expected 1"; bad=1; }
    [ "$fails" -eq 1 ] || { note "RT5 $phase: expected one resolveFailed, saw $fails"; bad=1; }
    [ "$failInflight" -eq 0 ] || { note "RT5 $phase: resolveFailed.inflight=$failInflight, expected 0"; bad=1; }
    [ "$failFailure" = "failed:fixture refusal" ] ||
      { note "RT5 $phase: resolveFailed.failure=$failFailure, expected failed:fixture refusal"; bad=1; }
    [ "$failStart" -eq "$startAt" ] ||
      { note "RT5 $phase: resolveFailed.startNanos=$failStart is not resolveStart.atNanos=$startAt"; bad=1; }
    [ "$failDurationOk" -eq 1 ] ||
      { note "RT5 $phase: durationNanos? is not endNanos-startNanos on resolveFailed"; bad=1; }
    [ "$connectFails" -eq 1 ] ||
      { note "RT5 $phase: expected one connectFailed, saw $connectFails"; bad=1; }
    [ "$connectFailError" = "dns" ] ||
      { note "RT5 $phase: connectFailed.error=$connectFailError, expected dns"; bad=1; }
    [ "$connectFailMessage" = "fixture refusal" ] ||
      { note "RT5 $phase: connectFailed message=[$connectFailMessage], expected [fixture refusal]"; bad=1; }
    [ "$outer" = "dns" ] || { note "RT5 $phase: connectHost returned [$outer], expected dns"; bad=1; }
    [ "$gauge" = "0" ] || { note "RT5 $phase: the traced resolver's gauge is [$gauge], expected 0"; bad=1; }
    if [ "$phase" = "first" ]; then
      first=("$failSource" "$connectFailSource" "$starts" "$fails" "$connectFails" "$outer" "$gauge")
    else
      second=("$failSource" "$connectFailSource" "$starts" "$fails" "$connectFails" "$outer" "$gauge")
    fi
  done

  [ "${first[0]}" = "custom" ] ||
    { note "RT5 first: resolveFailed.source=${first[0]}, expected custom for the miss"; bad=1; }
  [ "${first[1]}" = "custom" ] ||
    { note "RT5 first: connectFailed.source=${first[1]}, expected custom for the miss"; bad=1; }
  [ "${second[0]}" = "cache" ] ||
    { note "RT5 second: resolveFailed.source=${second[0]}, expected cache for the negative hit"; bad=1; }
  [ "${second[1]}" = "cache" ] ||
    { note "RT5 second: connectFailed.source=${second[1]}, expected cache for the negative hit"; bad=1; }

  [ "$bad" -eq 0 ] || return 1
  note "RT5|ok|miss=custom|hit=cache|outer=dns|gauge=0"
}

# --- RT6 — concurrent resolver instances keep separate in-flight counts ——————————————————————————————————————

check_rt6() {
  local phase body prefix starts startInflight gaugeAtStart dones doneStart doneInflight doneSource
  local doneAddresses doneDurationOk connectFails connectFailError connectFailSource gauge outer bad=0

  port=9
  run_scenario RT6

  for phase in alpha beta; do
    prefix="resolveTelemetry|RT6|$phase|"
    record_for "$prefix"
    body="${RECORD_LINE#"$prefix"}"
    check_general_shape "$body" "RT6 $phase"
    bound_nat_field starts starts "$body" "RT6 $phase"
    bound_nat_field startInflight startInflight "$body" "RT6 $phase"
    bound_nat_field gaugeAtStart gaugeAtStart "$body" "RT6 $phase"
    bound_nat_field dones dones "$body" "RT6 $phase"
    bound_nat_field doneStart doneStart "$body" "RT6 $phase"
    bound_nat_field doneInflight doneInflight "$body" "RT6 $phase"
    bound_field doneSource doneSource "$body" "RT6 $phase"
    bound_nat_field doneAddresses doneAddresses "$body" "RT6 $phase"
    bound_nat_field doneDurationOk doneDurationOk "$body" "RT6 $phase"
    bound_nat_field connectFails connectFails "$body" "RT6 $phase"
    bound_field connectFailError connectFailError "$body" "RT6 $phase"
    bound_field connectFailSource connectFailSource "$body" "RT6 $phase"
    bound_field gauge gauge "$body" "RT6 $phase"
    bound_field outer outer "$body" "RT6 $phase"

    [ "$starts" -eq 1 ] || { note "RT6 $phase: expected one resolveStart, saw $starts"; bad=1; }
    [ "$startInflight" -eq 1 ] ||
      { note "RT6 $phase: resolveStart.inflight=$startInflight, expected 1 while both lookups are outstanding"; bad=1; }
    [ "$gaugeAtStart" -eq 1 ] ||
      { note "RT6 $phase: this resolver's gauge read $gaugeAtStart while both lookups were outstanding, expected 1"; bad=1; }
    [ "$dones" -eq 1 ] || { note "RT6 $phase: expected one resolveDone, saw $dones"; bad=1; }
    [ "$doneInflight" -eq 0 ] || { note "RT6 $phase: resolveDone.inflight=$doneInflight, expected 0"; bad=1; }
    [ "$doneSource" = "custom" ] ||
      { note "RT6 $phase: resolveDone.source=$doneSource, expected custom"; bad=1; }
    [ "$doneAddresses" -eq 0 ] ||
      { note "RT6 $phase: resolveDone.addresses=$doneAddresses, expected 0"; bad=1; }
    [ "$doneDurationOk" -eq 1 ] ||
      { note "RT6 $phase: durationNanos? is not endNanos-startNanos on resolveDone"; bad=1; }
    [ "$connectFails" -eq 1 ] ||
      { note "RT6 $phase: expected one connectFailed, saw $connectFails"; bad=1; }
    [ "$connectFailError" = "dns" ] ||
      { note "RT6 $phase: connectFailed.error=$connectFailError, expected dns"; bad=1; }
    [ "$connectFailSource" = "custom" ] ||
      { note "RT6 $phase: connectFailed.source=$connectFailSource, expected custom"; bad=1; }
    [ "$outer" = "dns" ] || { note "RT6 $phase: connectHost returned [$outer], expected dns"; bad=1; }
    [ "$gauge" = "0" ] || { note "RT6 $phase: the traced resolver's gauge is [$gauge], expected 0"; bad=1; }
  done

  [ "$bad" -eq 0 ] || return 1
  note "RT6|ok|alphaInflight=1|betaInflight=1|gauges=0"
}

# --- RT7 — queued caller cancellation and deadline remain distinct ————————————————————————————————————————————

check_rt7_cancel() {
  local body starts startAt startInflight gaugeAtStart cancels cancelStart cancelEnd cancelInflight
  local cancelReason cancelSource cancelDurationOk connectCancels connectCancelSource gauge outer
  local controlStartedDelta startedDelta startedAtRegisterDelta parkedAtRegister parkedAtOuterResolve
  local parkedAfterPass nativeAfterPass withdrawn queuedRemoved bad=0

  record_for "resolveTelemetry|RT7|cancel|"
  body="${RECORD_LINE#resolveTelemetry|RT7|cancel|}"
  record_is "$body" "${GENERAL_FIELDS[@]}" "${RT7_DETECTOR_FIELDS[@]}" ||
    setup_error "RT7 cancel is not the fixture's record shape" "record: [$RECORD_LINE]"
  bound_nat_field starts starts "$body" "RT7 cancel"
  bound_nat_field startAt startAt "$body" "RT7 cancel"
  bound_nat_field startInflight startInflight "$body" "RT7 cancel"
  bound_nat_field cancels cancels "$body" "RT7 cancel"
  bound_nat_field cancelStart cancelStart "$body" "RT7 cancel"
  bound_nat_field cancelEnd cancelEnd "$body" "RT7 cancel"
  bound_nat_field cancelInflight cancelInflight "$body" "RT7 cancel"
  bound_field cancelReason cancelReason "$body" "RT7 cancel"
  bound_field cancelSource cancelSource "$body" "RT7 cancel"
  bound_nat_field cancelDurationOk cancelDurationOk "$body" "RT7 cancel"
  bound_nat_field connectCancels connectCancels "$body" "RT7 cancel"
  bound_field connectCancelSource connectCancelSource "$body" "RT7 cancel"
  bound_field gauge gauge "$body" "RT7 cancel"
  bound_field outer outer "$body" "RT7 cancel"
  bound_nat_field controlStartedDelta controlStartedDelta "$body" "RT7 cancel"
  bound_nat_field startedDelta startedDelta "$body" "RT7 cancel"
  bound_nat_field startedAtRegisterDelta startedAtRegisterDelta "$body" "RT7 cancel"
  bound_nat_field parkedAtRegister parkedAtRegister "$body" "RT7 cancel"
  bound_nat_field parkedAtOuterResolve parkedAtOuterResolve "$body" "RT7 cancel"
  bound_nat_field parkedAfterPass parkedAfterPass "$body" "RT7 cancel"
  # nativeAfterPass is read for the observation. After the queued withdrawal and the explicit pass it
  # corroborates them; it is informational and no assertion gates on its value.
  bound_nat_field nativeAfterPass nativeAfterPass "$body" "RT7 cancel"
  bound_nat_field withdrawn withdrawn "$body" "RT7 cancel"
  bound_nat_field queuedRemoved queuedRemoved "$body" "RT7 cancel"

  [ "$starts" -eq 1 ] || { note "RT7 cancel: expected one resolveStart, saw $starts"; bad=1; }
  [ "$startInflight" -eq 1 ] ||
    { note "RT7 cancel: resolveStart.inflight=$startInflight, expected 1"; bad=1; }
  [ "$cancels" -eq 1 ] || { note "RT7 cancel: expected one resolveCancelled, saw $cancels"; bad=1; }
  [ "$cancelReason" = "caller" ] ||
    { note "RT7 cancel: resolveCancelled.reason=$cancelReason, expected caller"; bad=1; }
  [ "$cancelInflight" -eq 0 ] ||
    { note "RT7 cancel: resolveCancelled.inflight=$cancelInflight, expected 0"; bad=1; }
  [ "$cancelSource" = "libuv" ] ||
    { note "RT7 cancel: resolveCancelled.source=$cancelSource, expected libuv"; bad=1; }
  [ "$cancelStart" -eq "$startAt" ] ||
    { note "RT7 cancel: resolveCancelled.startNanos=$cancelStart is not resolveStart.atNanos=$startAt"; bad=1; }
  [ "$cancelDurationOk" -eq 1 ] ||
    { note "RT7 cancel: durationNanos? is not endNanos-startNanos on resolveCancelled"; bad=1; }
  [ "$connectCancels" -eq 1 ] ||
    { note "RT7 cancel: expected one connectCancelled, saw $connectCancels"; bad=1; }
  [ "$connectCancelSource" = "libuv" ] ||
    { note "RT7 cancel: connectCancelled.source=$connectCancelSource, expected libuv"; bad=1; }
  [ "$gauge" = "0" ] ||
    { note "RT7 cancel: the traced resolver's gauge is [$gauge], expected 0 after the queued cancellation"; bad=1; }
  [ "$outer" = "cancelled" ] ||
    { note "RT7 cancel: connectHost returned [$outer], expected exactly cancelled"; bad=1; }
  [ "$cancelReason" != "deadline" ] ||
    { note "RT7 cancel: the caller cancellation was reported as a deadline"; bad=1; }
  [ "$outer" != "deadline" ] ||
    { note "RT7 cancel: the caller cancellation's result was a deadline"; bad=1; }
  [ "$controlStartedDelta" -eq 1 ] ||
    { note "RT7 cancel: the affirmative registered lookup started $controlStartedDelta time(s), expected 1"; bad=1; }
  [ "$startedDelta" -eq 0 ] ||
    { note "RT7 cancel: the same started detector moved by $startedDelta, expected 0 after the explicit pass"; bad=1; }
  [ "$startedAtRegisterDelta" -eq 0 ] ||
    { note "RT7 cancel: startedAtRegisterDelta=$startedAtRegisterDelta, expected 0 at the registration"; bad=1; }
  [ "$parkedAtRegister" -eq 1 ] ||
    { note "RT7 cancel: parkedAtRegister=$parkedAtRegister, expected 1 at the acknowledgement"; bad=1; }
  [ "$parkedAtOuterResolve" -eq 0 ] ||
    { note "RT7 cancel: parkedAtOuterResolve=$parkedAtOuterResolve, expected 0 at the cancellation"; bad=1; }
  [ "$parkedAfterPass" -eq 0 ] ||
    { note "RT7 cancel: parkedAfterPass=$parkedAfterPass, expected 0"; bad=1; }
  [ "$withdrawn" -eq 1 ] ||
    { note "RT7 cancel: withdrawn=$withdrawn, expected 1"; bad=1; }
  [ "$queuedRemoved" -eq 1 ] ||
    { note "RT7 cancel: queuedRemoved=$queuedRemoved, expected 1"; bad=1; }

  [ "$bad" -eq 0 ] || return 1
  note "RT7|cancel|ok|outer=cancelled|reason=caller|gauge=0|startedDelta=0"
}

check_rt7_deadline() {
  local body starts startAt startInflight cancels cancelStart cancelInflight cancelReason cancelSource
  local cancelDurationOk connectFails connectFailError connectFailSource gauge outer bad=0

  record_for "resolveTelemetry|RT7|deadline|"
  body="${RECORD_LINE#resolveTelemetry|RT7|deadline|}"
  check_general_shape "$body" "RT7 deadline"
  bound_nat_field starts starts "$body" "RT7 deadline"
  bound_nat_field startAt startAt "$body" "RT7 deadline"
  bound_nat_field startInflight startInflight "$body" "RT7 deadline"
  bound_nat_field cancels cancels "$body" "RT7 deadline"
  bound_nat_field cancelStart cancelStart "$body" "RT7 deadline"
  bound_nat_field cancelInflight cancelInflight "$body" "RT7 deadline"
  bound_field cancelReason cancelReason "$body" "RT7 deadline"
  bound_field cancelSource cancelSource "$body" "RT7 deadline"
  bound_nat_field cancelDurationOk cancelDurationOk "$body" "RT7 deadline"
  bound_nat_field connectFails connectFails "$body" "RT7 deadline"
  bound_field connectFailError connectFailError "$body" "RT7 deadline"
  bound_field connectFailSource connectFailSource "$body" "RT7 deadline"
  bound_field gauge gauge "$body" "RT7 deadline"
  bound_field outer outer "$body" "RT7 deadline"

  [ "$starts" -eq 1 ] || { note "RT7 deadline: expected one resolveStart, saw $starts"; bad=1; }
  [ "$startInflight" -eq 1 ] ||
    { note "RT7 deadline: resolveStart.inflight=$startInflight, expected 1"; bad=1; }
  [ "$cancels" -eq 1 ] || { note "RT7 deadline: expected one resolveCancelled, saw $cancels"; bad=1; }
  [ "$cancelReason" = "deadline" ] ||
    { note "RT7 deadline: resolveCancelled.reason=$cancelReason, expected deadline"; bad=1; }
  [ "$cancelInflight" -eq 0 ] ||
    { note "RT7 deadline: resolveCancelled.inflight=$cancelInflight, expected 0"; bad=1; }
  [ "$cancelSource" = "custom" ] ||
    { note "RT7 deadline: resolveCancelled.source=$cancelSource, expected custom"; bad=1; }
  [ "$cancelStart" -eq "$startAt" ] ||
    { note "RT7 deadline: resolveCancelled.startNanos=$cancelStart is not resolveStart.atNanos=$startAt"; bad=1; }
  [ "$cancelDurationOk" -eq 1 ] ||
    { note "RT7 deadline: durationNanos? is not endNanos-startNanos on resolveCancelled"; bad=1; }
  [ "$connectFails" -eq 1 ] ||
    { note "RT7 deadline: expected one connectFailed, saw $connectFails"; bad=1; }
  [ "$connectFailError" = "deadline" ] ||
    { note "RT7 deadline: connectFailed.error=$connectFailError, expected deadline"; bad=1; }
  [ "$connectFailSource" = "custom" ] ||
    { note "RT7 deadline: connectFailed.source=$connectFailSource, expected custom"; bad=1; }
  [ "$outer" = "deadline" ] ||
    { note "RT7 deadline: connectHost returned [$outer], expected exactly deadline"; bad=1; }
  [ "$cancelReason" != "caller" ] ||
    { note "RT7 deadline: the expired budget was reported as a caller cancellation"; bad=1; }
  [ "$outer" != "cancelled" ] ||
    { note "RT7 deadline: the expired budget's result was a caller cancellation"; bad=1; }
  [ "$gauge" = "0" ] ||
    { note "RT7 deadline: the traced resolver's gauge is [$gauge], expected 0"; bad=1; }

  [ "$bad" -eq 0 ] || return 1
  note "RT7|deadline|ok|outer=deadline|reason=deadline|gauge=0"
}

check_rt7() {
  local bad=0
  run_scenario RT7
  check_rt7_cancel || bad=1
  check_rt7_deadline || bad=1
  [ "$bad" -eq 0 ] && note "RT7|ok"
}

# --- RT8 — an inner negative cache hit keeps its source through an outer cache miss ——————————————————————

check_rt8() {
  local phase body full prefix starts startAt dones doneStart doneSource doneAddresses
  local doneDurationOk fails cancels connectFails connectFailError connectFailSource fillCount gauge outer bad=0

  run_scenario RT8

  for phase in alpha beta; do
    prefix="resolveTelemetry|RT8|$phase|"
    record_for "$prefix"
    full="${RECORD_LINE#"$prefix"}"
    bound_nat_field fillCount fillCount "$full" "RT8 $phase"
    body="${full%|fillCount=*}"
    check_general_shape "$body" "RT8 $phase"
    bound_nat_field starts starts "$body" "RT8 $phase"
    bound_nat_field startAt startAt "$body" "RT8 $phase"
    bound_nat_field dones dones "$body" "RT8 $phase"
    bound_nat_field doneStart doneStart "$body" "RT8 $phase"
    bound_field doneSource doneSource "$body" "RT8 $phase"
    bound_nat_field doneAddresses doneAddresses "$body" "RT8 $phase"
    bound_nat_field doneDurationOk doneDurationOk "$body" "RT8 $phase"
    bound_nat_field fails fails "$body" "RT8 $phase"
    bound_nat_field cancels cancels "$body" "RT8 $phase"
    bound_nat_field connectFails connectFails "$body" "RT8 $phase"
    bound_field connectFailError connectFailError "$body" "RT8 $phase"
    bound_field connectFailSource connectFailSource "$body" "RT8 $phase"
    bound_field gauge gauge "$body" "RT8 $phase"
    bound_field outer outer "$body" "RT8 $phase"

    [ "$starts" -eq 1 ] || { note "RT8 $phase: expected one resolveStart, saw $starts"; bad=1; }
    [ "$dones" -eq 1 ] || { note "RT8 $phase: expected one resolveDone, saw $dones"; bad=1; }
    [ "$doneAddresses" -eq 0 ] ||
      { note "RT8 $phase: resolveDone.addresses=$doneAddresses, expected 0"; bad=1; }
    [ "$doneStart" -eq "$startAt" ] ||
      { note "RT8 $phase: resolveDone.startNanos=$doneStart is not resolveStart.atNanos=$startAt"; bad=1; }
    [ "$doneDurationOk" -eq 1 ] ||
      { note "RT8 $phase: durationNanos? is not endNanos-startNanos on resolveDone"; bad=1; }
    [ "$fails" -eq 0 ] || { note "RT8 $phase: expected no resolveFailed, saw $fails"; bad=1; }
    [ "$cancels" -eq 0 ] || { note "RT8 $phase: expected no resolveCancelled, saw $cancels"; bad=1; }
    [ "$connectFails" -eq 1 ] ||
      { note "RT8 $phase: expected one connectFailed, saw $connectFails"; bad=1; }
    [ "$connectFailError" = "dns" ] ||
      { note "RT8 $phase: connectFailed.error=$connectFailError, expected dns"; bad=1; }
    [ "$outer" = "dns" ] || { note "RT8 $phase: connectHost returned [$outer], expected dns"; bad=1; }
    [ "$gauge" = "0" ] || { note "RT8 $phase: the traced resolver's gauge is [$gauge], expected 0"; bad=1; }
    [ "$fillCount" -eq 1 ] ||
      { note "RT8 $phase: observed $fillCount outer fill(s), expected 1"; bad=1; }
    [ "$doneSource" = "cache" ] ||
      { note "RT8 $phase: resolveDone.source=$doneSource, expected cache through the outer miss"; bad=1; }
    [ "$connectFailSource" = "cache" ] ||
      { note "RT8 $phase: connectFailed.source=$connectFailSource, expected cache through the outer miss"; bad=1; }
  done

  [ "$bad" -eq 0 ] || return 1
  note "RT8|ok|alpha=cache|beta=cache|outer=dns|fills=1|gauge=0"
}

# --- RT9 — an inner cached refusal keeps its source through an outer cache miss ————————————————————————————

check_rt9() {
  local phase body full prefix starts startAt fails failStart failFailure failSource
  local failDurationOk dones cancels connectFails connectFailError connectFailMessage connectFailSource
  local fillCount gauge outer bad=0

  run_scenario RT9

  for phase in alpha beta; do
    prefix="resolveTelemetry|RT9|$phase|"
    record_for "$prefix"
    full="${RECORD_LINE#"$prefix"}"
    bound_nat_field fillCount fillCount "$full" "RT9 $phase"
    body="${full%|fillCount=*}"
    check_general_shape "$body" "RT9 $phase"
    bound_nat_field starts starts "$body" "RT9 $phase"
    bound_nat_field startAt startAt "$body" "RT9 $phase"
    bound_nat_field fails fails "$body" "RT9 $phase"
    bound_nat_field failStart failStart "$body" "RT9 $phase"
    bound_field failFailure failFailure "$body" "RT9 $phase"
    bound_field failSource failSource "$body" "RT9 $phase"
    bound_nat_field failDurationOk failDurationOk "$body" "RT9 $phase"
    bound_nat_field dones dones "$body" "RT9 $phase"
    bound_nat_field cancels cancels "$body" "RT9 $phase"
    bound_nat_field connectFails connectFails "$body" "RT9 $phase"
    bound_field connectFailError connectFailError "$body" "RT9 $phase"
    bound_field connectFailMessage connectFailMessage "$body" "RT9 $phase"
    bound_field connectFailSource connectFailSource "$body" "RT9 $phase"
    bound_field gauge gauge "$body" "RT9 $phase"
    bound_field outer outer "$body" "RT9 $phase"

    [ "$starts" -eq 1 ] || { note "RT9 $phase: expected one resolveStart, saw $starts"; bad=1; }
    [ "$fails" -eq 1 ] || { note "RT9 $phase: expected one resolveFailed, saw $fails"; bad=1; }
    [ "$failFailure" = "failed:nested refusal" ] ||
      { note "RT9 $phase: resolveFailed.failure=$failFailure, expected failed:nested refusal"; bad=1; }
    [ "$failStart" -eq "$startAt" ] ||
      { note "RT9 $phase: resolveFailed.startNanos=$failStart is not resolveStart.atNanos=$startAt"; bad=1; }
    [ "$failDurationOk" -eq 1 ] ||
      { note "RT9 $phase: durationNanos? is not endNanos-startNanos on resolveFailed"; bad=1; }
    [ "$dones" -eq 0 ] || { note "RT9 $phase: expected no resolveDone, saw $dones"; bad=1; }
    [ "$cancels" -eq 0 ] || { note "RT9 $phase: expected no resolveCancelled, saw $cancels"; bad=1; }
    [ "$connectFails" -eq 1 ] ||
      { note "RT9 $phase: expected one connectFailed, saw $connectFails"; bad=1; }
    [ "$connectFailError" = "dns" ] ||
      { note "RT9 $phase: connectFailed.error=$connectFailError, expected dns"; bad=1; }
    [ "$connectFailMessage" = "nested refusal" ] ||
      { note "RT9 $phase: connectFailed message=[$connectFailMessage], expected [nested refusal]"; bad=1; }
    [ "$outer" = "dns" ] || { note "RT9 $phase: connectHost returned [$outer], expected dns"; bad=1; }
    [ "$gauge" = "0" ] || { note "RT9 $phase: the traced resolver's gauge is [$gauge], expected 0"; bad=1; }
    [ "$fillCount" -eq 1 ] ||
      { note "RT9 $phase: observed $fillCount outer fill(s), expected 1"; bad=1; }
    [ "$failSource" = "cache" ] ||
      { note "RT9 $phase: resolveFailed.source=$failSource, expected cache through the outer miss"; bad=1; }
    [ "$connectFailSource" = "cache" ] ||
      { note "RT9 $phase: connectFailed.source=$connectFailSource, expected cache through the outer miss"; bad=1; }
  done

  [ "$bad" -eq 0 ] || return 1
  note "RT9|ok|alpha=cache|beta=cache|outer=dns|fills=1|gauge=0"
}

# --- RT10 — a direct-root cancellation disposes the held client while the success control keeps it ————————————

check_rt10() {
  local cancelPort successPort nosinkPort nestedPort body
  local wins wonAddressMatches connectCancels outer
  local rootAtCancel rootAfterGate probe probeClosed probeMessage echoOk bad=0

  cancelPort="$(echo_port "$tmp/rt10-cancel.port")" ||
    setup_error "the cancellation fixture did not report its port"
  successPort="$(echo_port "$tmp/rt10-success.port")" ||
    setup_error "the success fixture did not report its port"
  nosinkPort="$(echo_port "$tmp/rt10-nosink.port")" ||
    setup_error "the no-sink cancellation fixture did not report its port"
  nestedPort="$(echo_port "$tmp/rt10-nested.port")" ||
    setup_error "the nested-handoff fixture did not report its port"
  run_scenario RT10 "$cancelPort" "$successPort" "$nosinkPort" "$nestedPort"

  record_for "resolveTelemetry|RT10|success|"
  body="${RECORD_LINE#resolveTelemetry|RT10|success|}"
  record_is "$body" "${GENERAL_FIELDS[@]}" "${RT10_FIELDS[@]}" ||
    setup_error "RT10 success is not the fixture's record shape" "record: [$RECORD_LINE]"
  bound_nat_field wins wins "$body" "RT10 success"
  bound_nat_field wonAddressMatches wonAddressMatches "$body" "RT10 success"
  bound_nat_field connectCancels connectCancels "$body" "RT10 success"
  bound_field outer outer "$body" "RT10 success"
  bound_field rootAfterGate rootAfterGate "$body" "RT10 success"
  bound_field probe probe "$body" "RT10 success"
  bound_nat_field probeClosed probeClosed "$body" "RT10 success"
  bound_field probeMessage probeMessage "$body" "RT10 success"
  bound_nat_field echoOk echoOk "$body" "RT10 success"

  [ "$outer" = "ok" ] ||
    { note "RT10 success: the root result is [$outer], expected ok"; bad=1; }
  [ "$rootAfterGate" = "ok" ] ||
    { note "RT10 success: the root handle settled as [$rootAfterGate], expected ok"; bad=1; }
  [ "$wins" -eq 1 ] ||
    { note "RT10 success: the success trace has $wins connectWon, expected exactly 1"; bad=1; }
  [ "$wonAddressMatches" -eq 1 ] ||
    { note "RT10 success: the single connectWon is not the fixture listener's address"; bad=1; }
  [ "$connectCancels" -eq 0 ] ||
    { note "RT10 success: the success trace has $connectCancels connectCancelled, expected exactly 0"; bad=1; }
  [ "$probe" = "ok" ] ||
    { note "RT10 success: the same send detector returned [$probe], expected ok"; bad=1; }
  [ "$probeClosed" -eq 0 ] ||
    { note "RT10 success: the client was refused as closed after a successful root settlement"; bad=1; }
  [ "$echoOk" -eq 1 ] ||
    { note "RT10 success: the client did not exchange the exact payload after settlement"; bad=1; }

  record_for "resolveTelemetry|RT10|cancel|"
  body="${RECORD_LINE#resolveTelemetry|RT10|cancel|}"
  record_is "$body" "${GENERAL_FIELDS[@]}" "${RT10_FIELDS[@]}" ||
    setup_error "RT10 cancel is not the fixture's record shape" "record: [$RECORD_LINE]"
  bound_nat_field wins wins "$body" "RT10 cancel"
  bound_nat_field connectCancels connectCancels "$body" "RT10 cancel"
  bound_field outer outer "$body" "RT10 cancel"
  bound_field rootAtCancel rootAtCancel "$body" "RT10 cancel"
  bound_field rootAfterGate rootAfterGate "$body" "RT10 cancel"
  bound_field probe probe "$body" "RT10 cancel"
  bound_nat_field probeClosed probeClosed "$body" "RT10 cancel"
  bound_field probeMessage probeMessage "$body" "RT10 cancel"

  [ "$rootAtCancel" = "cancelled" ] ||
    { note "RT10 cancel: the cancelled root handle was [$rootAtCancel], expected exactly cancelled"; bad=1; }
  [ "$rootAfterGate" = "cancelled" ] ||
    { note "RT10 cancel: the root handle became [$rootAfterGate] after the gate, expected exactly cancelled"; bad=1; }
  [ "$outer" = "cancelled" ] ||
    { note "RT10 cancel: the awaited root result is [$outer], expected exactly cancelled"; bad=1; }
  [ "$wins" -eq 0 ] ||
    { note "RT10 cancel: the cancellation trace has $wins connectWon, expected exactly 0"; bad=1; }
  [ "$connectCancels" -eq 1 ] ||
    { note "RT10 cancel: the cancellation trace has $connectCancels connectCancelled, expected exactly 1"; bad=1; }
  [ "$probe" = "error" ] ||
    { note "RT10 cancel: the held client's send returned [$probe], expected the closed refusal"; bad=1; }
  [ "$probeClosed" -eq 1 ] ||
    { note "RT10 cancel: the held client's send refusal is [$probeMessage], expected the client-closed refusal"; bad=1; }
  [ "$probeMessage" = "Tcp.Client: the connection is closed" ] ||
    { note "RT10 cancel: the held client's send refusal message is [$probeMessage], expected exactly [Tcp.Client: the connection is closed]"; bad=1; }

  record_for "resolveTelemetry|RT10|nosink|"
  body="${RECORD_LINE#resolveTelemetry|RT10|nosink|}"
  record_is "$body" "${RT10_NOSINK_FIELDS[@]}" ||
    setup_error "RT10 nosink is not the fixture's record shape" "record: [$RECORD_LINE]"
  bound_field outer outer "$body" "RT10 nosink"
  bound_field rootAtCancel rootAtCancel "$body" "RT10 nosink"
  bound_field rootAfterGate rootAfterGate "$body" "RT10 nosink"
  bound_field probe probe "$body" "RT10 nosink"
  bound_nat_field probeClosed probeClosed "$body" "RT10 nosink"
  bound_field probeMessage probeMessage "$body" "RT10 nosink"

  [ "$rootAtCancel" = "cancelled" ] ||
    { note "RT10 nosink: the no-sink root handle was [$rootAtCancel] at cancellation, expected exactly cancelled"; bad=1; }
  [ "$rootAfterGate" = "cancelled" ] ||
    { note "RT10 nosink: the no-sink root handle became [$rootAfterGate] after the gate, expected exactly cancelled"; bad=1; }
  [ "$outer" = "cancelled" ] ||
    { note "RT10 nosink: the awaited no-sink root result is [$outer], expected exactly cancelled"; bad=1; }
  [ "$probe" = "error" ] ||
    { note "RT10 nosink: the held client's send returned [$probe], expected the closed refusal"; bad=1; }
  [ "$probeClosed" -eq 1 ] ||
    { note "RT10 nosink: the held client's send refusal is [$probeMessage], expected the client-closed refusal"; bad=1; }
  [ "$probeMessage" = "Tcp.Client: the connection is closed" ] ||
    { note "RT10 nosink: the held client's send refusal message is [$probeMessage], expected exactly [Tcp.Client: the connection is closed]"; bad=1; }

  record_for "resolveTelemetry|RT10|nested|"
  body="${RECORD_LINE#resolveTelemetry|RT10|nested|}"
  record_is "$body" "${GENERAL_FIELDS[@]}" "${RT10_FIELDS[@]}" ||
    setup_error "RT10 nested is not the fixture's record shape" "record: [$RECORD_LINE]"
  bound_nat_field wins wins "$body" "RT10 nested"
  bound_nat_field wonAddressMatches wonAddressMatches "$body" "RT10 nested"
  bound_nat_field connectCancels connectCancels "$body" "RT10 nested"
  bound_field outer outer "$body" "RT10 nested"
  bound_field rootAtCancel rootAtCancel "$body" "RT10 nested"
  bound_field rootAfterGate rootAfterGate "$body" "RT10 nested"
  bound_field probe probe "$body" "RT10 nested"
  bound_nat_field probeClosed probeClosed "$body" "RT10 nested"
  bound_field probeMessage probeMessage "$body" "RT10 nested"
  bound_nat_field echoOk echoOk "$body" "RT10 nested"

  [ "$rootAtCancel" = "cancelled" ] ||
    { note "RT10 nested: the enclosing root handle was [$rootAtCancel] at cancellation, expected exactly cancelled"; bad=1; }
  [ "$rootAfterGate" = "cancelled" ] ||
    { note "RT10 nested: the enclosing root handle became [$rootAfterGate] after the gate, expected exactly cancelled"; bad=1; }
  [ "$outer" = "cancelled" ] ||
    { note "RT10 nested: the awaited enclosing root result is [$outer], expected exactly cancelled"; bad=1; }
  [ "$wins" -eq 1 ] ||
    { note "RT10 nested: the nested trace has $wins connectWon, expected exactly 1"; bad=1; }
  [ "$wonAddressMatches" -eq 1 ] ||
    { note "RT10 nested: the single connectWon is not the fixture listener's address"; bad=1; }
  [ "$connectCancels" -eq 0 ] ||
    { note "RT10 nested: the nested trace has $connectCancels connectCancelled, expected exactly 0 after the handoff"; bad=1; }
  [ "$probe" = "ok" ] ||
    { note "RT10 nested: the saved client's send returned [$probe], expected ok; the nested handoff owns the client"; bad=1; }
  [ "$probeClosed" -eq 0 ] ||
    { note "RT10 nested: the saved client's send refusal is [$probeMessage], expected the handed-off client to stay usable"; bad=1; }
  [ "$echoOk" -eq 1 ] ||
    { note "RT10 nested: the saved client did not exchange the exact payload after the enclosing root was cancelled"; bad=1; }

  [ "$bad" -eq 0 ] || return 1
  note "RT10|ok|cancel=cancelled|connectWon=0|connectCancelled=1|send=closed|controlWon=1|controlSend=ok|controlEcho=exact|nosink=cancelled|nosinkSend=closed|nested=cancelled|nestedWon=1|nestedCancelled=0|nestedSend=ok|nestedEcho=exact"
}

# --- RT11 — a handle cancelled through Task.cancel withdraws its queued lookup and reports it —————————————————

check_rt11() {
  local body starts startAt startInflight cancels cancelStart cancelEnd cancelInflight cancelReason
  local cancelSource cancelDurationOk connectCancels connectCancelSource gauge outer
  local controlStartedDelta startedDelta startedAtRegisterDelta parkedAtRegister parkedAfterPass
  local withdrawn queuedRemoved bad=0

  run_scenario RT11
  record_for "resolveTelemetry|RT11|cancel|"
  body="${RECORD_LINE#resolveTelemetry|RT11|cancel|}"
  record_is "$body" "${GENERAL_FIELDS[@]}" "${RT11_DETECTOR_FIELDS[@]}" ||
    setup_error "RT11 is not the fixture's record shape" "record: [$RECORD_LINE]"
  bound_nat_field starts starts "$body" "RT11"
  bound_nat_field startAt startAt "$body" "RT11"
  bound_nat_field startInflight startInflight "$body" "RT11"
  bound_nat_field cancels cancels "$body" "RT11"
  bound_nat_field cancelStart cancelStart "$body" "RT11"
  bound_nat_field cancelEnd cancelEnd "$body" "RT11"
  bound_nat_field cancelInflight cancelInflight "$body" "RT11"
  bound_field cancelReason cancelReason "$body" "RT11"
  bound_field cancelSource cancelSource "$body" "RT11"
  bound_nat_field cancelDurationOk cancelDurationOk "$body" "RT11"
  bound_nat_field connectCancels connectCancels "$body" "RT11"
  bound_field connectCancelSource connectCancelSource "$body" "RT11"
  bound_field gauge gauge "$body" "RT11"
  bound_field outer outer "$body" "RT11"
  bound_nat_field controlStartedDelta controlStartedDelta "$body" "RT11"
  bound_nat_field startedDelta startedDelta "$body" "RT11"
  bound_nat_field startedAtRegisterDelta startedAtRegisterDelta "$body" "RT11"
  bound_nat_field parkedAtRegister parkedAtRegister "$body" "RT11"
  bound_nat_field parkedAfterPass parkedAfterPass "$body" "RT11"
  bound_nat_field withdrawn withdrawn "$body" "RT11"
  bound_nat_field queuedRemoved queuedRemoved "$body" "RT11"

  [ "$starts" -eq 1 ] || { note "RT11: expected one resolveStart, saw $starts"; bad=1; }
  [ "$startInflight" -eq 1 ] ||
    { note "RT11: resolveStart.inflight=$startInflight, expected 1"; bad=1; }
  [ "$controlStartedDelta" -eq 1 ] ||
    { note "RT11: the affirmative registered lookup started $controlStartedDelta time(s), expected 1"; bad=1; }
  [ "$parkedAtRegister" -eq 1 ] ||
    { note "RT11: parkedAtRegister=$parkedAtRegister, expected 1 at the registration acknowledgement"; bad=1; }
  [ "$startedAtRegisterDelta" -eq 0 ] ||
    { note "RT11: startedAtRegisterDelta=$startedAtRegisterDelta, expected 0 at the registration acknowledgement"; bad=1; }
  [ "$cancels" -eq 1 ] ||
    { note "RT11: expected one resolveCancelled, saw $cancels"; bad=1; }
  [ "$cancelReason" = "caller" ] ||
    { note "RT11: resolveCancelled.reason=$cancelReason, expected caller"; bad=1; }
  [ "$cancelInflight" -eq 0 ] ||
    { note "RT11: resolveCancelled.inflight=$cancelInflight, expected 0"; bad=1; }
  [ "$cancelSource" = "libuv" ] ||
    { note "RT11: resolveCancelled.source=$cancelSource, expected libuv"; bad=1; }
  [ "$cancelStart" -eq "$startAt" ] ||
    { note "RT11: resolveCancelled.startNanos=$cancelStart is not resolveStart.atNanos=$startAt"; bad=1; }
  [ "$cancelDurationOk" -eq 1 ] ||
    { note "RT11: durationNanos? is not endNanos-startNanos on resolveCancelled"; bad=1; }
  [ "$connectCancels" -eq 1 ] ||
    { note "RT11: expected one connectCancelled, saw $connectCancels"; bad=1; }
  [ "$connectCancelSource" = "libuv" ] ||
    { note "RT11: connectCancelled.source=$connectCancelSource, expected libuv"; bad=1; }
  [ "$gauge" = "0" ] ||
    { note "RT11: the traced resolver's gauge is [$gauge], expected 0 after the cancellation"; bad=1; }
  [ "$outer" = "cancelled" ] ||
    { note "RT11: the awaited handle is [$outer], expected exactly cancelled"; bad=1; }
  [ "$startedDelta" -eq 0 ] ||
    { note "RT11: the started detector moved by $startedDelta after the queued cancellation and the explicit pass, expected 0"; bad=1; }
  [ "$parkedAfterPass" -eq 0 ] ||
    { note "RT11: parkedAfterPass=$parkedAfterPass, expected 0"; bad=1; }
  [ "$withdrawn" -eq 1 ] ||
    { note "RT11: withdrawn=$withdrawn, expected 1"; bad=1; }
  [ "$queuedRemoved" -eq 1 ] ||
    { note "RT11: queuedRemoved=$queuedRemoved, expected 1"; bad=1; }

  [ "$bad" -eq 0 ] || return 1
  note "RT11|ok|outer=cancelled|reason=caller|gauge=0|startedDelta=0"
}

# --- RT12 — a reserved cancellation beats a released direct-root completion —————————————————————————————————

check_rt12() {
  local successPort racePort body full starts dones wins wonAddressMatches connectCancels gauge outer echoOk
  local failureClass failureMessage rootAtFailure probe probeClosed probeMessage bad=0

  successPort="$(echo_port "$tmp/rt12-success.port")" ||
    setup_error "the RT12 success listener did not report its port"
  racePort="$(echo_port "$tmp/rt12-race.port")" ||
    setup_error "the RT12 race listener did not report its port"
  run_scenario RT12 "$successPort" "$racePort"

  record_for "resolveTelemetry|RT12|success|"
  body="${RECORD_LINE#resolveTelemetry|RT12|success|}"
  record_is "$body" "${GENERAL_FIELDS[@]}" ||
    setup_error "RT12 success is not the fixture's general record shape" "record: [$RECORD_LINE]"
  bound_nat_field starts starts "$body" "RT12 success"
  bound_nat_field dones dones "$body" "RT12 success"
  bound_nat_field wins wins "$body" "RT12 success"
  bound_nat_field wonAddressMatches wonAddressMatches "$body" "RT12 success"
  bound_nat_field connectCancels connectCancels "$body" "RT12 success"
  bound_field gauge gauge "$body" "RT12 success"
  bound_field outer outer "$body" "RT12 success"
  bound_nat_field echoOk echoOk "$body" "RT12 success"

  [ "$starts" -eq 1 ] || { note "RT12 success: expected one resolveStart, saw $starts"; bad=1; }
  [ "$dones" -eq 1 ] || { note "RT12 success: expected one resolveDone, saw $dones"; bad=1; }
  [ "$outer" = "ok" ] ||
    { note "RT12 success: the root result is [$outer], expected ok"; bad=1; }
  [ "$wins" -eq 1 ] || { note "RT12 success: expected one connectWon, saw $wins"; bad=1; }
  [ "$wonAddressMatches" -eq 1 ] ||
    { note "RT12 success: the connectWon is not the fixture listener's address"; bad=1; }
  [ "$connectCancels" -eq 0 ] ||
    { note "RT12 success: expected zero connectCancelled, saw $connectCancels"; bad=1; }
  [ "$gauge" = "0" ] ||
    { note "RT12 success: the traced gauge is [$gauge], expected 0 after the result"; bad=1; }
  [ "$echoOk" -eq 1 ] ||
    { note "RT12 success: the returned client did not exchange the exact payload"; bad=1; }

  record_for "resolveTelemetry|RT12|cancel|"
  full="${RECORD_LINE#resolveTelemetry|RT12|cancel|}"
  record_is "$full" "${RT12_CANCEL_FIELDS[@]}" ||
    setup_error "RT12 cancel is not the fixture's cancellation record shape" "record: [$RECORD_LINE]"
  body="${full%|failureClass=*}"
  bound_nat_field starts starts "$body" "RT12 cancel"
  bound_nat_field dones dones "$body" "RT12 cancel"
  bound_nat_field wins wins "$body" "RT12 cancel"
  bound_nat_field connectCancels connectCancels "$body" "RT12 cancel"
  bound_field gauge gauge "$body" "RT12 cancel"
  bound_field outer outer "$body" "RT12 cancel"
  bound_field failureClass failureClass "$full" "RT12 cancel"
  bound_field failureMessage failureMessage "$full" "RT12 cancel"
  bound_field rootAtFailure rootAtFailure "$full" "RT12 cancel"
  bound_field probe probe "$full" "RT12 cancel"
  bound_nat_field probeClosed probeClosed "$full" "RT12 cancel"
  bound_field probeMessage probeMessage "$full" "RT12 cancel"

  [ "$starts" -eq 1 ] || { note "RT12 cancel: expected one resolveStart, saw $starts"; bad=1; }
  [ "$dones" -eq 1 ] || { note "RT12 cancel: expected one resolveDone, saw $dones"; bad=1; }
  [ "$outer" = "cancelled" ] ||
    { note "RT12 cancel: the released completion did not lose to the reserved cancellation; root result is [$outer], expected exactly cancelled"; bad=1; }
  [ "$wins" -eq 0 ] ||
    { note "RT12 cancel: the cancellation trace has $wins connectWon, expected exactly 0"; bad=1; }
  [ "$connectCancels" -eq 1 ] ||
    { note "RT12 cancel: the cancellation trace has $connectCancels connectCancelled, expected exactly 1"; bad=1; }
  [ "$gauge" = "0" ] ||
    { note "RT12 cancel: the traced gauge is [$gauge], expected 0 after the result"; bad=1; }
  [ "$failureClass" = "userError" ] ||
    { note "RT12 cancel: the Task.cancel caller returned a [$failureClass] error, expected exactly a userError"; bad=1; }
  [ "$failureMessage" = "RT12 pre-settlement sentinel" ] ||
    { note "RT12 cancel: the Task.cancel caller's error message is [$failureMessage], expected exactly [RT12 pre-settlement sentinel]"; bad=1; }
  [ "$rootAtFailure" = "cancelled" ] ||
    { note "RT12 cancel: the root was [$rootAtFailure] when the sentinel reached the caller, expected exactly cancelled"; bad=1; }
  [ "$probe" = "error" ] ||
    { note "RT12 cancel: the saved client's send at the caller's return was [$probe], expected the closed refusal"; bad=1; }
  [ "$probeClosed" -eq 1 ] ||
    { note "RT12 cancel: the saved client's send refusal at the caller's return is not the client-closed refusal"; bad=1; }
  [ "$probeMessage" = "Tcp.Client: the connection is closed" ] ||
    { note "RT12 cancel: the saved client's send refusal message is [$probeMessage], expected exactly [Tcp.Client: the connection is closed]"; bad=1; }

  [ "$bad" -eq 0 ] || return 1
  note "RT12|ok|cancel=cancelled|connectWon=0|connectCancelled=1|controlWon=1|controlEcho=exact|failure=exact|rootAtFailure=cancelled|send=closed"
}

# --- RT13 — a late staggered winner after a direct-root cancellation is closed ——————————————————————————————

check_rt13() {
  local successPort v6Port v4Port ctlPort body starts dones wins wonAddressMatches connectCancels gauge
  local outer echoOk handoff cancelClass cancelMessage lateAccepted lateEof fillerHeld bad=0

  # The fixture's held-filler count is a setup reading, not a scenario assertion: at least one completed marked
  # filler must occupy the IPv6 backlog before the driver runs, or the late attempt cannot be parked. It is read
  # and reported here, before the driver starts.
  fillerHeld="$(echo_port "$tmp/rt13-held.count")" ||
    setup_error "the RT13 fixture did not report its held-filler count" \
      "stderr: [$(cat "$tmp/rt13.err" 2>/dev/null)]"
  is_nat "$fillerHeld" ||
    setup_error "the RT13 fixture's held-filler count is not a numeric reading" \
      "fillerHeld=$fillerHeld"
  [ "$fillerHeld" -ge 1 ] ||
    setup_error "the RT13 IPv6 accept backlog held no completed marked filler" \
      "fillerHeld=$fillerHeld" \
      "stderr: [$(cat "$tmp/rt13.err" 2>/dev/null)]"
  note "RT13|fillerHeld=$fillerHeld"

  successPort="$(echo_port "$tmp/rt13-success.port")" ||
    setup_error "the RT13 success listener did not report its port"
  v6Port="$(echo_port "$tmp/rt13-v6.port")" ||
    setup_error "the RT13 held IPv6 listener did not report its port"
  v4Port="$(echo_port "$tmp/rt13-v4.port")" ||
    setup_error "the RT13 unused IPv4 port was not reported"
  ctlPort="$(echo_port "$tmp/rt13-ctl.port")" ||
    setup_error "the RT13 control listener did not report its port"
  run_scenario RT13 "$successPort" "$v6Port" "$v4Port" "$ctlPort"

  record_for "resolveTelemetry|RT13|success|"
  body="${RECORD_LINE#resolveTelemetry|RT13|success|}"
  check_general_shape "$body" "RT13 success"
  bound_nat_field starts starts "$body" "RT13 success"
  bound_nat_field dones dones "$body" "RT13 success"
  bound_nat_field wins wins "$body" "RT13 success"
  bound_nat_field wonAddressMatches wonAddressMatches "$body" "RT13 success"
  bound_nat_field connectCancels connectCancels "$body" "RT13 success"
  bound_field gauge gauge "$body" "RT13 success"
  bound_field outer outer "$body" "RT13 success"
  bound_nat_field echoOk echoOk "$body" "RT13 success"

  [ "$starts" -eq 1 ] || { note "RT13 success: expected one resolveStart, saw $starts"; bad=1; }
  [ "$dones" -eq 1 ] || { note "RT13 success: expected one resolveDone, saw $dones"; bad=1; }
  [ "$outer" = "ok" ] ||
    { note "RT13 success: the root result is [$outer], expected ok"; bad=1; }
  [ "$wins" -eq 1 ] || { note "RT13 success: expected one connectWon, saw $wins"; bad=1; }
  [ "$wonAddressMatches" -eq 1 ] ||
    { note "RT13 success: the connectWon is not the fixture listener's address"; bad=1; }
  [ "$connectCancels" -eq 0 ] ||
    { note "RT13 success: expected zero connectCancelled, saw $connectCancels"; bad=1; }
  [ "$gauge" = "0" ] ||
    { note "RT13 success: the traced gauge is [$gauge], expected 0 after the result"; bad=1; }
  [ "$echoOk" -eq 1 ] ||
    { note "RT13 success: the returned client did not exchange the exact payload"; bad=1; }

  record_for "resolveTelemetry|RT13|cancel|"
  body="${RECORD_LINE#resolveTelemetry|RT13|cancel|}"
  record_is "$body" "${RT13_CANCEL_FIELDS[@]}" ||
    setup_error "RT13 cancel is not the fixture's cancellation record shape" "record: [$RECORD_LINE]"
  bound_nat_field starts starts "$body" "RT13 cancel"
  bound_nat_field dones dones "$body" "RT13 cancel"
  bound_nat_field wins wins "$body" "RT13 cancel"
  bound_nat_field connectCancels connectCancels "$body" "RT13 cancel"
  bound_field outer outer "$body" "RT13 cancel"
  bound_nat_field handoff handoff "$body" "RT13 cancel"
  bound_field cancelClass cancelClass "$body" "RT13 cancel"
  bound_field cancelMessage cancelMessage "$body" "RT13 cancel"
  bound_nat_field lateAccepted lateAccepted "$body" "RT13 cancel"
  bound_nat_field lateEof lateEof "$body" "RT13 cancel"

  [ "$outer" = "cancelled" ] ||
    { note "RT13 cancel: the cancelled root result is [$outer], expected exactly cancelled"; bad=1; }
  [ "$wins" -eq 0 ] ||
    { note "RT13 cancel: the trace has $wins connectWon, expected exactly 0"; bad=1; }
  [ "$connectCancels" -eq 1 ] ||
    { note "RT13 cancel: the trace has $connectCancels connectCancelled, expected exactly 1"; bad=1; }
  [ "$handoff" -eq 0 ] ||
    { note "RT13 cancel: the result-ready continuation handed off $handoff client(s), expected 0"; bad=1; }
  [ "$cancelClass" = "none" ] ||
    { note "RT13 cancel: the cancellation phase reported [$cancelClass: $cancelMessage], expected a clean return"; bad=1; }
  # Acceptance is the precondition for the leak assertion, not part of its red: a release that yields no late
  # IPv6 connection leaves no accepted socket for the EOF check to observe.
  [ "$lateAccepted" -eq 1 ] ||
    setup_error "RT13: the fixture did not accept the late IPv6 attempt after the release" \
      "the first staggered attempt did not reach the held IPv6 listener within the fixture's guard" \
      "fillerHeld=$fillerHeld" \
      "record: [$RECORD_LINE]"
  [ "$lateEof" -eq 1 ] ||
    { note "RT13 cancel: the accepted late IPv6 connection did not reach EOF after the root was cancelled; the late client is still open"; bad=1; }

  [ "$bad" -eq 0 ] || return 1
  note "RT13|ok|cancel=cancelled|connectWon=0|connectCancelled=1|handoff=0|controlWon=1|controlEcho=exact|fillerHeld=$fillerHeld|lateAccepted=1|lateEof=1"
}

# --- RT14 — a direct-root cancellation publishes its close refusal through the cleanup accessor ——————————————

check_rt14() {
  local port body queueRefused fillAttempts staged rootCell rootMessage cleanupClass cleanupMessage
  local cancelClass cancelMessage bad=0

  port="$(echo_port "$tmp/rt14.port")" || setup_error "the RT14 loopback listener did not report its port"
  run_scenario RT14 "$port"
  record_for "resolveTelemetry|RT14|"
  body="${RECORD_LINE#resolveTelemetry|RT14|}"
  record_is "$body" "${RT14_FIELDS[@]}" ||
    setup_error "RT14 is not the fixture's record shape" "record: [$RECORD_LINE]"
  bound_nat_field queueRefused queueRefused "$body" "RT14"
  bound_nat_field fillAttempts fillAttempts "$body" "RT14"
  bound_nat_field staged staged "$body" "RT14"
  bound_field rootCell rootCell "$body" "RT14"
  bound_field rootMessage rootMessage "$body" "RT14"
  bound_field cleanupClass cleanupClass "$body" "RT14"
  bound_field cleanupMessage cleanupMessage "$body" "RT14"
  bound_field cancelClass cancelClass "$body" "RT14"
  bound_field cancelMessage cancelMessage "$body" "RT14"

  # The same-run affirmative control: a connect submission was refused by the full native queue. Without it the
  # close refusal below could be inferred rather than observed, so its absence is a setup error, not this check's
  # red. A connect that did not stage a client is likewise setup, because no close submission would exist.
  [ "$queueRefused" -eq 1 ] ||
    setup_error "RT14: the native submission queue refusal control was not observed" \
      "the queue fill attempted $fillAttempts submissions and none was refused" \
      "record: [$RECORD_LINE]"
  [ "$fillAttempts" -ge 1 ] ||
    setup_error "RT14: the queue fill made no submission attempt" "record: [$RECORD_LINE]"
  [ "$staged" -eq 1 ] ||
    setup_error "RT14: the direct root did not produce a staged client" \
      "the connect result carried no client, so no close submission exists to refuse" \
      "record: [$RECORD_LINE]"

  [ "$rootCell" = "cancelled" ] ||
    { note "RT14: the root cell is [$rootCell], expected exactly cancelled"; bad=1; }
  [ "$rootMessage" = "-" ] ||
    { note "RT14: the root cell message is [$rootMessage], expected a cancellation with no message"; bad=1; }
  [ "$cleanupClass" = "userError" ] ||
    { note "RT14: the cleanup result class is [$cleanupClass], expected the published close refusal"; bad=1; }
  [ "$cleanupMessage" = "Io.close: the shim refused to close the connection" ] ||
    { note "RT14: the cleanup result message is [$cleanupMessage], expected exactly [Io.close: the shim refused to close the connection]"; bad=1; }
  # `Task.cancel` may return or throw; the record carries what it did, and no assertion depends on an asynchronous
  # observer failure escaping it.
  note "RT14|cancel=$cancelClass:$cancelMessage"

  [ "$bad" -eq 0 ] || return 1
  note "RT14|ok|root=cancelled|cleanup=exact|queueRefused=1|staged=1"
}

# --- RT15 — a finalizer's refused close is published through the cleanup accessor on the pinned route ————————

check_rt15() {
  local body queueRefused fillAttempts cell cleanup route routeCount bad=0

  run_scenario RT15
  record_for "resolveTelemetry|RT15|"
  body="${RECORD_LINE#resolveTelemetry|RT15|}"
  record_is "$body" queueRefused fillAttempts cell cleanup ||
    setup_error "RT15 is not the fixture's record shape" "record: [$RECORD_LINE]"
  bound_nat_field queueRefused queueRefused "$body" "RT15"
  bound_nat_field fillAttempts fillAttempts "$body" "RT15"
  bound_field cell cell "$body" "RT15"
  bound_field cleanup cleanup "$body" "RT15"

  # The same-run affirmative control: the finalizer's fill was refused by the full native queue, and it made at
  # least one submission. Without the refusal the close could not be refused for the reason this check names.
  [ "$queueRefused" -eq 1 ] ||
    setup_error "RT15: the native submission queue refusal control was not observed" \
      "the finalizer's queue fill attempted $fillAttempts submissions and none was refused" \
      "record: [$RECORD_LINE]"
  [ "$fillAttempts" -ge 1 ] ||
    setup_error "RT15: the finalizer's queue fill made no submission attempt" "record: [$RECORD_LINE]"

  # The child cell is the cancellation the caller supplied. That binds the observation to this cancellation; a
  # different value means the finalizer path was not reached for this child and is a setup error, not this
  # scenario's red.
  [ "$cell" = "userError:RT15 supplied cancellation" ] ||
    setup_error "RT15: the child cell is [$cell], expected the supplied cancellation payload" \
      "expected: [userError:RT15 supplied cancellation]" \
      "record: [$RECORD_LINE]"

  # The scenario's own Then: the public cleanup accessor publishes the finalizer's close refusal rather than a
  # clean result.
  [ "$cleanup" = "userError:Io.close: the shim refused to close the connection" ] ||
    { note "RT15: the cleanup result is [$cleanup], expected the published close refusal [userError:Io.close: the shim refused to close the connection]"; bad=1; }
  [ "$bad" -eq 0 ] || return 1

  # Evaluated only after the own Then holds: the route's own result is a setup control, never a substitute for or
  # mask of the assertion above.
  routeCount="$(grep -c '^resolveTelemetry|RT15-route|' <<<"$SCENARIO_OUTPUT" || true)"
  [ "$routeCount" -eq 1 ] ||
    setup_error "RT15: the driver's route result is missing or repeated" \
      "expected exactly one resolveTelemetry|RT15-route| line, saw ${routeCount:-0}" \
      "output: [$SCENARIO_OUTPUT]"
  route="$(grep '^resolveTelemetry|RT15-route|' <<<"$SCENARIO_OUTPUT")"
  route="${route#resolveTelemetry|RT15-route|}"
  [ "$route" = "ok" ] ||
    setup_error "RT15: the pinned route returned [$route] after the own Then held" \
      "record: [$RECORD_LINE]" "output: [$SCENARIO_OUTPUT]"

  note "RT15|ok|cell=supplied-cancellation|cleanup=exact|queueRefused=1"
}

case "${1:-}" in
RT1)
  start_echo_server "$tmp/echo.log" "$tmp/echo.port" 1
  build_driver
  check_rt1
  ;;
RT2)
  start_echo_server "$tmp/echo.log" "$tmp/echo.port" 1
  build_driver
  check_rt2
  ;;
RT3)
  start_echo_server "$tmp/echo.log" "$tmp/echo.port" 2
  build_driver
  check_rt3
  ;;
RT4 | RT5 | RT6)
  build_driver
  if [ "$1" = "RT4" ]; then check_rt4; elif [ "$1" = "RT5" ]; then check_rt5; else check_rt6; fi
  ;;
RT7)
  build_driver
  check_rt7
  ;;
RT8 | RT9)
  build_driver
  if [ "$1" = "RT8" ]; then check_rt8; else check_rt9; fi
  ;;
RT10)
  build_driver
  start_echo_server "$tmp/rt10-cancel.log" "$tmp/rt10-cancel.port" 1
  cancelPid="$server_pid"
  start_echo_server "$tmp/rt10-success.log" "$tmp/rt10-success.port" 1
  successPid="$server_pid"
  start_echo_server "$tmp/rt10-nosink.log" "$tmp/rt10-nosink.port" 1
  nosinkPid="$server_pid"
  start_echo_server "$tmp/rt10-nested.log" "$tmp/rt10-nested.port" 1
  nestedPid="$server_pid"
  server_pid="$cancelPid"
  server_pid2="$successPid"
  server_pid3="$nosinkPid"
  server_pid4="$nestedPid"
  check_rt10
  ;;
RT11)
  build_driver
  check_rt11
  ;;
RT12)
  build_driver
  start_echo_server "$tmp/rt12-success.log" "$tmp/rt12-success.port" 1
  successPid="$server_pid"
  start_echo_server "$tmp/rt12-race.log" "$tmp/rt12-race.port" 1
  racePid="$server_pid"
  server_pid="$successPid"
  server_pid2="$racePid"
  check_rt12
  ;;
RT13)
  build_driver
  start_echo_server "$tmp/rt13-success.log" "$tmp/rt13-success.port" 1
  successPid="$server_pid"
  start_rt13_fixture "$tmp/rt13-v6.port" "$tmp/rt13-v4.port" "$tmp/rt13-ctl.port" "$tmp/rt13-held.count"
  rt13Pid="$server_pid"
  server_pid="$rt13Pid"
  server_pid2="$successPid"
  check_rt13
  ;;
RT14)
  build_driver
  start_echo_server "$tmp/rt14.log" "$tmp/rt14.port" 1
  check_rt14
  ;;
RT15)
  build_driver
  check_rt15
  ;;
*)
  printf 'usage: %s RT1|RT2|RT3|RT4|RT5|RT6|RT7|RT8|RT9|RT10|RT11|RT12|RT13|RT14|RT15\n' "$0" >&2
  exit 2
  ;;
esac
