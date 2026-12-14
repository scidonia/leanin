#!/usr/bin/env bash
# Generic endpoint capability contract: see tests/uds-capability-contract.md.
#
#   nix develop -c bash tests/uds-capability-contract.sh CAPG1
#
# The fixture builds the existing capabilityTest and tcpClient targets, runs the existing default-endpoint TCP
# consumer as its affirmative control, compiles a probe that applies both capability records at the consumer's
# endpoint type, then compiles the consumer itself from stdin and links it against the tcpClient link response
# file with the executable's own root object removed. No tracked executable and no Lake target is added.
#
# The fixture is local only: the control exchanges one payload on an ephemeral loopback endpoint inside the
# existing executable, and the consumer is entirely in process. No assertion reads a live clock.
#
# The exit status classifies a run exactly:
#   0   the scenario passed
#   1   the scenario's own Then failed: the control's record or the consumer's record does not bind the fields
#       the outcome names, or the consumer did not elaborate after the probe accepted its endpoint type, so one
#       of its operations (the bound-address report included) does not have the generic signature
#   2   setup only (no scenario id or an unknown one, a target or the interpreter library that did not build, a
#       missing link input, a consumer that did not link, or probe diagnostics that are not the expected
#       endpoint-arity rejection)
#   3   the probe's error lines are exactly the two endpoint-arity diagnostics, one per capability record, with
#       no unrelated diagnostic: the capability does not accept the consumer's endpoint type at this revision,
#       so the consumer produced no record to assert against
#   124 the subject outlived the bounded invocation (watchdog expiry; neither Then nor setup)
#   137 the subject was terminated by SIGKILL (neither Then nor setup)
set -u -o pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root" || {
  printf 'uds-capability-contract: SETUP ERROR: cannot enter %s\n' "$repo_root" >&2
  exit 2
}

readonly WATCHDOG="${LEANIN_WATCHDOG:-60}"
readonly BUILD_WATCHDOG="${LEANIN_BUILD_WATCHDOG:-300}"
readonly CAP_EXE=".lake/build/bin/capabilityTest"
readonly RSP=".lake/build/bin/tcpClient.rsp"
readonly CONTROL_PREFIX="capabilityTest|listener-connector|"
readonly CONSUMER_PREFIX="udsCapability|capg1|"

setup_error() {
  printf 'uds-capability-contract: SETUP ERROR: %s\n' "$1" >&2
  shift
  local detail
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 2
}

note() { printf '%s\n' "$*"; }
bounded() { timeout "$WATCHDOG" "$@"; }
bounded_build() { timeout "$BUILD_WATCHDOG" "$@"; }
then_failed() { printf '%s\n' "$1"; exit 1; }

watchdog_expired() { # <what> <detail>...
  printf 'uds-capability-contract: WATCHDOG EXPIRED: %s: the subject did not finish within %ss; this is neither a Then nor a setup failure\n' "$1" "$WATCHDOG" >&2
  shift
  local detail
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 124
}

sigkill_terminated() { # <what> <detail>...
  printf 'uds-capability-contract: TERMINATED: %s: the subject was terminated by SIGKILL; this is neither a Then nor a setup failure\n' "$1" >&2
  shift
  local detail
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 137
}

# subject_status <what> <rc> <stdout> <stderr file> — a zero subject exit proceeds to the scenario's own Then.
# A nonzero one is classified: 124 is the subject outliving the watchdog and 137 is a SIGKILL termination; both
# are reported distinctly and are neither a Then failure nor a setup failure. GNU timeout's own execution errors
# (125-127) are setup failures. Every other nonzero exit is the subject's observable outcome, so it fails the
# scenario's own Then.
subject_status() {
  local what="$1" rc="$2" out="$3" errfile="$4" err
  err="$(cat "$errfile" 2>/dev/null || true)"
  case "$rc" in
  0) return 0 ;;
  124) watchdog_expired "$what" "stdout: [$out]" "stderr: [$err]" ;;
  137) sigkill_terminated "$what" "stdout: [$out]" "stderr: [$err]" ;;
  125 | 126 | 127)
    setup_error "$what: GNU timeout could not run the subject (exit $rc)" \
      "stdout: [$out]" "stderr: [$err]"
    ;;
  *)
    then_failed "$what exited $rc: stdout=[$out] stderr=[$err]"
    ;;
  esac
}

[ "$#" -eq 1 ] ||
  setup_error "expected one scenario id" \
    "usage: nix develop -c bash tests/uds-capability-contract.sh <CAPG1>"
scenario="$1"

tmp="$(mktemp -d)"
cleanup() { rm -rf "$tmp"; }
trap cleanup EXIT

# --- record reading ------------------------------------------------------------------------------

# only_record <output> <prefix> <what> — the one structured record on stdout. A subject that prints none, or
# more than one line, has an observable outcome, so this fails the scenario's own Then.
only_record() {
  local output="$1" prefix="$2" what="$3"
  local -a lines=()
  mapfile -t lines <<<"$output"
  [ "${#lines[@]}" -eq 1 ] && [[ "${lines[0]}" == "$prefix"* ]] ||
    then_failed "$what did not print exactly one $prefix record (output: [$output])"
  printf '%s' "${lines[0]}"
}

# FIELDS is the parsed key/value map of the current record.
declare -A FIELDS=()

# parse_record <record> <prefix> <what> — fill FIELDS from the record's `key=value` segments after its two
# leading labels. A segment without `=`, an empty or malformed key, and a repeated key are all rejected, so a
# required value can never be read from a duplicate or a neighbouring field.
parse_record() {
  local rec="$1" prefix="$2" what="$3" rest tok key
  FIELDS=()
  [[ "$rec" == "$prefix"* ]] ||
    then_failed "$what is not a $prefix record (record: [$rec])"
  rest="${rec#"$prefix"}"
  [ -n "$rest" ] || then_failed "$what carries no fields (record: [$rec])"
  while IFS= read -r tok; do
    case "$tok" in
    *=*) : ;;
    *) then_failed "$what has a field without key=value form: [$tok] (record: [$rec])" ;;
    esac
    key="${tok%%=*}"
    case "$key" in
    '' | *[!A-Za-z0-9_]*) then_failed "$what has a malformed field key: [$key] (record: [$rec])" ;;
    esac
    [ -z "${FIELDS[$key]+present}" ] || then_failed "$what repeats the $key field (record: [$rec])"
    FIELDS["$key"]="${tok#*=}"
  done < <(printf '%s\n' "$rest" | tr '|' '\n')
}

# require_field <key> <what> — print the record's single nonempty field value. A missing or empty required field
# is an observable subject outcome.
require_field() {
  local key="$1" what="$2"
  [ -n "${FIELDS[$key]+present}" ] || then_failed "$what has no $key field"
  [ -n "${FIELDS[$key]}" ] || then_failed "$what has an empty $key field"
  printf '%s' "${FIELDS[$key]}"
}

# bound_field <variable> <key> <what> — bind a required field's value to a shell variable.
bound_field() {
  local var="$1" key="$2" what="$3"
  printf -v "$var" '%s' "$(require_field "$key" "$what")"
}

# --- the temporary consumer ----------------------------------------------------------------------

consumer_source() {
  cat >"$1" <<'LEAN'
import LeanIn
import LeanIn.Net.Capability

open LeanIn

/-! A downstream consumer of the shared capability: its own endpoint and handle types, unrelated to
`Std.Net.SocketAddress`, with no socket, filesystem or clock access. -/

private structure ConsumerEndpoint where
  name : String
  deriving Inhabited

private structure ConsumerListener where
  bound : ConsumerEndpoint
  deriving Inhabited

private structure ConsumerConn where
  peer : ConsumerEndpoint
  deriving Inhabited

private def ioAct {α : Type} (act : IO α) : Task.EAsync IO.Error α :=
  Task.EAsync.ofAsync (Task.Async.ofIO act)

/-- The consumer's listener capability applied at its own endpoint and handle types. `sockName` reports the
endpoint the listener was bound to, and the scenario calls it. -/
private def consumerListener :
    LeanIn.Net.Listener IO.Error ConsumerListener ConsumerConn ConsumerEndpoint where
  bind := fun endpoint => pure ⟨endpoint⟩
  sockName := fun listener => pure listener.bound
  accept := fun listener => pure ⟨listener.bound⟩
  close := fun _ => pure ()

/-- The consumer's connector capability over the same endpoint type. -/
private def consumerConnector :
    LeanIn.Net.Connector IO.Error ConsumerConn ConsumerEndpoint where
  connect := fun endpoint => pure ⟨endpoint⟩

private def program : Task.EAsync IO.Error Unit := do
  let bindEndpoint : ConsumerEndpoint := ⟨"consumer-bind"⟩
  let connectEndpoint : ConsumerEndpoint := ⟨"consumer-connect"⟩
  let listener ← consumerListener.bind bindEndpoint
  let named ← consumerListener.sockName listener
  let accepted ← consumerListener.accept listener
  let reached ← consumerConnector.connect connectEndpoint
  consumerListener.close listener
  ioAct (IO.println s!"udsCapability|capg1|bindEndpoint={bindEndpoint.name}|bound={listener.bound.name}|sockName={named.name}|accepted={accepted.peer.name}|connectEndpoint={connectEndpoint.name}|reached={reached.peer.name}")

public def main : IO UInt32 := do
  let e ← LeanIn.Sched.Executor.new LeanIn.Task.Item 256 1
  let outcome : Except IO.Error Unit ← LeanIn.Runtime.run e program
  LeanIn.Runtime.Io.stop
  match outcome with
  | .ok () => return 0
  | .error err => IO.eprintln s!"udsCapability|capg1|error={err}"; return 1
LEAN
}

# build_inputs — the existing targets the fixture runs and links against, the filtered link response, and the
# interpreter library the compile step loads. Building is setup, not an observation.
build_inputs() {
  local atomic_obj="$repo_root/.lake/build/ir/LeanIn/Runtime/AtomicUInt64.c.o.export"
  local netuv_lib="$repo_root/.lake/build/lib/libnetuv.a"
  bounded_build lake build capabilityTest tcpClient >"$tmp/build.log" 2>&1 ||
    setup_error "the capabilityTest and tcpClient targets did not build" "$(tail -n 20 "$tmp/build.log")"
  [ -x "$CAP_EXE" ] || setup_error "missing executable: $CAP_EXE" "run: nix develop -c lake build capabilityTest"
  [ -f "$RSP" ] || setup_error "missing link response file: $RSP" "run: nix develop -c lake build tcpClient"
  grep -v 'LeanIn/Exe/TcpClient\.c\.o\.export' "$RSP" >"$tmp/link.rsp" ||
    setup_error "could not read the link response file: $RSP"
  # Test-only import support: the interpreter runs imported module initializers while it elaborates the caller,
  # and Task.Basic creates its atomic cell through a native extern. Load the built interpreter implementation of
  # AtomicUInt64 and the shim that provides its C symbol for the compile step; the linked consumer uses the
  # ordinary target response above.
  [ -f "$atomic_obj" ] || setup_error "missing interpreter object: $atomic_obj" "run: nix develop -c lake build tcpClient"
  [ -f "$netuv_lib" ] || setup_error "missing socket shim archive: $netuv_lib" "run: nix develop -c lake build tcpClient"
  bounded_build "${CC:-cc}" -shared -fPIC -o "$tmp/lp-atomic.so" "$atomic_obj" "$netuv_lib" -luv \
    >"$tmp/dynlib.log" 2>&1 ||
    setup_error "the fixture's interpreter library did not build" "$(tail -n 20 "$tmp/dynlib.log")"
}

# The arity probe: both public records applied at the consumer's endpoint type and nothing else, so the probe
# isolates the endpoint-arity observation from the rest of the consumer.
probe_source() {
  cat >"$1" <<'LEAN'
import LeanIn
import LeanIn.Net.Capability

open LeanIn

private structure ConsumerEndpoint where
  name : String

private structure ConsumerListener where
  bound : ConsumerEndpoint

private structure ConsumerConn where
  peer : ConsumerEndpoint

/-- The public listener record applied at the consumer's own endpoint type. -/
private def listenerAtConsumerEndpoint : Type :=
  LeanIn.Net.Listener IO.Error ConsumerListener ConsumerConn ConsumerEndpoint

/-- The public connector record applied at the consumer's own endpoint type. -/
private def connectorAtConsumerEndpoint : Type :=
  LeanIn.Net.Connector IO.Error ConsumerConn ConsumerEndpoint
LEAN
}

# arity_only <log> — the probe's diagnostics are exactly the two endpoint-arity errors the capability's public
# records produce while they take `Std.Net.SocketAddress`: one per record, with no unrelated error. A different
# compiler diagnostic is a fixture or setup fault, not the absent endpoint type.
arity_only() {
  local log="$1" headers
  headers="$(grep -E ': error|error\(' "$log" || true)"
  [ "$(printf '%s\n' "$headers" | grep -c .)" -eq 2 ] || return 1
  [ "$(printf '%s\n' "$headers" | grep -c 'Function expected at$')" -eq 2 ] || return 1
  grep -q 'Net.Listener IO.Error ConsumerListener ConsumerConn' "$log" || return 1
  grep -q 'Net.Connector IO.Error ConsumerConn' "$log" || return 1
  return 0
}

# arity_probe — compiles the probe. A failure whose diagnostics are exactly the two endpoint-arity errors is the
# absent endpoint type and reports status 3; anything else is a setup failure.
arity_probe() {
  local log="$tmp/arity-lean.log" rc
  probe_source "$tmp/CapabilityArity.lean"
  bounded_build lake env lean --load-dynlib="$tmp/lp-atomic.so" --stdin -c "$tmp/CapabilityArity.c" \
    <"$tmp/CapabilityArity.lean" >"$log" 2>&1
  rc=$?
  [ "$rc" -eq 124 ] &&
    watchdog_expired "the capability-arity probe compile" "$(tail -n 10 "$log")"
  [ "$rc" -eq 0 ] && return 0
  if arity_only "$log"; then
    printf 'CAPG1: the capability does not accept the consumer-defined endpoint type at this revision, so the consumer produced no record\n' >&2
    sed -n '1,24p' "$log" >&2
    exit 3
  fi
  setup_error "the capability-arity probe failed with diagnostics that are not the expected endpoint-arity rejection" \
    "$(tail -n 30 "$log")"
}

# --- scenarios -----------------------------------------------------------------------------------

# The affirmative control: the existing TCP consumer, written at the capability's default endpoint type, still
# compiles and its live loopback exchange still matches the payload it reports.
default_control() {
  local out rc rec bound port sent received payload match close expected_len payload_len
  out="$(bounded "$CAP_EXE" listener-connector 2>"$tmp/control.err")"
  rc=$?
  subject_status "the default-endpoint TCP control" "$rc" "$out" "$tmp/control.err"
  rec="$(only_record "$out" "$CONTROL_PREFIX" "the default-endpoint TCP control")"
  parse_record "$rec" "$CONTROL_PREFIX" "the default-endpoint TCP control record"
  bound_field bound bound "the default-endpoint TCP control record"
  bound_field port port "the default-endpoint TCP control record"
  bound_field sent sent "the default-endpoint TCP control record"
  bound_field received received "the default-endpoint TCP control record"
  bound_field payload payload "the default-endpoint TCP control record"
  bound_field match match "the default-endpoint TCP control record"
  bound_field close close "the default-endpoint TCP control record"

  [ "$bound" = "v4" ] ||
    then_failed "CAPG1: the default-endpoint control bound=[$bound] is not its IPv4 loopback address (record: $rec)"
  case "$port" in
  '' | *[!0-9]*) then_failed "CAPG1: the default-endpoint control port=[$port] is not a decimal port (record: $rec)" ;;
  esac
  [ "${#port}" -le 5 ] ||
    then_failed "CAPG1: the default-endpoint control port=[$port] is longer than a decimal port (record: $rec)"
  port=$((10#$port))
  [ "$port" -ge 1 ] && [ "$port" -le 65535 ] ||
    then_failed "CAPG1: the default-endpoint control port=[$port] is outside 1-65535 (record: $rec)"

  # The expected byte length is the control record's own payload, written to a file so it cannot be read from a
  # token or retyped here.
  printf '%s' "$payload" >"$tmp/control.payload"
  expected_len="$(wc -c <"$tmp/control.payload")"
  expected_len="${expected_len//[[:space:]]/}"
  [ "$sent" = "$expected_len" ] ||
    then_failed "CAPG1: the default-endpoint control sent=[$sent] is not its payload length $expected_len (record: $rec)"
  [ "$received" = "$expected_len" ] ||
    then_failed "CAPG1: the default-endpoint control received=[$received] is not its payload length $expected_len (record: $rec)"
  [ "$match" = "yes" ] ||
    then_failed "CAPG1: the default-endpoint control match=[$match] does not report the connector's bytes (record: $rec)"
  [ "$close" = "ok" ] ||
    then_failed "CAPG1: the default-endpoint control close=[$close] does not report a released listener (record: $rec)"
  note "CAPG1|control|$rec"
}

# The consumer: it must elaborate at its own endpoint type, link, run, and report the endpoint each capability
# operation received or produced.
consumer_run() {
  local driver="$tmp/capabilityConsumer" out rc rec bind_ep bound sockname accepted connect_ep reached
  consumer_source "$tmp/CapabilityConsumer.lean"
  bounded_build lake env lean --load-dynlib="$tmp/lp-atomic.so" --stdin -c "$tmp/CapabilityConsumer.c" \
    <"$tmp/CapabilityConsumer.lean" >"$tmp/consumer-lean.log" 2>&1
  rc=$?
  [ "$rc" -eq 124 ] &&
    watchdog_expired "the consumer compile" "$(tail -n 10 "$tmp/consumer-lean.log")"
  if [ "$rc" -ne 0 ]; then
    sed -n '1,24p' "$tmp/consumer-lean.log" >&2
    then_failed "CAPG1: the consumer did not elaborate after the capability accepted its endpoint type; one of its operations does not have the generic signature"
  fi
  [ -s "$tmp/CapabilityConsumer.c" ] ||
    setup_error "the consumer produced no C output" "expected a nonempty $tmp/CapabilityConsumer.c"
  bounded_build lake env leanc -o "$driver" "$tmp/CapabilityConsumer.c" "@$tmp/link.rsp" \
    >"$tmp/consumer-link.log" 2>&1 ||
    setup_error "the consumer did not link" "$(tail -n 20 "$tmp/consumer-link.log")"
  [ -x "$driver" ] || setup_error "the consumer was not produced" "expected $driver to be executable"

  out="$(bounded "$driver" 2>"$tmp/consumer.err")"
  rc=$?
  subject_status "the consumer" "$rc" "$out" "$tmp/consumer.err"
  rec="$(only_record "$out" "$CONSUMER_PREFIX" "the consumer")"
  parse_record "$rec" "$CONSUMER_PREFIX" "the consumer record"
  bound_field bind_ep bindEndpoint "the consumer record"
  bound_field bound bound "the consumer record"
  bound_field sockname sockName "the consumer record"
  bound_field accepted accepted "the consumer record"
  bound_field connect_ep connectEndpoint "the consumer record"
  bound_field reached reached "the consumer record"

  [ "$bound" = "$bind_ep" ] ||
    then_failed "CAPG1: bind returned bound=[$bound], not the endpoint $bind_ep it was given (record: $rec)"
  [ "$sockname" = "$bind_ep" ] ||
    then_failed "CAPG1: sockName reported sockName=[$sockname], not the endpoint $bind_ep the listener was bound to (record: $rec)"
  [ "$accepted" = "$bind_ep" ] ||
    then_failed "CAPG1: accept returned accepted=[$accepted], not the endpoint $bind_ep the listener was bound to (record: $rec)"
  [ "$reached" = "$connect_ep" ] ||
    then_failed "CAPG1: connect returned reached=[$reached], not the endpoint $connect_ep it was given (record: $rec)"
  note "CAPG1|ok|$rec"
}

capg1() {
  build_inputs
  default_control
  arity_probe
  consumer_run
}

case "$scenario" in
CAPG1) capg1 ;;
*) setup_error "unknown scenario '$scenario'" "known: CAPG1" ;;
esac
