#!/usr/bin/env bash
#
# Behavior contract for `Pinned.spawn` first-step placement, see
# tests/pinned-spawn-first-step-contract.md.
#
# Resolve the local packages and build the controls executable once in a clean checkout:
#
#   nix develop -c lake build controls
#
# Then run one scenario:
#
#   nix develop -c bash tests/pinned-spawn-first-step-contract.sh PS1
#
# PS1-PS3 drive the public `Runtime.Pinned.spawn`, `Runtime.Pinned.await`, `Runtime.Pinned.handle`,
# `Runtime.PinnedConn.liftIO`, `Runtime.Pinned.start`/`PinnedEntry.await`, `Runtime.connectPinned` and
# `Runtime.serveGroupCarriers` from tests/pinned-spawn-first-step-contract.lean compiled into mktemp scratch
# and linked with the unchanged in-process loopback peer fixture tests/pinned-owner-lane/OWN1-peer.c. The shell
# parses the caller's single structured record and owns the assertions.
#
# PS4 drives the public `Runtime.Pinned.spawn`, `Runtime.Pinned.await`, `Runtime.Pinned.handle`,
# `Runtime.PinnedConn.awaitLeaf`, `Runtime.PinnedConn.liftIO`, `Runtime.serveGroupCarriers` and
# `Sched.Executor.stop` in the same fixture.
#
# Exit: 0 when the scenario's record holds; 1 when the scenario's own Then fails; 2 on a setup error (usage,
# missing repository file or built tree, build/compile/link failure, peer/route startup failure, watchdog
# timeout, caller nonzero exit, missing/repeated/extra/malformed record).

set -uo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root" || {
  printf 'setup error: cannot enter %s\n' "$repo_root" >&2
  exit 2
}

readonly scenario="${1:-}"
readonly watchdog="${LEANIN_PINNED_SPAWN_FIRST_STEP_WATCHDOG:-300}"
readonly build_watchdog="${LEANIN_PINNED_SPAWN_FIRST_STEP_BUILD_WATCHDOG:-1800}"

case "$scenario" in
  PS1 | PS2 | PS3 | PS4) ;;
  *)
    printf 'setup error: usage: %s PS1|PS2|PS3|PS4\n' "$0" >&2
    exit 2
    ;;
esac

setup_error() {
  printf 'pinned-spawn-first-step-contract: SETUP ERROR: %s\n' "$1" >&2
  shift
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 2
}

assertion_failed() {
  printf 'pinned-spawn-first-step-contract: %s assertion failed: %s\n' "$scenario" "$1" >&2
  shift
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 1
}

bounded_build() {
  timeout "$build_watchdog" "$@"
}

# field <record> <key> — the `key=value` member of a `|`-separated record, or empty.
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
[[ -f LeanIn/Runtime/Net.lean ]] || setup_error "LeanIn/Runtime/Net.lean is absent"
[[ -f tests/pinned-spawn-first-step-contract.lean ]] ||
  setup_error "tests/pinned-spawn-first-step-contract.lean is absent"
[[ -f tests/pinned-owner-lane/OWN1-peer.c ]] ||
  setup_error "tests/pinned-owner-lane/OWN1-peer.c is absent"
[[ -d .lake/packages ]] || mkdir -p .lake/packages ||
  setup_error "cannot create .lake/packages" \
    "resolved local dependencies are required (no fetch, no lake update, no manifest mutation)"

tmp="$(mktemp -d)" || setup_error "cannot create a temporary directory"
driver=""
trap 'rm -rf "$tmp"' EXIT

build_driver() {
  local rsp="$repo_root/.lake/build/bin/controls.rsp"
  local link="$repo_root/.lake/build/bin/controls.rsp"
  local link_dir="$tmp/link.rsp" obj name lean_prefix
  local loader_so="$tmp/lp-atomic.so"
  local atomic_obj="$repo_root/.lake/build/ir/LeanIn/Runtime/AtomicUInt64.c.o.export"
  local netuv_lib="$repo_root/.lake/build/lib/libnetuv.a"
  bounded_build lake build controls >"$tmp/build.log" 2>&1 ||
    setup_error "the controls executable did not build" "$(tail -n 20 "$tmp/build.log")"
  [ -f "$link" ] ||
    setup_error "missing link response file: $link" "run: nix develop -c lake build controls"
  [ -f "$atomic_obj" ] ||
    setup_error "missing interpreter object: $atomic_obj" "run: nix develop -c lake build controls"
  [ -f "$netuv_lib" ] ||
    setup_error "missing socket shim archive: $netuv_lib" "run: nix develop -c lake build controls"
  bounded_build cc -shared -fPIC -o "$loader_so" "$atomic_obj" "$netuv_lib" -luv \
    >"$tmp/loader.log" 2>&1 ||
    setup_error "the fixture's interpreter library did not build" "$(tail -n 20 "$tmp/loader.log")"
  grep -v 'LeanIn/Exe/Controls\.c\.o\.export' "$link" >"$link_dir" ||
    setup_error "could not read the link response file: $link"
  for name in Runtime/Basic Runtime/Io Runtime/Multi Runtime/VM Runtime/Leaf Runtime/Clock \
    Runtime/Time Runtime/Net Task/Basic Task/Send Task/Error Sched/Basic Sched/Executor; do
    if ! grep -q "LeanIn/$name\.c\.o\.export" "$link_dir"; then
      obj="$repo_root/.lake/build/ir/LeanIn/$name.c.o.export"
      [ -f "$obj" ] ||
        setup_error "the $name object is absent from the link response and the build tree" "$obj"
      printf '"%s"\n' "$obj" >>"$link_dir"
    fi
  done
  lean_prefix="$(lean --print-prefix)" ||
    setup_error "could not read the Lean toolchain prefix"
  bounded_build cc -c -O2 -I"$lean_prefix/include" -o "$tmp/peer.o" \
    tests/pinned-owner-lane/OWN1-peer.c >"$tmp/peer.log" 2>&1 ||
    setup_error "the loopback peer fixture did not compile" "$(tail -n 30 "$tmp/peer.log")"
  bounded_build lake env lean --load-dynlib="$loader_so" --stdin -c "$tmp/caller.c" \
    <tests/pinned-spawn-first-step-contract.lean >"$tmp/lean.log" 2>&1 ||
    setup_error "the scenario caller did not compile" "$(tail -n 60 "$tmp/lean.log")"
  [ -s "$tmp/caller.c" ] || setup_error "the scenario caller produced no C output"
  bounded_build lake env leanc -o "$tmp/pinnedSpawnFirstStep" "$tmp/caller.c" "$tmp/peer.o" \
    "@$link_dir" >"$tmp/link.log" 2>&1 ||
    setup_error "the scenario caller did not link" "$(tail -n 40 "$tmp/link.log")"
  [ -x "$tmp/pinnedSpawnFirstStep" ] || setup_error "the scenario caller was not produced"
  driver="$tmp/pinnedSpawnFirstStep"
}

run_caller() {
  local log="$tmp/caller.log" rc
  : >"$log"
  timeout "$watchdog" "$driver" "$scenario" >"$log" 2>&1
  rc=$?
  [ "$rc" -ne 124 ] || setup_error "the caller did not finish within ${watchdog}s" "$(tail -n 20 "$log")"
  [ "$rc" -eq 0 ] || setup_error "the caller exited $rc" "$(tail -n 20 "$log")"
  local count
  count="$(grep -c '^record:pinnedSpawnFirstStep|' "$log" || true)"
  [ "$count" -eq 1 ] ||
    setup_error "the caller did not produce exactly one record (found $count)" "$(tail -n 20 "$log")"
  local line
  line="$(grep '^record:pinnedSpawnFirstStep|' "$log" | head -1)"
  printf '%s' "$line"
}

require_field_value() {
  local line="$1" key="$2"
  local value
  value="$(field "$line" "$key")"
  [ -n "$value" ] || setup_error "record field '$key' is absent or empty" "record: $line"
}

check_shared_fields() {
  local line="$1" name="$2" owner marker
  require_field_value "$line" ownerTid
  require_field_value "$line" ownerWorker
  require_field_value "$line" markerWorker
  require_field_value "$line" targetResult
  require_field_value "$line" targetTid
  require_field_value "$line" controlResult
  require_field_value "$line" controlTid
  is_nat "$(field "$line" ownerTid)" ||
    setup_error "$name record field ownerTid is not decimal" "record: $line"
  owner="$(field "$line" ownerWorker)"
  marker="$(field "$line" markerWorker)"
  is_nat "$owner" || setup_error "$name record field ownerWorker is not decimal" "record: $line"
  is_nat "$marker" || setup_error "$name record field markerWorker is not decimal" "record: $line"
  [ "$owner" = "0" ] || [ "$owner" = "1" ] ||
    setup_error "$name ownerWorker is '$owner', not a worker of the two-worker executor" "record: $line"
  [ "$marker" = "0" ] || [ "$marker" = "1" ] ||
    setup_error "$name markerWorker is '$marker', not a worker of the two-worker executor" "record: $line"
  [ "$marker" != "$owner" ] ||
    setup_error "$name marker ran on the owner worker $owner; the sibling carrier mechanism was not staged" \
      "record: $line"
  case "$(field "$line" targetTid)" in
    none) ;;
    *)
      is_nat "$(field "$line" targetTid)" ||
        setup_error "$name record field targetTid is not decimal or none" "record: $line" ;;
  esac
  case "$(field "$line" controlTid)" in
    none) ;;
    *)
      is_nat "$(field "$line" controlTid)" ||
        setup_error "$name record field controlTid is not decimal or none" "record: $line" ;;
  esac
}

check_shared_scenario() {
  local line="$1" name="$2"
  check_shared_fields "$line" "$name"
  local owner controlTid controlResult targetResult targetTid
  owner="$(field "$line" ownerTid)"
  controlResult="$(field "$line" controlResult)"
  controlTid="$(field "$line" controlTid)"
  targetResult="$(field "$line" targetResult)"
  targetTid="$(field "$line" targetTid)"
  # Same-run affirmative control: a child that stays in the owner's LIFO slot on the base route (and on the
  # owner's pinned lane on the fixed route) performs the owner-only action and records the owner thread.
  [ "$controlResult" = "control=ok" ] ||
    assertion_failed "the control child did not complete its owner-only action" \
      "controlResult=$controlResult" "record: $line"
  [ "$controlTid" = "$owner" ] ||
    assertion_failed "the control child ran on thread '${controlTid}', not the owner thread '${owner}'" \
      "record: $line"
  # The target child's first step must run on the owner lane, not on the sibling that stole its route item.
  [ "$targetResult" = "target=ok" ] ||
    assertion_failed "the target child's first step was not run on the connection owner lane" \
      "targetResult=$targetResult" "record: $line"
  [ "$targetTid" = "$owner" ] ||
    assertion_failed "the target child ran on thread '${targetTid}', not the owner thread '${owner}'" \
      "record: $line"
  case "$name" in
    PS2)
      [ "$(field "$line" connectExit)" = "done" ] ||
        assertion_failed "connectPinned did not report a clean done exit" \
          "connectExit=$(field "$line" connectExit)" "record: $line" ;;
    PS3)
      [ "$(field "$line" entrySettlement)" = "completed" ] ||
        assertion_failed "Pinned.start's entry did not complete" \
          "entrySettlement=$(field "$line" entrySettlement)" "record: $line" ;;
  esac
  printf 'pinned-spawn-first-step-contract|%s|ownerWorker=%s|markerWorker=%s|targetResult=%s|targetTid=%s|controlResult=%s|controlTid=%s\n' \
    "$name" "$(field "$line" ownerWorker)" "$(field "$line" markerWorker)" \
    "$targetResult" "$targetTid" "$controlResult" "$controlTid"
}

check_ps4() {
  local line="$1"
  require_field_value "$line" controlResult
  require_field_value "$line" closedCause
  require_field_value "$line" postStopSpawn
  require_field_value "$line" postStopKind
  require_field_value "$line" postStopMessage
  local control closed spawn kind message
  control="$(field "$line" controlResult)"
  closed="$(field "$line" closedCause)"
  spawn="$(field "$line" postStopSpawn)"
  kind="$(field "$line" postStopKind)"
  message="$(field "$line" postStopMessage)"
  # Same-run affirmative detector control: the spawn/await pair succeeds while admission is open.
  [ "$control" = "ok:7" ] ||
    assertion_failed "the live spawn/await control did not return its child value" \
      "controlResult=$control" "record: $line"
  case "$closed" in
    caught:userError:*) ;;
    *)
      assertion_failed "the stopped executor did not settle the awaited leaf with a typed error" \
        "closedCause=$closed" "record: $line" ;;
  esac
  # After the executor stop closes pinned-lane admission, Pinned.spawn must fail through the pinned error
  # channel with a typed userError naming Pinned.spawn before returning any handle.
  [ "$spawn" = "error" ] ||
    assertion_failed "Pinned.spawn returned a handle after the executor stopped admitting pinned work" \
      "postStopMessage=$message" "record: $line"
  [ "$kind" = "userError" ] ||
    assertion_failed "the post-stop Pinned.spawn failure was not IO.Error.userError (kind=$kind)" \
      "postStopMessage=$message" "record: $line"
  case "$message" in
    *Pinned.spawn*)
      ;;
    *)
      assertion_failed "the post-stop Pinned.spawn failure does not name Pinned.spawn" \
        "postStopMessage=$message" "record: $line" ;;
  esac
  printf 'pinned-spawn-first-step-contract|PS4|controlResult=%s|closedCause=%s|postStopSpawn=%s|postStopKind=%s\n' \
    "$control" "$closed" "$spawn" "$kind"
}

build_driver

record="$(run_caller)"
case "$scenario" in
  PS1 | PS2 | PS3) check_shared_scenario "$record" "$scenario" ;;
  PS4) check_ps4 "$record" ;;
esac
