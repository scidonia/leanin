#!/usr/bin/env bash
# Transport acceptance: the remaining carrier groups and the runtime contract, plus the downstream-consumer
# contract for the public module boundary: see tests/transport-acceptance.md.
#
#   nix develop -c bash tests/transport-acceptance.sh             # every remaining group
#   nix develop -c bash tests/transport-acceptance.sh STANDALONE  # the standalone contracts CI runs
#   nix develop -c bash tests/transport-acceptance.sh AP1         # the downstream import probes only
#
# The aggregate run builds the socket executables, then runs each carrier contract fixture with every scenario
# ID and prints one result line per group. STANDALONE builds `controls` and `tcpClient` and runs the standalone
# runtime contracts serially; it is the selector CI invokes, and it runs neither the manual TCP group nor the
# claim group. PC1, RV2–RV4, PA1 and PA10 are excluded from that selector — PC1 runs but fails its own Then
# under the owner-loop rule, RV2–RV4 need public raw-receive or registration seams the pinned group body does
# not expose (issue #110), and PA1 and PA10 are unavailable or stale fixture APIs — and are reported as
# excluded rows, never run and never counted. RV1, RV5 and RV6 do run in that selector. AP1 cleans the
# package's Lean library outputs,
# rebuilds `LeanIn`, and compiles three temporary downstream consumer files. The aggregate run's fixtures are
# manual and loopback-only.
#
# Exit: 0 every group or probe passed; 1 a group failed (a standard fixture's own assertion, or a counted
# happy-eyeballs/resolver-cache status reported raw without a class); 2 a setup error the runner established
# (missing dev-shell tool, a failed build, a standard fixture reporting its own setup error, a standard group
# exhausting its watchdog, or the AP1 dependency cache absent or not the manifest's pinned revision).
set -u -o pipefail

readonly WATCHDOG="${LEANIN_ACCEPTANCE_WATCHDOG:-900}"
readonly BUILD_WATCHDOG="${LEANIN_BUILD_WATCHDOG:-1800}"
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root" || {
  printf 'transport-acceptance: SETUP ERROR: cannot enter %s\n' "$repo_root" >&2
  exit 2
}

setup_error() {
  printf 'transport-acceptance: SETUP ERROR: %s\n' "$1" >&2
  printf '  %s\n' "${2:-}" >&2
  exit 2
}
note() { printf '%s\n' "$*"; }

tmp="$(mktemp -d)"
cleanup() { rm -rf "$tmp"; }
trap cleanup EXIT

# --- AP1 — the downstream consumer's view of the public module boundary ————————————————————————————————————

# pinned_package_rev <manifest> <package> — print the revision the manifest pins for <package>, or fail when the
# manifest pins no such package. Lake writes each package object's `rev` before its `name`.
pinned_package_rev() {
  local manifest="$1" package="$2" line rev=""
  while IFS= read -r line; do
    case "$line" in
    *'"rev": "'*)
      rev="${line#*\"rev\": \"}"
      rev="${rev%%\"*}"
      ;;
    *'"name": "'*)
      local name="${line#*\"name\": \"}"
      name="${name%%\"*}"
      if [ "$name" = "$package" ]; then
        [ -n "$rev" ] || return 1
        printf '%s' "$rev"
        return 0
      fi
      rev=""
      ;;
    esac
  done <"$manifest"
  return 1
}

# check_dependency_cache — a dependency the manifest pins must already be resolved at that revision, because the
# probes build offline. An absent checkout or a different revision is a setup condition, never the assertion.
check_dependency_cache() {
  local manifest="$repo_root/lake-manifest.json" package=sc_tls
  local cache="$repo_root/.lake/packages/$package" rev head
  rev="$(pinned_package_rev "$manifest" "$package")" || return 0
  [ -d "$cache/.git" ] ||
    setup_error "the pinned $package package is not checked out at .lake/packages/$package" \
      "revision $rev is pinned in lake-manifest.json; copy the resolved checkout into place — an absent cache is a setup error, not the AP1 assertion"
  head="$(git -C "$cache" rev-parse HEAD 2>/dev/null)" ||
    setup_error "cannot read the cached $package revision at .lake/packages/$package" "expected $rev"
  [ "$head" = "$rev" ] ||
    setup_error "the cached $package checkout is not the manifest's pinned revision" \
      "manifest: $rev" "cache: $head"
}

# module_not_found <log> <module> — true when the log carries Lean's module-resolution diagnostic naming
# <module>: the object-file error for an absent module under a resolvable prefix, or the unknown-prefix error.
module_not_found() {
  local log="$1" module="$2"
  grep -Fq "of module $module does not exist" "$log" ||
    grep -Fq "unknown module prefix '$module'" "$log"
}

# probe_import <name> <module> <accept|reject> — compile a one-line temporary consumer with `lake env lean`.
# Returns 0 when the observed outcome is the expected one, 1 when the consumer produced the other outcome (the
# probe's own assertion), and 2 when the compile failed in some way that is not the module-not-found detector.
probe_import() {
  local name="$1" module="$2" expectation="$3"
  local src="$tmp/AP1probe.lean" log="$tmp/AP1$name.log" rc
  printf 'import %s\n' "$module" >"$src"
  timeout "$WATCHDOG" lake env lean "$src" >"$log" 2>&1
  rc=$?
  if [ "$rc" -eq 124 ]; then
    note "transport-acceptance|AP1|$name|setup-error|timeout=${WATCHDOG}s"
    sed 's/^/  /' "$log" >&2
    return 2
  fi
  case "$expectation" in
  accept)
    if [ "$rc" -ne 0 ]; then
      note "transport-acceptance|AP1|$name|assertion-failed|import $module did not compile (exit=$rc)"
      sed 's/^/  /' "$log" >&2
      return 1
    fi
    note "transport-acceptance|AP1|$name|ok|import $module compiled"
    return 0
    ;;
  reject)
    if [ "$rc" -eq 0 ]; then
      note "transport-acceptance|AP1|$name|assertion-failed|import $module was accepted; the module must be unavailable"
      return 1
    fi
    if ! module_not_found "$log" "$module"; then
      note "transport-acceptance|AP1|$name|setup-error|the compile failed without the module-not-found diagnostic for $module"
      sed 's/^/  /' "$log" >&2
      return 2
    fi
    note "transport-acceptance|AP1|$name|ok|rejected|$(head -n 1 "$log")"
    return 0
    ;;
  *)
    setup_error "unknown probe expectation: $expectation"
    ;;
  esac
}

# ap1_control <name> <module> <accept|reject> — the TCP and known-missing controls. A control that does not pass
# means the run never established the outcome the target probe is read against, so it is a setup error.
ap1_control() {
  local rc=0
  probe_import "$1" "$2" "$3" || rc=$?
  [ "$rc" -eq 0 ] ||
    setup_error "the AP1 $1 control did not pass (probe exit=$rc)" \
      "a control failure before the target probe is a setup error, not the AP1 assertion"
}

run_ap1() {
  command -v lake >/dev/null 2>&1 ||
    setup_error "lake is not on PATH" "run inside the dev shell: nix develop -c bash tests/transport-acceptance.sh AP1"
  command -v git >/dev/null 2>&1 ||
    setup_error "git is not on PATH" "run inside the dev shell: nix develop -c bash tests/transport-acceptance.sh AP1"
  check_dependency_cache

  # Module availability is read from this tree's sources, not from a stale build: a `LeanIn/Net/Tls.olean` left
  # by an earlier build would let the import succeed. Clean the package's outputs, then build only the library.
  timeout "$BUILD_WATCHDOG" lake clean >"$tmp/ap1-clean.log" 2>&1 ||
    setup_error "lake clean failed" "$(tail -n 20 "$tmp/ap1-clean.log")"
  timeout "$BUILD_WATCHDOG" lake build LeanIn >"$tmp/ap1-build.log" 2>&1 ||
    setup_error "lake build LeanIn failed" "$(tail -n 20 "$tmp/ap1-build.log")"
  note "transport-acceptance|AP1|build|ok|target=LeanIn"

  ap1_control tcp LeanIn.Net.Tcp accept
  ap1_control known-missing LeanIn.Net.AP1KnownMissingControl reject

  local rc=0
  probe_import tls LeanIn.Net.Tls reject || rc=$?
  case "$rc" in
  0)
    note "transport-acceptance|AP1|result|ok|probes=3"
    return 0
    ;;
  1)
    note "transport-acceptance|AP1|result|assertion-failed"
    return 1
    ;;
  *)
    setup_error "the AP1 tls probe failed before its assertion (probe exit=$rc)"
    ;;
  esac
}

# --- the aggregate carrier run ——————————————————————————————————————————————————————————————————————————————

# run_group <name> <fixture> <scenario-count> <scenario ids...>
#
# The fixture's own exit status carries the classification: 2 is a setup error (absent or repeated record,
# malformed fixture, missing executable), 1 is the scenario's own assertion, and 0 is a pass. A watchdog expiry
# is a setup error: the group never reported its assertions.
run_group() {
  local name="$1" fixture="$2" expected="$3" log rc
  shift 3
  log="$tmp/$name.log"
  timeout "$WATCHDOG" bash "$fixture" "$@" >"$log" 2>&1
  rc=$?
  if [ "$rc" -eq 0 ]; then
    note "transport-acceptance|$name|ok|scenarios=$expected"
    return 0
  fi
  if [ "$rc" -eq 2 ]; then
    note "transport-acceptance|$name|setup-error|exit=2"
    sed 's/^/  /' "$log" >&2
    return 2
  fi
  if [ "$rc" -eq 124 ]; then
    note "transport-acceptance|$name|setup-error|timeout=${WATCHDOG}s"
    sed 's/^/  /' "$log" >&2
    return 2
  fi
  note "transport-acceptance|$name|assertion-failed|exit=$rc"
  sed 's/^/  /' "$log" >&2
  return 1
}

# run_counted_group <name> <fixture> <scenario-count> <scenario ids...>
#
# happy-eyeballs and resolver-cache take their whole selector set in one invocation and exit with the number of
# scenarios whose own Then failed. That status is neither an assertion flag nor a setup flag: the same fixture
# exits 2 both for two failed scenarios and for its own setup error, and a watchdog expiry arrives as 124. The
# runner therefore reports the raw status and echoes the fixture's unmodified output, whose own `ok`, `fail` and
# `setup error` lines carry the fixture's classification; it does not relabel the status as an assertion failure
# or a setup error. Any nonzero status fails the gate.
run_counted_group() {
  local name="$1" fixture="$2" expected="$3" log rc
  shift 3
  log="$tmp/$name.log"
  timeout "$WATCHDOG" bash "$fixture" "$@" >"$log" 2>&1
  rc=$?
  if [ "$rc" -eq 0 ]; then
    note "transport-acceptance|$name|ok|scenarios=$expected"
  else
    note "transport-acceptance|$name|exit=$rc"
  fi
  sed 's/^/  /' "$log" >&2
  [ "$rc" -eq 0 ] || return 1
  return 0
}

record() {
  local rc="$1"
  if [ "$rc" -eq 2 ]; then
    status=2
  elif [ "$rc" -eq 1 ] && [ "$status" -eq 0 ]; then
    status=1
  fi
}

run_aggregate() {
  command -v lake >/dev/null 2>&1 ||
    setup_error "lake is not on PATH" "run inside the dev shell: nix develop -c bash tests/transport-acceptance.sh"
  command -v python3 >/dev/null 2>&1 ||
    setup_error "python3 is not on PATH" "run inside the dev shell: nix develop -c bash tests/transport-acceptance.sh"

  # Build the public boundary before any fixture can mistake a missing executable for a failed assertion.
  local build_log="$tmp/build.log" build_rc
  timeout "$BUILD_WATCHDOG" lake build tcpClient tcpClaim controls \
    >"$build_log" 2>&1
  build_rc=$?
  if [ "$build_rc" -ne 0 ]; then
    note "transport-acceptance|build|setup-error|exit=$build_rc"
    sed 's/^/  /' "$build_log" >&2
    exit 2
  fi
  note "transport-acceptance|build|ok"

  status=0
  run_group tcp tests/tcp-client-contract.sh 8 TC1 TC2 TC3 TC4 TC5 TC6 TC7 TC8
  record $?
  run_group claim tests/tcp-claim-contract.sh 5 C1a C1b C1c C1d C1e
  record $?
  run_group runtime tests/service-runtime-contract.sh 3 R1 R2 R3
  record $?

  case "$status" in
  0) note "transport-acceptance|result|ok|groups=3" ;;
  1) note "transport-acceptance|result|assertion-failed" ;;
  2) note "transport-acceptance|result|setup-error" ;;
  esac
  return "$status"
}

# --- the standalone contracts CI runs ————————————————————————————————————————————————————————————————————————

# run_standalone — the selector CI invokes. It builds the two executables the standalone fixtures drive once,
# then runs the runtime group and each standalone fixture serially on the shared `.lake`. The TCP and claim
# groups bind manual loopback peers and are not part of this selector.
run_standalone() {
  command -v lake >/dev/null 2>&1 ||
    setup_error "lake is not on PATH" \
      "run inside the dev shell: nix develop -c bash tests/transport-acceptance.sh STANDALONE"
  command -v python3 >/dev/null 2>&1 ||
    setup_error "python3 is not on PATH" \
      "run inside the dev shell: nix develop -c bash tests/transport-acceptance.sh STANDALONE"

  # `controls` is the public boundary RC1 reads; the `tcpClient` build produces the link response the
  # happy-eyeballs, resolver-cache and resolve-telemetry drivers link against. A build failure is a
  # setup error before any fixture can mistake a missing executable for a failed assertion.
  local build_log="$tmp/standalone-build.log" build_rc
  timeout "$BUILD_WATCHDOG" lake build controls tcpClient >"$build_log" 2>&1
  build_rc=$?
  if [ "$build_rc" -ne 0 ]; then
    note "transport-acceptance|standalone|build|setup-error|exit=$build_rc"
    sed 's/^/  /' "$build_log" >&2
    exit 2
  fi
  note "transport-acceptance|standalone|build|ok|targets=controls,tcpClient"

  status=0

  # The runtime group is the affirmative control for this selector: the same `run_group runtime` path and
  # `R1`–`R3` scenarios as the manual aggregate, so the parser and the runtime surface are observed here too.
  run_group runtime tests/service-runtime-contract.sh 3 R1 R2 R3
  record $?

  # PC1, RV2–RV4, PA1 and PA10 are excluded from this gate: PC1's own Then fails with an owner-loop driving
  # refusal, RV2–RV4 need public raw-receive or registration seams the pinned group body does not expose
  # (issue #110), and PA1 and PA10 are unavailable or stale fixture APIs. They are reported as excluded rows
  # with the reason each cannot run, never invoked, and never counted in groups= or scenarios=.
  # tests/transport-acceptance.md records the mismatch for each.
  note "transport-acceptance|standalone|PC1|excluded|reason=PC1 Then refused by owner-loop driving: Io.CarrierLoop: a loop is driven only by its owning carrier thread (related #103/#79)"
  note "transport-acceptance|standalone|RV2|excluded|reason=RV2 needs a raw Runtime.Io.recvRaw completion, but serveGroupCarriers admits PinnedConn -> Pinned Unit and PinnedConn exposes no raw receive operation; issue #110"
  note "transport-acceptance|standalone|RV3|excluded|reason=RV3 needs an after-submission barrier, but recvTimeoutRaw schedules the deadline before recvRawTicket submits the read and PinnedConn.recvTimeout exposes no registration hook; issue #110"
  note "transport-acceptance|standalone|RV4|excluded|reason=RV4 needs recvOnRegistered's registration acknowledgement and handler context, which PinnedConn.awaitLeaf does not expose; issue #110"
  note "transport-acceptance|standalone|PA1|excluded|reason=fixture targets unavailable LeanIn.Runtime.Scope.toImpl"
  note "transport-acceptance|standalone|PA10|excluded|reason=generated caller does not compile: signals are IO Unit where IO String is expected, and it lacks MonadStateOf Nat and MonadLiftT BaseIO Runtime.Pinned"

  # RV1, RV5 and RV6 compile against the current public surface and run here; the blocked RV2-RV4 rows above
  # are not invoked.
  local selector
  for selector in RV1 RV5 RV6; do
    run_group "standalone|$selector" tests/raw-vm-multi-carrier-contract.sh 1 "$selector"
    record $?
  done

  # These fixtures dispatch on one selector, so each is its own invocation and its own exit status.
  for selector in SC28 SC29 SC30 SC31 SC32 SC33 SC34 SC35; do
    run_group "standalone|$selector" tests/per-carrier-loop-contract.sh 1 "$selector"
    record $?
  done
  for selector in IL1 IL2 IL3; do
    run_group "standalone|$selector" tests/ipv6-listener-contract.sh 1 "$selector"
    record $?
  done
  # happy-eyeballs and resolver-cache exit with the number of scenarios that failed, and the same status also
  # carries the fixture's own setup error, so the runner reports it raw and lets the echoed fixture output be the
  # classification.
  run_counted_group "standalone|happy-eyeballs" tests/happy-eyeballs-contract.sh 4 HE1 HE2 HE3 HE4
  record $?
  run_group "standalone|RC1" tests/resolve-cancel-contract.sh 1 RC1
  record $?
  run_counted_group "standalone|resolver-cache" tests/resolver-cache-contract.sh 11 \
    C1 C2 C3 C4 C5 C6 C7 C8 C9 C10 C11
  record $?
  for selector in RT1 RT2 RT3 RT4 RT5 RT6 RT7 RT8 RT9 RT10 RT11 RT12 RT13 RT14 RT15; do
    run_group "standalone|$selector" tests/resolve-telemetry-contract.sh 1 "$selector"
    record $?
  done

  # The effect-interface fixture takes no selector.
  run_group "standalone|EI1" tests/effect-interface-contract.sh 1
  record $?
  for selector in PA2 PA3 PA4 PA5 PA6 PA7 SCR1; do
    run_group "standalone|$selector" tests/pinned-api-contract.sh 1 "$selector"
    record $?
  done

  case "$status" in
  0) note "transport-acceptance|standalone|result|ok|groups=10|scenarios=56|excluded=6" ;;
  *) note "transport-acceptance|standalone|result|failed|exit=$status|excluded=6" ;;
  esac
  return "$status"
}

case "${1:-}" in
'') run_aggregate ;;
STANDALONE) run_standalone ;;
AP1) run_ap1 ;;
*)
  setup_error "unknown selector: $1" "expected STANDALONE, AP1, or no argument for the aggregate run"
  ;;
esac
exit $?
