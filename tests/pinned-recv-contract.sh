#!/usr/bin/env bash
#
# Contract for the withdrawable swept read seam, see tests/pinned-recv-contract.md.
#
# Resolve the local packages and build the controls executable once in a clean checkout; the guard below
# checks `.lake/packages`, which this setup step creates:
#
#   nix develop -c lake build controls
#
# Then run the scenario:
#
#   nix develop -c bash tests/pinned-recv-contract.sh PR-a
#
# PR-a drives the public `Runtime.Io.recvStallWithdrawable` over one owner carrier loop, one harness clock
# installed on that loop's wheel, and one in-process local loopback peer. The shell parses the caller's
# single structured record and owns the assertions.
#
# Exit: 0 when the scenario's record holds; 1 when the scenario's own Then fails; 2 on a setup error (build,
# compile, link, run, watchdog, missing/repeated/malformed record or field).

set -uo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root" || {
  printf 'setup error: cannot enter %s\n' "$repo_root" >&2
  exit 2
}

readonly scenario="${1:-}"
readonly watchdog="${LEANIN_PINNED_RECV_WATCHDOG:-300}"
readonly build_watchdog="${LEANIN_PINNED_RECV_BUILD_WATCHDOG:-1800}"

case "$scenario" in
  PR-a) ;;
  *)
    printf 'setup error: usage: %s PR-a\n' "$0" >&2
    exit 2
    ;;
esac

setup_error() {
  printf 'pinned-recv-contract: SETUP ERROR: %s\n' "$1" >&2
  shift
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 2
}

assertion_failed() {
  printf 'pinned-recv-contract: %s assertion failed: %s\n' "$scenario" "$1" >&2
  shift
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 1
}

bounded_build() {
  timeout "$build_watchdog" "$@"
}

field() {
  printf '%s\n' "$1" | tr '|' '\n' | sed -n "s/^$2=//p" | head -1
}

is_nat() {
  case "$1" in
    '' | *[!0-9]*) return 1 ;;
    *) return 0 ;;
  esac
}

[[ -f lakefile.lean ]] || setup_error "lakefile.lean is absent"
[[ -f lake-manifest.json ]] || setup_error "lake-manifest.json is absent"
[[ -f LeanIn/Runtime/Io.lean ]] || setup_error "LeanIn/Runtime/Io.lean is absent"
if grep -Eq '"packages"[[:space:]]*:[[:space:]]*\[\]' lake-manifest.json; then
  [[ -d .lake ]] ||
    setup_error ".lake is absent; run 'nix develop -c lake build controls' in this checkout first" \
      "a built checkout is required (no fetch, no lake update, no manifest mutation)"
else
  [[ -d .lake/packages ]] ||
    setup_error ".lake/packages is absent; run 'nix develop -c lake build controls' in this checkout first" \
      "resolved local dependencies are required (no fetch, no lake update, no manifest mutation)"
fi

tmp="$(mktemp -d)" || setup_error "cannot create a temporary directory"
trap 'rm -rf "$tmp"' EXIT

readonly loader_so="$tmp/lp-atomic.so"
readonly atomic_obj="$repo_root/.lake/build/ir/LeanIn/Runtime/AtomicUInt64.c.o.export"
readonly netuv_lib="$repo_root/.lake/build/lib/libnetuv.a"

build_driver() {
  local rsp="$repo_root/.lake/build/bin/controls.rsp"
  local link="$tmp/link.rsp" obj name
  bounded_build lake build controls >"$tmp/build.log" 2>&1 ||
    setup_error "the controls executable did not build" "$(tail -n 20 "$tmp/build.log")"
  [ -f "$rsp" ] ||
    setup_error "missing link response file: $rsp" "run: nix develop -c lake build controls"
  [ -f "$atomic_obj" ] ||
    setup_error "missing interpreter object: $atomic_obj" "run: nix develop -c lake build controls"
  [ -f "$netuv_lib" ] ||
    setup_error "missing socket shim archive: $netuv_lib" "run: nix develop -c lake build controls"
  bounded_build cc -shared -fPIC -o "$loader_so" "$atomic_obj" "$netuv_lib" -luv \
    >"$tmp/loader.log" 2>&1 ||
    setup_error "the fixture's interpreter library did not build" "$(tail -n 20 "$tmp/loader.log")"

  grep -v 'LeanIn/Exe/Controls\.c\.o\.export' "$rsp" >"$link" ||
    setup_error "could not read the link response file: $rsp"
  for name in Runtime/Basic Runtime/Io Runtime/Multi Runtime/VM Runtime/Leaf Runtime/Clock \
    Runtime/Time Runtime/Net Task/Basic Task/Send Task/Error Sched/Basic Sched/Executor; do
    if ! grep -q "LeanIn/$name\.c\.o\.export" "$link"; then
      obj="$repo_root/.lake/build/ir/LeanIn/$name.c.o.export"
      [ -f "$obj" ] ||
        setup_error "the $name object is absent from the link response and the build tree" "$obj"
      printf '"%s"\n' "$obj" >>"$link"
    fi
  done

  bounded_build cc -c -O2 -I"$(lean --print-prefix)/include" -o "$tmp/peer.o" \
    tests/pinned-recv/PR-a-peer.c >"$tmp/peer.log" 2>&1 ||
    setup_error "the loopback peer fixture did not compile" "$(tail -n 30 "$tmp/peer.log")"

  bounded_build lake env lean --load-dynlib="$loader_so" --stdin -c "$tmp/PR-a-caller.c" \
    <tests/pinned-recv/PR-a-caller.lean >"$tmp/lean.log" 2>&1 ||
    setup_error "the PR-a caller did not compile" "$(tail -n 40 "$tmp/lean.log")"
  [ -s "$tmp/PR-a-caller.c" ] || setup_error "the PR-a caller produced no C output"
  bounded_build lake env leanc -o "$tmp/caller" "$tmp/PR-a-caller.c" "$tmp/peer.o" "@$link" \
    >"$tmp/link.log" 2>&1 ||
    setup_error "the PR-a caller did not link" "$(tail -n 30 "$tmp/link.log")"
  [ -x "$tmp/caller" ] || setup_error "the PR-a caller was not produced"
}

build_driver

timeout "$watchdog" "$tmp/caller" PR-a >"$tmp/run.log" 2>"$tmp/run.err"
rc=$?
if [ "$rc" -eq 124 ]; then
  setup_error "the PR-a caller did not finish within ${watchdog}s" "$(tail -n 20 "$tmp/run.log")" "$(tail -n 20 "$tmp/run.err")"
fi
if [ "$rc" -ne 0 ]; then
  setup_error "the PR-a caller exited $rc before the scenario's assertion" \
    "$(tail -n 20 "$tmp/run.log")" "$(tail -n 20 "$tmp/run.err")"
fi

count="$(grep -c '^record:pinnedRecv|case=PR-a|' "$tmp/run.log" || true)"
[ "$count" -eq 1 ] ||
  setup_error "expected exactly one record:pinnedRecv|case=PR-a record, found $count" "$(cat "$tmp/run.log")"
record="$(grep '^record:pinnedRecv|case=PR-a|' "$tmp/run.log" | head -1)"

expected_keys=(
  dataCount dataClass dataHex dataLen dataSize
  eofCount eofClass
  sweepCount sweepClass sweepAfterAdvanceCount sweepAfterLateCount
  withdrawImmediateCount withdrawRepeatCount withdrawSweepCount withdrawLateCount withdrawLaterSweepCount
  slotACount slotAAfterFirstAdvance slotBAfterFirstAdvance slotBCount slotBClass slotALater
  refusalRoute refusalCount refusalClass refusalDetailLen refusalRepeatCount done
)

IFS='|' read -r -a tokens <<<"$record"
[ "${tokens[0]:-}" = "record:pinnedRecv" ] ||
  setup_error "record does not begin with record:pinnedRecv" "record=[$record]"
[ "${tokens[1]:-}" = "case=PR-a" ] ||
  setup_error "record does not carry case=PR-a" "record=[$record]"
[ "${#tokens[@]}" -eq "$((2 + ${#expected_keys[@]}))" ] ||
  setup_error "record has ${#tokens[@]} members, expected $((2 + ${#expected_keys[@]}))" "record=[$record]"
for i in "${!expected_keys[@]}"; do
  key="${expected_keys[$i]}"
  tok="${tokens[$((i + 2))]}"
  case "$tok" in
    "$key="?*) ;;
    *) setup_error "record member $((i + 2)) is not a nonempty $key field" "record=[$record]" ;;
  esac
done

for key in dataCount dataLen dataSize eofCount sweepCount sweepAfterAdvanceCount sweepAfterLateCount \
  withdrawImmediateCount withdrawRepeatCount withdrawSweepCount withdrawLateCount withdrawLaterSweepCount \
  slotACount slotAAfterFirstAdvance slotBAfterFirstAdvance slotBCount slotALater \
  refusalCount refusalDetailLen refusalRepeatCount done; do
  is_nat "$(field "$record" "$key")" ||
    setup_error "record field '$key' is not decimal" "record=[$record]"
done

assert_eq() {
  local key="$1" want="$2" what="$3" got
  got="$(field "$record" "$key")"
  [ "$got" = "$want" ] ||
    assertion_failed "$what (field $key=$got, want $want)" "record=[$record]"
}

payload="pr-a-short"
expected_hex="$(printf '%s' "$payload" | od -An -v -tx1 | tr -d ' \n')"
expected_len="${#payload}"

# Same-run affirmative controls first: the same record detector must see a present normal completion, a
# present EOF and present sweep expiries before any absence assertion is trusted.
assert_eq dataCount 1 "the data read did not resume exactly once"
assert_eq dataClass data "the data read did not complete as data"
assert_eq dataSize 64 "the request size field is not the requested 64"
assert_eq dataLen "$expected_len" "the data read did not carry the peer's payload length"
assert_eq dataHex "$expected_hex" "the data read did not carry the peer's payload bytes"
[ "$(field "$record" dataLen)" -lt "$(field "$record" dataSize)" ] ||
  assertion_failed "the data completion was not a short read (len $(field "$record" dataLen), size $(field "$record" dataSize))" \
    "record=[$record]"
assert_eq eofCount 1 "the clean EOF read did not resume exactly once"
assert_eq eofClass eof "the clean EOF read did not complete as EOF"

assert_eq sweepCount 1 "the swept expiry did not resume exactly once"
assert_eq sweepClass none "the swept expiry did not map to none"
assert_eq sweepAfterAdvanceCount 1 "a later wheel advance resumed the expired read a second time"
assert_eq sweepAfterLateCount 1 "a late native completion resumed the expired read a second time"

assert_eq slotBAfterFirstAdvance 0 "the 20 ms control read expired at the 10 ms advance"
assert_eq slotBCount 1 "the 20 ms control read did not sweep exactly once at its own instant"
assert_eq slotBClass none "the 20 ms control read did not map its sweep to none"

# Exact-slot withdrawal relation: A was withdrawn at 10 ms, B at 20 ms on the same connection.
assert_eq slotACount 0 "withdrawing the 10 ms read invoked resume"
assert_eq slotAAfterFirstAdvance 0 "the withdrawn 10 ms read resumed at the first wheel advance"
assert_eq slotALater 0 "the withdrawn 10 ms read resumed after the separate 20 ms slot swept"

# Absence assertions after the affirmative controls: withdraw never resumes and the withdrawn slot is gone.
assert_eq withdrawImmediateCount 0 "the first withdraw invoked resume"
assert_eq withdrawRepeatCount 0 "a repeated withdraw invoked resume"
assert_eq withdrawSweepCount 0 "a wheel sweep after withdrawal invoked resume"
assert_eq withdrawLateCount 0 "a late native completion after withdrawal invoked resume"
assert_eq withdrawLaterSweepCount 0 "a later wheel sweep after withdrawal invoked resume"

# Public refusal route: resume once with a nonempty error detail, inert idempotent withdraw.
assert_eq refusalRoute retired-loop "the refusal episode did not record the retired-loop refusal route"
assert_eq refusalCount 1 "the refusal route did not resume exactly once"
assert_eq refusalClass error "the refusal route did not report an error"
[ "$(field "$record" refusalDetailLen)" -gt 0 ] ||
  assertion_failed "the refusal error carried an empty detail (refusalDetailLen=0)" "record=[$record]"
assert_eq refusalRepeatCount 1 "the inert refusal withdraw invoked resume again"

assert_eq done 1 "the record did not complete"

printf 'pinned-recv-contract|PR-a|dataClass=%s|dataLen=%s|eofClass=%s|sweepClass=%s|withdrawLate=%s|refusalRoute=%s|ok=1\n' \
  "$(field "$record" dataClass)" "$(field "$record" dataLen)" "$(field "$record" eofClass)" \
  "$(field "$record" sweepClass)" "$(field "$record" withdrawLateCount)" "$(field "$record" refusalRoute)"
