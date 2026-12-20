#!/usr/bin/env bash
#
# Native sync core contract checks. See tests/native-sync-contract.md.
#
# The selected scenario compiles the fixture under tests/native-sync against a temporary -DNATIVE_SYNC_TEST
# build of leanin-core/c/sync_core.c, runs it, and checks its records together with the production archive's exported
# symbols and absence of test-only probe symbols. NS4 compiles the public-surface consumer and probes the
# narrowed representation names against the selected Sync build. The stress selector runs the public
# Task.Sync stress fixture against the production archive. NS6 is a literal documentation check over the
# three documentation pages with a same-run positive-control detector. The base-archive mode reads an isolated
# source archive without building in the repository and records the absent native sync boundary with a
# same-detector positive control, and for NS4 compiles a base-Sync build in a temporary output directory and
# records the negative probes that still resolve.
#
# Usage, from the repository root:
#   nix develop -c bash tests/native-sync-contract.sh NS1
#   nix develop -c bash tests/native-sync-contract.sh NS2
#   nix develop -c bash tests/native-sync-contract.sh NS3
#   nix develop -c bash tests/native-sync-contract.sh NS4
#   nix develop -c bash tests/native-sync-contract.sh NS6
#   nix develop -c bash tests/native-sync-contract.sh stress
#   nix develop -c bash tests/native-sync-contract.sh NS1 --base-root /absolute/base/archive
#   nix develop -c bash tests/native-sync-contract.sh NS2 --base-root /absolute/base/archive
#   nix develop -c bash tests/native-sync-contract.sh NS3 --base-root /absolute/base/archive
#   nix develop -c bash tests/native-sync-contract.sh NS4 --base-root /absolute/base/archive
#   nix develop -c bash tests/native-sync-contract.sh NS6 --base-root /absolute/base/archive
#
# Exit 2 is a setup failure: a build, compile, link, symbol probe or control failed, the fixture exited
# without producing its records, the base archive is missing or the invocation is malformed. Exit 1 is a
# scenario's own assertion failing. Exit 0 is every assertion of the selected scenario holding.

set -uo pipefail

setup_error() {
  printf 'native-sync-contract: SETUP ERROR: %s\n' "$1" >&2
  shift
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 2
}

assertion_failed() {
  printf 'native-sync-contract: %s assertion failed: %s\n' "$scenario" "$1" >&2
  shift
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 1
}

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)" ||
  setup_error "cannot locate the repository root"
cd "$repo_root" || setup_error "cannot enter $repo_root"

scenario="${1:-}"
shift || true
base_root=""
while [ "$#" -gt 0 ]; do
  case "$1" in
  --base-root)
    shift
    [ "$#" -gt 0 ] || setup_error "--base-root requires an archive path"
    base_root="$1"
    ;;
  *)
    setup_error "unexpected argument: $1"
    ;;
  esac
  shift
done

case "$scenario" in
NS1 | NS2 | NS3 | NS4 | NS6 | stress) ;;
*) setup_error "usage: nix develop -c bash tests/native-sync-contract.sh NS1|NS2|NS3|NS4|NS6|stress [--base-root <absolute path>]" ;;
esac

readonly watchdog="${LEANIN_NATIVE_SYNC_WATCHDOG:-300}"
readonly build_watchdog="${LEANIN_NATIVE_SYNC_BUILD_WATCHDOG:-1800}"

# field <record> <key> — the single nonempty `key=value` member of a `|`-separated record.
field() {
  local rec="$1" key="$2" tok n=0 val=""
  while IFS= read -r tok; do
    case "$tok" in
    "$key="*)
      n=$((n + 1))
      val="${tok#"$key="}"
      ;;
    esac
  done < <(printf '%s\n' "$rec" | tr '|' '\n')
  [ "$n" -eq 1 ] && [ -n "$val" ] || return 1
  printf '%s' "$val"
}

is_nat() {
  case "$1" in
  '' | *[!0-9]*) return 1 ;;
  *) return 0 ;;
  esac
}

assert_field() {
  local rec="$1" key="$2" want="$3" got
  got="$(field "$rec" "$key")" || setup_error "$scenario record has no single nonempty $key field" "record: [$rec]"
  [ "$got" = "$want" ] || assertion_failed "$key=$got, expected $want" "record: [$rec]"
}

assert_eq_fields() {
  local rec="$1" left="$2" right="$3" what="$4" l r
  l="$(field "$rec" "$left")" || setup_error "$scenario record has no single nonempty $left field" "record: [$rec]"
  r="$(field "$rec" "$right")" || setup_error "$scenario record has no single nonempty $right field" "record: [$rec]"
  [ "$l" = "$r" ] || assertion_failed "$what: $left=$l differs from $right=$r" "record: [$rec]"
}

assert_delta() {
  local rec="$1" afterKey="$2" beforeKey="$3" delta="$4" what="$5" before after
  before="$(field "$rec" "$beforeKey")" || setup_error "$scenario record has no single nonempty $beforeKey field" "record: [$rec]"
  after="$(field "$rec" "$afterKey")" || setup_error "$scenario record has no single nonempty $afterKey field" "record: [$rec]"
  is_nat "$before" || setup_error "$scenario record field '$beforeKey' is not decimal" "record: [$rec]"
  is_nat "$after" || setup_error "$scenario record field '$afterKey' is not decimal" "record: [$rec]"
  [ $((10#$after)) -eq $((10#$before + delta)) ] ||
    assertion_failed "$what: $afterKey=$after, expected $beforeKey=$before + $delta" "record: [$rec]"
}

assert_le() {
  local rec="$1" key="$2" bound="$3" got
  got="$(field "$rec" "$key")" || setup_error "$scenario record has no single nonempty $key field" "record: [$rec]"
  is_nat "$got" || setup_error "$scenario record field '$key' is not decimal" "record: [$rec]"
  [ "$got" -le "$bound" ] || assertion_failed "$key=$got, expected at most $bound" "record: [$rec]"
}

require_nat() {
  local rec="$1" key="$2" got
  got="$(field "$rec" "$key")" || setup_error "$scenario record has no single nonempty $key field" "record: [$rec]"
  is_nat "$got" || setup_error "$scenario record field '$key' is not decimal" "record: [$rec]"
}

assert_csv_set() {
  local rec="$1" key="$2" expected="$3" got got_sorted want_sorted
  got="$(field "$rec" "$key")" || setup_error "$scenario record has no single nonempty $key field" "record: [$rec]"
  got_sorted="$(printf '%s' "$got" | tr ',' '\n' | sort | paste -sd, -)"
  want_sorted="$(printf '%s' "$expected" | tr ' ' '\n' | sort | paste -sd, -)"
  [ "$got_sorted" = "$want_sorted" ] ||
    assertion_failed "$key=[$got], expected the same set as [$expected]" "record: [$rec]"
}

case_row() {
  local prefix="$1" case_name="$2" found n
  found="$(grep -E "^${prefix}\\|case=${case_name}\\|" "$out" || true)"
  if [ -z "$found" ]; then
    setup_error "$scenario produced no record for case $case_name" "fixture output: $(tail -n 20 "$out")"
  fi
  n="$(printf '%s\n' "$found" | grep -c '^' || true)"
  [ "$n" -eq 1 ] || setup_error "$scenario produced $n records for case $case_name, expected 1"
  printf '%s' "$found"
}

tmp="$(mktemp -d)" || setup_error "cannot create a temporary directory"
caller_pid=""
trap 'if [ -n "$caller_pid" ] && kill -0 "$caller_pid" 2>/dev/null; then kill "$caller_pid" 2>/dev/null || true; wait "$caller_pid" 2>/dev/null || true; fi; rm -rf "$tmp"' EXIT

# =====================================================================================================
# Base archive observation: absent native sync boundary with a same-detector control
# =====================================================================================================

run_base_observation() {
  local base="$1" scratch="$tmp/base"
  [ -n "$base" ] || setup_error "--base-root requires an absolute archive path"
  case "$base" in
  /*) ;;
  *) setup_error "--base-root must be an absolute path: $base" ;;
  esac
  [ -d "$base" ] || setup_error "base archive directory is missing: $base"
  [ -f "$base/LeanIn/Task/Sync.lean" ] || setup_error "base archive has no LeanIn/Task/Sync.lean: $base"
  [ -f "$base/lakefile.lean" ] || setup_error "base archive has no lakefile.lean: $base"
  mkdir -p "$scratch" || setup_error "cannot create the base observation scratch directory"

  local sync_core_present=0
  [ -f "$base/c/sync_core.c" ] && sync_core_present=1

  count_in_base() {
    local pat="$1"
    grep -rF -- "$pat" "$base/c" "$base/LeanIn" "$base/lakefile.lean" 2>/dev/null | wc -l | tr -d ' '
  }

  local np_chan_new np_node_new np_park_send np_park_recv np_cancel np_attach np_test
  local sync_core_name sync_core_file chan_core
  local np_sem_new np_sem_release np_sem_park np_sem_cancel np_sem_attach np_sem_try
  local np_test_sem sem_core
  np_chan_new="$(count_in_base 'np_sync_chan_new')"
  np_node_new="$(count_in_base 'np_sync_node_new')"
  np_park_send="$(count_in_base 'np_sync_chan_park_send_locked')"
  np_park_recv="$(count_in_base 'np_sync_chan_park_recv_locked')"
  np_cancel="$(count_in_base 'np_sync_chan_cancel_node')"
  np_attach="$(count_in_base 'np_sync_chan_attach_node')"
  np_test="$(count_in_base 'np_sync_test_')"
  np_sem_new="$(count_in_base 'np_sync_sem_new')"
  np_sem_release="$(count_in_base 'np_sync_sem_release')"
  np_sem_park="$(count_in_base 'np_sync_sem_park_locked')"
  np_sem_cancel="$(count_in_base 'np_sync_sem_cancel_node')"
  np_sem_attach="$(count_in_base 'np_sync_sem_attach_node')"
  np_sem_try="$(count_in_base 'np_sync_sem_try_acquire')"
  np_test_sem="$(count_in_base 'np_sync_test_sem_')"
  sem_core="$(count_in_base 'SemCore')"
  sync_core_name="$(count_in_base 'SyncCore')"
  sync_core_file="$(count_in_base 'sync_core.c')"
  chan_core="$(count_in_base 'ChanCore')"
  local base_sync_lean="$base/LeanIn/Task/Sync.lean"
  local base_std_mutex base_chan_state base_sem_state base_sem_std_mutex
  base_std_mutex="$(grep -cF -- 'Std.Mutex' "$base_sync_lean" || true)"
  base_chan_state="$(grep -cF -- 'ChanState' "$base_sync_lean" || true)"
  base_sem_state="$(grep -cF -- 'SemState' "$base_sync_lean" || true)"
  base_sem_std_mutex="$(grep -cF -- 'Std.Mutex SemState' "$base_sync_lean" || true)"

  local fixture="$repo_root/tests/native-sync/fixture.lean"
  if [ "$scenario" = NS3 ]; then
    fixture="$repo_root/tests/native-sync/ns3.lean"
  fi
  [ -f "$fixture" ] || setup_error "fixture declarations are absent: $fixture"
  local -a sync_exts=()
  local sym
  while IFS= read -r sym; do
    [ -n "$sym" ] && sync_exts+=("$sym")
  done < <(sed -n 's/.*@\[extern "\(np_sync_[^"]*\)"\].*/\1/p' "$fixture" | sort -u)
  [ "${#sync_exts[@]}" -gt 0 ] || setup_error "no np_sync extern declarations found in $fixture"
  local fixture_source_matches=0 count
  for sym in "${sync_exts[@]}"; do
    count="$(count_in_base "$sym")"
    fixture_source_matches=$((fixture_source_matches + count))
  done

  # Compile every native C source in the base archive into a local archive for the symbol detector.
  local inc
  inc="$(lean --print-prefix)/include" || setup_error "lean --print-prefix failed"
  local -a objs=()
  local src obj base_src
  for src in "$base"/c/*.c; do
    [ -f "$src" ] || continue
    base_src="$(basename "$src")"
    obj="$scratch/${base_src%.c}.o"
    timeout 300 "${CC:-cc}" -c -O2 -fPIC -I"$inc" -o "$obj" "$src" \
      >"$scratch/compile-$base_src.log" 2>&1 ||
      setup_error "base native source failed to compile: $src" "$(tail -n 20 "$scratch/compile-$base_src.log")"
    objs+=("$obj")
  done
  [ "${#objs[@]}" -gt 0 ] || setup_error "base archive has no native C sources under $base/c"
  ar rcs "$scratch/base_native.a" "${objs[@]}" >"$scratch/ar.log" 2>&1 ||
    setup_error "could not archive the base native objects" "$(tail -n 20 "$scratch/ar.log")"

  local base_symbols synced_defined sem_defined pinned_defined lane_defined
  base_symbols="$(nm --defined-only "$scratch/base_native.a" 2>/dev/null)" ||
    setup_error "nm could not read the base native archive"
  synced_defined="$(printf '%s\n' "$base_symbols" |
    grep -Ec ' (T|t) (np_sync_chan_new|np_sync_node_new|np_sync_chan_park_send_locked|np_sync_chan_park_recv_locked|np_sync_chan_cancel_node|np_sync_chan_attach_node|np_sync_test_)' || true)"
  sem_defined="$(printf '%s\n' "$base_symbols" |
    grep -Ec ' (T|t) (np_sync_sem_|np_sync_test_sem_)' || true)"
  pinned_defined="$(printf '%s\n' "$base_symbols" | grep -cE ' (T|t) np_pinned_cell_new$' || true)"
  lane_defined="$(printf '%s\n' "$base_symbols" | grep -cE ' (T|t) np_lane_slot_new$' || true)"

  # Absence evidence: the fixture's own np_sync externs cannot be resolved by a link probe against the base archive.
  local -a probe_lines=()
  local idx=0
  {
    printf 'module\n\nimport Std\n\n'
    idx=0
    for sym in "${sync_exts[@]}"; do
      printf '@[extern "%s"] opaque syncExt%d : IO Unit\n' "$sym" "$idx"
      idx=$((idx + 1))
    done
    printf '\npublic def main : IO UInt32 := do\n'
    local j
    for ((j = 0; j < idx; j++)); do
      printf '  let _ ← syncExt%d\n' "$j"
    done
    printf '  return 0\n'
  } >"$scratch/absence.lean"
  timeout "$build_watchdog" lake env lean --stdin -c "$scratch/absence.c" <"$scratch/absence.lean" \
    >"$scratch/absence-lean.log" 2>&1 ||
    setup_error "the base fixture extern probe did not compile" "$(tail -n 20 "$scratch/absence-lean.log")"
  local absence_link_rc=0
  timeout 300 lake env leanc -o "$scratch/absence_probe" "$scratch/absence.c" "$scratch/base_native.a" -luv \
    >"$scratch/absence-link.log" 2>&1
  absence_link_rc=$?
  [ "$absence_link_rc" -ne 124 ] ||
    setup_error "the base fixture extern link probe did not finish before its bound"
  local probe_refused=0
  if [ "$absence_link_rc" -ne 0 ]; then
    if grep -Eq 'undefined (reference|symbol)' "$scratch/absence-link.log" &&
      grep -q 'np_sync_' "$scratch/absence-link.log"; then
      probe_refused=1
    else
      setup_error "the base fixture extern link probe failed for a reason other than missing np_sync symbols" \
        "$(tail -n 20 "$scratch/absence-link.log")"
    fi
  fi

  # Detector-validity control: the same archive symbol detector and link probe resolve an existing native symbol.
  {
    printf 'module\n\nimport Std\n\n'
    printf 'opaque Pin : Type\nopaque Lane : Type\n\n'
    printf '@[extern "np_pinned_cell_new"] opaque pin : IO Pin\n'
    printf '@[extern "np_lane_slot_new"] opaque lane : UInt64 -> IO Lane\n\n'
    printf 'public def main : IO UInt32 := do\n  let _ ← pin\n  let _ ← lane 1\n  return 0\n'
  } >"$scratch/control.lean"
  timeout "$build_watchdog" lake env lean --stdin -c "$scratch/control.c" <"$scratch/control.lean" \
    >"$scratch/control-lean.log" 2>&1 ||
    setup_error "the base detector-validity control did not compile" "$(tail -n 20 "$scratch/control-lean.log")"
  timeout 300 lake env leanc -o "$scratch/control_probe" "$scratch/control.c" "$scratch/base_native.a" -luv \
    >"$scratch/control-link.log" 2>&1 ||
    setup_error "the base detector-validity control did not link against the base archive" \
      "$(tail -n 20 "$scratch/control-link.log")"

  local probe_refused_text=0
  [ "$probe_refused" -eq 1 ] && probe_refused_text=1

  if [ "$sync_core_present" -ne 0 ]; then
    assertion_failed "base archive contains c/sync_core.c; the native sync boundary is not absent"
  fi
  local pair
  for pair in "npSyncChanNewMatches=$np_chan_new" "npSyncNodeNewMatches=$np_node_new" \
    "npSyncParkSendMatches=$np_park_send" "npSyncParkRecvMatches=$np_park_recv" \
    "npSyncCancelMatches=$np_cancel" "npSyncAttachMatches=$np_attach" \
    "npSyncTestMatches=$np_test" "syncCoreNameMatches=$sync_core_name" \
    "syncCoreFileMatches=$sync_core_file" "chanCoreMatches=$chan_core" \
    "fixtureExternSourceMatches=$fixture_source_matches" \
    "archiveSyncSymbolMatches=$synced_defined"; do
    [ "${pair#*=}" -eq 0 ] || assertion_failed "base absence detector found ${pair}"
  done
  if [ "$scenario" = NS3 ]; then
    for pair in "npSyncSemNewMatches=$np_sem_new" "npSyncSemReleaseMatches=$np_sem_release" \
      "npSyncSemParkMatches=$np_sem_park" "npSyncSemCancelMatches=$np_sem_cancel" \
      "npSyncSemAttachMatches=$np_sem_attach" \
      "npSyncSemTryAcquireMatches=$np_sem_try" "npSyncTestSemMatches=$np_test_sem" \
      "semCoreMatches=$sem_core" "archiveSemSymbolMatches=$sem_defined"; do
      [ "${pair#*=}" -eq 0 ] || assertion_failed "base absence detector found ${pair}"
    done
    [ "$base_sem_state" -gt 0 ] && [ "$base_sem_std_mutex" -gt 0 ] ||
      setup_error "the base Semaphore representation check found no Std.Mutex SemState in $base_sync_lean"
  fi
  [ "$probe_refused" -eq 1 ] ||
    assertion_failed "the fixture extern link probe resolved np_sync symbols in the base archive"
  [ "$pinned_defined" -gt 0 ] || setup_error "the same detector did not resolve np_pinned_cell_new in the base archive"
  [ "$lane_defined" -gt 0 ] || setup_error "the same detector did not resolve np_lane_slot_new in the base archive"
  [ "$base_std_mutex" -gt 0 ] && [ "$base_chan_state" -gt 0 ] ||
    setup_error "the base Channel representation check found no Std.Mutex/ChanState in $base_sync_lean"

  if [ "$scenario" = NS3 ]; then
    printf 'ns-base|role=absence-evidence|baseRoot=%s|scenario=%s|syncCoreSourcePresent=%s|npSyncChanNewMatches=%s|npSyncNodeNewMatches=%s|npSyncParkSendMatches=%s|npSyncParkRecvMatches=%s|npSyncCancelMatches=%s|npSyncAttachMatches=%s|npSyncTestMatches=%s|syncCoreNameMatches=%s|syncCoreFileMatches=%s|chanCoreMatches=%s|npSyncSemNewMatches=%s|npSyncSemReleaseMatches=%s|npSyncSemParkMatches=%s|npSyncSemCancelMatches=%s|npSyncSemAttachMatches=%s|npSyncSemTryAcquireMatches=%s|npSyncTestSemMatches=%s|semCoreMatches=%s|fixtureExternSymbols=%s|fixtureExternSourceMatches=%s|archiveSyncSymbolMatches=%s|archiveSemSymbolMatches=%s|fixtureExternProbeRefused=%s|done=1\n' \
      "$base" "$scenario" "$sync_core_present" "$np_chan_new" "$np_node_new" "$np_park_send" "$np_park_recv" \
      "$np_cancel" "$np_attach" "$np_test" "$sync_core_name" "$sync_core_file" "$chan_core" \
      "$np_sem_new" "$np_sem_release" "$np_sem_park" "$np_sem_cancel" "$np_sem_attach" "$np_sem_try" \
      "$np_test_sem" "$sem_core" "${#sync_exts[@]}" "$fixture_source_matches" "$synced_defined" \
      "$sem_defined" "$probe_refused_text"
    printf 'ns-base|role=equivalent-exposure-check|baseRoot=%s|baseChannelStdMutexMatches=%s|baseChannelChanStateMatches=%s|baseSemaphoreStdMutexSemStateMatches=%s|baseSemaphoreSemStateMatches=%s|syncCoreNameMatches=%s|syncCoreFileMatches=%s|chanCoreMatches=%s|semCoreMatches=%s|done=1\n' \
      "$base" "$base_std_mutex" "$base_chan_state" "$base_sem_std_mutex" "$base_sem_state" \
      "$sync_core_name" "$sync_core_file" "$chan_core" "$sem_core"
  else
    printf 'ns-base|role=absence-evidence|baseRoot=%s|scenario=%s|syncCoreSourcePresent=%s|npSyncChanNewMatches=%s|npSyncNodeNewMatches=%s|npSyncParkSendMatches=%s|npSyncParkRecvMatches=%s|npSyncCancelMatches=%s|npSyncAttachMatches=%s|npSyncTestMatches=%s|syncCoreNameMatches=%s|syncCoreFileMatches=%s|chanCoreMatches=%s|fixtureExternSymbols=%s|fixtureExternSourceMatches=%s|archiveSyncSymbolMatches=%s|fixtureExternProbeRefused=%s|done=1\n' \
      "$base" "$scenario" "$sync_core_present" "$np_chan_new" "$np_node_new" "$np_park_send" "$np_park_recv" \
      "$np_cancel" "$np_attach" "$np_test" "$sync_core_name" "$sync_core_file" "$chan_core" \
      "${#sync_exts[@]}" "$fixture_source_matches" "$synced_defined" "$probe_refused_text"
    printf 'ns-base|role=equivalent-exposure-check|baseRoot=%s|baseChannelStdMutexMatches=%s|baseChannelChanStateMatches=%s|syncCoreNameMatches=%s|syncCoreFileMatches=%s|chanCoreMatches=%s|done=1\n' \
      "$base" "$base_std_mutex" "$base_chan_state" "$sync_core_name" "$sync_core_file" "$chan_core"
  fi
  printf 'ns-base|role=detector-validity-control|baseRoot=%s|npPinnedCellNewInArchive=%s|npLaneSlotNewInArchive=%s|controlProbeLinked=1|done=1\n' \
    "$base" "$pinned_defined" "$lane_defined"
}

# =====================================================================================================
# NS6: native sync trusted-base documentation records
# =====================================================================================================

run_ns6() {
  local root="$1" mode="green" path
  if [ -n "$root" ]; then
    mode="base"
    case "$root" in
    /*) ;;
    *) setup_error "--base-root must be an absolute path: $root" ;;
    esac
    [ -d "$root" ] || setup_error "base archive directory is missing: $root"
  fi

  doc_path() {
    if [ "$mode" = base ]; then printf '%s' "$root/$1"; else printf '%s' "$repo_root/$1"; fi
  }

  local -a doc_files=(docs/decisions.md docs/primitive-theory.md docs/proof-strategy.md)
  local f
  for f in "${doc_files[@]}"; do
    path="$(doc_path "$f")"
    [ -f "$path" ] || setup_error "the documentation page is absent: $path"
  done

  local control_total=0 control_matched=0 marker_total=0 marker_matched=0
  local -a missing=()
  local entry file marker literal matched
  local -a control_specs=(
    'docs/decisions.md|d14-heading|### D14 — The sync primitives are the task layer'
    'docs/primitive-theory.md|w6-d14-record|No change from the sync primitives (W6, D14).'
    'docs/proof-strategy.md|w6-d14-record|sync primitives change the TCB in no way (D14).'
    'docs/proof-strategy.md|pinned-cell-path|c/pinned_cell.c'
  )
  for entry in "${control_specs[@]}"; do
    file="${entry%%|*}"
    entry="${entry#*|}"
    marker="${entry%%|*}"
    literal="${entry#*|}"
    control_total=$((control_total + 1))
    matched=0
    if grep -Fq -- "$literal" "$(doc_path "$file")"; then
      matched=1
      control_matched=$((control_matched + 1))
    fi
    printf 'ns6|role=detector-control|mode=%s|file=%s|marker=%s|matched=%s|done=1\n' \
      "$mode" "$file" "$marker" "$matched"
  done
  [ "$control_matched" -eq "$control_total" ] ||
    setup_error "the NS6 detector-validity control did not match the base documentation text" \
      "matched $control_matched of $control_total control markers"

  local -a required_specs=(
    'docs/decisions.md|d36-heading|### D36 — The Task.Sync hot state and waiter storage are a native C core behind private externs; public operations stay in Lean.'
    'docs/decisions.md|sync-core-file|leanin-core/c/sync_core.c'
    'docs/decisions.md|np-sync-chan-family|np_sync_chan_*'
    'docs/decisions.md|np-sync-sem-family|np_sync_sem_*'
    'docs/decisions.md|np-sync-node-family|np_sync_node_*'
    'docs/decisions.md|pthread-mutex|pthread_mutex_t'
    'docs/decisions.md|c11-atomics|C11 `_Atomic`'
    'docs/decisions.md|lean-mark-mt|lean_mark_mt'
    'docs/decisions.md|d14-supersession|Historical note, superseded for the native core (D36).'
    'docs/decisions.md|w6-history-retained|records the Lean-only `Std.Mutex`/list mechanism as it stood at W6 and is retained as that history'
    'docs/decisions.md|control-ns1|NS1 (native channel ABI'
    'docs/decisions.md|control-ns4|NS4 (compile-only public surface preservation'
    'docs/decisions.md|control-stress|`stress` (public multi-carrier channel/semaphore/mutex contention'
    'docs/decisions.md|limits|**Limits.**'
    'docs/primitive-theory.md|native-sync-section|## Native sync core'
    'docs/primitive-theory.md|sync-core-file|leanin-core/c/sync_core.c'
    'docs/primitive-theory.md|np-sync-chan-family|np_sync_chan_*'
    'docs/primitive-theory.md|np-sync-sem-family|np_sync_sem_*'
    'docs/primitive-theory.md|np-sync-node-family|np_sync_node_*'
    'docs/primitive-theory.md|pthread-mutex|pthread_mutex_t'
    'docs/primitive-theory.md|c11-atomics|C11 atomics'
    'docs/primitive-theory.md|lean-mark-mt|lean_mark_mt'
    'docs/primitive-theory.md|d36-supersession|Superseded for the native core (D36).'
    'docs/primitive-theory.md|w6-history-retained|remains the W6 historical record'
    'docs/primitive-theory.md|control-ns1|NS1–NS3'
    'docs/primitive-theory.md|control-ns4|NS4 is a compile-only'
    'docs/primitive-theory.md|control-stress|`stress` drives public multi-carrier contention'
    'docs/primitive-theory.md|no-new-axiom|No new Lean axiom or theorem is added'
    'docs/primitive-theory.md|limits|**Limits.**'
    'docs/proof-strategy.md|d36-trusted-row|**The native sync core adds one bounded trusted row (D36).**'
    'docs/proof-strategy.md|sync-core-file|leanin-core/c/sync_core.c'
    'docs/proof-strategy.md|np-sync-chan-family|np_sync_chan_*'
    'docs/proof-strategy.md|np-sync-sem-family|np_sync_sem_*'
    'docs/proof-strategy.md|np-sync-node-family|np_sync_node_*'
    'docs/proof-strategy.md|pthread-mutex|pthread_mutex_t'
    'docs/proof-strategy.md|c11-atomics|C11 `_Atomic`'
    'docs/proof-strategy.md|lean-mark-mt|lean_mark_mt'
    'docs/proof-strategy.md|control-ns1-ns4-stress|NS1–NS4 and `stress`'
    'docs/proof-strategy.md|not-proved-or-refined|not proved or refined'
  )
  for entry in "${required_specs[@]}"; do
    file="${entry%%|*}"
    entry="${entry#*|}"
    marker="${entry%%|*}"
    literal="${entry#*|}"
    marker_total=$((marker_total + 1))
    matched=0
    if grep -Fq -- "$literal" "$(doc_path "$file")"; then
      matched=1
      marker_matched=$((marker_matched + 1))
    else
      missing+=("$file:$marker")
    fi
    printf 'ns6|role=required-marker|mode=%s|file=%s|marker=%s|matched=%s|done=1\n' \
      "$mode" "$file" "$marker" "$matched"
  done

  local missing_text="none"
  if [ "${#missing[@]}" -gt 0 ]; then
    missing_text="$(printf '%s,' "${missing[@]}")"
    missing_text="${missing_text%,}"
  fi
  printf 'ns6|role=missing-marker-assertion|mode=%s|controlMatched=%s|controlTotal=%s|requiredMatched=%s|requiredTotal=%s|missing=%s|done=1\n' \
    "$mode" "$control_matched" "$control_total" "$marker_matched" "$marker_total" "$missing_text"
  if [ "${#missing[@]}" -gt 0 ]; then
    assertion_failed "required native sync markers are missing (${#missing[@]} of $marker_total)" \
      "missing: $missing_text" "${missing[@]}"
  fi
  printf 'native-sync-contract: NS6 assertions hold\n'
}

# =====================================================================================================
# NS4: public surface preservation and representation narrowing
# =====================================================================================================

run_ns4() {
  local base_arg="$1" mode="green"
  [[ -f tests/native-sync/ns4.lean ]] || setup_error "tests/native-sync/ns4.lean is absent"
  timeout "$build_watchdog" lake build LeanIn >"$tmp/ns4-build.log" 2>&1 ||
    setup_error "the LeanIn target did not build for NS4" "$(tail -n 40 "$tmp/ns4-build.log")"
  local base_lp selected_lp
  base_lp="$(lake env printenv LEAN_PATH 2>/dev/null)" ||
    setup_error "could not read LEAN_PATH from lake env"
  [ -n "$base_lp" ] || setup_error "lake env reported an empty LEAN_PATH"
  selected_lp="$base_lp"
  if [ -n "$base_arg" ]; then
    mode="base"
    case "$base_arg" in
    /*) ;;
    *) setup_error "--base-root must be an absolute path: $base_arg" ;;
    esac
    [ -d "$base_arg" ] || setup_error "base archive directory is missing: $base_arg"
    [ -f "$base_arg/LeanIn/Task/Sync.lean" ] || setup_error "base archive has no LeanIn/Task/Sync.lean: $base_arg"
    local base_out="$tmp/ns4-base-sync"
    mkdir -p "$base_out/root" || setup_error "cannot create the base-Sync build directory"
    cp -a .lake/build/lib/lean/. "$base_out/root/" ||
      setup_error "could not stage the upstream module build for NS4"
    rm -f "$base_out/root/LeanIn/Task/Sync.olean" ||
      setup_error "could not clear the staged Sync build for NS4"
    cp "$base_arg/LeanIn/Task/Sync.lean" "$base_out/root/LeanIn/Task/Sync.lean" ||
      setup_error "could not copy the base Sync source for NS4"
    LEAN_PATH="$base_out/root:$base_lp" timeout "$build_watchdog" lean \
      --root="$base_out/root" -o "$base_out/root/LeanIn/Task/Sync.olean" \
      "$base_out/root/LeanIn/Task/Sync.lean" >"$base_out/sync-compile.log" 2>&1 ||
      setup_error "the base-Sync build did not compile" "$(tail -n 30 "$base_out/sync-compile.log")"
    [ -f "$base_out/root/LeanIn/Task/Sync.olean" ] ||
      setup_error "the base-Sync build produced no Sync.olean"
    selected_lp="$base_out/root:$base_lp"
  fi

  cp tests/native-sync/ns4.lean "$tmp/ns4.lean" ||
    setup_error "could not stage the NS4 positive consumer"
  local pos_rc=0
  LEAN_PATH="$selected_lp" timeout "$build_watchdog" lean --root="$tmp" -c "$tmp/ns4.c" \
    "$tmp/ns4.lean" >"$tmp/ns4-positive.log" 2>&1 || pos_rc=$?
  if [ "$pos_rc" -ne 0 ]; then
    [ "$pos_rc" -eq 124 ] && setup_error "the NS4 positive consumer did not compile before its bound"
    printf 'ns4|role=positive-consumer|mode=%s|compiled=0|done=1\n' "$mode"
    assertion_failed "positive public-surface consumer failed to compile" \
      "$(tail -n 30 "$tmp/ns4-positive.log")"
  fi
  printf 'ns4|role=positive-consumer|mode=%s|compiled=1|done=1\n' "$mode"

  local -a probe_names=(
    Semaphore.state SemState Semaphore.mk Mutex.sem Mutex.mk
    Semaphore.core Mutex.core Channel.mk Channel.state Channel.cap ChanState
  )
  local -a probe_bodies=(
    'def probe (s : LeanIn.Task.Sync.Semaphore) := s.state'
    'def probe : Type := LeanIn.Task.Sync.SemState'
    'def probe := LeanIn.Task.Sync.Semaphore.mk'
    'def probe (m : LeanIn.Task.Sync.Mutex) := m.sem'
    'def probe := LeanIn.Task.Sync.Mutex.mk'
    'def probe (s : LeanIn.Task.Sync.Semaphore) := s.core'
    'def probe (m : LeanIn.Task.Sync.Mutex) := m.core'
    'def probe := LeanIn.Task.Sync.Channel.mk'
    'def probe (c : LeanIn.Task.Sync.Channel Nat) := c.state'
    'def probe (c : LeanIn.Task.Sync.Channel Nat) := c.cap'
    'def probe : Type := LeanIn.Task.Sync.ChanState'
  )
  local i name body safe rc resolved="" resolved_count=0 refused_count=0 total="${#probe_names[@]}"
  for ((i = 0; i < total; i++)); do
    name="${probe_names[$i]}"
    body="${probe_bodies[$i]}"
    safe="${name//./_}"
    printf 'module\n\npublic import LeanIn.Task.Sync\n\n%s\n' "$body" >"$tmp/probe-$safe.lean"
    rc=0
    LEAN_PATH="$selected_lp" timeout "$build_watchdog" lean --root="$tmp" "$tmp/probe-$safe.lean" \
      >"$tmp/probe-$safe.log" 2>&1 || rc=$?
    [ "$rc" -eq 124 ] && setup_error "the NS4 probe $name did not finish before its bound"
    if [ "$rc" -eq 0 ]; then
      resolved="$resolved $name"
      resolved_count=$((resolved_count + 1))
      printf 'ns4|role=representation-narrowing|mode=%s|probe=%s|outcome=resolved|done=1\n' \
        "$mode" "$name"
    else
      if grep -Eq 'error\(lean\.(unknownIdentifier|unknownConstant|invalidField)\)|is marked as private' \
        "$tmp/probe-$safe.log" && grep -qF -- "$name" "$tmp/probe-$safe.log"; then
        refused_count=$((refused_count + 1))
        printf 'ns4|role=representation-narrowing|mode=%s|probe=%s|outcome=refused|done=1\n' \
          "$mode" "$name"
      else
        setup_error "the NS4 probe $name failed for an unexpected reason" \
          "$(tail -n 20 "$tmp/probe-$safe.log")"
      fi
    fi
  done
  printf 'ns4|role=unavailable-name-assertion|mode=%s|probes=%d|resolved=%d|refused=%d|done=1\n' \
    "$mode" "$total" "$resolved_count" "$refused_count"
  if [ "$resolved_count" -ne 0 ]; then
    assertion_failed "representation internals remain available:${resolved}" "resolved probes:${resolved}"
  fi
  printf 'native-sync-contract: NS4 assertions hold\n'
}

if [ -n "$base_root" ]; then
  if [ "$scenario" = stress ]; then
    setup_error "the stress selector does not take --base-root"
  fi
  if [ "$scenario" = NS6 ]; then
    run_ns6 "$base_root"
    exit $?
  fi
  if [ "$scenario" = NS4 ]; then
    run_ns4 "$base_root"
    exit $?
  fi
  run_base_observation "$base_root"
  exit 0
fi
if [ "$scenario" = NS6 ]; then
  run_ns6 ""
  exit $?
fi
if [ "$scenario" = NS4 ]; then
  run_ns4 ""
  exit $?
fi

# =====================================================================================================
# Focused native fixture build and run
# =====================================================================================================

[[ -f lakefile.lean ]] || setup_error "lakefile.lean is absent"
[[ -f lake-manifest.json ]] || setup_error "lake-manifest.json is absent"
[[ -f LeanIn/Task/Sync.lean ]] || setup_error "LeanIn/Task/Sync.lean is absent"
[[ -f leanin-core/c/sync_core.c ]] || setup_error "leanin-core/c/sync_core.c is absent"
[[ -f tests/native-sync/fixture.lean ]] || setup_error "tests/native-sync/fixture.lean is absent"
[[ -f "tests/native-sync/$(printf '%s' "$scenario" | tr 'NS12' 'ns12').lean" ]] ||
  setup_error "the selected fixture file is absent"

case "$scenario" in
NS1)
  build_targets=(sync_core)
  ;;
NS2 | NS3 | stress)
  build_targets=(LeanIn:static lane_handoff_common pinned_cell netuv sync_core LeanIn.Runtime.AtomicUInt64:c.o.export @leanin-core/LeanInCore:static.export)
  ;;
esac

timeout "$build_watchdog" lake build "${build_targets[@]}" >"$tmp/build.log" 2>&1 ||
  setup_error "the required build targets did not build" "$(tail -n 40 "$tmp/build.log")"

check_production_archive() {
  local archive="$repo_root/leanin-core/.lake/build/lib/libsync_core.a"
  [ -f "$archive" ] || setup_error "production archive is absent: $archive" "run: nix develop -c lake build sync_core"
  local objects
  objects="$(ar t "$archive" 2>/dev/null)" || setup_error "ar could not read $archive"
  printf '%s\n' "$objects" | grep -qx 'sync_core.o' ||
    assertion_failed "production archive has no sync_core.o member" "members: $objects"
  local syms
  syms="$(nm --defined-only "$archive" 2>/dev/null)" || setup_error "nm could not read $archive"
  local -a required=(
    np_sync_chan_new np_sync_chan_destroy np_sync_chan_try_send np_sync_chan_try_recv
    np_sync_chan_close np_sync_chan_lock np_sync_chan_unlock np_sync_chan_send_ready_locked
    np_sync_chan_recv_ready_locked np_sync_chan_park_send_locked np_sync_chan_park_recv_locked
    np_sync_chan_attach_node np_sync_chan_cancel_node np_sync_node_new np_sync_node_destroy
  )
  if [ "$scenario" = NS3 ]; then
    required+=(
      np_sync_sem_new np_sync_sem_destroy np_sync_sem_try_acquire np_sync_sem_release
      np_sync_sem_lock np_sync_sem_unlock np_sync_sem_try_acquire_locked
      np_sync_sem_park_locked np_sync_sem_attach_node np_sync_sem_cancel_node
    )
  fi
  local -a missing=()
  local s
  for s in "${required[@]}"; do
    printf '%s\n' "$syms" | grep -Eq "[[:space:]]T $s$" || missing+=("$s")
  done
  [ "${#missing[@]}" -eq 0 ] ||
    assertion_failed "production archive lacks required symbols: ${missing[*]}"
  local test_syms
  test_syms="$(nm "$archive" 2>/dev/null | grep -cF 'np_sync_test_' || true)"
  [ "$test_syms" -eq 0 ] ||
    assertion_failed "production archive carries $test_syms np_sync_test_ symbol occurrence(s)"
  printf 'native-sync-contract: production archive %s object=sync_core.o requiredSymbols=%d missing=0 testSymbols=%s\n' \
    "$archive" "${#required[@]}" "$test_syms"
}

check_production_archive

inc="$(lean --print-prefix)/include" || setup_error "lean --print-prefix failed"
timeout 300 "${CC:-cc}" -c -O2 -fPIC -pthread -DNATIVE_SYNC_TEST -I"$inc" \
  -o "$tmp/sync_core_test.o" leanin-core/c/sync_core.c >"$tmp/sync-core-compile.log" 2>&1 ||
  setup_error "the test-native build of leanin-core/c/sync_core.c did not compile" "$(tail -n 30 "$tmp/sync-core-compile.log")"
[ -s "$tmp/sync_core_test.o" ] || setup_error "the test-native build produced no object"

cat >"$tmp/sentinel.c" <<'SENTINEL_C'
#include <lean/lean.h>

#include <pthread.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdlib.h>

typedef struct { uint64_t tag; } ns_sentinel_t;

static _Atomic(uint64_t) g_ns_sentinel_finalizers;
static lean_external_class *g_ns_sentinel_class;
static pthread_once_t g_ns_sentinel_once = PTHREAD_ONCE_INIT;

static void ns_sentinel_finalize(void *data) {
  atomic_fetch_add_explicit(&g_ns_sentinel_finalizers, 1, memory_order_relaxed);
  free(data);
}

static void ns_sentinel_foreach(void *data, b_lean_obj_arg fn) {
  (void)data;
  (void)fn;
}

static void init_ns_sentinel_class(void) {
  g_ns_sentinel_class = lean_register_external_class(ns_sentinel_finalize, ns_sentinel_foreach);
}

LEAN_EXPORT lean_object *ns_sentinel_new(uint64_t tag) {
  pthread_once(&g_ns_sentinel_once, init_ns_sentinel_class);
  ns_sentinel_t *p = (ns_sentinel_t *)malloc(sizeof(ns_sentinel_t));
  if (p == NULL)
    return lean_io_result_mk_error(lean_mk_io_user_error(lean_mk_string(
      "native-sync-contract: the fixture sentinel could not be allocated")));
  p->tag = tag;
  return lean_io_result_mk_ok(lean_alloc_external(g_ns_sentinel_class, p));
}

LEAN_EXPORT uint64_t ns_sentinel_tag(b_lean_obj_arg s) {
  return ((ns_sentinel_t *)lean_get_external_data(s))->tag;
}

LEAN_EXPORT uint64_t ns_sentinel_is_mt(b_lean_obj_arg s) {
  return lean_is_mt(s) ? 1 : 0;
}

LEAN_EXPORT uint64_t ns_sentinel_rc(b_lean_obj_arg s) {
  int rc = lean_internal_get_rc(s);
  return (uint64_t)(rc < 0 ? -rc : rc);
}

LEAN_EXPORT uint64_t ns_sentinel_finalized(void) {
  return atomic_load_explicit(&g_ns_sentinel_finalizers, memory_order_relaxed);
}

LEAN_EXPORT lean_object *ns_sentinel_reset(void) {
  atomic_store_explicit(&g_ns_sentinel_finalizers, 0, memory_order_relaxed);
  return lean_box(0);
}
SENTINEL_C
timeout 300 "${CC:-cc}" -c -O2 -fPIC -pthread -I"$inc" -o "$tmp/sentinel.o" "$tmp/sentinel.c" \
  >"$tmp/sentinel-compile.log" 2>&1 ||
  setup_error "the fixture sentinel shim did not compile" "$(tail -n 30 "$tmp/sentinel-compile.log")"
[ -s "$tmp/sentinel.o" ] || setup_error "the fixture sentinel shim produced no object"

a4_loader_so="$tmp/lp-atomic.so"
build_interpreter_loader() {
  local atomic_obj="$repo_root/.lake/build/ir/LeanIn/Runtime/AtomicUInt64.c.o.export"
  local netuv_lib="$repo_root/.lake/build/lib/libnetuv.a"
  [ -f "$atomic_obj" ] ||
    setup_error "missing interpreter object: $atomic_obj" "run: lake build LeanIn.Runtime.AtomicUInt64:c.o.export"
  [ -f "$netuv_lib" ] || setup_error "missing socket shim archive: $netuv_lib" "run: lake build netuv"
  timeout 300 "${CC:-cc}" -shared -fPIC -o "$a4_loader_so" "$atomic_obj" "$netuv_lib" -luv \
    >"$tmp/loader.log" 2>&1 ||
    setup_error "the fixture interpreter library did not build" "$(tail -n 20 "$tmp/loader.log")"
}

if [ "$scenario" = stress ]; then
  cp tests/native-sync/stress.lean "$tmp/stress.lean" ||
    setup_error "could not copy the stress fixture into the scratch directory"
  build_interpreter_loader
  LEAN_PATH="$tmp:${LEAN_PATH:-}" timeout "$build_watchdog" lake env lean --load-dynlib="$a4_loader_so" --root="$tmp" \
    -c "$tmp/stress.c" "$tmp/stress.lean" >"$tmp/stress-lean.log" 2>&1 ||
    setup_error "the stress fixture did not compile" "$(tail -n 40 "$tmp/stress-lean.log")"
    timeout 600 lake env leanc -o "$tmp/stress" "$tmp/stress.c" \
      -L .lake/build/lib -L leanin-core/.lake/build/lib .lake/build/lib/libleanin_LeanIn.a leanin-core/.lake/build/lib/libleanin_x2dcore_LeanInCore.a.export leanin-core/.lake/build/lib/libsync_core.a .lake/build/lib/liblane_handoff_common.a .lake/build/lib/libpinned_cell.a .lake/build/lib/libnetuv.a -luv -pthread \
    >"$tmp/stress-link.log" 2>&1 ||
    setup_error "the stress fixture did not link" "$(tail -n 30 "$tmp/stress-link.log")"
  fixture_exe="$tmp/stress"
else
  cp tests/native-sync/fixture.lean "tests/native-sync/$(printf '%s' "$scenario" | tr 'NS12' 'ns12').lean" "$tmp/" ||
    setup_error "could not copy the fixture sources into the scratch directory"

  LEAN_PATH="$tmp:${LEAN_PATH:-}" timeout "$build_watchdog" lake env lean --root="$tmp" \
    -o "$tmp/fixture.olean" "$tmp/fixture.lean" >"$tmp/fixture-olean.log" 2>&1 ||
    setup_error "the shared fixture module did not compile" "$(tail -n 30 "$tmp/fixture-olean.log")"
  LEAN_PATH="$tmp:${LEAN_PATH:-}" timeout "$build_watchdog" lake env lean --root="$tmp" \
    -c "$tmp/fixture.c" "$tmp/fixture.lean" >"$tmp/fixture-c.log" 2>&1 ||
    setup_error "the shared fixture module did not emit C" "$(tail -n 30 "$tmp/fixture-c.log")"

  if [ "$scenario" = NS2 ] || [ "$scenario" = NS3 ]; then
    build_interpreter_loader
    LEAN_PATH="$tmp:${LEAN_PATH:-}" timeout "$build_watchdog" lake env lean --load-dynlib="$a4_loader_so" --root="$tmp" \
      -c "$tmp/$scenario.c" "$tmp/$(printf '%s' "$scenario" | tr 'NS12' 'ns12').lean" \
      >"$tmp/$scenario-lean.log" 2>&1 ||
      setup_error "the $scenario fixture did not compile" "$(tail -n 40 "$tmp/$scenario-lean.log")"
      timeout 600 lake env leanc -o "$tmp/$scenario" "$tmp/$scenario.c" "$tmp/fixture.c" "$tmp/sync_core_test.o" "$tmp/sentinel.o" \
        -L .lake/build/lib .lake/build/lib/libleanin_LeanIn.a leanin-core/.lake/build/lib/libleanin_x2dcore_LeanInCore.a.export .lake/build/lib/liblane_handoff_common.a .lake/build/lib/libpinned_cell.a .lake/build/lib/libnetuv.a -luv -pthread \
      >"$tmp/$scenario-link.log" 2>&1 ||
      setup_error "the $scenario fixture did not link" "$(tail -n 30 "$tmp/$scenario-link.log")"
    fixture_exe="$tmp/$scenario"
  else
    LEAN_PATH="$tmp:${LEAN_PATH:-}" timeout "$build_watchdog" lake env lean --root="$tmp" \
      -c "$tmp/ns1.c" "$tmp/ns1.lean" >"$tmp/ns1-lean.log" 2>&1 ||
      setup_error "the NS1 fixture did not compile" "$(tail -n 40 "$tmp/ns1-lean.log")"
    timeout 600 lake env leanc -o "$tmp/ns1" "$tmp/ns1.c" "$tmp/fixture.c" "$tmp/sync_core_test.o" "$tmp/sentinel.o" -pthread \
      >"$tmp/ns1-link.log" 2>&1 ||
      setup_error "the NS1 fixture did not link" "$(tail -n 30 "$tmp/ns1-link.log")"
    fixture_exe="$tmp/ns1"
  fi
fi
[ -x "$fixture_exe" ] || setup_error "the selected fixture executable was not produced"

out="$tmp/$scenario.out"
: >"$out"
timeout "$watchdog" "$fixture_exe" >"$out" 2>&1 &
caller_pid=$!
wait "$caller_pid"
fixture_rc=$?
caller_pid=""
[ "$fixture_rc" -ne 124 ] ||
  setup_error "$scenario did not finish before the watchdog" "output: $(tail -n 30 "$out")"
[ "$fixture_rc" -eq 0 ] ||
  setup_error "$scenario fixture exited $fixture_rc" "output: $(tail -n 30 "$out")"

# =====================================================================================================
# Scenario record checks
# =====================================================================================================

check_ns1() {
  local rec

  rec="$(case_row ns1 class)"
  assert_field "$rec" chanClassReady 1
  assert_field "$rec" nodeClassReady 1
  assert_field "$rec" chanIsMt 1
  assert_field "$rec" nodeIsMt 1
  require_nat "$rec" nodeSeq

  rec="$(case_row ns1 new)"
  assert_field "$rec" zeroKind userError
  assert_field "$rec" zeroMentions 1
  assert_field "$rec" hugeUnbounded 1
  assert_field "$rec" hugeCapLow 0
  assert_field "$rec" hugeRingCap 8
  assert_field "$rec" hugeSize 0
  assert_field "$rec" hugeHead 0
  assert_field "$rec" hugeTail 0
  assert_field "$rec" hugeSend sentNoWake
  assert_field "$rec" hugeSizeAfter 1
  assert_field "$rec" cap5Low 5
  assert_field "$rec" cap5Ring 5
  assert_field "$rec" cap5Unbounded 0
  assert_field "$rec" cap1Low 1
  assert_field "$rec" cap1Ring 1
  assert_field "$rec" cap1Send sentNoWake
  assert_field "$rec" cap1Size 1
  assert_field "$rec" cap1Head 0
  assert_field "$rec" cap1Tail 0
  assert_field "$rec" cap1Full full
  assert_field "$rec" cap1Recv1 value:10
  assert_field "$rec" cap1Recv2 empty
  assert_field "$rec" cap1SizeAfter 0

  rec="$(case_row ns1 growth)"
  assert_field "$rec" capLow 12
  assert_field "$rec" initRing 8
  assert_field "$rec" initSize 0
  assert_field "$rec" initHead 0
  assert_field "$rec" initTail 0
  assert_field "$rec" after6Size 6
  assert_field "$rec" after6Head 0
  assert_field "$rec" after6Tail 6
  assert_field "$rec" after6Ring 8
  assert_field "$rec" drained1 value:1,value:2,value:3
  assert_field "$rec" afterDrainSize 3
  assert_field "$rec" afterDrainHead 3
  assert_field "$rec" afterDrainTail 6
  assert_field "$rec" afterDrainRing 8
  assert_field "$rec" after11Size 8
  assert_field "$rec" after11Head 3
  assert_field "$rec" after11Tail 3
  assert_field "$rec" after11Ring 8
  assert_field "$rec" send12 sentNoWake
  assert_field "$rec" after12Size 9
  assert_field "$rec" after12Head 0
  assert_field "$rec" after12Tail 9
  assert_field "$rec" after12Ring 12
  assert_field "$rec" after15Size 12
  assert_field "$rec" after15Head 0
  assert_field "$rec" after15Tail 0
  assert_field "$rec" after15Ring 12
  assert_field "$rec" after15CapLow 12
  assert_field "$rec" fullSend full
  assert_field "$rec" afterFullSize 12
  assert_field "$rec" afterFullHead 0
  assert_field "$rec" afterFullTail 0
  assert_field "$rec" afterFullRing 12
  assert_field "$rec" drainedAll value:4,value:5,value:6,value:7,value:8,value:9,value:10,value:11,value:12,value:13,value:14,value:15
  assert_field "$rec" afterAllSize 0
  assert_field "$rec" afterAllHead 0
  assert_field "$rec" afterAllTail 0
  assert_field "$rec" afterAllRing 12
  assert_field "$rec" emptyAfter empty

  rec="$(case_row ns1 ownership)"
  assert_field "$rec" acceptResult sentNoWake
  assert_field "$rec" acceptMtBefore 0
  assert_field "$rec" acceptMtAfter 1
  assert_field "$rec" acceptRcBefore 1
  assert_field "$rec" acceptRcAfter 2
  assert_field "$rec" acceptFinalBefore 0
  assert_field "$rec" acceptFinalAfter 0
  assert_field "$rec" fullResult full
  assert_field "$rec" fullMtBefore 0
  assert_field "$rec" fullMtAfter 0
  assert_field "$rec" fullRcBefore 1
  assert_field "$rec" fullRcAfter 1
  assert_field "$rec" fullFinalBefore 0
  assert_field "$rec" fullFinalAfter 1
  assert_field "$rec" recvResult valueNoWake
  assert_field "$rec" recvTag 1001
  assert_field "$rec" recvMt 1
  assert_field "$rec" recvRc 1
  assert_field "$rec" recvFinalBefore 1
  assert_field "$rec" recvFinalAfter 2
  assert_field "$rec" closeLen 0
  assert_field "$rec" closedResult closed
  assert_field "$rec" closedMtBefore 0
  assert_field "$rec" closedMtAfter 0
  assert_field "$rec" closedRcBefore 1
  assert_field "$rec" closedRcAfter 1
  assert_field "$rec" closedFinalBefore 2
  assert_field "$rec" closedFinalAfter 3

  rec="$(case_row ns1 closeDrain)"
  assert_field "$rec" close1Len 0
  assert_field "$rec" closedAfterClose 1
  assert_field "$rec" sizeAfterClose 2
  assert_field "$rec" headAfterClose 0
  assert_field "$rec" tailAfterClose 0
  assert_field "$rec" ringAfterClose 2
  assert_field "$rec" lateSend closed
  assert_field "$rec" drain1 value:11
  assert_field "$rec" drain2 value:22
  assert_field "$rec" drain3 closed
  assert_field "$rec" sizeAfterDrain 0
  assert_field "$rec" headAfterDrain 0
  assert_field "$rec" tailAfterDrain 0
  assert_field "$rec" ringAfterDrain 2
  assert_field "$rec" close2Len 0

  rec="$(case_row ns1 destroy)"
  assert_field "$rec" sentBeforeDestroy 0
  assert_field "$rec" sentAfterDestroy 3
  assert_field "$rec" sentAfterSecondDestroy 3
  assert_field "$rec" sentAfterShell 3
  assert_field "$rec" chanDestroyed 1
  assert_field "$rec" chanClosed 1
  assert_field "$rec" chanSize 0
  assert_field "$rec" chanHead 0
  assert_field "$rec" chanTail 0
  assert_field "$rec" chanRing 0
  assert_field "$rec" chanSenders 0
  assert_field "$rec" chanReceivers 0
  assert_field "$rec" nodeState 4
  assert_field "$rec" nodeLinked 0
  assert_field "$rec" nodeHasWaiter 0
  assert_field "$rec" nodeListKind 0
  assert_delta "$rec" chanFinalizersAfter chanFinalizersBefore 1 "channel shell finalizer count"
  assert_delta "$rec" nodeFinalizersAfter nodeFinalizersBefore 1 "node shell finalizer count"

  rec="$(case_row ns1 shellFinalizer)"
  assert_delta "$rec" chanFinalizersAfter chanFinalizersBefore 1 "channel shell finalizer count"
  assert_field "$rec" sentinelFinalizedAfter 2
}

check_ns2() {
  local rec

  rec="$(case_row ns2 nodeBasics)"
  assert_field "$rec" chanClassReady 1
  assert_field "$rec" nodeClassReady 1
  assert_field "$rec" nodeMt 1
  assert_field "$rec" nodeState 0
  assert_field "$rec" nodeHasWaiter 0
  assert_field "$rec" nodeLinked 0
  assert_field "$rec" nodeListKind 0
  assert_field "$rec" cancelPrepKind none
  assert_field "$rec" stateAfterCancelPrep 3
  assert_field "$rec" hasWaiterAfterCancelPrep 0
  assert_field "$rec" refusedAttachRes 0
  assert_field "$rec" refusedMtBefore 0
  assert_field "$rec" refusedMtAfter 0
  assert_field "$rec" finAfterRefusedAttach 1
  assert_field "$rec" stateAfterRefusedAttach 3
  assert_field "$rec" hasWaiterAfterRefusedAttach 0
  assert_field "$rec" parkCanceledSend 1
  assert_field "$rec" stateAfterParkRefuse 3
  assert_field "$rec" linkedAfterParkRefuse 0
  assert_field "$rec" sendersAfterParkRefuse 0
  assert_field "$rec" parkCanceledRecv 1
  assert_field "$rec" receiversAfterParkRefuse 0
  assert_field "$rec" stateDone 4
  assert_field "$rec" cancelDoneKind none
  assert_field "$rec" stateAfterCancelDone 4
  assert_field "$rec" attachRes 1
  assert_field "$rec" attachMtBefore 0
  assert_field "$rec" attachMtAfter 1
  assert_field "$rec" finAfterAttach 0
  assert_field "$rec" stateAfterAttach 0
  assert_field "$rec" hasWaiterAfterAttach 1
  assert_field "$rec" linkedAfterAttach 0
  assert_field "$rec" finAfterDestroy 1
  assert_field "$rec" stateAfterDestroy 4
  assert_field "$rec" hasWaiterAfterDestroy 0
  assert_field "$rec" finAfterSecondDestroy 1

  rec="$(case_row ns2 parkCancel)"
  assert_field "$rec" attachS 1
  assert_field "$rec" mtBeforeS 0
  assert_field "$rec" mtAfterS 1
  assert_field "$rec" parkS 0
  assert_field "$rec" sState 1
  assert_field "$rec" sLinked 1
  assert_field "$rec" sKind 1
  assert_field "$rec" sHasWaiter 1
  assert_field "$rec" sSenders 1
  assert_field "$rec" sReceivers 0
  assert_field "$rec" attachR 1
  assert_field "$rec" mtBeforeR 0
  assert_field "$rec" mtAfterR 1
  assert_field "$rec" parkR 0
  assert_field "$rec" rState 1
  assert_field "$rec" rLinked 1
  assert_field "$rec" rKind 2
  assert_field "$rec" rHasWaiter 1
  assert_field "$rec" rSenders 0
  assert_field "$rec" rReceivers 1
  assert_field "$rec" finBeforeCancel 0
  assert_field "$rec" removedKind some
  assert_field "$rec" removedTag 3001
  assert_field "$rec" removedMt 1
  assert_field "$rec" finWhileHeld 0
  assert_field "$rec" stateCanceledS 3
  assert_field "$rec" linkedCanceledS 0
  assert_field "$rec" kindCanceledS 0
  assert_field "$rec" hasWaiterCanceledS 0
  assert_field "$rec" sendersAfterCancel 0
  assert_field "$rec" secondKind none
  assert_field "$rec" finAfterSecond 0
  assert_field "$rec" finAfterDrop 1

  rec="$(case_row ns2 taken)"
  assert_field "$rec" valueText 5
  assert_field "$rec" wsSummary 3003:1
  assert_field "$rec" wsLen 1
  assert_field "$rec" stateDetached 2
  assert_field "$rec" linkedDetached 0
  assert_field "$rec" hasWaiterDetached 0
  assert_field "$rec" sendersDetached 0
  assert_field "$rec" cancelKind none
  assert_field "$rec" stateAfterCancel 2
  assert_field "$rec" finBeforeCancel 0
  assert_field "$rec" finAfterCancel 0
  assert_field "$rec" stateAfterNodeDestroy 2
  assert_field "$rec" finAfterNodeDestroy 0
  assert_field "$rec" wsStillHeld 1
  assert_field "$rec" finWhileHeld 0
  assert_field "$rec" finAfterDrop 1

  rec="$(case_row ns2 nodeDestroyPrep)"
  assert_field "$rec" attach 1
  assert_field "$rec" state 4
  assert_field "$rec" linked 0
  assert_field "$rec" hasWaiter 0
  assert_field "$rec" finAfter 1
  assert_field "$rec" finAfterSecond 1

  rec="$(case_row ns2 nodeDestroyCancelled)"
  assert_field "$rec" refused 0
  assert_field "$rec" finAfterRefused 1
  assert_field "$rec" state 4
  assert_field "$rec" linked 0
  assert_field "$rec" hasWaiter 0
  assert_field "$rec" finAfter 1
  assert_field "$rec" finAfterSecond 1

  rec="$(case_row ns2 nodeDestroyParked)"
  assert_field "$rec" attach 1
  assert_field "$rec" park 0
  assert_field "$rec" linkedBefore 1
  assert_field "$rec" sendersBefore 1
  assert_field "$rec" state 4
  assert_field "$rec" linked 0
  assert_field "$rec" hasWaiter 0
  assert_field "$rec" sendersAfter 0
  assert_field "$rec" finAfter 1
  assert_field "$rec" finAfterSecond 1

  rec="$(case_row ns2 nodeDestroyDone)"
  assert_field "$rec" state 4
  assert_field "$rec" linked 0
  assert_field "$rec" hasWaiter 0
  assert_field "$rec" finAfter 0
  assert_field "$rec" stateSecond 4
  assert_field "$rec" finAfterSecond 0

  rec="$(case_row ns2 linkedShell)"
  assert_delta "$rec" nodeFinAfterPark nodeFinBefore 0 "linked node shell finalizer count before close"
  assert_field "$rec" sentAfterPark 0
  assert_delta "$rec" nodeFinBeforeClose nodeFinAfterPark 0 "linked node shell finalizer count before close"
  assert_delta "$rec" nodeFinAfterClose nodeFinBeforeClose 1 "linked node shell finalizer count"
  assert_field "$rec" batchLen 1
  assert_csv_set "$rec" batchSummary "4101:1"
  assert_field "$rec" sentAfterBatchDrop 1
  assert_field "$rec" closedProbe 1

  rec="$(case_row ns2 closeBatch)"
  assert_field "$rec" sendersBefore 1
  assert_field "$rec" receiversBefore 1
  assert_field "$rec" batchLen 2
  assert_csv_set "$rec" batchSummary "5001:1 5002:1"
  assert_field "$rec" closedAfter 1
  assert_field "$rec" sendersAfter 0
  assert_field "$rec" receiversAfter 0
  assert_field "$rec" sState 2
  assert_field "$rec" sLinked 0
  assert_field "$rec" sHasWaiter 0
  assert_field "$rec" sKind 0
  assert_field "$rec" rState 2
  assert_field "$rec" rLinked 0
  assert_field "$rec" rHasWaiter 0
  assert_field "$rec" rKind 0
  assert_field "$rec" secondLen 0
  assert_field "$rec" drain1 value:11
  assert_field "$rec" drain2 value:22
  assert_field "$rec" drain3 closed
  assert_field "$rec" lateSend closed
  assert_field "$rec" finWhileHeld 0
  assert_field "$rec" batchStillHeld 2
  assert_field "$rec" finAfterDrop 2

  rec="$(case_row ns2 chanDestroy)"
  assert_field "$rec" finAfterDestroy 3
  assert_field "$rec" finAfterSecond 3
  assert_field "$rec" finAfterHelper 3
  assert_field "$rec" destroyed 1
  assert_field "$rec" closed 1
  assert_field "$rec" size 0
  assert_field "$rec" head 0
  assert_field "$rec" tail 0
  assert_field "$rec" ring 0
  assert_field "$rec" senders 0
  assert_field "$rec" receivers 0
  assert_field "$rec" sState 4
  assert_field "$rec" sLinked 0
  assert_field "$rec" sHasWaiter 0
  assert_field "$rec" sKind 0
  assert_field "$rec" rState 4
  assert_field "$rec" rLinked 0
  assert_field "$rec" rHasWaiter 0
  assert_field "$rec" rKind 0

  rec="$(case_row ns2 senderBatch)"
  assert_field "$rec" resultKind valueWake
  assert_field "$rec" valueText 5
  assert_field "$rec" batchLen 2
  assert_csv_set "$rec" batchSummary "7001:1 7002:1"
  assert_field "$rec" sendersBefore 2
  assert_field "$rec" sendersAfter 0
  assert_field "$rec" state1 2
  assert_field "$rec" state2 2
  assert_field "$rec" linked1 0
  assert_field "$rec" linked2 0
  assert_field "$rec" hasWaiter1 0
  assert_field "$rec" hasWaiter2 0
  assert_field "$rec" finWhileHeld 0
  assert_field "$rec" batchStillHeld 2
  assert_field "$rec" finAfterDrop 2

  rec="$(case_row ns2 receiverBatch)"
  assert_field "$rec" resultKind sentWake
  assert_field "$rec" batchLen 2
  assert_csv_set "$rec" batchSummary "7003:1 7004:1"
  assert_field "$rec" receiversBefore 2
  assert_field "$rec" receiversAfter 0
  assert_field "$rec" state1 2
  assert_field "$rec" state2 2
  assert_field "$rec" linked1 0
  assert_field "$rec" linked2 0
  assert_field "$rec" hasWaiter1 0
  assert_field "$rec" hasWaiter2 0
  assert_field "$rec" finWhileHeld 0
  assert_field "$rec" batchStillHeld 2
  assert_field "$rec" finAfterDrop 2

  rec="$(case_row ns2 readiness)"
  assert_field "$rec" sendEmpty 2
  assert_field "$rec" recvEmpty 0
  assert_field "$rec" sendResult sentNoWake
  assert_field "$rec" sendFull 0
  assert_field "$rec" recvValue 2
  assert_field "$rec" recvGot value:5
  assert_field "$rec" sendClosed 1
  assert_field "$rec" recvClosedEmpty 1
  assert_field "$rec" recvClosedValue 2
  assert_field "$rec" recvBuffered value:6
  assert_field "$rec" recvClosedAfterDrain 1
  assert_field "$rec" parkClosedSend 2
  assert_field "$rec" parkClosedRecv 2
  assert_field "$rec" nodeClosedState 0
  assert_field "$rec" nodeClosedLinked 0
  assert_field "$rec" closedSenders 0
  assert_field "$rec" closedReceivers 0
  assert_field "$rec" parkDestroyedSend 1
  assert_field "$rec" parkDestroyedRecv 1
  assert_field "$rec" nodeDestroyedState 0
  assert_field "$rec" nodeDestroyedLinked 0

  rec="$(case_row ns2 publicRoutes)"
  assert_field "$rec" trySendResult sent
  assert_field "$rec" trySendBefore none
  assert_field "$rec" trySendAfter none
  assert_field "$rec" trySendRoute 1
  assert_field "$rec" trySendWaiterRoute 0
  assert_field "$rec" trySendDone value:via-trySend
  assert_field "$rec" tryRecvResult value:seed
  assert_field "$rec" tryRecvBefore none
  assert_field "$rec" tryRecvAfter none
  assert_field "$rec" tryRecvRoute 1
  assert_field "$rec" tryRecvWaiterRoute 0
  assert_field "$rec" tryRecvDone sent
  assert_field "$rec" sendBeforeFire sent
  assert_field "$rec" sendRoute 1
  assert_field "$rec" sendWaiterRoute 0
  assert_field "$rec" sendDone sent,value:via-send
  assert_field "$rec" recvBeforeFire value:seedD
  assert_field "$rec" recvRoute 1
  assert_field "$rec" recvWaiterRoute 0
  assert_field "$rec" recvDone value:seedD,sent
  assert_field "$rec" closeBeforeFire none
  assert_field "$rec" closeRoute 1
  assert_field "$rec" closeWaiterRoute 0
  assert_field "$rec" closeDone closed

  rec="$(case_row ns2 concurrentRoutes)"
  assert_field "$rec" trySendResult sent
  assert_field "$rec" tryRecvResult value:seedB
  assert_field "$rec" trySendWaiterRoute 0
  assert_field "$rec" trySendWakerRoute 1
  assert_field "$rec" tryRecvWaiterRoute 0
  assert_field "$rec" tryRecvWakerRoute 1
  assert_field "$rec" trySendBefore none
  assert_field "$rec" tryRecvBefore none
  assert_field "$rec" trySendDone value:viaA
  assert_field "$rec" tryRecvDone sent

  rec="$(case_row ns2 ownerStop)"
  require_nat "$rec" cancelOwnerTid
  assert_field "$rec" cancelDoneAfterCancel 0
  assert_field "$rec" cancelDoneAfterBarrier 0
  assert_field "$rec" cancelDoneAfterSend 0
  assert_field "$rec" cancelSendResult sent
  assert_field "$rec" cancelRecvResult value:after-cancel
  require_nat "$rec" acceptedOwnerTid
  assert_eq_fields "$rec" acceptedDoneTid acceptedOwnerTid "accepted retry runs on owner lane"
  assert_field "$rec" acceptedDoneLane 1
  assert_field "$rec" acceptedDoneResult value:accepted
  assert_field "$rec" acceptedSendResult sent
  assert_field "$rec" acceptedDoneCount 1
  require_nat "$rec" closedRecvOwnerTid
  assert_eq_fields "$rec" closedRecvDoneTid closedRecvOwnerTid "closed receiver settles on owner lane"
  assert_field "$rec" closedRecvDoneLane 1
  assert_field "$rec" closedRecvDoneResult closed
  assert_field "$rec" closedRecvDoneCount 1
  require_nat "$rec" closedSendOwnerTid
  assert_eq_fields "$rec" closedSendDoneTid closedSendOwnerTid "closed sender settles on owner lane"
  assert_field "$rec" closedSendDoneLane 1
  assert_field "$rec" closedSendDoneResult closed
  assert_field "$rec" closedSendDoneCount 1
}

check_ns3() {
  local rec

  rec="$(case_row ns3 class)"
  assert_field "$rec" semClassReady 1
  assert_field "$rec" semClassReadyAgain 1
  assert_field "$rec" semShellMt 1
  assert_field "$rec" nodeShellMt 1

  rec="$(case_row ns3 permits)"
  assert_field "$rec" zeroLow 0
  assert_field "$rec" zeroLimbs 0
  assert_field "$rec" zeroZero 1
  assert_field "$rec" zeroAcquire 0
  assert_field "$rec" zeroLockedAcquire 0
  assert_field "$rec" zeroReleaseLen 0
  assert_field "$rec" zeroReleaseLow 1
  assert_field "$rec" zeroReleaseZero 0
  assert_field "$rec" zeroAfterAcquire 1
  assert_field "$rec" zeroAfterLow 0
  assert_field "$rec" zeroAfterZero 1
  assert_field "$rec" smallLow0 3
  assert_field "$rec" smallLimbs0 0
  assert_field "$rec" smallZero0 0
  assert_field "$rec" smallAcquire 1
  assert_field "$rec" smallLow1 2
  assert_field "$rec" smallReleaseLen 0
  assert_field "$rec" smallLow2 3
  assert_field "$rec" maxLow0 18446744073709551615
  assert_field "$rec" maxLimbs0 0
  assert_field "$rec" maxZero0 0
  assert_field "$rec" maxAcquire 1
  assert_field "$rec" maxLow1 18446744073709551614
  assert_field "$rec" maxRelease1Len 0
  assert_field "$rec" maxLow2 18446744073709551615
  assert_field "$rec" maxLimbs2 0
  assert_field "$rec" maxRelease2Len 0
  assert_field "$rec" maxCarryLow 0
  assert_field "$rec" maxCarryLimbs 1
  assert_field "$rec" maxCarryLimb0 1
  assert_field "$rec" maxCarryZero 0
  assert_field "$rec" maxBorrowAcquire 1
  assert_field "$rec" maxBorrowLow 18446744073709551615
  assert_field "$rec" maxBorrowLimbs 0
  assert_field "$rec" maxBorrowLimb0 0
  assert_field "$rec" maxBorrowZero 0
  assert_field "$rec" powLow0 0
  assert_field "$rec" powLimbs0 1
  assert_field "$rec" powLimb0_0 1
  assert_field "$rec" powZero0 0
  assert_field "$rec" powAcquire 1
  assert_field "$rec" powLow1 18446744073709551615
  assert_field "$rec" powLimbs1 0
  assert_field "$rec" powLimb0_1 0
  assert_field "$rec" powZero1 0
  assert_field "$rec" powReleaseLen 0
  assert_field "$rec" powLow2 0
  assert_field "$rec" powLimbs2 1
  assert_field "$rec" powLimb0_2 1
  assert_field "$rec" plusLow0 5
  assert_field "$rec" plusLimbs0 1
  assert_field "$rec" plusLimb0_0 1
  assert_field "$rec" plusZero0 0
  assert_field "$rec" plusFiveAcquires 5
  assert_field "$rec" plusLow5 0
  assert_field "$rec" plusLimbs5 1
  assert_field "$rec" plusLimb0_5 1
  assert_field "$rec" plusSixth 1
  assert_field "$rec" plusLow6 18446744073709551615
  assert_field "$rec" plusLimbs6 0
  assert_field "$rec" plusReleaseLen 0
  assert_field "$rec" plusLow7 0
  assert_field "$rec" plusLimbs7 1
  assert_field "$rec" plusLimb0_7 1
  assert_field "$rec" multiLow0 18446744073709551615
  assert_field "$rec" multiLimbs0 2
  assert_field "$rec" multiLimb0_0 4294967295
  assert_field "$rec" multiLimb1_0 4294967295
  assert_field "$rec" multiLimb2_0 0
  assert_field "$rec" multiLimb3_0 0
  assert_field "$rec" multiZero0 0
  assert_field "$rec" multiReleaseLen 0
  assert_field "$rec" multiRelLow 0
  assert_field "$rec" multiRelLimbs 3
  assert_field "$rec" multiRelLimb0 0
  assert_field "$rec" multiRelLimb1 0
  assert_field "$rec" multiRelLimb2 1
  assert_field "$rec" multiRelZero 0
  assert_field "$rec" multiAcquire 1
  assert_field "$rec" multiAcqLow 18446744073709551615
  assert_field "$rec" multiAcqLimbs 2
  assert_field "$rec" multiAcqLimb0 4294967295
  assert_field "$rec" multiAcqLimb1 4294967295
  assert_field "$rec" multiAcqLimb2 0
  assert_field "$rec" multiAcqZero 0

  rec="$(case_row ns3 releaseBatch)"
  assert_field "$rec" waitersBeforeA 2
  assert_field "$rec" waitersBeforeB 1
  assert_field "$rec" batchALen 2
  assert_csv_set "$rec" batchASummary "9001:1 9002:1"
  assert_field "$rec" waitersAfterA 0
  assert_field "$rec" lowAfterA 1
  assert_field "$rec" zeroAfterA 0
  assert_field "$rec" n1State 2
  assert_field "$rec" n2State 2
  assert_field "$rec" n1Linked 0
  assert_field "$rec" n2Linked 0
  assert_field "$rec" n1Kind 0
  assert_field "$rec" n2Kind 0
  assert_field "$rec" n1HasWaiter 0
  assert_field "$rec" n2HasWaiter 0
  assert_field "$rec" waitersBAfterA 1
  assert_field "$rec" nBStateAfterA 1
  assert_field "$rec" batchBLen 1
  assert_field "$rec" batchBSummary 9003:1
  assert_field "$rec" waitersBAfterB 0
  assert_field "$rec" lowAfterB 1
  assert_field "$rec" secondALen 0
  assert_field "$rec" lowAfterSecond 2
  assert_field "$rec" finWhileHeld 0
  assert_field "$rec" finAfterDrop 3

  rec="$(case_row ns3 attach)"
  assert_field "$rec" attachRes 1
  assert_field "$rec" mtBefore 0
  assert_field "$rec" mtAfter 1
  assert_field "$rec" stateAfterAttach 0
  assert_field "$rec" hasWaiterAfterAttach 1
  assert_field "$rec" linkedAfterAttach 0
  assert_field "$rec" waitersAfterAttach 0
  assert_field "$rec" finAfterLiveAttach 0
  assert_field "$rec" cancelPrepKind none
  assert_field "$rec" stateAfterCancelPrep 3
  assert_field "$rec" linkedAfterCancelPrep 0
  assert_field "$rec" hasWaiterAfterCancelPrep 0
  assert_field "$rec" attachCancelRes 0
  assert_field "$rec" mtBeforeCancel 0
  assert_field "$rec" mtAfterCancel 0
  assert_field "$rec" finAfterAttachCancel 1
  assert_field "$rec" stateAfterAttachCancel 3
  assert_field "$rec" hasWaiterAfterAttachCancel 0
  assert_field "$rec" parkCancelledNode 1
  assert_field "$rec" stateAfterParkCancel 3
  assert_field "$rec" linkedAfterParkCancel 0
  assert_field "$rec" waitersAfterParkCancel 0
  assert_field "$rec" attachDestroyedRes 0
  assert_field "$rec" mtBeforeDestroyed 0
  assert_field "$rec" mtAfterDestroyed 0
  assert_field "$rec" finAfterAttachDestroyed 2
  assert_field "$rec" stateAfterAttachDestroyed 0
  assert_field "$rec" hasWaiterAfterAttachDestroyed 0
  assert_field "$rec" destroyedProbe 1
  assert_field "$rec" waitersAfterDestroy 0
  assert_field "$rec" parkDestroyedNode 1
  assert_field "$rec" stateAfterParkDestroyed 0
  assert_field "$rec" linkedAfterParkDestroyed 0
  assert_field "$rec" finAfterDestroyedNodeDrop 2

  rec="$(case_row ns3 parkCancel)"
  assert_field "$rec" attachResZero 1
  assert_field "$rec" parkZero 0
  assert_field "$rec" parkSecond 1
  assert_field "$rec" zState 1
  assert_field "$rec" zLinked 1
  assert_field "$rec" zKind 3
  assert_field "$rec" zHasWaiter 1
  assert_field "$rec" zWaiters 1
  assert_field "$rec" removedKind some
  assert_field "$rec" removedTag 9201
  assert_field "$rec" removedMt 1
  assert_field "$rec" finWhileHeld 0
  assert_field "$rec" zStateAfterCancel 3
  assert_field "$rec" zLinkedAfterCancel 0
  assert_field "$rec" zKindAfterCancel 0
  assert_field "$rec" zHasWaiterAfterCancel 0
  assert_field "$rec" zWaitersAfterCancel 0
  assert_field "$rec" secondCancelKind none
  assert_field "$rec" finAfterSecondCancel 0
  assert_field "$rec" finAfterDrop 1
  assert_field "$rec" parkServed 2
  assert_field "$rec" servedState 0
  assert_field "$rec" servedLinked 0
  assert_field "$rec" servedHasWaiter 1
  assert_field "$rec" servedWaiters 0
  assert_field "$rec" servedLow 0
  assert_field "$rec" servedZero 1
  assert_field "$rec" servedCancelKind none
  assert_field "$rec" servedFinBeforeDrop 1
  assert_field "$rec" servedFinAfterDrop 2
  assert_field "$rec" cancelCKind none
  assert_field "$rec" parkCancelled 1
  assert_field "$rec" cancelledState 3
  assert_field "$rec" cancelledLinked 0
  assert_field "$rec" cancelledWaiters 0
  assert_field "$rec" parkDestroyed 1
  assert_field "$rec" destroyedState 0
  assert_field "$rec" destroyedLinked 0
  assert_field "$rec" destroyedWaiters 0
  assert_field "$rec" destroyedFinBeforeDrop 0
  assert_field "$rec" destroyedFinAfterDrop 1
  assert_field "$rec" takenState 2
  assert_field "$rec" takenCancelKind none
  assert_field "$rec" takenStateAfter 2
  assert_field "$rec" takenFinBeforeDrop 0
  assert_field "$rec" takenFinAfterDrop 1
  assert_field "$rec" doneState 4
  assert_field "$rec" doneCancelKind none
  assert_field "$rec" doneStateAfter 4

  rec="$(case_row ns3 destroy)"
  assert_field "$rec" waitersBefore 2
  assert_field "$rec" finBeforeDestroy 0
  assert_field "$rec" finAfterDestroy 2
  assert_field "$rec" finAfterSecondDestroy 2
  assert_field "$rec" finAfterHelper 2
  assert_field "$rec" destroyed 1
  assert_field "$rec" waitersAfter 0
  assert_field "$rec" low 0
  assert_field "$rec" limbs 0
  assert_field "$rec" zero 1
  assert_field "$rec" n1State 4
  assert_field "$rec" n2State 4
  assert_field "$rec" n1Linked 0
  assert_field "$rec" n2Linked 0
  assert_field "$rec" n1HasWaiter 0
  assert_field "$rec" n2HasWaiter 0
  assert_field "$rec" n1Kind 0
  assert_field "$rec" n2Kind 0
  assert_delta "$rec" semFinalizersAfter semFinalizersBefore 1 "semaphore shell finalizer count"
  assert_delta "$rec" nodeFinalizersAfter nodeFinalizersBefore 2 "node shell finalizer count"

  rec="$(case_row ns3 shellFinalizer)"
  assert_field "$rec" state 1
  assert_field "$rec" linked 1
  assert_field "$rec" waiters 1
  assert_field "$rec" finBefore 0
  assert_delta "$rec" semFinalizersAfter semFinalizersBefore 1 "semaphore shell finalizer count"
  assert_delta "$rec" nodeFinalizersAfter nodeFinalizersBefore 1 "node shell finalizer count"
  assert_field "$rec" sentAfter 1

  rec="$(case_row ns3 publicCancel)"
  assert_field "$rec" cancelDoneAfterCancel 0
  assert_field "$rec" cancelDoneAfterRelease 0
  assert_field "$rec" cancelPermitTaken 1
  assert_field "$rec" cancelSecondAcquire 0
  assert_field "$rec" raceDone 0
  assert_field "$rec" racePermitTaken 1
  assert_field "$rec" raceSecondAcquire 0

  rec="$(case_row ns3 publicMutex)"
  assert_field "$rec" tryLockFirst 1
  assert_field "$rec" tryLockSecond 0
  assert_field "$rec" waiterRoute 0
  assert_field "$rec" wakerRoute 1
  assert_field "$rec" beforeFire none
  assert_field "$rec" beforeFireAfterUnlock none
  assert_field "$rec" afterFire acquired
  assert_field "$rec" doneCount 1
  assert_field "$rec" heldTryLock 0
  assert_field "$rec" afterUnlockTryLock 1
}

check_stress() {
  local rec

  rec="$(case_row stress channelPressure)"
  assert_field "$rec" receivedCount 120
  assert_field "$rec" expectedCount 120
  assert_field "$rec" badExpected 0
  assert_field "$rec" extra 0
  assert_field "$rec" failures none
  assert_field "$rec" closeCalls 2

  rec="$(case_row stress semaphorePermits)"
  assert_field "$rec" active 0
  assert_le "$rec" maxActive 2
  assert_field "$rec" total 160
  assert_field "$rec" acquire1 1
  assert_field "$rec" acquire2 1
  assert_field "$rec" acquire3 0

  rec="$(case_row stress mutexOwnership)"
  assert_field "$rec" active 0
  assert_le "$rec" maxActive 1
  assert_field "$rec" total 160
  assert_field "$rec" tryLock1 1
  assert_field "$rec" tryLock2 0

  rec="$(case_row stress cancellation)"
  assert_field "$rec" beforeParkRounds 8
  assert_field "$rec" beforeParkStepDone 0
  assert_field "$rec" beforeParkDone 0
  assert_field "$rec" beforeParkTaken 8
  assert_field "$rec" beforeParkSecond 0
  assert_field "$rec" beforeParkWaker 0
  assert_field "$rec" parkedRounds 8
  assert_field "$rec" parkedStepDone 0
  assert_field "$rec" parkedDone 0
  assert_field "$rec" parkedTaken 8
  assert_field "$rec" parkedSecond 0
  assert_field "$rec" parkedWaker 0
  assert_field "$rec" wakeRaceRounds 8
  assert_field "$rec" wakeRaceStepDone 0
  assert_field "$rec" wakeRaceDone 0
  assert_field "$rec" wakeRaceTaken 8
  assert_field "$rec" wakeRaceSecond 0
  assert_field "$rec" wakeRaceWaker 8

  rec="$(case_row stress closeDrain)"
  assert_field "$rec" drain 1,2,3
  assert_field "$rec" terminal closed
  assert_field "$rec" lateSend closed
  assert_field "$rec" extraRecv closed
  assert_field "$rec" receiverBeforeClose none
  assert_field "$rec" senderBeforeClose none
  assert_field "$rec" receiverRoute 1
  assert_field "$rec" senderRoute 1
  assert_field "$rec" receiverBeforeFire none
  assert_field "$rec" senderBeforeFire none
  assert_field "$rec" receiverAfter closed
  assert_field "$rec" senderAfter closed
  assert_field "$rec" senderSeed sent
  assert_field "$rec" buffered1 value:seed
  assert_field "$rec" buffered2 closed

  rec="$(case_row stress ownerStop)"
  assert_field "$rec" acceptedSend sent
  assert_field "$rec" entriesCount 5
  assert_csv_set "$rec" entries "acceptedRecv:value:accepted closedRecv1:closed closedRecv2:closed closedSend1:closed closedSend2:closed"
  assert_field "$rec" acceptedCount 1
  assert_field "$rec" recv1Count 1
  assert_field "$rec" recv2Count 1
  assert_field "$rec" send1Count 1
  assert_field "$rec" send2Count 1
}

case "$scenario" in
NS1) check_ns1 ;;
NS2) check_ns2 ;;
NS3) check_ns3 ;;
stress) check_stress ;;
esac

printf 'native-sync-contract: %s assertions hold\n' "$scenario"
exit 0
