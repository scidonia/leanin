#!/usr/bin/env bash
#
# Local propagation contract: LP1–LP12 over compiled machine entries, awaited op contexts, direct calls,
# compiled spawn/spawnAwait and spawn+join collapse, kept callbacks/finalizers, Tier-1 timeoutRaw over an
# op-route await, paired default-empty public entries in LP1, pinned route/finalizer local propagation
# (LP7–LP8), WorkerBinding.run / OwnerSession.step caller-local inheritance with paired empty controls
# (LP9–LP10), and Service handler/publication Local propagation plus HandlerWithLocal/Service.newWithLocal
# rows (LP11–LP12). See tests/local-propagation-contract.md.
#
# Select one row from the repository root:
#
#   nix develop -c bash tests/local-propagation-contract.sh LP1
#   ...
#   nix develop -c bash tests/local-propagation-contract.sh LP12
#
# Base-red mode (stages an isolated archive of 1640384ff664d64f75256c5df079621af6342efb outside the
# repository, copies these three contract files into it, builds the base tree, and runs the same row
# source against it):
#
#   nix develop -c bash tests/local-propagation-contract.sh BASE
#   nix develop -c bash tests/local-propagation-contract.sh BASE-LP1
#   ...
#   nix develop -c bash tests/local-propagation-contract.sh BASE-LP12
#
# A non-pinned compiled op-route await constructs the public route value `Machine.ContextRoute`
# (`{ «local» := __asyncLocal, push := push }` / `Machine.ContextRoute.mk __asyncLocal push`) and calls the
# existing `Machine.awaitOp`; the LeanIn `Awaitable` instance for `ContextRoute Local (Item→BaseIO Unit)`
# installs the route's local, while the low-priority generic compatibility instance delegates to the route's
# push and ignores the local, and the StdAsync instance is generic over the local type.
#
# The Lean container tests/local-propagation-contract.lean holds a common prefix and twelve delimited row
# blocks (`-- @row LPn` / `-- @row-end LPn` for LP1–LP12). Each invocation validates the marker set, extracts
# the common prefix plus only the selected block with awk into a fresh mktemp file, builds LeanIn:static and
# the native link archives if needed, compiles/link the row with `lake env lean --stdin -c` and `lake env
# leanc`, and runs it under an external watchdog. LP1–LP11 are the red propagation rows (their own Then
# assertion fails at base with the empty Local); LP12 is the Service local-aware new-surface row whose base
# observation is the absence search/build probe in BASE mode. LP1, LP7, LP8, LP9 and LP11 carry paired
# controls alongside their red entry clauses. LP7 and LP8 additionally handshake with one same-host loopback
# Python client staged in $tmp to admit their single `Runtime.serveGroupCarriers` handler connection.
#
# Exit status:
#   0  every assertion of the selected row's Then holds (or BASE observed every expected base red)
#   1  the selected row's own Then failed (a record field expected value differs), or BASE did not observe
#      the expected red outcome
#   2  setup condition before the assertion: unknown selector, missing/malformed/unpaired row marker,
#      build/compile/link/run failure, watchdog expiry, missing or malformed/repeated record, parser or
#      detector self-control failure, base archive extraction failure

set -uo pipefail
export LC_ALL=C

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)" || {
  printf 'local-propagation-contract: SETUP ERROR: cannot locate the repository root\n' >&2
  exit 2
}
cd "$repo_root" || {
  printf 'local-propagation-contract: SETUP ERROR: cannot enter the repository root\n' >&2
  exit 2
}

readonly scenario="${1:-}"
readonly watchdog="${LEANIN_LOCAL_PROPAGATION_WATCHDOG:-120}"
readonly build_watchdog="${LEANIN_LOCAL_PROPAGATION_BUILD_WATCHDOG:-1800}"
readonly base_watchdog="${LEANIN_LOCAL_PROPAGATION_BASE_WATCHDOG:-2400}"
readonly base_rev="${LEANIN_LOCAL_PROPAGATION_BASE_REV:-1640384ff664d64f75256c5df079621af6342efb}"
readonly -a all_rows=(LP1 LP2 LP3 LP4 LP5 LP6 LP7 LP8 LP9 LP10 LP11 LP12)

case "$scenario" in
LP1 | LP2 | LP3 | LP4 | LP5 | LP6 | LP7 | LP8 | LP9 | LP10 | LP11 | LP12 | BASE | BASE-LP1 | \
  BASE-LP2 | BASE-LP3 | BASE-LP4 | BASE-LP5 | BASE-LP6 | BASE-LP7 | BASE-LP8 | BASE-LP9 | BASE-LP10 | \
  BASE-LP11 | BASE-LP12) ;;
*)
  printf 'local-propagation-contract: SETUP ERROR: usage: %s LP1|...|LP12|BASE|BASE-LP1..BASE-LP12\n' "$0" >&2
  exit 2
  ;;
esac

setup_error() {
  printf '%s: SETUP ERROR: %s\n' "$scenario" "$1" >&2
  shift
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 2
}

then_failed() {
  printf '%s Then failed: %s\n' "$scenario" "$1" >&2
  shift
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 1
}

bounded_build() {
  timeout "$build_watchdog" "$@"
}

tmp="$(mktemp -d)" || setup_error "cannot create a temporary directory"
base_tmp=""
peer_pid=""
cleanup() {
  if [ -n "$peer_pid" ] && kill -0 "$peer_pid" 2>/dev/null; then
    kill "$peer_pid" 2>/dev/null || true
    wait "$peer_pid" 2>/dev/null || true
  fi
  rm -rf "$tmp"
  if [ -n "$base_tmp" ]; then rm -rf "$base_tmp"; fi
}
trap cleanup EXIT

# --- record grammar and parser self-control ---------------------------------------------------------

tokens() {
  printf '%s\n' "$1" | tr '|' '\n'
}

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

parser_control() {
  local canonical='alpha=1|beta=yes'
  record_is "$canonical" alpha beta || setup_error "parser control: rejected the canonical record"
  if record_is 'alpha=1|alpha=2' alpha beta; then
    setup_error "parser control: accepted a repeated field"
  fi
  if record_is 'beta=yes|alpha=1' alpha beta; then
    setup_error "parser control: accepted a reordered record"
  fi
  if record_is 'alpha=1' alpha beta; then
    setup_error "parser control: accepted a missing field"
  fi
  if record_is 'alpha=|beta=yes' alpha beta; then
    setup_error "parser control: accepted an empty field value"
  fi
  if record_is 'alpha=1|beta=yes|gamma=1' alpha beta; then
    setup_error "parser control: accepted an extra field"
  fi
  if field alpha 'alpha=1|alpha=2' >/dev/null 2>&1; then
    setup_error "parser control: field accepted a repeated key"
  fi
  if field alpha 'alpha=' >/dev/null 2>&1; then
    setup_error "parser control: field accepted an empty value"
  fi
  if field gamma 'alpha=1' >/dev/null 2>&1; then
    setup_error "parser control: field accepted an absent key"
  fi
}

assert_expected() {
  local rec="$1" expected="$2" tok key want got
  while IFS= read -r tok; do
    key="${tok%%=*}"
    want="${tok#*=}"
    got="$(field "$key" "$rec")" ||
      setup_error "${scenario}: field ${key} missing or repeated after shape validation" "record=[$rec]"
    [ "$got" = "$want" ] ||
      then_failed "${key}=${got}, expected ${want}" "record=[$rec]"
  done < <(tokens "$expected")
}

# --- row markers and field-order expectations -------------------------------------------------------

readonly -a lp1_fields=(entry observed publicRun publicSpawn publicSpawnAwait directAwaitOp ctxUnbound)
readonly expected_lp1='entry=11:lp-entry|observed=11:lp-entry|publicRun=0:|publicSpawn=0:|publicSpawnAwait=0:|directAwaitOp=0:|ctxUnbound=0:'
readonly -a lp2_fields=(entry span scoped after)
readonly expected_lp2='entry=11:lp-entry|span=33:lp-child|scoped=33:lp-child|after=11:lp-entry'
readonly -a lp3_fields=(entry observed)
readonly expected_lp3='entry=11:lp-entry|observed=11:lp-entry'
readonly -a lp4_fields=(entry observed)
readonly expected_lp4='entry=11:lp-entry|observed=11:lp-entry,11:lp-entry,11:lp-entry'
readonly -a lp5_fields=(entry driver seen)
readonly expected_lp5='entry=11:lp-entry|driver=ok:done|seen=11:lp-entry,11:lp-entry,fin:11:lp-entry'
readonly -a lp6_fields=(entry observed)
readonly expected_lp6='entry=11:lp-entry|observed=some:11:lp-entry'
readonly -a lp7_fields=(entry observed unboundNew unboundOp publicRun)
readonly expected_lp7='entry=11:lp-entry|observed=11:lp-entry|unboundNew=0:|unboundOp=0:|publicRun=0:'
readonly -a lp8_fields=(entry body fin publicBody publicFin)
readonly expected_lp8='entry=11:lp-entry|body=11:lp-entry|fin=fin:11:lp-entry|publicBody=0:|publicFin=fin:0:'
readonly -a lp9_fields=(entry observed control)
readonly expected_lp9='entry=11:lp-entry|observed=11:lp-entry|control=ok:0:'
readonly -a lp10_fields=(entry observed)
readonly expected_lp10='entry=11:lp-entry|observed=11:lp-entry'
readonly -a lp11_fields=(entry published legacyMachine ioPublished defaultPublished braceForm angleForm
  lifecycle perEntryA perEntryB perEntryLifecycle faults)
readonly expected_lp11='entry=11:lp-entry|published=11:lp-entry|legacyMachine=0:|ioPublished=0:ok|defaultPublished=0:|braceForm=ok:0:|angleForm=ok:0:|lifecycle=ok|perEntryA=22:lp-A=A|perEntryB=44:lp-B=B|perEntryLifecycle=ok|faults=none'
readonly -a lp12_fields=(entry observed published directObserved directPublished defaultNone withLocalSome
  legacyMachine legacyPublished ioPublished defaultPublished braceForm angleForm lifecycle faults)
readonly expected_lp12='entry=11:lp-entry|observed=11:lp-entry|published=11:lp-entry|directObserved=11:lp-entry|directPublished=11:lp-entry|defaultNone=yes|withLocalSome=yes|legacyMachine=0:|legacyPublished=0:|ioPublished=0:ok|defaultPublished=0:|braceForm=ok:0:|angleForm=ok:0:|lifecycle=ok|faults=none'

fields_for() {
  local row="$1"
  case "$row" in
  LP1) printf '%s\n' "${lp1_fields[@]}" ;;
  LP2) printf '%s\n' "${lp2_fields[@]}" ;;
  LP3) printf '%s\n' "${lp3_fields[@]}" ;;
  LP4) printf '%s\n' "${lp4_fields[@]}" ;;
  LP5) printf '%s\n' "${lp5_fields[@]}" ;;
  LP6) printf '%s\n' "${lp6_fields[@]}" ;;
  LP7) printf '%s\n' "${lp7_fields[@]}" ;;
  LP8) printf '%s\n' "${lp8_fields[@]}" ;;
  LP9) printf '%s\n' "${lp9_fields[@]}" ;;
  LP10) printf '%s\n' "${lp10_fields[@]}" ;;
  LP11) printf '%s\n' "${lp11_fields[@]}" ;;
  LP12) printf '%s\n' "${lp12_fields[@]}" ;;
  esac
}

expected_for() {
  case "$1" in
  LP1) printf '%s' "$expected_lp1" ;;
  LP2) printf '%s' "$expected_lp2" ;;
  LP3) printf '%s' "$expected_lp3" ;;
  LP4) printf '%s' "$expected_lp4" ;;
  LP5) printf '%s' "$expected_lp5" ;;
  LP6) printf '%s' "$expected_lp6" ;;
  LP7) printf '%s' "$expected_lp7" ;;
  LP8) printf '%s' "$expected_lp8" ;;
  LP9) printf '%s' "$expected_lp9" ;;
  LP10) printf '%s' "$expected_lp10" ;;
  LP11) printf '%s' "$expected_lp11" ;;
  LP12) printf '%s' "$expected_lp12" ;;
  esac
}

validate_markers() {
  local src="$repo_root/tests/local-propagation-contract.lean" row starts ends first_marker
  [ -f "$src" ] || setup_error "required container file is absent: $src"
  for row in "${all_rows[@]}"; do
    starts="$(grep -cFx -- "-- @row $row" "$src" || true)"
    ends="$(grep -cFx -- "-- @row-end $row" "$src" || true)"
    if [ "$starts" -ne 1 ] || [ "$ends" -ne 1 ]; then
      setup_error "row marker uniqueness/coverage failed for ${row}: starts=${starts} ends=${ends}"
    fi
  done
  awk '
    /^-- @row / {
      name = $0; sub(/^-- @row /, "", name)
      if (name in open) exit 10
      open[name] = 1; starts++; next
    }
    /^-- @row-end / {
      name = $0; sub(/^-- @row-end /, "", name)
      if (!(name in open)) exit 11
      delete open[name]; ends++; next
    }
    END {
      if (length(open) > 0) exit 12
      if (starts == 0 || starts != ends) exit 13
    }
  ' "$src" || setup_error "row markers are nested, overlapping, unpaired or unordered"
  first_marker="$(grep -n '^-- @row ' "$src" | head -n 1 | cut -d: -f1)"
  [ -n "$first_marker" ] && [ "$first_marker" -gt 1 ] ||
    setup_error "the container has no common prefix before its first row marker"
  grep -q '^import LeanIn$' "$src" || setup_error "the container common prefix does not import LeanIn"
}

extract_row() {
  local row="$1" out="$2" src="$repo_root/tests/local-propagation-contract.lean"
  mkdir -p "$(dirname "$out")" || setup_error "cannot create row scratch directory for $row"
  awk -v row="$row" '
    /^-- @row / {
      if (NR == 1) exit 20
      first_seen = 1
      name = $0; sub(/^-- @row /, "", name)
      if (name == row) {
        if (inrow || seen) exit 21
        seen = 1; inrow = 1; next
      }
      if (inrow) exit 22
      next
    }
    /^-- @row-end / {
      name = $0; sub(/^-- @row-end /, "", name)
      if (name == row) {
        if (!inrow) exit 23
        inrow = 0; done = 1; next
      }
      if (inrow) exit 24
      next
    }
    !first_seen { print; next }
    inrow { print }
    END {
      if (!seen || !done) exit 25
    }
  ' "$src" >"$out" || setup_error "could not extract common prefix and row ${row} into $out"
  [ -s "$out" ] || setup_error "extracted row file is empty: $out"
}

# --- driver build and current-tree run ---------------------------------------------------------------

row_bin=""
build_row_binary() {
  local row="$1"
  local lean="$tmp/${row}.lean" cfile="$tmp/${row}.c" bin="$tmp/${row}"
  extract_row "$row" "$lean"
  local -a targets=(LeanIn:static netuv pinned_cell lane_handoff_common lane_handoff_mpsc
    lane_handoff_spsc sync_core)
  if [ -f leanin-core/lakefile.lean ]; then
    targets+=(@leanin-core/LeanInCore:static.export)
  fi
  bounded_build lake build "${targets[@]}" >"$tmp/build.log" 2>&1 ||
    setup_error "the LeanIn library or native link archives did not build" "$(tail -n 40 "$tmp/build.log")"
  bounded_build lake env lean --stdin -c "$cfile" <"$lean" >"$tmp/lean-${row}.log" 2>&1 ||
    setup_error "${row} did not compile against the tree" "$(tail -n 40 "$tmp/lean-${row}.log")"
  [ -s "$cfile" ] || setup_error "${row} produced no C output"
  local -a archives=(
    .lake/build/lib/libleanin_LeanIn.a
    leanin-core/.lake/build/lib/libleanin_x2dcore_LeanInCore.a.export
    .lake/build/lib/liblane_handoff_mpsc.a
    .lake/build/lib/liblane_handoff_spsc.a
    leanin-core/.lake/build/lib/libsync_core.a
    .lake/build/lib/liblane_handoff_common.a
    .lake/build/lib/libpinned_cell.a
    .lake/build/lib/libnetuv.a
  )
  local archive
  for archive in "${archives[@]}"; do
    [ -f "$archive" ] ||
      setup_error "missing link archive: $archive" "run: lake build ${targets[*]}"
  done
  bounded_build lake env leanc -o "$bin" "$cfile" -L .lake/build/lib -L leanin-core/.lake/build/lib \
    "${archives[@]}" -luv >"$tmp/link-${row}.log" 2>&1 ||
    setup_error "${row} did not link" "$(tail -n 40 "$tmp/link-${row}.log")"
  [ -x "$bin" ] || setup_error "${row} executable was not produced"
  row_bin="$bin"
}

write_lp_client() {
  cat >"$tmp/lp-client.py" <<'PY'
import socket
import sys

port = int(sys.argv[1])
sock = socket.create_connection(("127.0.0.1", port), timeout=60)
try:
    sock.settimeout(None)
    while True:
        chunk = sock.recv(4096)
        if not chunk:
            break
finally:
    sock.close()
PY
}

wait_lp_line() {
  local file="$1" pattern="$2" pid="$3" attempt
  for attempt in $(seq 1 2000); do
    if grep -Eq "$pattern" "$file" 2>/dev/null; then return 0; fi
    if ! kill -0 "$pid" 2>/dev/null; then return 1; fi
    sleep 0.01
  done
  return 2
}

run_current_row() {
  local row="$1"
  parser_control
  validate_markers
  build_row_binary "$row"
  local bin="$row_bin"
  local out="$tmp/${row}.out" err="$tmp/${row}.err" status=0 prefix="record:localpropagation|case=${row}|"
  if [ "$row" = LP7 ] || [ "$row" = LP8 ]; then
    write_lp_client
    timeout "$watchdog" "$bin" >"$out" 2>"$err" &
    peer_pid=$!
    local wrc port
    wait_lp_line "$out" '^lp\|ready=127\.0\.0\.1:[0-9]+$' "$peer_pid"
    wrc=$?
    if [ "$wrc" -ne 0 ]; then
      local why="the probe exited before publishing its ready address"
      [ "$wrc" -eq 2 ] && why="the probe did not publish its ready address before the handshake bound"
      setup_error "${row}: ${why}" "stdout: $(tail -n 10 "$out" | tr '\n' ' ')" "stderr: $(tail -n 10 "$err" | tr '\n' ' ')"
    fi
    port="$(sed -n 's/^lp|ready=127\.0\.0\.1:\([0-9][0-9]*\)$/\1/p' "$out" | head -1)"
    [ -n "$port" ] || setup_error "${row}: the ready address could not be read" "stdout: $(tail -n 10 "$out")"
    if ! timeout "$watchdog" python3 "$tmp/lp-client.py" "$port" >"$tmp/${row}.client.log" 2>&1; then
      setup_error "${row}: the staged loopback client did not run" "$(tail -n 20 "$tmp/${row}.client.log")"
    fi
    wait "$peer_pid" || status=$?
    peer_pid=""
  else
    timeout "$watchdog" "$bin" >"$out" 2>"$err" || status=$?
  fi
  if [ "$status" -eq 124 ]; then
    setup_error "${row}: the probe did not finish within ${watchdog}s; a bounded wait is not an assertion" \
      "stdout: $(tail -n 5 "$out" | tr '\n' ' ')" "stderr: $(tail -n 5 "$err" | tr '\n' ' ')"
  fi
  if [ "$status" -ne 0 ]; then
    setup_error "${row}: the probe exited with status ${status}" "$(tail -n 10 "$err")"
  fi
  if grep -q 'SETUP ERROR' "$err"; then
    setup_error "${row}: the probe reported a setup error" "$(tail -n 10 "$err")"
  fi
  local line=""
  if [ "$row" = LP7 ] || [ "$row" = LP8 ]; then
    local unexpected
    unexpected="$(grep -vE '^lp\|ready=127\.0\.0\.1:[0-9]+$' "$out" |
      grep -vF -- "$prefix" || true)"
    [ -z "$unexpected" ] ||
      setup_error "${row}: unexpected output line" "output: $(tail -n 10 "$out")"
    local count
    count="$(grep -Fc -- "$prefix" "$out" || true)"
    [ "$count" -eq 1 ] ||
      setup_error "${row}: expected exactly one record line, got ${count}" "output: $(tail -n 5 "$out")"
    line="$(grep -F -- "$prefix" "$out" | head -1)"
  else
    local -a lines=()
    mapfile -t lines < <(grep -v '^[[:space:]]*$' "$out")
    [ "${#lines[@]}" -eq 1 ] ||
      setup_error "${row}: expected exactly one record line, got ${#lines[@]}" "output: $(tail -n 5 "$out")"
    line="${lines[0]}"
  fi
  case "$line" in
  "$prefix"*) : ;;
  *) setup_error "${row}: record line lacks prefix ${prefix}" "line=[$line]" ;;
  esac
  local body="${line#"$prefix"}"
  local -a fields=()
  mapfile -t fields < <(fields_for "$row")
  record_is "$body" "${fields[@]}" ||
    setup_error "${row}: record fields are missing, repeated, reordered or extra" "record=[$line]"
  local expected
  expected="$(expected_for "$row")"
  printf '%s\n' "$line"
  assert_expected "$body" "$expected"
}

# --- base-red mode: isolated archive of 1640384 ----------------------------------------------------

base_lp_search() {
  local root="$1"
  shift
  grep -rnF --include='*.lean' "$@" "$root" 2>/dev/null || true
}

run_lp12_absence() {
  local base="$base_tmp"
  local service_lean="$base/LeanIn/Async/Service.lean"
  [ -f "$service_lean" ] || setup_error "base archive lacks LeanIn/Async/Service.lean"
  command -v grep >/dev/null 2>&1 || setup_error "grep is absent"

  local absent_lines absent_hits
  absent_lines="$(base_lp_search "$base/LeanIn" -e HandlerWithLocal -e machineWithLocal \
    -e handlerWithLocal -e newWithLocal -e runWithLocal)"
  absent_hits="$(printf '%s\n' "$absent_lines" | grep -c '^' || true)"
  [ -n "$absent_lines" ] || absent_hits=0

  local tasklocal_lines tasklocal_hits
  tasklocal_lines="$(grep -Fn -e 'LeanIn.Task.Local' -e 'Task.Local' "$service_lean" 2>/dev/null || true)"
  tasklocal_hits="$(printf '%s\n' "$tasklocal_lines" | grep -c '^' || true)"
  [ -n "$tasklocal_lines" ] || tasklocal_hits=0
  local localhandler_hits machinelocal_hits publication_empty_hits
  localhandler_hits="$(grep -Fc -- 'structure LocalHandler' "$service_lean" || true)"
  machinelocal_hits="$(grep -Fc -- 'def machineLocal' "$service_lean" || true)"
  publication_empty_hits="$(grep -Fc -- '«local» := {}' "$service_lean" || true)"

  local -a control_literals=(
    'structure Handler (Req Res : Type) where'
    'def machine (f : Runner Req Res) : Handler Req Res := ⟨f⟩'
    'def io (f : Accepted (Request Req) → IO Res) : Handler Req Res :='
    'def new {Req Res ε : Type} (handler : Handler Req Res)'
  )
  local literal lines hits control_hits=0
  for literal in "${control_literals[@]}"; do
    lines="$(base_lp_search "$base/LeanIn" -e "$literal")"
    hits="$(printf '%s\n' "$lines" | grep -c '^' || true)"
    [ -n "$lines" ] || hits=0
    [ "$hits" -gt 0 ] ||
      setup_error "LP12 detector-validity control failed: base source search did not find pinned declaration: $literal"
    control_hits=$((control_hits + hits))
  done

  local olean="$base/.lake/build/lib/lean/LeanIn/Async/Service.olean"
  local atomic_obj="$base/.lake/build/ir/LeanIn/Runtime/AtomicUInt64.c.o.export"
  local netuv_lib="$base/.lake/build/lib/libnetuv.a"
  if [ ! -f "$olean" ] || [ ! -f "$atomic_obj" ] || [ ! -f "$netuv_lib" ]; then
    (cd "$base" && timeout "$base_watchdog" lake build LeanIn.Async.Service \
      LeanIn.Runtime.AtomicUInt64:c.o.export netuv >"$tmp/base-lp12-build.log" 2>&1) ||
      setup_error "LP12 base absence probe build failed" "$(tail -n 30 "$tmp/base-lp12-build.log")"
  fi
  [ -f "$olean" ] || setup_error "LP12 base absence probe lacks LeanIn/Async/Service.olean: $olean"
  [ -f "$atomic_obj" ] || setup_error "LP12 base probe lacks interpreter object: $atomic_obj"
  [ -f "$netuv_lib" ] || setup_error "LP12 base probe lacks socket shim archive: $netuv_lib"
  command -v "${CC:-cc}" >/dev/null 2>&1 || setup_error "C compiler is absent"
  timeout 300 "${CC:-cc}" -shared -fPIC -o "$tmp/lp12-base-loader.so" \
    "$atomic_obj" "$netuv_lib" -luv >"$tmp/lp12-base-cc.log" 2>&1 ||
    setup_error "LP12 base probe interpreter library did not build" "$(tail -n 20 "$tmp/lp12-base-cc.log")"

  cat >"$tmp/lp12-absent.lean" <<'LEAN'
import LeanIn.Async.Service
#check LeanIn.Async.Service.HandlerWithLocal
#check LeanIn.Async.Service.HandlerWithLocal.runWithLocal
#check LeanIn.Async.Service.Handler.machineWithLocal
#check LeanIn.Async.Service.Service.handlerWithLocal
#check LeanIn.Async.Service.newWithLocal
LEAN
  cat >"$tmp/lp12-control.lean" <<'LEAN'
import LeanIn.Async.Service
#check LeanIn.Async.Service.Handler
#check LeanIn.Async.Service.Handler.machine
#check LeanIn.Async.Service.Handler.io
#check LeanIn.Async.Service.Service
#check LeanIn.Async.Service.new
#check LeanIn.Async.Service.LocalHandler
#check LeanIn.Async.Service.Handler.machineLocal
LEAN
  local absent_status=0 control_status=0
  (cd "$base" && timeout "$base_watchdog" lake env lean \
    --load-dynlib="$tmp/lp12-base-loader.so" --stdin -c "$tmp/lp12-absent.c" \
    <"$tmp/lp12-absent.lean") >"$tmp/lp12-absent.log" 2>&1 || absent_status=$?
  [ "$absent_status" -ne 124 ] || setup_error "LP12 base absence compile probe timed out"
  (cd "$base" && timeout "$base_watchdog" lake env lean \
    --load-dynlib="$tmp/lp12-base-loader.so" --stdin -c "$tmp/lp12-control.c" \
    <"$tmp/lp12-control.lean") >"$tmp/lp12-control.log" 2>&1 || control_status=$?
  [ "$control_status" -ne 124 ] || setup_error "LP12 base control compile probe timed out"
  [ "$control_status" -eq 0 ] ||
    setup_error "LP12 compile detector control did not resolve existing base declarations" \
      "$(tail -n 20 "$tmp/lp12-control.log")"

  local compile_absent=no all_unknown=yes name
  if [ "$absent_status" -eq 0 ]; then
    compile_absent=no
  else
    grep -Eqi 'unknown identifier|unknown constant' "$tmp/lp12-absent.log" ||
      setup_error "LP12 base absence compile probe failed for a non-absence reason" \
        "$(tail -n 20 "$tmp/lp12-absent.log")"
    for name in LeanIn.Async.Service.HandlerWithLocal \
      LeanIn.Async.Service.HandlerWithLocal.runWithLocal \
      LeanIn.Async.Service.Handler.machineWithLocal \
      LeanIn.Async.Service.Service.handlerWithLocal \
      LeanIn.Async.Service.newWithLocal; do
      if ! grep -Ei 'unknown identifier|unknown constant' "$tmp/lp12-absent.log" |
        grep -Fq -- "$name"; then
        all_unknown=no
        break
      fi
    done
    [ "$all_unknown" = yes ] && compile_absent=yes
  fi

  local source_absent=no exposure_ok=no
  [ "$absent_hits" -eq 0 ] && source_absent=yes
  if [ "$absent_hits" -eq 0 ] && [ "$tasklocal_hits" -eq 0 ] &&
    [ "$publication_empty_hits" -ge 1 ] && [ "$localhandler_hits" -ge 1 ] &&
    [ "$machinelocal_hits" -ge 1 ]; then
    exposure_ok=yes
  fi

  printf 'role=absence-evidence-source|baseRev=%s|absentNameHits=%s\n' \
    "$base_rev" "$absent_hits" >&2
  printf 'role=absence-evidence-compile|compileRefused=%s|unknownNames=%s\n' \
    "$([ "$absent_status" -ne 0 ] && printf yes || printf no)" "$all_unknown" >&2
  printf 'role=detector-validity-control-source|declarationHits=%s\n' "$control_hits" >&2
  printf 'role=detector-validity-control-compile|compileAccepted=yes\n' >&2
  printf 'role=equivalent-exposure-check|taskLocalHits=%s|localHandlerHits=%s|machineLocalHits=%s|publicationEmptyLocal=%s|exposureOk=%s\n' \
    "$tasklocal_hits" "$localhandler_hits" "$machinelocal_hits" "$publication_empty_hits" "$exposure_ok" >&2

  local rec="record:localpropagationbase|case=LP12|baseRev=${base_rev}|sourceAbsent=${source_absent}|compileAbsent=${compile_absent}|controlSource=present|controlCompile=resolved|exposureOk=${exposure_ok}"
  printf '%s\n' "$rec"
  if [ "$source_absent" = yes ] && [ "$compile_absent" = yes ] && [ "$exposure_ok" = yes ]; then
    printf 'BASE LP12 new surface record=%s\n' "$rec"
    return 0
  fi
  printf 'LP12 Then failed: base new-surface absence observation did not hold\n' >&2
  printf '  record=[%s]\n' "$rec" >&2
  exit 1
}

run_base_mode() {
  local -a selected=()
  local run_absence=no
  if [ "$scenario" = BASE ]; then
    selected=(LP1 LP2 LP3 LP4 LP5 LP6 LP7 LP8 LP9 LP10 LP11)
    run_absence=yes
  elif [ "$scenario" = BASE-LP12 ]; then
    selected=()
    run_absence=yes
  else
    selected=("${scenario#BASE-}")
  fi
  command -v git >/dev/null 2>&1 || setup_error "git is absent"
  command -v tar >/dev/null 2>&1 || setup_error "tar is absent"
  for f in tests/local-propagation-contract.lean tests/local-propagation-contract.sh \
    tests/local-propagation-contract.md; do
    [ -f "$f" ] || setup_error "required contract file is absent: $f"
  done
  base_tmp="$(mktemp -d)" || setup_error "cannot create a fresh base archive directory"
  case "$base_tmp" in
  "$repo_root"/* | "$repo_root") setup_error "base archive directory is inside the repository: $base_tmp" ;;
  esac
  git archive "$base_rev" | tar -x -C "$base_tmp" ||
    setup_error "could not extract base revision $base_rev into $base_tmp"
  [ -f "$base_tmp/LeanIn/Async.lean" ] || setup_error "base archive lacks LeanIn/Async.lean"
  [ -f "$base_tmp/LeanIn/Task/Basic.lean" ] || setup_error "base archive lacks LeanIn/Task/Basic.lean"
  [ -d "$base_tmp/tests" ] || setup_error "base archive lacks tests/"
  cp tests/local-propagation-contract.lean "$base_tmp/tests/local-propagation-contract.lean" ||
    setup_error "could not copy the Lean container into the base archive"
  cp tests/local-propagation-contract.sh "$base_tmp/tests/local-propagation-contract.sh" ||
    setup_error "could not copy the shell fixture into the base archive"
  cp tests/local-propagation-contract.md "$base_tmp/tests/local-propagation-contract.md" ||
    setup_error "could not copy the contract page into the base archive"
  chmod +x "$base_tmp/tests/local-propagation-contract.sh" ||
    setup_error "could not mark the copied base fixture executable"

  local row out err status rec failure
  for row in "${selected[@]}"; do
    out="$tmp/base-${row}.out"
    err="$tmp/base-${row}.err"
    status=0
    timeout "$base_watchdog" bash "$base_tmp/tests/local-propagation-contract.sh" "$row" \
      >"$out" 2>"$err" || status=$?
    if [ "$status" -eq 124 ]; then
      setup_error "BASE ${row}: the base invocation did not finish within ${base_watchdog}s"
    fi
    if [ "$status" -eq 2 ]; then
      setup_error "BASE ${row}: base build/compile/setup failed" "$(tail -n 30 "$err")"
    fi
    if [ "$status" -ne 1 ]; then
      then_failed "BASE ${row}: expected the row's own assertion red (exit 1), got exit ${status}" \
        "stdout: $(tail -n 5 "$out" | tr '\n' ' ')" "stderr: $(tail -n 5 "$err" | tr '\n' ' ')"
    fi
    rec="$(grep -m1 '^record:localpropagation|case=' "$out" || true)"
    [ -n "$rec" ] || setup_error "BASE ${row}: failed without emitting its record line" \
      "stdout: $(tail -n 5 "$out")" "stderr: $(tail -n 5 "$err")"
    failure="$(grep -m1 -E '^LP[0-9]+ Then failed:' "$err" || true)"
    [ -n "$failure" ] || setup_error "BASE ${row}: exit 1 without the row's own Then failure line" \
      "stderr: $(tail -n 15 "$err")"
    printf 'BASE %s red exit=1 record=%s\n' "$row" "$rec"
    printf 'BASE %s red assertion: %s\n' "$row" "$failure"
  done
  if [ "$run_absence" = yes ]; then
    run_lp12_absence
  fi
  if [ "$scenario" = BASE ]; then
    printf 'BASE observed red rows LP1-LP11 and LP12 new surface against %s\n' "$base_rev"
  fi
}

if [ "$scenario" = BASE ] || [[ "$scenario" == BASE-LP* ]]; then
  run_base_mode
  exit 0
fi

run_current_row "$scenario"
exit 0
