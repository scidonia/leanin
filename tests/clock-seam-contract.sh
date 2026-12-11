#!/usr/bin/env bash
#
# Clock seam contract. See tests/clock-seam-contract.md.
#
# CS1 drives the public clock-taking connect and serve-accept entries from one compiled standalone LeanIn
# caller, on one carrier loop and one fresh `Runtime.HarnessClock`, and runs the production live-clock route in
# the same invocation. The caller is embedded below, compiled to C with `lake env lean --stdin -c`, and linked
# against the `tcpClient` link response (the executable's root object removed) and the socket shim; the carrier
# loop needs the shim's native loop
# context, which `lake env lean --run` cannot resolve.
#
# Clause one, deterministic serve-accept: a loopback `Listener` is bound on the caller's carrier loop and one
# stock `Std.Async.TCP` connection is queued before serving. The caller serves it with
# `Runtime.serveUntilStoppedWithDeadlineWithClock` on the harness clock. The fixture body records its start,
# arms a 600 s harness sleep, and parks; it does not stop the executor. The caller's own carrier-loop driver
# issues the public `Sched.Executor.stop` on the empty round after that step and advances one harness deadline
# per empty executor round, never past the recorded grace due, so the accept loop observes the stop at its next
# poll instant and arms its grace; the grace cancels the parked body. The record binds `bodyStarted`,
# `afterSleep`, `serveReturned`, and the return instant to the grace due computed from the body's own start
# instant plus one poll interval plus the grace.
#
# Clause two, deterministic connect: on the same loop and clock, `LeanIn.Net.Tcp.connectHostWithClock` runs with
# a 30 ms total budget and a custom `Resolver` that marks its start and then returns a computation that never
# completes. The driver advances the budget, so the host budget expires during resolution. The record binds the
# typed outcome to `deadline`, the recorded harness instant to the budget armed from the recorded base, and a
# further public harness arm on the same loop to `ok`.
#
# Clause three, the no-deadline accept loop: on the same loop and clock, `Runtime.serveUntilStoppedWithClock`
# serves the loop's loopback `Listener` and a stock connection is connected only after the first poll sleep is
# armed. The body records its start and completes; the driver advances one poll interval, then issues the public
# stop and advances the next poll so the loop drains and returns. The record binds the return, the body's start,
# and that start to the recorded begin plus one poll interval.
#
# Clause four, the returned client's stored clock: on the same loop and clock, that loopback `Listener` is
# connected with `LeanIn.Net.Tcp.connectAddrWithClock` on the harness clock, and the non-cancelable
# `LeanIn.Net.Tcp.recv` is called with an idle deadline while the peer sends nothing. The harness instant before
# that call plus the supplied idle is the due; the record binds the outcome to `deadline`, the due to the base
# plus the idle, and the recorded instant to that due.
#
# Clause five, the untyped connect's returned client's stored clock: on the same loop and clock, that loopback
# `Listener` is connected with `LeanIn.Net.Tcp.connectWithClock` on the harness clock, and the non-cancelable
# `LeanIn.Net.Tcp.recv` is called with an idle deadline while the peer sends nothing. The harness instant before
# that call plus the supplied idle is the due; the record binds the outcome to `deadline`, the due to the base
# plus the idle, and the recorded instant to that due.
#
# Clause six, the direct-root host connect's returned client's stored clock: on the same loop and clock, the
# public `LeanIn.Net.Tcp.connectHostRootWithClock` is entered as a direct root through the public root-task entry,
# with a local resolver that returns the listener bound before clause one. The successful root result's client is
# captured through the public result handoff, and the non-cancelable `LeanIn.Net.Tcp.recv` is called on it with an
# idle deadline while the peer sends nothing. The record binds the root result to `ok`, the outcome to `deadline`,
# the due to the base plus the idle, and the recorded instant to that due.
#
# A carrier loop owns one listening handle, so the listener bound before clause one is the one clauses three to
# six reuse; each of them starts from an empty accept table, so its recorded instants come from its own act.
#
# Clause seven, the same-run live control: the production `LeanIn.Net.Tcp.connectHost` (no clock argument)
# connects to a fresh loopback `Listener` served through the production `Runtime.serveUntilStopped`, exchanges
# one request and one reply, and the server is stopped. The record binds `liveExchange=ok` and `liveServed=1`.
#
# The caller prints each clause's record as that clause completes, and it runs every deterministic clause and
# the live control before it evaluates any relation, so a failed relation never short-circuits a later clause.
# Then it prints one `CS1fail|clause=<name>|<fields>` record per failed relation and exits 1; the fixture
# reports those records as CS1's own Then. The fixture first checks that every observation record is present
# exactly once and well-formed, using the same shape checks as the green path: a missing, repeated or malformed
# observation is a setup error with exit 2, never a red. A failure before the records — the build, compile or
# link, a detector control that does not hold, or the watchdog — is also a setup error with exit 2. The
# `timeout` wrapper bounds a hang only and is never the scenario's result.
#
# Usage, from the repository root:
#   nix develop -c bash tests/clock-seam-contract.sh CS1

set -uo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root" || {
  printf 'setup error: cannot enter %s\n' "$repo_root" >&2
  exit 2
}

case "${1:-}" in
CS1)
  readonly then_text='CS1 Then: one supplied harness clock drives the typed, untyped and direct-root returned clients'"'"' receive deadlines, the no-deadline accept loop'"'"'s poll, the serve-accept grace, and the host connect budget on the caller carrier loop (each recorded relation binds its instants to the harness), while the production live-clock connect and serve exchange one request and reply'
  ;;
*)
  printf 'setup error: usage: %s CS1\n' "$0" >&2
  exit 2
  ;;
esac

# Seconds one invocation is allowed before it is bounded. Generous: they bound a hang, they do not budget a run.
watchdog_seconds="${LEANIN_WATCHDOG:-300}"
build_watchdog_seconds="${LEANIN_BUILD_WATCHDOG:-1800}"

mkdir -p "$repo_root/.lake" || {
  printf 'setup error: cannot create the package build directory\n' >&2
  exit 2
}
tmp="$(mktemp -d "$repo_root/.lake/clock-seam.XXXXXX")" || {
  printf 'setup error: cannot create a scratch directory under the package root\n' >&2
  exit 2
}
cleanup() { rm -rf "$tmp"; }
trap cleanup EXIT

setup_error() {
  printf 'setup error: %s\n' "$1" >&2
  shift
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 2
}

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

fail() {
  printf '%s\n' "$1" >&2
  shift
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 1
}

# bounded <command...> — run the caller under the scenario watchdog.
bounded() {
  timeout "$watchdog_seconds" "$@"
}

# bounded_build <command...> — run one build, compile or link step under its own, wider bound.
bounded_build() {
  timeout "$build_watchdog_seconds" "$@"
}

# tokens <record> — the |-separated fields of a record, one per line, the final line newline terminated so a
# `read` loop delivers the last field instead of stopping at EOF without it.
tokens() {
  printf '%s\n' "$1" | tr '|' '\n'
}

# field <key> <record> — print the value of the record's single `key=` field. Exits nonzero when the key is
# absent, repeated or empty, so a value is never bound from a neighbouring field, from a repeat of the key, or
# from the tail of a longer one.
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

# is_nat <value> — a decimal natural number, the only spelling the caller prints for an instant it observed.
is_nat() {
  case "$1" in
  '' | *[!0-9]*) return 1 ;;
  *) return 0 ;;
  esac
}

# is_nat_or_none <value> — a decimal natural number, or the caller's `none` marker for an instant that clause
# could not observe because its precondition was absent. The relation detectors still insist on the number.
is_nat_or_none() {
  [ "$1" = none ] && return 0
  is_nat "$1"
}

# is_choice <value> <allowed>... — one of the named spellings a decision field uses.
is_choice() {
  local value="$1"
  shift
  local allowed
  for allowed in "$@"; do
    [ "$value" = "$allowed" ] && return 0
  done
  return 1
}

# --- the record shapes ——————————————————————————————————————————————————————————————————————————————————————

# cs1_serve_shape <record> — the serve record's exact fields and value domains, with no timing relation. The
# shape is what the red path validates before it treats a failure record as CS1's Then, so an instant the
# clause could not observe is still well-formed as `none`.
cs1_serve_shape() {
  local rec="$1" bodyStarted afterSleep serveReturned start poll grace due ret
  record_is "$rec" bodyStarted afterSleep serveReturned bodyStartInstantNs pollIntervalNs graceNs \
    graceDueNs serveReturnInstantNs || return 1
  bodyStarted="$(field bodyStarted "$rec")" || return 1
  afterSleep="$(field afterSleep "$rec")" || return 1
  serveReturned="$(field serveReturned "$rec")" || return 1
  start="$(field bodyStartInstantNs "$rec")" || return 1
  poll="$(field pollIntervalNs "$rec")" || return 1
  grace="$(field graceNs "$rec")" || return 1
  due="$(field graceDueNs "$rec")" || return 1
  ret="$(field serveReturnInstantNs "$rec")" || return 1
  is_choice "$bodyStarted" yes no || return 1
  is_choice "$afterSleep" yes no || return 1
  is_choice "$serveReturned" yes no || return 1
  is_nat_or_none "$start" || return 1
  is_nat "$poll" || return 1
  is_nat "$grace" || return 1
  is_nat_or_none "$due" || return 1
  is_nat_or_none "$ret"
}

# cs1_connect_shape <record> — the connect record's exact fields and value domains, with no outcome relation.
cs1_connect_shape() {
  local rec="$1" started outcome base budget due instant arm
  record_is "$rec" resolverStarted connectOutcome connectBaseNs connectBudgetNs connectDueNs \
    connectInstantNs armAfterCall || return 1
  started="$(field resolverStarted "$rec")" || return 1
  outcome="$(field connectOutcome "$rec")" || return 1
  base="$(field connectBaseNs "$rec")" || return 1
  budget="$(field connectBudgetNs "$rec")" || return 1
  due="$(field connectDueNs "$rec")" || return 1
  instant="$(field connectInstantNs "$rec")" || return 1
  arm="$(field armAfterCall "$rec")" || return 1
  is_choice "$started" yes no || return 1
  is_choice "$outcome" deadline cancelled connect dns io busy closed ok error || return 1
  is_nat "$base" || return 1
  is_nat "$budget" || return 1
  is_nat "$due" || return 1
  is_nat "$instant" || return 1
  is_choice "$arm" ok refused
}

# cs1_client_recv_shape <record> — the returned client's receive record: exact fields, outcome in its domain,
# and the instants either numeric or `none` when the connect or the deadline was never reached.
cs1_client_recv_shape() {
  local rec="$1" outcome base idle due instant
  record_is "$rec" clientRecvOutcome clientRecvBaseNs clientRecvIdleNs clientRecvDueNs \
    clientRecvInstantNs || return 1
  outcome="$(field clientRecvOutcome "$rec")" || return 1
  base="$(field clientRecvBaseNs "$rec")" || return 1
  idle="$(field clientRecvIdleNs "$rec")" || return 1
  due="$(field clientRecvDueNs "$rec")" || return 1
  instant="$(field clientRecvInstantNs "$rec")" || return 1
  is_choice "$outcome" deadline data error connect || return 1
  is_nat_or_none "$base" || return 1
  is_nat "$idle" || return 1
  is_nat_or_none "$due" || return 1
  is_nat_or_none "$instant"
}

# cs1_client_recv_untyped_shape <record> — the untyped connect's returned-client receive record: exact fields,
# outcome in its domain, and the instants either numeric or `none` when the connect or the deadline was never
# reached.
cs1_client_recv_untyped_shape() {
  local rec="$1" outcome base idle due instant
  record_is "$rec" clientRecvUntypedOutcome clientRecvUntypedBaseNs clientRecvUntypedIdleNs \
    clientRecvUntypedDueNs clientRecvUntypedInstantNs || return 1
  outcome="$(field clientRecvUntypedOutcome "$rec")" || return 1
  base="$(field clientRecvUntypedBaseNs "$rec")" || return 1
  idle="$(field clientRecvUntypedIdleNs "$rec")" || return 1
  due="$(field clientRecvUntypedDueNs "$rec")" || return 1
  instant="$(field clientRecvUntypedInstantNs "$rec")" || return 1
  is_choice "$outcome" deadline data error connect || return 1
  is_nat_or_none "$base" || return 1
  is_nat "$idle" || return 1
  is_nat_or_none "$due" || return 1
  is_nat_or_none "$instant"
}

# cs1_root_client_recv_shape <record> — the direct-root host connect's record: the root outcome in its domain,
# the receive's outcome in its domain, and the instants either numeric or `none` when the handoff or the deadline
# was never reached.
cs1_root_client_recv_shape() {
  local rec="$1" root outcome base idle due instant
  record_is "$rec" rootOutcome rootRecvOutcome rootRecvBaseNs rootRecvIdleNs rootRecvDueNs \
    rootRecvInstantNs || return 1
  root="$(field rootOutcome "$rec")" || return 1
  outcome="$(field rootRecvOutcome "$rec")" || return 1
  base="$(field rootRecvBaseNs "$rec")" || return 1
  idle="$(field rootRecvIdleNs "$rec")" || return 1
  due="$(field rootRecvDueNs "$rec")" || return 1
  instant="$(field rootRecvInstantNs "$rec")" || return 1
  is_choice "$root" ok connect dns deadline cancelled busy closed io error || return 1
  is_choice "$outcome" deadline data error connect || return 1
  is_nat_or_none "$base" || return 1
  is_nat "$idle" || return 1
  is_nat_or_none "$due" || return 1
  is_nat_or_none "$instant"
}

# cs1_serve_no_deadline_shape <record> — the no-deadline serve record: exact fields, yes/no decisions, the
# begin and poll numeric, and the body's start instant numeric or `none` when no body ever ran.
cs1_serve_no_deadline_shape() {
  local rec="$1" returned started begin poll start
  record_is "$rec" serveNoDeadlineReturned noDeadlineBodyStarted serveNoDeadlineBeginNs \
    noDeadlinePollNs noDeadlineBodyStartInstantNs || return 1
  returned="$(field serveNoDeadlineReturned "$rec")" || return 1
  started="$(field noDeadlineBodyStarted "$rec")" || return 1
  begin="$(field serveNoDeadlineBeginNs "$rec")" || return 1
  poll="$(field noDeadlinePollNs "$rec")" || return 1
  start="$(field noDeadlineBodyStartInstantNs "$rec")" || return 1
  is_choice "$returned" yes no || return 1
  is_choice "$started" yes no || return 1
  is_nat "$begin" || return 1
  is_nat "$poll" || return 1
  is_nat_or_none "$start"
}

# cs1_live_shape <record> — the same-run control's exact two fields and their domains.
cs1_live_shape() {
  local rec="$1" exchange served
  record_is "$rec" liveExchange liveServed || return 1
  exchange="$(field liveExchange "$rec")" || return 1
  served="$(field liveServed "$rec")" || return 1
  is_choice "$exchange" ok no || return 1
  is_nat "$served"
}

# --- the detectors ——————————————————————————————————————————————————————————————————————————————————————————

# cs1_serve_ok <record> — the deterministic serve observations. The body started, its post-sleep continuation
# never ran, the loop returned, the grace due is the body's own start plus one poll interval plus the grace, and
# the recorded return instant is exactly that grace due.
cs1_serve_ok() {
  cs1_serve_shape "$1" || return 1
  local rec="$1" bodyStarted afterSleep serveReturned start poll grace due ret
  bodyStarted="$(field bodyStarted "$rec")" || return 1
  afterSleep="$(field afterSleep "$rec")" || return 1
  serveReturned="$(field serveReturned "$rec")" || return 1
  start="$(field bodyStartInstantNs "$rec")" || return 1
  poll="$(field pollIntervalNs "$rec")" || return 1
  grace="$(field graceNs "$rec")" || return 1
  due="$(field graceDueNs "$rec")" || return 1
  ret="$(field serveReturnInstantNs "$rec")" || return 1
  for value in "$start" "$poll" "$grace" "$due" "$ret"; do
    is_nat "$value" || return 1
  done
  [ "$bodyStarted" = yes ] && [ "$afterSleep" = no ] && [ "$serveReturned" = yes ] || return 1
  [ "$poll" -gt 0 ] && [ "$grace" -gt 0 ] || return 1
  [ "$due" -eq $((start + poll + grace)) ] || return 1
  [ "$ret" -eq "$due" ]
}

# cs1_connect_ok <record> — the deterministic connect observations. The resolver started and never completed,
# the typed outcome is `deadline`, the budget is the 30 ms the caller requested, the due instant is the base the
# caller recorded plus that budget, the recorded harness instant is exactly the due, and the post-connect public
# harness arm on the same loop returned.
cs1_connect_ok() {
  cs1_connect_shape "$1" || return 1
  local rec="$1" started outcome base budget due instant arm
  started="$(field resolverStarted "$rec")" || return 1
  outcome="$(field connectOutcome "$rec")" || return 1
  base="$(field connectBaseNs "$rec")" || return 1
  budget="$(field connectBudgetNs "$rec")" || return 1
  due="$(field connectDueNs "$rec")" || return 1
  instant="$(field connectInstantNs "$rec")" || return 1
  arm="$(field armAfterCall "$rec")" || return 1
  [ "$started" = yes ] && [ "$outcome" = deadline ] && [ "$arm" = ok ] || return 1
  [ "$budget" -eq 30000000 ] || return 1
  [ "$due" -eq $((base + budget)) ] || return 1
  [ "$instant" -eq "$due" ]
}

# cs1_client_recv_ok <record> — the returned client's stored clock. The receive reported the idle deadline, the
# supplied idle is one the caller recorded as positive, the due is the base plus that idle, and the recorded
# harness instant is exactly that due.
cs1_client_recv_ok() {
  cs1_client_recv_shape "$1" || return 1
  local rec="$1" outcome base idle due instant
  outcome="$(field clientRecvOutcome "$rec")" || return 1
  base="$(field clientRecvBaseNs "$rec")" || return 1
  idle="$(field clientRecvIdleNs "$rec")" || return 1
  due="$(field clientRecvDueNs "$rec")" || return 1
  instant="$(field clientRecvInstantNs "$rec")" || return 1
  for value in "$base" "$due" "$instant"; do
    is_nat "$value" || return 1
  done
  [ "$outcome" = deadline ] || return 1
  [ "$idle" -gt 0 ] || return 1
  [ "$due" -eq $((base + idle)) ] || return 1
  [ "$instant" -eq "$due" ]
}

# cs1_client_recv_untyped_ok <record> — the untyped connect's returned client's stored clock. The receive
# reported the idle deadline, the supplied idle is positive, the due is the base plus that idle, and the recorded
# harness instant is exactly that due.
cs1_client_recv_untyped_ok() {
  cs1_client_recv_untyped_shape "$1" || return 1
  local rec="$1" outcome base idle due instant
  outcome="$(field clientRecvUntypedOutcome "$rec")" || return 1
  base="$(field clientRecvUntypedBaseNs "$rec")" || return 1
  idle="$(field clientRecvUntypedIdleNs "$rec")" || return 1
  due="$(field clientRecvUntypedDueNs "$rec")" || return 1
  instant="$(field clientRecvUntypedInstantNs "$rec")" || return 1
  for value in "$base" "$due" "$instant"; do
    is_nat "$value" || return 1
  done
  [ "$outcome" = deadline ] || return 1
  [ "$idle" -gt 0 ] || return 1
  [ "$due" -eq $((base + idle)) ] || return 1
  [ "$instant" -eq "$due" ]
}

# cs1_root_client_recv_ok <record> — the direct-root host connect's returned client's stored clock. The root
# result was a success, the returned client's receive reported the idle deadline, the supplied idle is positive,
# the due is the recorded base plus that idle, and the recorded harness instant is exactly that due.
cs1_root_client_recv_ok() {
  cs1_root_client_recv_shape "$1" || return 1
  local rec="$1" root outcome base idle due instant
  root="$(field rootOutcome "$rec")" || return 1
  outcome="$(field rootRecvOutcome "$rec")" || return 1
  base="$(field rootRecvBaseNs "$rec")" || return 1
  idle="$(field rootRecvIdleNs "$rec")" || return 1
  due="$(field rootRecvDueNs "$rec")" || return 1
  instant="$(field rootRecvInstantNs "$rec")" || return 1
  for value in "$base" "$due" "$instant"; do
    is_nat "$value" || return 1
  done
  [ "$root" = ok ] && [ "$outcome" = deadline ] || return 1
  [ "$idle" -gt 0 ] || return 1
  [ "$due" -eq $((base + idle)) ] || return 1
  [ "$instant" -eq "$due" ]
}

# cs1_serve_no_deadline_ok <record> — the no-deadline accept loop. The loop returned, a body started, the poll
# interval is positive, and the body's start is exactly the recorded begin plus one poll interval.
cs1_serve_no_deadline_ok() {
  cs1_serve_no_deadline_shape "$1" || return 1
  local rec="$1" returned started begin poll start
  returned="$(field serveNoDeadlineReturned "$rec")" || return 1
  started="$(field noDeadlineBodyStarted "$rec")" || return 1
  begin="$(field serveNoDeadlineBeginNs "$rec")" || return 1
  poll="$(field noDeadlinePollNs "$rec")" || return 1
  start="$(field noDeadlineBodyStartInstantNs "$rec")" || return 1
  for value in "$begin" "$poll" "$start"; do
    is_nat "$value" || return 1
  done
  [ "$returned" = yes ] && [ "$started" = yes ] || return 1
  [ "$poll" -gt 0 ] || return 1
  [ "$start" -eq $((begin + poll)) ]
}

# cs1_live_ok <record> — the same-run production control: one request and reply, one connection served.
cs1_live_ok() {
  cs1_live_shape "$1" || return 1
  local rec="$1" exchange served
  exchange="$(field liveExchange "$rec")" || return 1
  served="$(field liveServed "$rec")" || return 1
  [ "$exchange" = ok ] && [ "$served" -eq 1 ]
}

# check_detector_controls — the affirmative control and the near misses of every relation detector, plus the
# shape checks the red path uses. A control that does not hold is a fixture defect (setup, exit 2), never
# CS1's Then.
check_detector_controls() {
  cs1_serve_ok 'bodyStarted=yes|afterSleep=no|serveReturned=yes|bodyStartInstantNs=10000000|pollIntervalNs=10000000|graceNs=20000000|graceDueNs=40000000|serveReturnInstantNs=40000000' ||
    setup_error "the serve detector rejected a well-formed record" "the detector's own control, not CS1's Then"
  local serve_near
  for serve_near in \
    'bodyStarted=no|afterSleep=no|serveReturned=yes|bodyStartInstantNs=10000000|pollIntervalNs=10000000|graceNs=20000000|graceDueNs=40000000|serveReturnInstantNs=40000000' \
    'bodyStarted=yes|afterSleep=yes|serveReturned=yes|bodyStartInstantNs=10000000|pollIntervalNs=10000000|graceNs=20000000|graceDueNs=40000000|serveReturnInstantNs=40000000' \
    'bodyStarted=yes|afterSleep=no|serveReturned=no|bodyStartInstantNs=10000000|pollIntervalNs=10000000|graceNs=20000000|graceDueNs=40000000|serveReturnInstantNs=40000000' \
    'bodyStarted=yes|afterSleep=no|serveReturned=yes|bodyStartInstantNs=10000000|pollIntervalNs=10000000|graceNs=20000000|graceDueNs=40000000|serveReturnInstantNs=40000001' \
    'bodyStarted=yes|afterSleep=no|serveReturned=yes|bodyStartInstantNs=10000000|pollIntervalNs=10000000|graceNs=20000000|graceDueNs=40000001|serveReturnInstantNs=40000001' \
    'bodyStarted=yes|afterSleep=no|serveReturned=yes|bodyStartInstantNs=none|pollIntervalNs=10000000|graceNs=20000000|graceDueNs=40000000|serveReturnInstantNs=40000000' \
    'bodyStarted=yes|afterSleep=no|serveReturned=yes|bodyStartInstantNs=10000000|pollIntervalNs=10000000|graceNs=20000000|graceDueNs=none|serveReturnInstantNs=40000000' \
    'bodyStarted=maybe|afterSleep=no|serveReturned=yes|bodyStartInstantNs=10000000|pollIntervalNs=10000000|graceNs=20000000|graceDueNs=40000000|serveReturnInstantNs=40000000' \
    'bodyStarted=yes|afterSleep=no|serveReturned=yes|bodyStartInstantNs=10000000|pollIntervalNs=10000000|graceNs=20000000|serveReturnInstantNs=40000000' \
    'bodyStarted=yes|afterSleep=no|serveReturned=yes|bodyStartInstantNs=10000000|pollIntervalNs=10000000|graceNs=20000000|graceDueNs=40000000|graceDueNs=40000000|serveReturnInstantNs=40000000' \
    'bodyStarted=yes|afterSleep=no|serveReturned=yes|bodyStartInstantNs=10000000|pollIntervalNs=10000000|graceNs=20000000|serveReturnInstantNs=40000000|graceDueNs=40000000' \
    'bodyStarted=yes|afterSleep=no|serveReturned=yes|bodyStartInstantNs=|pollIntervalNs=10000000|graceNs=20000000|graceDueNs=40000000|serveReturnInstantNs=40000000' \
    'bodyStarted=yes|afterSleep=no|serveReturned=yes|bodyStartInstantNs=10000000|pollIntervalNs=10000000|graceNs=20000000|graceDueNs=40000000|serveReturnInstantNs=40000000:extra'; do
    if cs1_serve_ok "$serve_near"; then
      setup_error "the serve detector accepted a near miss" "record: [$serve_near]" \
        "the detector's own control, not CS1's Then"
    fi
  done

  cs1_connect_ok 'resolverStarted=yes|connectOutcome=deadline|connectBaseNs=40000000|connectBudgetNs=30000000|connectDueNs=70000000|connectInstantNs=70000000|armAfterCall=ok' ||
    setup_error "the connect detector rejected a well-formed record" "the detector's own control, not CS1's Then"
  local connect_near
  for connect_near in \
    'resolverStarted=no|connectOutcome=deadline|connectBaseNs=40000000|connectBudgetNs=30000000|connectDueNs=70000000|connectInstantNs=70000000|armAfterCall=ok' \
    'resolverStarted=yes|connectOutcome=cancelled|connectBaseNs=40000000|connectBudgetNs=30000000|connectDueNs=70000000|connectInstantNs=70000000|armAfterCall=ok' \
    'resolverStarted=yes|connectOutcome=deadline|connectBaseNs=40000000|connectBudgetNs=30000000|connectDueNs=70000000|connectInstantNs=70000001|armAfterCall=ok' \
    'resolverStarted=yes|connectOutcome=deadline|connectBaseNs=40000000|connectBudgetNs=30000000|connectDueNs=71000000|connectInstantNs=71000000|armAfterCall=ok' \
    'resolverStarted=yes|connectOutcome=deadline|connectBaseNs=40000000|connectBudgetNs=30000000|connectDueNs=70000000|connectInstantNs=70000000|armAfterCall=refused' \
    'resolverStarted=yes|connectOutcome=deadline|connectBaseNs=40000000|connectBudgetNs=20000000|connectDueNs=60000000|connectInstantNs=60000000|armAfterCall=ok' \
    'resolverStarted=yes|connectOutcome=refused|connectBaseNs=40000000|connectBudgetNs=30000000|connectDueNs=70000000|connectInstantNs=70000000|armAfterCall=ok' \
    'resolverStarted=yes|connectOutcome=deadline|connectBaseNs=40000000|connectBudgetNs=30000000|connectDueNs=70000000|armAfterCall=ok' \
    'resolverStarted=yes|connectOutcome=deadline|connectBaseNs=40000000|connectBudgetNs=30000000|connectInstantNs=70000000|connectDueNs=70000000|armAfterCall=ok'; do
    if cs1_connect_ok "$connect_near"; then
      setup_error "the connect detector accepted a near miss" "record: [$connect_near]" \
        "the detector's own control, not CS1's Then"
    fi
  done

  cs1_client_recv_ok 'clientRecvOutcome=deadline|clientRecvBaseNs=70000000|clientRecvIdleNs=10000000|clientRecvDueNs=80000000|clientRecvInstantNs=80000000' ||
    setup_error "the returned-client detector rejected a well-formed record" "the detector's own control, not CS1's Then"
  local client_recv_near
  for client_recv_near in \
    'clientRecvOutcome=data|clientRecvBaseNs=70000000|clientRecvIdleNs=10000000|clientRecvDueNs=80000000|clientRecvInstantNs=80000000' \
    'clientRecvOutcome=error|clientRecvBaseNs=70000000|clientRecvIdleNs=10000000|clientRecvDueNs=80000000|clientRecvInstantNs=80000000' \
    'clientRecvOutcome=deadline|clientRecvBaseNs=70000000|clientRecvIdleNs=10000000|clientRecvDueNs=80000000|clientRecvInstantNs=80000001' \
    'clientRecvOutcome=deadline|clientRecvBaseNs=70000000|clientRecvIdleNs=10000000|clientRecvDueNs=80000001|clientRecvInstantNs=80000001' \
    'clientRecvOutcome=deadline|clientRecvBaseNs=70000000|clientRecvIdleNs=0|clientRecvDueNs=70000000|clientRecvInstantNs=70000000' \
    'clientRecvOutcome=deadline|clientRecvBaseNs=none|clientRecvIdleNs=10000000|clientRecvDueNs=none|clientRecvInstantNs=none' \
    'clientRecvOutcome=deadline|clientRecvBaseNs=70000000|clientRecvIdleNs=none|clientRecvDueNs=80000000|clientRecvInstantNs=80000000' \
    'clientRecvOutcome=deadline|clientRecvBaseNs=70000000|clientRecvIdleNs=10000000|clientRecvInstantNs=80000000' \
    'clientRecvOutcome=deadline|clientRecvIdleNs=10000000|clientRecvBaseNs=70000000|clientRecvDueNs=80000000|clientRecvInstantNs=80000000' \
    'clientRecvOutcome=deadline|clientRecvBaseNs=70000000|clientRecvIdleNs=10000000|clientRecvDueNs=80000000|clientRecvInstantNs=80000000|clientRecvInstantNs=80000000' \
    'clientRecvOutcome=deadline|clientRecvBaseNs=|clientRecvIdleNs=10000000|clientRecvDueNs=80000000|clientRecvInstantNs=80000000'; do
    if cs1_client_recv_ok "$client_recv_near"; then
      setup_error "the returned-client detector accepted a near miss" "record: [$client_recv_near]" \
        "the detector's own control, not CS1's Then"
    fi
  done

  cs1_client_recv_untyped_ok 'clientRecvUntypedOutcome=deadline|clientRecvUntypedBaseNs=100000000|clientRecvUntypedIdleNs=10000000|clientRecvUntypedDueNs=110000000|clientRecvUntypedInstantNs=110000000' ||
    setup_error "the untyped returned-client detector rejected a well-formed record" "the detector's own control, not CS1's Then"
  local client_recv_untyped_near
  for client_recv_untyped_near in \
    'clientRecvUntypedOutcome=data|clientRecvUntypedBaseNs=100000000|clientRecvUntypedIdleNs=10000000|clientRecvUntypedDueNs=110000000|clientRecvUntypedInstantNs=110000000' \
    'clientRecvUntypedOutcome=error|clientRecvUntypedBaseNs=100000000|clientRecvUntypedIdleNs=10000000|clientRecvUntypedDueNs=110000000|clientRecvUntypedInstantNs=110000000' \
    'clientRecvUntypedOutcome=connect|clientRecvUntypedBaseNs=100000000|clientRecvUntypedIdleNs=10000000|clientRecvUntypedDueNs=110000000|clientRecvUntypedInstantNs=110000000' \
    'clientRecvUntypedOutcome=deadline|clientRecvUntypedBaseNs=100000000|clientRecvUntypedIdleNs=10000000|clientRecvUntypedDueNs=110000000|clientRecvUntypedInstantNs=110000001' \
    'clientRecvUntypedOutcome=deadline|clientRecvUntypedBaseNs=100000000|clientRecvUntypedIdleNs=10000000|clientRecvUntypedDueNs=110000001|clientRecvUntypedInstantNs=110000001' \
    'clientRecvUntypedOutcome=deadline|clientRecvUntypedBaseNs=100000000|clientRecvUntypedIdleNs=0|clientRecvUntypedDueNs=100000000|clientRecvUntypedInstantNs=100000000' \
    'clientRecvUntypedOutcome=deadline|clientRecvUntypedBaseNs=none|clientRecvUntypedIdleNs=10000000|clientRecvUntypedDueNs=none|clientRecvUntypedInstantNs=none' \
    'clientRecvUntypedOutcome=deadline|clientRecvUntypedBaseNs=100000000|clientRecvUntypedIdleNs=none|clientRecvUntypedDueNs=110000000|clientRecvUntypedInstantNs=110000000' \
    'clientRecvUntypedOutcome=deadline|clientRecvUntypedBaseNs=100000000|clientRecvUntypedIdleNs=10000000|clientRecvUntypedInstantNs=110000000' \
    'clientRecvUntypedOutcome=deadline|clientRecvUntypedIdleNs=10000000|clientRecvUntypedBaseNs=100000000|clientRecvUntypedDueNs=110000000|clientRecvUntypedInstantNs=110000000' \
    'clientRecvUntypedOutcome=deadline|clientRecvUntypedBaseNs=100000000|clientRecvUntypedIdleNs=10000000|clientRecvUntypedDueNs=110000000|clientRecvUntypedInstantNs=110000000|clientRecvUntypedInstantNs=110000000' \
    'clientRecvUntypedOutcome=deadline|clientRecvUntypedBaseNs=|clientRecvUntypedIdleNs=10000000|clientRecvUntypedDueNs=110000000|clientRecvUntypedInstantNs=110000000' \
    'clientRecvUntypedOutcome=maybe|clientRecvUntypedBaseNs=100000000|clientRecvUntypedIdleNs=10000000|clientRecvUntypedDueNs=110000000|clientRecvUntypedInstantNs=110000000'; do
    if cs1_client_recv_untyped_ok "$client_recv_untyped_near"; then
      setup_error "the untyped returned-client detector accepted a near miss" "record: [$client_recv_untyped_near]" \
        "the detector's own control, not CS1's Then"
    fi
  done

  cs1_root_client_recv_ok 'rootOutcome=ok|rootRecvOutcome=deadline|rootRecvBaseNs=110000000|rootRecvIdleNs=10000000|rootRecvDueNs=120000000|rootRecvInstantNs=120000000' ||
    setup_error "the direct-root returned-client detector rejected a well-formed record" "the detector's own control, not CS1's Then"
  local root_client_recv_near
  for root_client_recv_near in \
    'rootOutcome=connect|rootRecvOutcome=deadline|rootRecvBaseNs=110000000|rootRecvIdleNs=10000000|rootRecvDueNs=120000000|rootRecvInstantNs=120000000' \
    'rootOutcome=dns|rootRecvOutcome=deadline|rootRecvBaseNs=110000000|rootRecvIdleNs=10000000|rootRecvDueNs=120000000|rootRecvInstantNs=120000000' \
    'rootOutcome=cancelled|rootRecvOutcome=deadline|rootRecvBaseNs=110000000|rootRecvIdleNs=10000000|rootRecvDueNs=120000000|rootRecvInstantNs=120000000' \
    'rootOutcome=error|rootRecvOutcome=deadline|rootRecvBaseNs=110000000|rootRecvIdleNs=10000000|rootRecvDueNs=120000000|rootRecvInstantNs=120000000' \
    'rootOutcome=ok|rootRecvOutcome=data|rootRecvBaseNs=110000000|rootRecvIdleNs=10000000|rootRecvDueNs=120000000|rootRecvInstantNs=120000000' \
    'rootOutcome=ok|rootRecvOutcome=error|rootRecvBaseNs=110000000|rootRecvIdleNs=10000000|rootRecvDueNs=120000000|rootRecvInstantNs=120000000' \
    'rootOutcome=ok|rootRecvOutcome=connect|rootRecvBaseNs=110000000|rootRecvIdleNs=10000000|rootRecvDueNs=120000000|rootRecvInstantNs=120000000' \
    'rootOutcome=ok|rootRecvOutcome=deadline|rootRecvBaseNs=110000000|rootRecvIdleNs=10000000|rootRecvDueNs=120000000|rootRecvInstantNs=120000001' \
    'rootOutcome=ok|rootRecvOutcome=deadline|rootRecvBaseNs=110000000|rootRecvIdleNs=10000000|rootRecvDueNs=120000001|rootRecvInstantNs=120000001' \
    'rootOutcome=ok|rootRecvOutcome=deadline|rootRecvBaseNs=110000000|rootRecvIdleNs=0|rootRecvDueNs=110000000|rootRecvInstantNs=110000000' \
    'rootOutcome=ok|rootRecvOutcome=deadline|rootRecvBaseNs=none|rootRecvIdleNs=10000000|rootRecvDueNs=none|rootRecvInstantNs=none' \
    'rootOutcome=ok|rootRecvOutcome=deadline|rootRecvBaseNs=110000000|rootRecvIdleNs=none|rootRecvDueNs=120000000|rootRecvInstantNs=120000000' \
    'rootRecvOutcome=deadline|rootOutcome=ok|rootRecvBaseNs=110000000|rootRecvIdleNs=10000000|rootRecvDueNs=120000000|rootRecvInstantNs=120000000' \
    'rootOutcome=ok|rootRecvOutcome=deadline|rootRecvBaseNs=110000000|rootRecvIdleNs=10000000|rootRecvDueNs=120000000|rootRecvInstantNs=120000000|rootRecvIdleNs=10000000' \
    'rootOutcome=ok|rootRecvOutcome=deadline|rootRecvBaseNs=110000000|rootRecvIdleNs=10000000|rootRecvInstantNs=120000000' \
    'rootOutcome=maybe|rootRecvOutcome=deadline|rootRecvBaseNs=110000000|rootRecvIdleNs=10000000|rootRecvDueNs=120000000|rootRecvInstantNs=120000000' \
    'rootOutcome=ok|rootRecvOutcome=deadline|rootRecvBaseNs=|rootRecvIdleNs=10000000|rootRecvDueNs=120000000|rootRecvInstantNs=120000000'; do
    if cs1_root_client_recv_ok "$root_client_recv_near"; then
      setup_error "the direct-root returned-client detector accepted a near miss" "record: [$root_client_recv_near]" \
        "the detector's own control, not CS1's Then"
    fi
  done

  cs1_serve_no_deadline_ok 'serveNoDeadlineReturned=yes|noDeadlineBodyStarted=yes|serveNoDeadlineBeginNs=80000000|noDeadlinePollNs=10000000|noDeadlineBodyStartInstantNs=90000000' ||
    setup_error "the no-deadline serve detector rejected a well-formed record" "the detector's own control, not CS1's Then"
  local no_deadline_near
  for no_deadline_near in \
    'serveNoDeadlineReturned=no|noDeadlineBodyStarted=yes|serveNoDeadlineBeginNs=80000000|noDeadlinePollNs=10000000|noDeadlineBodyStartInstantNs=90000000' \
    'serveNoDeadlineReturned=yes|noDeadlineBodyStarted=no|serveNoDeadlineBeginNs=80000000|noDeadlinePollNs=10000000|noDeadlineBodyStartInstantNs=90000000' \
    'serveNoDeadlineReturned=yes|noDeadlineBodyStarted=yes|serveNoDeadlineBeginNs=80000000|noDeadlinePollNs=10000000|noDeadlineBodyStartInstantNs=90000001' \
    'serveNoDeadlineReturned=yes|noDeadlineBodyStarted=yes|serveNoDeadlineBeginNs=80000001|noDeadlinePollNs=10000000|noDeadlineBodyStartInstantNs=90000000' \
    'serveNoDeadlineReturned=yes|noDeadlineBodyStarted=yes|serveNoDeadlineBeginNs=80000000|noDeadlinePollNs=10000000|noDeadlineBodyStartInstantNs=none' \
    'serveNoDeadlineReturned=yes|noDeadlineBodyStarted=yes|serveNoDeadlineBeginNs=90000000|noDeadlinePollNs=0|noDeadlineBodyStartInstantNs=90000000' \
    'serveNoDeadlineReturned=maybe|noDeadlineBodyStarted=yes|serveNoDeadlineBeginNs=80000000|noDeadlinePollNs=10000000|noDeadlineBodyStartInstantNs=90000000' \
    'serveNoDeadlineReturned=yes|noDeadlineBodyStarted=yes|serveNoDeadlineBeginNs=80000000|noDeadlinePollNs=10000000' \
    'serveNoDeadlineReturned=yes|noDeadlineBodyStarted=yes|noDeadlinePollNs=10000000|serveNoDeadlineBeginNs=80000000|noDeadlineBodyStartInstantNs=90000000' \
    'serveNoDeadlineReturned=yes|noDeadlineBodyStarted=yes|serveNoDeadlineBeginNs=80000000|noDeadlinePollNs=10000000|noDeadlineBodyStartInstantNs=90000000|noDeadlinePollNs=10000000'; do
    if cs1_serve_no_deadline_ok "$no_deadline_near"; then
      setup_error "the no-deadline serve detector accepted a near miss" "record: [$no_deadline_near]" \
        "the detector's own control, not CS1's Then"
    fi
  done

  cs1_live_ok 'liveExchange=ok|liveServed=1' ||
    setup_error "the live detector rejected a well-formed record" "the detector's own control, not CS1's Then"
  local live_near
  for live_near in \
    'liveExchange=no|liveServed=1' \
    'liveExchange=ok|liveServed=0' \
    'liveExchange=ok|liveServed=2' \
    'liveExchange=ok' \
    'liveExchange=ok|liveExchange=ok|liveServed=1' \
    'liveServed=1|liveExchange=ok'; do
    if cs1_live_ok "$live_near"; then
      setup_error "the live detector accepted a near miss" "record: [$live_near]" \
        "the detector's own control, not CS1's Then"
    fi
  done

  # The shape checks are the red path's gate, so an absent precondition must still be well-formed there while a
  # missing, reordered, empty or out-of-domain field is not.
  cs1_serve_shape 'bodyStarted=no|afterSleep=no|serveReturned=no|bodyStartInstantNs=none|pollIntervalNs=10000000|graceNs=20000000|graceDueNs=none|serveReturnInstantNs=0' ||
    setup_error "the serve shape check rejected an unobserved-precondition record" \
      "the red path's own control, not CS1's Then"
  cs1_client_recv_shape 'clientRecvOutcome=error|clientRecvBaseNs=none|clientRecvIdleNs=10000000|clientRecvDueNs=none|clientRecvInstantNs=0' ||
    setup_error "the returned-client shape check rejected an unobserved-precondition record" \
      "the red path's own control, not CS1's Then"
  cs1_serve_no_deadline_shape 'serveNoDeadlineReturned=no|noDeadlineBodyStarted=no|serveNoDeadlineBeginNs=80000000|noDeadlinePollNs=10000000|noDeadlineBodyStartInstantNs=none' ||
    setup_error "the no-deadline serve shape check rejected an unobserved-precondition record" \
      "the red path's own control, not CS1's Then"
  cs1_client_recv_untyped_shape 'clientRecvUntypedOutcome=connect|clientRecvUntypedBaseNs=none|clientRecvUntypedIdleNs=10000000|clientRecvUntypedDueNs=none|clientRecvUntypedInstantNs=0' ||
    setup_error "the untyped returned-client shape check rejected an unobserved-precondition record" \
      "the red path's own control, not CS1's Then"
  cs1_root_client_recv_shape 'rootOutcome=error|rootRecvOutcome=connect|rootRecvBaseNs=none|rootRecvIdleNs=10000000|rootRecvDueNs=none|rootRecvInstantNs=0' ||
    setup_error "the direct-root returned-client shape check rejected an unobserved-precondition record" \
      "the red path's own control, not CS1's Then"
  local shape_near
  for shape_near in \
    'bodyStarted=no|afterSleep=no|serveReturned=no|bodyStartInstantNs=|pollIntervalNs=10000000|graceNs=20000000|graceDueNs=none|serveReturnInstantNs=0' \
    'bodyStarted=yes|afterSleep=no|serveReturned=no|bodyStartInstantNs=none|pollIntervalNs=10000000|graceNs=20000000|graceDueNs=none' \
    'bodyStarted=yes|afterSleep=no|serveReturned=no|pollIntervalNs=10000000|bodyStartInstantNs=none|graceNs=20000000|graceDueNs=none|serveReturnInstantNs=0' \
    'bodyStarted=yes|afterSleep=no|serveReturned=maybe|bodyStartInstantNs=none|pollIntervalNs=10000000|graceNs=20000000|graceDueNs=none|serveReturnInstantNs=0' \
    'bodyStarted=yes|afterSleep=no|serveReturned=no|bodyStartInstantNs=none|pollIntervalNs=one|graceNs=20000000|graceDueNs=none|serveReturnInstantNs=0'; do
    if cs1_serve_shape "$shape_near"; then
      setup_error "the serve shape check accepted a malformed record" "record: [$shape_near]" \
        "the red path's own control, not CS1's Then"
    fi
  done
  local untyped_shape_near
  for untyped_shape_near in \
    'clientRecvUntypedOutcome=connect|clientRecvUntypedBaseNs=|clientRecvUntypedIdleNs=10000000|clientRecvUntypedDueNs=none|clientRecvUntypedInstantNs=0' \
    'clientRecvUntypedOutcome=connect|clientRecvUntypedIdleNs=10000000|clientRecvUntypedBaseNs=none|clientRecvUntypedDueNs=none|clientRecvUntypedInstantNs=0' \
    'clientRecvUntypedOutcome=connect|clientRecvUntypedBaseNs=none|clientRecvUntypedIdleNs=10000000|clientRecvUntypedDueNs=none' \
    'clientRecvUntypedOutcome=maybe|clientRecvUntypedBaseNs=none|clientRecvUntypedIdleNs=10000000|clientRecvUntypedDueNs=none|clientRecvUntypedInstantNs=0' \
    'clientRecvUntypedOutcome=connect|clientRecvUntypedBaseNs=none|clientRecvUntypedIdleNs=one|clientRecvUntypedDueNs=none|clientRecvUntypedInstantNs=0'; do
    if cs1_client_recv_untyped_shape "$untyped_shape_near"; then
      setup_error "the untyped returned-client shape check accepted a malformed record" \
        "record: [$untyped_shape_near]" "the red path's own control, not CS1's Then"
    fi
  done
  local root_shape_near
  for root_shape_near in \
    'rootOutcome=error|rootRecvOutcome=connect|rootRecvBaseNs=none|rootRecvIdleNs=10000000|rootRecvDueNs=none|rootRecvInstantNs=0|rootRecvInstantNs=0' \
    'rootOutcome=error|rootRecvOutcome=connect|rootRecvIdleNs=10000000|rootRecvBaseNs=none|rootRecvDueNs=none|rootRecvInstantNs=0' \
    'rootOutcome=error|rootRecvOutcome=connect|rootRecvBaseNs=none|rootRecvIdleNs=10000000|rootRecvDueNs=none' \
    'rootOutcome=rooterror|rootRecvOutcome=connect|rootRecvBaseNs=none|rootRecvIdleNs=10000000|rootRecvDueNs=none|rootRecvInstantNs=0' \
    'rootOutcome=error|rootRecvOutcome=insufficient|rootRecvBaseNs=none|rootRecvIdleNs=10000000|rootRecvDueNs=none|rootRecvInstantNs=0' \
    'rootOutcome=error|rootRecvOutcome=connect|rootRecvBaseNs=none|rootRecvIdleNs=10000000|rootRecvDueNs=none|rootRecvInstantNs=xyz'; do
    if cs1_root_client_recv_shape "$root_shape_near"; then
      setup_error "the direct-root returned-client shape check accepted a malformed record" \
        "record: [$root_shape_near]" "the red path's own control, not CS1's Then"
    fi
  done

  printf 'CS1 control: accepted one well-formed record per detector and rejected a body that slept through the grace, a serve loop that did not return, a bounced grace due, a one-nanosecond return offset, a non-deadline connect outcome, a one-nanosecond connect offset, a refused post-connect harness arm, a resolver that never started, a wrong budget, a receive that reported data or a plain error, a receive due off the base plus idle, a zero idle, an unobserved receive base, a body that started off the poll interval, a no-deadline loop that did not return, an unobserved body start, an untyped receive that reported data, a plain error or a connect failure, an untyped receive due off its base plus idle, a zero untyped idle, an unobserved untyped base, a one-nanosecond untyped offset, a direct-root result that was a failure, a direct-root receive that reported data, a plain error or a connect failure, a direct-root receive due off its base plus idle, a zero direct-root idle, an unobserved direct-root base, a one-nanosecond direct-root offset, an out-of-domain root outcome, a zero or doubled live count, and missing, repeated, reordered, empty and out-of-domain fields; accepted the shapes a pre-fix run prints with absent instants and rejected their malformed variants\n'
}

# --- the temporary caller ————————————————————————————————————————————————————————————————————————————————————

# caller_source <path> — write the temporary Lean caller. It imports the public library root and the stdlib's
# async TCP client, drives the six deterministic clauses on one `withCarrierLoop` loop and one harness clock,
# then the production live control. The records are printed here, at the clause sites.
caller_source() {
  cat >"$1" <<'LEAN'
import LeanIn.Runtime.Basic
import LeanIn.Runtime.Clock
import LeanIn.Runtime.Net
import LeanIn.Sched.Executor
import LeanIn.Net.Tcp
import Std.Async.TCP

open LeanIn

namespace ClockSeamContract

private abbrev Ex := LeanIn.Sched.Executor LeanIn.Task.Item 256

private def offset (ms : Nat) : Std.Time.Millisecond.Offset := Std.Time.Millisecond.Offset.ofNat ms

private def pollMs : Nat := 10
private def graceMs : Nat := 20
private def pollNs : Nat := pollMs * 1000000
private def graceNs : Nat := graceMs * 1000000
private def noDeadlinePollMs : Nat := pollMs
private def noDeadlinePollNs : Nat := noDeadlinePollMs * 1000000
private def connectBudgetMs : Nat := 30
private def connectBudgetNs : Nat := connectBudgetMs * 1000000
private def clientRecvIdleMs : Nat := 10
private def clientRecvIdleNs : Nat := clientRecvIdleMs * 1000000
private def clientRecvUntypedIdleMs : Nat := 10
private def clientRecvUntypedIdleNs : Nat := clientRecvUntypedIdleMs * 1000000
private def rootConnectBudgetMs : Nat := 5000
private def rootRecvIdleMs : Nat := 10
private def rootRecvIdleNs : Nat := rootRecvIdleMs * 1000000
private def longSleepMs : Nat := 600000

private def liftA {α : Type} (a : LeanIn.Task.Async α) : LeanIn.Task.EAsync IO.Error α :=
  LeanIn.Task.EAsync.ofAsync a

private def liftIO {α : Type} (act : IO α) : LeanIn.Task.EAsync IO.Error α :=
  LeanIn.Task.EAsync.ofAsync (LeanIn.Task.Async.ofIO act)

/-- Run one clause computation, turning an escaped IO exception into the clause's recorded error rather than an
uncaught process failure. A deterministic mismatch is a value; an exception on the pre-fix route is recorded the
same way so the later clauses and the live control still run. -/
private def captureRun {α : Type} (act : IO α) : IO (Except IO.Error α) := do
  try
    return .ok (← act)
  catch e =>
    IO.eprintln s!"CS1 clause exception: {e}"
    return .error e

private def netTag : LeanIn.Net.Error → String
  | .connect _ => "connect"
  | .dns _     => "dns"
  | .deadline  => "deadline"
  | .cancelled => "cancelled"
  | .busy      => "busy"
  | .closed    => "closed"
  | .io _      => "io"

private def liftNet {α : Type} (a : LeanIn.Task.EAsync LeanIn.Net.Error α) :
    LeanIn.Task.EAsync IO.Error α :=
  ⟨fun k ctx => a.step (fun r ctx' => k (match r with
    | .ok v    => .ok v
    | .error e => .error (.userError (netTag e))) ctx') ctx⟩

private def captureNet {α : Type} (a : LeanIn.Task.EAsync LeanIn.Net.Error α) :
    LeanIn.Task.EAsync LeanIn.Net.Error (Except LeanIn.Net.Error α) :=
  ⟨fun k ctx => a.step (fun r ctx' => k (.ok r) ctx') ctx⟩

/-- Await a computation on the `IO.Error` channel as a value, so a connect refusal is recorded rather than
escaping the clause. -/
private def captureIo {α : Type} (a : LeanIn.Task.EAsync IO.Error α) :
    LeanIn.Task.EAsync IO.Error (Except IO.Error α) :=
  ⟨fun k ctx => a.step (fun r ctx' => k (.ok r) ctx') ctx⟩

/-- Await one public `Task.Join` handle as a value. -/
private def awaitJoin {ε α : Type} (j : LeanIn.Task.Join α) : LeanIn.Task.EAsync ε α :=
  ⟨fun k ctx => LeanIn.Task.Join.onReady j ctx (fun v ctx' => k (.ok v) ctx')⟩

/-- Resolve one public `Task.Join` handle from an asynchronous step. -/
private def resolveJoinPlain {α : Type} (j : LeanIn.Task.Join α) (v : α) :
    LeanIn.Task.Async Unit := do
  let push ← LeanIn.Task.Async.push
  let _ ← LeanIn.Task.Async.ofIO (LeanIn.Task.Join.resolveFirst j push v)
  pure ()

/-- Await a direct root's raw `Except`-valued handle as a value, so a failed root is a recorded outcome rather
than an escaped exception. -/
private def captureHandle {α : Type} (h : LeanIn.Task.Task (Except LeanIn.Net.Error α)) :
    LeanIn.Task.EAsync LeanIn.Net.Error (Except LeanIn.Net.Error α) :=
  ⟨fun k ctx => (LeanIn.Task.Async.await h).step (fun r ctx' => k (.ok r) ctx') ctx⟩

private def natText (o : Option Nat) : String :=
  match o with
  | some n => toString n
  | none   => "none"

private def yesNo (b : Bool) : String := if b then "yes" else "no"

/-- The receive outcome as its recorded spelling. The deadline is the exact `IO.Error` the established `TC3`
check asserts on this surface; anything else is recorded as `error` rather than mistaken for it. -/
private def recvOutcome (e : IO.Error) : String :=
  match e with
  | .userError m => if m == "Tcp.Client: the receive deadline expired" then "deadline" else "error"
  | _ => "error"

/-- The deterministic clauses. One loop and one harness clock across all six. Clause one serves the loop's
listener with the deadline variant: the body's start records the accepting poll instant and the grace due the
driver must stop at; the body then arms a long harness sleep and parks, and the idle driver issues the stop, so
the accept loop observes it on its next poll and arms its grace at that poll instant plus the grace. Clause two
runs the clock-taking host connect against a resolver that never completes. Clause three serves the same
listener with the no-deadline entry and a connection made after the first poll sleep. Clause four reads the
clock-taking typed-address client with an idle deadline and no peer data. Clause five reads the untyped
`connectWithClock` client the same way. Clause six enters the direct-root `connectHostRootWithClock` through the
public root-task entry with a local resolver for the same listener, takes the returned client from the public
result handoff, and reads it the same way. Each idle driver advances only the deadlines its own clause armed and
drives the loop so a harness fire reaches the executor. -/
private def deterministicClauses : IO (List String) :=
  Runtime.withCarrierLoop fun lp => do
    let hooks ← Runtime.Hooks.new
    let eBind : Ex ← Sched.Executor.new LeanIn.Task.Item 256 1
    let e1 : Ex ← Sched.Executor.new LeanIn.Task.Item 256 1
    let hc ← Runtime.HarnessClock.new
    let (l, addr) ← Runtime.runOn lp eBind (LeanIn.Task.Async.ofIO do
      let l ← Runtime.Listener.bind (Runtime.loopback 0)
      let addr ← Runtime.Listener.sockName l
      return (l, addr))
    let stockOut ← IO.wait (← IO.asTask (Std.Async.Async.block do
      let c ← Std.Async.TCP.Socket.Client.mk
      c.connect addr
      return c) _root_.Task.Priority.dedicated)
    let stock ← match stockOut with
      | .ok c    => pure c
      | .error e => throw e
    let mut failures : List String := []
    let bodyStartRef ← IO.mkRef (none : Option Nat)
    let stopIssuedRef ← IO.mkRef false
    let afterSleepRef ← IO.mkRef false
    let serveLimitRef ← IO.mkRef (none : Option Nat)
    let body (_c : Runtime.Conn) : LeanIn.Task.EAsync IO.Error Unit := do
      let startNs ← liftIO (Runtime.HarnessClock.now hc)
      liftIO (bodyStartRef.set (some startNs))
      liftIO (serveLimitRef.set (some (startNs + pollNs + graceNs)))
      try
        liftA ((Runtime.HarnessClock.clock hc).sleep (offset longSleepMs))
        liftIO (afterSleepRef.set true)
      catch _ =>
        pure ()
    let serveProg : LeanIn.Task.EAsync IO.Error Unit :=
      Runtime.serveUntilStoppedWithDeadlineWithClock hooks (Runtime.HarnessClock.clock hc) e1 l
        (offset pollMs) (offset graceMs) body []
    let serveIdle : IO Bool := do
      -- The driver acts on the empty round after the body's own step has parked: the start was recorded and
      -- the long harness sleep armed in that step, so the stop is issued after both observations and the
      -- accept loop's next harness poll observes it.
      let started ← bodyStartRef.get
      let issued ← stopIssuedRef.get
      if started.isSome && !issued then
        stopIssuedRef.set true
        e1.stop
      let limit ← serveLimitRef.get
      let mut result := false
      let mut go := true
      while go do
        let now ← Runtime.HarnessClock.now hc
        let moved ← match limit with
          | some bound => if now >= bound then pure false else Runtime.HarnessClock.advance hc
          | none       => Runtime.HarnessClock.advance hc
        let went ← Runtime.Io.driveOnce true
        result := result || moved || went
        let (held, _) ← e1.observe
        if held > 0 || (!moved && !went) then
          go := false
      pure result
    let serveOut ← captureRun (Runtime.runWith e1 (Runtime.HarnessClock.now hc) serveIdle serveProg)
    let serveReturnInstant ← Runtime.HarnessClock.now hc
    let bodyStart ← bodyStartRef.get
    let afterSleep ← afterSleepRef.get
    let serveReturned := match serveOut with
      | .ok _     => true
      | .error _  => false
    let graceDue := bodyStart.map (fun a => a + pollNs + graceNs)
    let serveOk := bodyStart.isSome && !afterSleep && serveReturned &&
      graceDue == some serveReturnInstant
    let serveText : String :=
      s!"bodyStarted={yesNo bodyStart.isSome}" ++
      s!"|afterSleep={yesNo afterSleep}" ++
      s!"|serveReturned={yesNo serveReturned}" ++
      s!"|bodyStartInstantNs={natText bodyStart}" ++
      s!"|pollIntervalNs={pollNs}" ++
      s!"|graceNs={graceNs}" ++
      s!"|graceDueNs={natText graceDue}" ++
      s!"|serveReturnInstantNs={serveReturnInstant}"
    IO.println s!"CS1serve|{serveText}"
    if !serveOk then
      failures := failures ++ [s!"CS1fail|clause=serve|{serveText}"]

    -- Clause two: the same loop and clock. The resolver marks its start and never completes; the driver
    -- advances only to the due instant recorded before the connect, so the host budget is the completion.
    let resolverStartedRef ← IO.mkRef false
    let connectDueRef ← IO.mkRef (none : Option Nat)
    let resolver : LeanIn.Net.Resolver :=
      { resolve := fun _ _ => ⟨fun _ _ => resolverStartedRef.set true⟩ }
    let e2 : Ex ← Sched.Executor.new LeanIn.Task.Item 256 1
    let connectProg : LeanIn.Task.EAsync IO.Error (Nat × Nat × String × String) := do
      let base ← liftIO (Runtime.HarnessClock.now hc)
      liftIO (connectDueRef.set (some (base + connectBudgetNs)))
      let result ← liftNet (captureNet (LeanIn.Net.Tcp.connectHostWithClock
        "scidonia-clock-seam.invalid" 8080 (Runtime.HarnessClock.clock hc)
        (timeout := offset connectBudgetMs) (resolver := resolver)))
      let outcome ← match result with
        | .ok c => do
            try LeanIn.Net.Tcp.close c catch _ => pure ()
            pure "ok"
        | .error err => pure (netTag err)
      let instant ← liftIO (Runtime.HarnessClock.now hc)
      let arm ← try
          let clock := Runtime.HarnessClock.clock hc
          let token ← liftIO (LeanIn.Task.Cancel.new : IO LeanIn.Task.Cancel)
          let retire ← liftIO (clock.scheduleCancel (offset 10) token (pure ()) (pure ()))
          liftIO retire
          pure "ok"
        catch _ => pure "refused"
      return (base, instant, outcome, arm)
    let connectIdle : IO Bool := do
      let due? ← connectDueRef.get
      let mut result := false
      let mut go := true
      while go do
        let now ← Runtime.HarnessClock.now hc
        let moved ← match due? with
          | some due => if now >= due then pure false else Runtime.HarnessClock.advance hc
          | none     => pure false
        let went ← Runtime.Io.driveOnce true
        result := result || moved || went
        let (held, _) ← e2.observe
        if held > 0 || (!moved && !went) then
          go := false
      pure result
    let connectOut ← captureRun (Runtime.runWith e2 (Runtime.HarnessClock.now hc) connectIdle connectProg)
    let connectVal : Except IO.Error (Nat × Nat × String × String) :=
      match connectOut with
      | .ok v => v
      | .error e => .error e
    let (base, instant, outcome, arm) := match connectVal with
      | .ok v => v
      | .error _ => (0, 0, "error", "refused")
    let resolverStarted ← resolverStartedRef.get
    let connectDue := base + connectBudgetNs
    let connectOk := resolverStarted && outcome == "deadline" && instant == connectDue && arm == "ok"
    let connectText : String :=
      s!"resolverStarted={yesNo resolverStarted}" ++
      s!"|connectOutcome={outcome}" ++
      s!"|connectBaseNs={base}" ++
      s!"|connectBudgetNs={connectBudgetNs}" ++
      s!"|connectDueNs={connectDue}" ++
      s!"|connectInstantNs={instant}" ++
      s!"|armAfterCall={arm}"
    IO.println s!"CS1connect|{connectText}"
    if !connectOk then
      failures := failures ++ [s!"CS1fail|clause=connect|{connectText}"]

    -- Clause three: the no-deadline accept loop's poll, on the listener bound at the top of this loop. The
    -- first poll finds an empty listener and arms its sleep on the supplied clock; only then is a stock
    -- connection made. The body records its start and completes, so the start is exactly one poll interval
    -- after the loop began. The driver then issues the public stop and advances the next poll so the loop
    -- observes it and drains.
    let noDeadlineBegin ← Runtime.HarnessClock.now hc
    let noDeadlineBodyStartRef ← IO.mkRef (none : Option Nat)
    let noDeadlineStockRef ← IO.mkRef (none : Option Std.Async.TCP.Socket.Client)
    let noDeadlineStopRef ← IO.mkRef false
    let e4 : Ex ← Sched.Executor.new LeanIn.Task.Item 256 1
    let ndBody (_c : Runtime.Conn) : LeanIn.Task.EAsync IO.Error Unit := do
      let start ← liftIO (Runtime.HarnessClock.now hc)
      liftIO (noDeadlineBodyStartRef.set (some start))
    let ndProg : LeanIn.Task.EAsync IO.Error Unit :=
      Runtime.serveUntilStoppedWithClock hooks (Runtime.HarnessClock.clock hc) e4 l
        (offset pollMs) ndBody []
    let ndIdle : IO Bool := do
      let mut work := false
      -- The first poll sleep is armed by now. Connect once, then pump the loop a fixed few rounds so the
      -- native accept callback has run before any poll advance. `driveOnce` says only that the loop is still
      -- active — a bound listener keeps it so — and never that nothing is pending.
      let stock? ← noDeadlineStockRef.get
      if stock?.isNone then
        let out ← IO.wait (← IO.asTask (Std.Async.Async.block do
          let c ← Std.Async.TCP.Socket.Client.mk
          c.connect addr
          return c) _root_.Task.Priority.dedicated)
        match out with
        | .ok c =>
            noDeadlineStockRef.set (some c)
            for _ in [0:4] do
              let _ ← Runtime.Io.driveOnce true
        | .error _ => pure ()
      let mut go := true
      while go do
        let started ← noDeadlineBodyStartRef.get
        let stopped ← noDeadlineStopRef.get
        let now ← Runtime.HarnessClock.now hc
        let (held, _) ← e4.observe
        if held > 0 then
          work := true
          go := false
        else if started.isNone then
          if now < noDeadlineBegin + noDeadlinePollNs then
            let _ ← Runtime.HarnessClock.advance hc
          let _ ← Runtime.Io.driveOnce true
          let (heldAfter, _) ← e4.observe
          if heldAfter > 0 then
            work := true
          else if now >= noDeadlineBegin + noDeadlinePollNs then
            go := false
        else if !stopped then
          e4.stop
          noDeadlineStopRef.set true
        else if now < noDeadlineBegin + 2 * noDeadlinePollNs then
          let _ ← Runtime.HarnessClock.advance hc
          let _ ← Runtime.Io.driveOnce true
          let (heldAfter, _) ← e4.observe
          if heldAfter > 0 then
            work := true
          else
            go := false
        else
          go := false
      pure work
    let ndOut ← captureRun (Runtime.runWith e4 (Runtime.HarnessClock.now hc) ndIdle ndProg)
    let ndStarted ← noDeadlineBodyStartRef.get
    let ndReturned := match ndOut with
      | .ok (.ok ()) => true
      | _            => false
    let ndOk := ndReturned && ndStarted == some (noDeadlineBegin + noDeadlinePollNs)
    let ndText : String :=
      s!"serveNoDeadlineReturned={yesNo ndReturned}" ++
      s!"|noDeadlineBodyStarted={yesNo ndStarted.isSome}" ++
      s!"|serveNoDeadlineBeginNs={noDeadlineBegin}" ++
      s!"|noDeadlinePollNs={noDeadlinePollNs}" ++
      s!"|noDeadlineBodyStartInstantNs={natText ndStarted}"
    IO.println s!"CS1serveNoDeadline|{ndText}"
    if !ndOk then
      failures := failures ++ [s!"CS1fail|clause=serveNoDeadline|{ndText}"]

    -- Clause four: the returned client's stored clock. The listener bound at the top of this loop is still
    -- bound on this loop; connect to it on the harness clock and read with no peer data, so the read's idle
    -- deadline must be the harness instant recorded immediately before the call plus the supplied idle, and
    -- the read must report that deadline at exactly that instant. The non-cancelable `recv` is the public
    -- surface whose deadline is the client's stored clock.
    let clientRecvBaseRef ← IO.mkRef (none : Option Nat)
    let e3 : Ex ← Sched.Executor.new LeanIn.Task.Item 256 1
    let clientProg : LeanIn.Task.EAsync IO.Error (Option Nat × String × Nat) := do
      let connected ← liftNet (captureNet (LeanIn.Net.Tcp.connectAddrWithClock addr
        (Runtime.HarnessClock.clock hc)))
      match connected with
      | .error _ =>
          let now ← liftIO (Runtime.HarnessClock.now hc)
          return (none, "connect", now)
      | .ok c =>
          let base ← liftIO (Runtime.HarnessClock.now hc)
          liftIO (clientRecvBaseRef.set (some base))
          let outcome ← try
              let _ ← LeanIn.Net.Tcp.recv c 65536 (some (offset clientRecvIdleMs))
              pure "data"
            catch e =>
              pure (recvOutcome e)
          let instant ← liftIO (Runtime.HarnessClock.now hc)
          try LeanIn.Net.Tcp.close c catch _ => pure ()
          return (some base, outcome, instant)
    let clientIdle : IO Bool := do
      let mut work := false
      let mut go := true
      while go do
        let (held, _) ← e3.observe
        if held > 0 then
          work := true
          go := false
        else
          let base? ← clientRecvBaseRef.get
          let now ← Runtime.HarnessClock.now hc
          match base? with
          | some base =>
              if now < base + clientRecvIdleNs then
                let _ ← Runtime.HarnessClock.advance hc
          | none => pure ()
          let _ ← Runtime.Io.driveOnce true
          let (heldAfter, _) ← e3.observe
          if heldAfter > 0 then
            work := true
          else
            go := false
      pure work
    let clientOut ← captureRun (Runtime.runWith e3 (Runtime.HarnessClock.now hc) clientIdle clientProg)
    let clientRecvInstant ← Runtime.HarnessClock.now hc
    let clientVal : Except IO.Error (Option Nat × String × Nat) :=
      match clientOut with
      | .ok v    => v
      | .error e => .error e
    let (clientBase, clientOutcome, clientInstant) := match clientVal with
      | .ok (base, outcome, instant) => (base, outcome, instant)
      | .error _ => ((none : Option Nat), "error", clientRecvInstant)
    let clientDue := clientBase.map (fun base => base + clientRecvIdleNs)
    let clientOk := clientOutcome == "deadline" && clientDue == some clientInstant
    let clientText : String :=
      s!"clientRecvOutcome={clientOutcome}" ++
      s!"|clientRecvBaseNs={natText clientBase}" ++
      s!"|clientRecvIdleNs={clientRecvIdleNs}" ++
      s!"|clientRecvDueNs={natText clientDue}" ++
      s!"|clientRecvInstantNs={clientInstant}"
    IO.println s!"CS1clientRecv|{clientText}"
    if !clientOk then
      failures := failures ++ [s!"CS1fail|clause=clientRecv|{clientText}"]

    -- Clause five: the untyped public connect's returned client's stored clock, on the same loop and clock.
    -- The connect is the public `connectWithClock`; the listener bound at the top of this loop is still bound,
    -- so the client connects to it on the harness clock. With no peer data the read's idle deadline must be the
    -- harness instant recorded immediately before the call plus the supplied idle, reported at exactly that
    -- instant. The base is read from its own record after the run, so a failure that abandons the read is still
    -- reported with the instant it observed rather than as an absent precondition.
    let untypedBaseRef ← IO.mkRef (none : Option Nat)
    let eU : Ex ← Sched.Executor.new LeanIn.Task.Item 256 1
    let untypedProg : LeanIn.Task.EAsync IO.Error (String × Nat) := do
      match ← captureIo (LeanIn.Net.Tcp.connectWithClock addr (Runtime.HarnessClock.clock hc)) with
      | .error _ =>
          let now ← liftIO (Runtime.HarnessClock.now hc)
          return ("connect", now)
      | .ok c =>
          let base ← liftIO (Runtime.HarnessClock.now hc)
          liftIO (untypedBaseRef.set (some base))
          let outcome ← try
              let _ ← LeanIn.Net.Tcp.recv c 65536 (some (offset clientRecvUntypedIdleMs))
              pure "data"
            catch e =>
              pure (recvOutcome e)
          let instant ← liftIO (Runtime.HarnessClock.now hc)
          try LeanIn.Net.Tcp.close c catch _ => pure ()
          return (outcome, instant)
    let untypedIdle : IO Bool := do
      let mut work := false
      let mut go := true
      while go do
        let (held, _) ← eU.observe
        if held > 0 then
          work := true
          go := false
        else
          let base? ← untypedBaseRef.get
          let now ← Runtime.HarnessClock.now hc
          match base? with
          | some base =>
              if now < base + clientRecvUntypedIdleNs then
                let _ ← Runtime.HarnessClock.advance hc
          | none => pure ()
          let _ ← Runtime.Io.driveOnce true
          let (heldAfter, _) ← eU.observe
          if heldAfter > 0 then
            work := true
          else
            go := false
      pure work
    let untypedOut ← captureRun (Runtime.runWith eU (Runtime.HarnessClock.now hc) untypedIdle untypedProg)
    let untypedCatchInstant ← Runtime.HarnessClock.now hc
    let untypedBase ← untypedBaseRef.get
    let untypedVal : Except IO.Error (String × Nat) :=
      match untypedOut with
      | .ok v    => v
      | .error e => .error e
    let (untypedOutcome, untypedInstant) := match untypedVal with
      | .ok (outcome, instant) => (outcome, instant)
      | .error _                => ("error", untypedCatchInstant)
    let untypedDue := untypedBase.map (fun base => base + clientRecvUntypedIdleNs)
    let untypedOk := untypedOutcome == "deadline" && untypedDue == some untypedInstant
    let untypedText : String :=
      s!"clientRecvUntypedOutcome={untypedOutcome}" ++
      s!"|clientRecvUntypedBaseNs={natText untypedBase}" ++
      s!"|clientRecvUntypedIdleNs={clientRecvUntypedIdleNs}" ++
      s!"|clientRecvUntypedDueNs={natText untypedDue}" ++
      s!"|clientRecvUntypedInstantNs={untypedInstant}"
    IO.println s!"CS1clientRecvUntyped|{untypedText}"
    if !untypedOk then
      failures := failures ++ [s!"CS1fail|clause=clientRecvUntyped|{untypedText}"]

    -- Clause six: the direct-root host connect's returned client's stored clock, on the same loop and clock.
    -- The connect is the public `connectHostRootWithClock`, entered as a direct root through the public
    -- root-task entry with a local resolver that returns the listener bound at the top of this loop. The
    -- successful root result's client is captured through the public result handoff, and with no peer data its
    -- read's idle deadline must be the harness instant recorded immediately before the call plus the supplied
    -- idle, reported at that instant; the root result itself must be a success.
    let rootPort : UInt16 := match addr with
      | .v4 a => a.port
      | _     => 0
    let rootResolver : LeanIn.Net.Resolver :=
      { resolve := fun _ _ =>
          pure (#[LeanIn.Net.Resolved.ofAddress (Runtime.loopback rootPort)] :
            Array LeanIn.Net.Resolved) }
    let rootHeldRef ← IO.mkRef (none : Option LeanIn.Net.Tcp.Client)
    let rootReady ← (LeanIn.Task.Join.new : IO (LeanIn.Task.Join Unit))
    let rootBaseRef ← IO.mkRef (none : Option Nat)
    let eR : Ex ← Sched.Executor.new LeanIn.Task.Item 256 1
    let rootProg : LeanIn.Task.EAsync IO.Error (String × String × Nat) := do
      let handle ← LeanIn.Task.EAsync.ofAsync (LeanIn.Task.Async.spawnRoot
        (LeanIn.Net.Tcp.connectHostRootWithClock "clock-seam-root.invalid" rootPort
          (Runtime.HarnessClock.clock hc) (timeout := offset rootConnectBudgetMs)
          (resolver := rootResolver))
        (fun result => do
          match result with
          | .ok c     => LeanIn.Task.Async.ofIO (rootHeldRef.set (some c))
          | .error _  => pure ()
          resolveJoinPlain rootReady ()))
      awaitJoin rootReady
      let result ← liftNet (captureHandle handle)
      let rootTag := match result with
        | .ok _      => "ok"
        | .error err => netTag err
      match ← liftIO rootHeldRef.get with
      | none =>
          let now ← liftIO (Runtime.HarnessClock.now hc)
          return (rootTag, "connect", now)
      | some c =>
          let base ← liftIO (Runtime.HarnessClock.now hc)
          liftIO (rootBaseRef.set (some base))
          let outcome ← try
              let _ ← LeanIn.Net.Tcp.recv c 65536 (some (offset rootRecvIdleMs))
              pure "data"
            catch e =>
              pure (recvOutcome e)
          let instant ← liftIO (Runtime.HarnessClock.now hc)
          try LeanIn.Net.Tcp.close c catch _ => pure ()
          return (rootTag, outcome, instant)
    let rootIdle : IO Bool := do
      let mut work := false
      let mut go := true
      while go do
        let (held, _) ← eR.observe
        if held > 0 then
          work := true
          go := false
        else
          let base? ← rootBaseRef.get
          let now ← Runtime.HarnessClock.now hc
          match base? with
          | some base =>
              if now < base + rootRecvIdleNs then
                let _ ← Runtime.HarnessClock.advance hc
          | none => pure ()
          let _ ← Runtime.Io.driveOnce true
          let (heldAfter, _) ← eR.observe
          if heldAfter > 0 then
            work := true
          else
            go := false
      pure work
    let rootOut ← captureRun (Runtime.runWith eR (Runtime.HarnessClock.now hc) rootIdle rootProg)
    let rootCatchInstant ← Runtime.HarnessClock.now hc
    let rootBase ← rootBaseRef.get
    let rootVal : Except IO.Error (String × String × Nat) :=
      match rootOut with
      | .ok v    => v
      | .error e => .error e
    let (rootTag, rootOutcome, rootInstant) := match rootVal with
      | .ok (tag, outcome, instant) => (tag, outcome, instant)
      | .error _                    => ("error", "error", rootCatchInstant)
    let rootDue := rootBase.map (fun base => base + rootRecvIdleNs)
    let rootOk := rootTag == "ok" && rootOutcome == "deadline" && rootDue == some rootInstant
    let rootText : String :=
      s!"rootOutcome={rootTag}" ++
      s!"|rootRecvOutcome={rootOutcome}" ++
      s!"|rootRecvBaseNs={natText rootBase}" ++
      s!"|rootRecvIdleNs={rootRecvIdleNs}" ++
      s!"|rootRecvDueNs={natText rootDue}" ++
      s!"|rootRecvInstantNs={rootInstant}"
    IO.println s!"CS1rootClientRecv|{rootText}"
    if !rootOk then
      failures := failures ++ [s!"CS1fail|clause=rootClientRecv|{rootText}"]

    let _ ← (try Std.Async.Async.block stock.shutdown catch _ => pure ())
    return failures

/-- The same-run production control: `Runtime.serveUntilStopped` on a fresh loopback listener, one exchange
through the production `LeanIn.Net.Tcp.connectHost` (no clock argument), then the public stop. -/
private def liveClause : IO (Bool × Nat) := do
  let hooks ← Runtime.Hooks.new
  let eServer : Ex ← Sched.Executor.new LeanIn.Task.Item 256 1
  let eClient : Ex ← Sched.Executor.new LeanIn.Task.Item 256 1
  let l ← Runtime.Listener.bind (Runtime.loopback 0)
  let addr ← Runtime.Listener.sockName l
  let port : UInt16 := match addr with
    | .v4 a => a.port
    | _     => 0
  let served ← IO.mkRef 0
  let body (c : Runtime.Conn) : LeanIn.Task.EAsync IO.Error Unit := do
    match ← Runtime.Conn.recv c hooks 65536 with
    | some _req =>
        let _ ← Runtime.Conn.send c hooks "pong".toUTF8
        liftIO (served.modify (fun n => n + 1))
        try Runtime.Conn.shutdown c hooks catch _ => pure ()
    | none => pure ()
  let serverProg := Runtime.serveUntilStopped hooks eServer l 1 body []
  let serverT ← IO.asTask (Runtime.run eServer serverProg) _root_.Task.Priority.dedicated
  let clientProg : LeanIn.Task.EAsync IO.Error Bool := do
    let c ← liftNet (LeanIn.Net.Tcp.connectHost "127.0.0.1" port (timeout := offset 5000))
    let sent ← try
        LeanIn.Net.Tcp.send c "ping".toUTF8
        pure true
      catch _ => pure false
    let reply ← if sent then
        try
          match ← LeanIn.Net.Tcp.recv c 65536 with
          | some bytes => pure bytes
          | none       => pure ByteArray.empty
        catch _ => pure ByteArray.empty
      else pure ByteArray.empty
    try LeanIn.Net.Tcp.close c catch _ => pure ()
    return reply == "pong".toUTF8
  let exchanged ← Runtime.runFresh eClient clientProg
  eServer.stop
  let serverOut ← IO.wait serverT
  let servedCount ← served.get
  let returnedOk := match serverOut with
    | .ok (.ok ()) => true
    | _            => false
  let exchangeOk := match exchanged with
    | .ok true => true
    | _        => false
  return (exchangeOk && returnedOk, servedCount)

def CL1 : IO UInt32 := do
  let deterministicFailures ← deterministicClauses
  let (liveOk, liveServed) ← liveClause
  let liveText := s!"liveExchange={if liveOk then "ok" else "no"}|liveServed={liveServed}"
  IO.println s!"CS1live|{liveText}"
  let liveFailures :=
    if liveOk && liveServed == 1 then [] else [s!"CS1fail|clause=live|{liveText}"]
  let failures := deterministicFailures ++ liveFailures
  for failure in failures do
    IO.println failure
  if failures.isEmpty then return 0 else return 1

end ClockSeamContract

def main : IO UInt32 := ClockSeamContract.CL1
LEAN
}

# prepare_caller — build the executable whose link response the caller links against, compile the embedded
# caller, and link it with that response (the executable's own root object removed) and the socket shim. Every
# step here is setup: a caller that did not build produced no record to assert on.
prepare_caller() {
  local caller_exe="$tmp/clock-seam-contract"
  local rsp="$repo_root/.lake/build/bin/tcpClient.rsp"
  local link="$tmp/link.rsp"

  caller_source "$tmp/ClockSeamContract.lean"
  bounded_build lake build tcpClient >"$tmp/exe-build.log" 2>&1 ||
    setup_error "the tcpClient executable did not build" "$(tail -n 30 "$tmp/exe-build.log")"
  [ -f "$rsp" ] ||
    setup_error "missing link response file: $rsp" "run: nix develop -c lake build tcpClient"
  grep -v 'LeanIn/Exe/TcpClient\.c\.o\.export' "$rsp" >"$link" ||
    setup_error "could not read the link response file: $rsp"
  bounded_build lake env lean --load-dynlib="$a4_loader_so" --stdin -c "$tmp/ClockSeamContract.c" \
    <"$tmp/ClockSeamContract.lean" >"$tmp/caller-compile.log" 2>&1 ||
    setup_error "the CS1 caller did not compile" "$(tail -n 40 "$tmp/caller-compile.log")"
  [ -s "$tmp/ClockSeamContract.c" ] ||
    setup_error "the CS1 caller produced no C output" "expected a nonempty $tmp/ClockSeamContract.c"
  bounded_build lake env leanc -o "$caller_exe" "$tmp/ClockSeamContract.c" "@$link" \
    >"$tmp/caller-link.log" 2>&1 ||
    setup_error "the CS1 caller did not link" "$(tail -n 30 "$tmp/caller-link.log")"
  [ -x "$caller_exe" ] ||
    setup_error "the CS1 caller executable was not produced" "expected $caller_exe to be executable"
  printf '%s' "$caller_exe"
}

# --- CS1 — one supplied clock drives connect and serve-accept ———————————————————————————————————————————————

check_cs1() {
  local caller out status line
  local -a serve_records connect_records client_recv_records client_recv_untyped_records \
    root_client_recv_records no_deadline_records live_records
  local -a failure_lines observations
  local serve_line connect_line client_recv_line client_recv_untyped_line root_client_recv_line \
    no_deadline_line live_line failure clause payload observation

  check_detector_controls

  caller="$(prepare_caller)" || exit 2
  out="$(bounded "$caller" 2>&1)"
  status=$?
  if [ "$status" -eq 124 ]; then
    setup_error "CS1: the invocation did not finish within ${watchdog_seconds}s — a bounded wait, not a check result" \
      "the records were not all printed, so nothing is asserted either way" \
      "output: $(printf '%s' "$out" | head -c 800)"
  fi
  if [ "$status" -ne 0 ] && [ "$status" -ne 1 ]; then
    setup_error "CS1: the caller exited $status" "output: $(printf '%s' "$out" | head -c 800)"
  fi

  # Every observation is checked present exactly once and well-formed before a nonzero exit is classified as
  # CS1's Then. A missing, repeated or malformed record means the run never produced an observation to assert
  # on, so it is a setup error and never a red.
  mapfile -t serve_records < <(grep '^CS1serve|' <<<"$out" || true)
  mapfile -t connect_records < <(grep '^CS1connect|' <<<"$out" || true)
  mapfile -t client_recv_records < <(grep '^CS1clientRecv|' <<<"$out" || true)
  mapfile -t client_recv_untyped_records < <(grep '^CS1clientRecvUntyped|' <<<"$out" || true)
  mapfile -t root_client_recv_records < <(grep '^CS1rootClientRecv|' <<<"$out" || true)
  mapfile -t no_deadline_records < <(grep '^CS1serveNoDeadline|' <<<"$out" || true)
  mapfile -t live_records < <(grep '^CS1live|' <<<"$out" || true)
  [ "${#serve_records[@]}" -eq 1 ] ||
    setup_error "CS1: the serve record is missing or repeated" \
      "expected exactly one CS1serve record, saw ${#serve_records[@]}" \
      "output: $(printf '%s' "$out" | head -c 800)"
  [ "${#connect_records[@]}" -eq 1 ] ||
    setup_error "CS1: the connect record is missing or repeated" \
      "expected exactly one CS1connect record, saw ${#connect_records[@]}" \
      "output: $(printf '%s' "$out" | head -c 800)"
  [ "${#client_recv_records[@]}" -eq 1 ] ||
    setup_error "CS1: the returned-client record is missing or repeated" \
      "expected exactly one CS1clientRecv record, saw ${#client_recv_records[@]}" \
      "output: $(printf '%s' "$out" | head -c 800)"
  [ "${#client_recv_untyped_records[@]}" -eq 1 ] ||
    setup_error "CS1: the untyped returned-client record is missing or repeated" \
      "expected exactly one CS1clientRecvUntyped record, saw ${#client_recv_untyped_records[@]}" \
      "output: $(printf '%s' "$out" | head -c 800)"
  [ "${#root_client_recv_records[@]}" -eq 1 ] ||
    setup_error "CS1: the direct-root returned-client record is missing or repeated" \
      "expected exactly one CS1rootClientRecv record, saw ${#root_client_recv_records[@]}" \
      "output: $(printf '%s' "$out" | head -c 800)"
  [ "${#no_deadline_records[@]}" -eq 1 ] ||
    setup_error "CS1: the no-deadline serve record is missing or repeated" \
      "expected exactly one CS1serveNoDeadline record, saw ${#no_deadline_records[@]}" \
      "output: $(printf '%s' "$out" | head -c 800)"
  [ "${#live_records[@]}" -eq 1 ] ||
    setup_error "CS1: the live record is missing or repeated" \
      "expected exactly one CS1live record, saw ${#live_records[@]}" \
      "output: $(printf '%s' "$out" | head -c 800)"

  serve_line="${serve_records[0]#CS1serve|}"
  connect_line="${connect_records[0]#CS1connect|}"
  client_recv_line="${client_recv_records[0]#CS1clientRecv|}"
  client_recv_untyped_line="${client_recv_untyped_records[0]#CS1clientRecvUntyped|}"
  root_client_recv_line="${root_client_recv_records[0]#CS1rootClientRecv|}"
  no_deadline_line="${no_deadline_records[0]#CS1serveNoDeadline|}"
  live_line="${live_records[0]#CS1live|}"

  cs1_serve_shape "$serve_line" ||
    setup_error "CS1: the serve record is malformed" "record: [$serve_line]"
  cs1_connect_shape "$connect_line" ||
    setup_error "CS1: the connect record is malformed" "record: [$connect_line]"
  cs1_client_recv_shape "$client_recv_line" ||
    setup_error "CS1: the returned-client record is malformed" "record: [$client_recv_line]"
  cs1_client_recv_untyped_shape "$client_recv_untyped_line" ||
    setup_error "CS1: the untyped returned-client record is malformed" \
      "record: [$client_recv_untyped_line]"
  cs1_root_client_recv_shape "$root_client_recv_line" ||
    setup_error "CS1: the direct-root returned-client record is malformed" \
      "record: [$root_client_recv_line]"
  cs1_serve_no_deadline_shape "$no_deadline_line" ||
    setup_error "CS1: the no-deadline serve record is malformed" "record: [$no_deadline_line]"
  cs1_live_shape "$live_line" ||
    setup_error "CS1: the live record is malformed" "record: [$live_line]"

  mapfile -t failure_lines < <(grep '^CS1fail|' <<<"$out" || true)
  if [ "$status" -eq 1 ]; then
    if [ "${#failure_lines[@]}" -eq 0 ]; then
      setup_error "CS1: the caller failed without its own clause failure record" \
        "exit status 1 carries no CS1fail records; a failed relation prints one per failing clause" \
        "output: $(printf '%s' "$out" | head -c 800)"
    fi
    for failure in "${failure_lines[@]}"; do
      line="${failure#CS1fail|}"
      clause="$(field clause "$line")" ||
        setup_error "CS1: a clause failure record has no single clause name" "record: [$line]"
      payload="${line#"clause=$clause|"}"
      case "$clause" in
      serve) cs1_serve_shape "$payload" || setup_error "CS1: the serve failure record is malformed" "record: [$line]" ;;
      connect) cs1_connect_shape "$payload" || setup_error "CS1: the connect failure record is malformed" "record: [$line]" ;;
      clientRecv) cs1_client_recv_shape "$payload" || setup_error "CS1: the returned-client failure record is malformed" "record: [$line]" ;;
      clientRecvUntyped) cs1_client_recv_untyped_shape "$payload" || setup_error "CS1: the untyped returned-client failure record is malformed" "record: [$line]" ;;
      rootClientRecv) cs1_root_client_recv_shape "$payload" || setup_error "CS1: the direct-root returned-client failure record is malformed" "record: [$line]" ;;
      serveNoDeadline) cs1_serve_no_deadline_shape "$payload" || setup_error "CS1: the no-deadline serve failure record is malformed" "record: [$line]" ;;
      live) cs1_live_shape "$payload" || setup_error "CS1: the live failure record is malformed" "record: [$line]" ;;
      *) setup_error "CS1: the failure record names an unknown clause" "record: [$line]" ;;
      esac
    done
    mapfile -t observations < <(grep -E '^CS1(serve|connect|clientRecv|clientRecvUntyped|rootClientRecv|serveNoDeadline|live)\|' <<<"$out" || true)
    for observation in "${observations[@]}"; do
      printf 'observation: %s\n' "$observation" >&2
    done
    fail "CS1 Then: one or more recorded relations did not hold" \
      "records: $(printf '%s; ' "${failure_lines[@]}")" \
      "$then_text"
  fi

  if [ "${#failure_lines[@]}" -ne 0 ]; then
    setup_error "CS1: a successful invocation printed a clause failure record" \
      "records: $(printf '%s' "${failure_lines[*]}")"
  fi

  cs1_serve_ok "$serve_line" ||
    fail "CS1 Then: the deterministic serve clause did not hold its recorded relation" \
      "record: $serve_line" \
      "expected bodyStarted=yes, afterSleep=no, serveReturned=yes, graceDueNs = bodyStartInstantNs + pollIntervalNs + graceNs, and serveReturnInstantNs = graceDueNs"
  cs1_connect_ok "$connect_line" ||
    fail "CS1 Then: the deterministic connect clause did not hold its recorded relation" \
      "record: $connect_line" \
      "expected resolverStarted=yes, connectOutcome=deadline, connectBudgetNs=30000000, connectDueNs = connectBaseNs + connectBudgetNs, connectInstantNs = connectDueNs, and armAfterCall=ok"
  cs1_client_recv_ok "$client_recv_line" ||
    fail "CS1 Then: the typed returned client's stored-clock clause did not hold its recorded relation" \
      "record: $client_recv_line" \
      "expected clientRecvOutcome=deadline, clientRecvIdleNs > 0, clientRecvDueNs = clientRecvBaseNs + clientRecvIdleNs, and clientRecvInstantNs = clientRecvDueNs"
  cs1_client_recv_untyped_ok "$client_recv_untyped_line" ||
    fail "CS1 Then: the untyped returned client's stored-clock clause did not hold its recorded relation" \
      "record: $client_recv_untyped_line" \
      "expected clientRecvUntypedOutcome=deadline, clientRecvUntypedIdleNs > 0, clientRecvUntypedDueNs = clientRecvUntypedBaseNs + clientRecvUntypedIdleNs, and clientRecvUntypedInstantNs = clientRecvUntypedDueNs"
  cs1_root_client_recv_ok "$root_client_recv_line" ||
    fail "CS1 Then: the direct-root returned client's stored-clock clause did not hold its recorded relation" \
      "record: $root_client_recv_line" \
      "expected rootOutcome=ok, rootRecvOutcome=deadline, rootRecvIdleNs > 0, rootRecvDueNs = rootRecvBaseNs + rootRecvIdleNs, and rootRecvInstantNs = rootRecvDueNs"
  cs1_serve_no_deadline_ok "$no_deadline_line" ||
    fail "CS1 Then: the no-deadline serve clause did not hold its recorded relation" \
      "record: $no_deadline_line" \
      "expected serveNoDeadlineReturned=yes, noDeadlineBodyStarted=yes, and noDeadlineBodyStartInstantNs = serveNoDeadlineBeginNs + noDeadlinePollNs"
  cs1_live_ok "$live_line" ||
    fail "CS1 Then: the same-run production live control did not hold its recorded relation" \
      "record: $live_line" \
      "expected liveExchange=ok and liveServed=1"

  printf 'CS1 ok: %s\n' "$serve_line"
  printf 'CS1 ok: %s\n' "$connect_line"
  printf 'CS1 ok: %s\n' "$no_deadline_line"
  printf 'CS1 ok: %s\n' "$client_recv_line"
  printf 'CS1 ok: %s\n' "$client_recv_untyped_line"
  printf 'CS1 ok: %s\n' "$root_client_recv_line"
  printf 'CS1 ok: %s — one supplied harness clock drove the typed, untyped and direct-root returned clients'"'"' receive deadlines, the no-deadline poll, the serve grace and the host connect budget, and the production live route still exchanged\n' "$live_line"
}

check_cs1
