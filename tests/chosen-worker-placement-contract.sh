#!/usr/bin/env bash
#
# The chosen-worker placement and targeted home-wake contract. See
# tests/chosen-worker-placement-contract.md.
#
# Setup builds the controls executable once in a clean checkout (the guard below checks that the build tree
# exists):
#
#   nix develop -c lake build controls
#
# Then run one scenario:
#
#   nix develop -c bash tests/chosen-worker-placement-contract.sh CW1
#
# CW1-CW6 compile one temporary public-API caller from the embedded source below against the tree it sits in,
# link it with the filtered controls response, and run it under a bounded watchdog. CW7 is a pure text and
# selector check over the repository files; it runs no Lean build or scenario.
#
# Exit: 0 when the selected scenario's record and same-run controls hold; 1 when the scenario's own Then fails;
# 2 on a setup error (build, compile, link, run, watchdog, missing/repeated/malformed record, or a detector
# self-control that did not hold).

set -uo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root" || {
  printf 'setup error: cannot enter %s\n' "$repo_root" >&2
  exit 2
}

readonly scenario="${1:-}"
readonly watchdog="${LEANIN_CHOSEN_WORKER_PLACEMENT_WATCHDOG:-300}"
readonly build_watchdog="${LEANIN_CHOSEN_WORKER_PLACEMENT_BUILD_WATCHDOG:-1800}"

case "$scenario" in
  CW1 | CW2 | CW3 | CW4 | CW5 | CW6 | CW7) ;;
  *)
    printf 'setup error: usage: %s CW1|CW2|CW3|CW4|CW5|CW6|CW7\n' "$0" >&2
    exit 2
    ;;
esac

setup_error() {
  printf 'chosen-worker-placement-contract: SETUP ERROR: %s\n' "$1" >&2
  shift
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 2
}

assertion_failed() {
  printf 'chosen-worker-placement-contract: %s assertion failed: %s\n' "$scenario" "$1" >&2
  shift
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 1
}

bounded_build() {
  timeout "$build_watchdog" "$@"
}

tmp="$(mktemp -d)" || setup_error "cannot create a temporary directory"
trap 'rm -rf "$tmp"' EXIT

is_nat() {
  case "$1" in
    '' | *[!0-9]*) return 1 ;;
    *) return 0 ;;
  esac
}

field() {
  printf '%s\n' "$1" | tr '|' '\n' | sed -n "s/^$2=//p" | head -1
}

one_row() {
  local pattern="$1" what="$2" count line
  count="$(grep -Ec "$pattern" "$out" 2>/dev/null || true)"
  [ "$count" -eq 1 ] ||
    setup_error "$what: expected exactly one record (found $count)" "output: $(tail -n 30 "$out")"
  line="$(grep -E "$pattern" "$out" | head -1)"
  printf '%s' "$line"
}

require_shape() {
  local line="$1" head="$2"
  shift 2
  [ "${line%%|*}" = "$head" ] ||
    setup_error "$scenario record has the wrong prefix" "record: $line"
  local -a want=("$@") got=()
  local tok n=0 key val
  while IFS= read -r tok; do
    [ -n "$tok" ] || setup_error "$scenario record has an empty field" "record: $line"
    case "$tok" in
      *=*) key="${tok%%=*}"; val="${tok#*=}" ;;
      *) setup_error "$scenario record token '$tok' is not key=value" "record: $line" ;;
    esac
    [ -n "$val" ] || setup_error "$scenario record field '$key' is empty" "record: $line"
    got+=("$key")
    n=$((n + 1))
  done < <(printf '%s\n' "${line#*|}" | tr '|' '\n')
  [ "$n" -eq "${#want[@]}" ] ||
    setup_error "$scenario record has $n fields, expected ${#want[@]}" \
      "expected: ${want[*]}" "record: $line"
  local i
  for i in "${!want[@]}"; do
    [ "${got[$i]}" = "${want[$i]}" ] ||
      setup_error "$scenario record field $((i + 1)) is '${got[$i]}', expected '${want[$i]}'" \
        "expected: ${want[*]}" "record: $line"
  done
}

require_nat() {
  local line="$1" what="$2"
  shift 2
  local key val
  for key in "$@"; do
    val="$(field "$line" "$key")"
    if [ "$val" = "none" ]; then
      assertion_failed "$what: field '$key' recorded the sentinel none, not a decimal observation" \
        "record: $line"
    fi
    is_nat "$val" ||
      setup_error "$what: field '$key' is not a decimal observation (got '$val')" "record: $line"
  done
}

require_eq() {
  local line="$1" key="$2" want="$3" what="$4" got
  got="$(field "$line" "$key")"
  [ "$got" = "$want" ] ||
    assertion_failed "$what: $key was '$got', expected '$want'" "record: $line"
}

require_same() {
  local line="$1" k1="$2" k2="$3" what="$4" a b
  a="$(field "$line" "$k1")"
  b="$(field "$line" "$k2")"
  [ "$a" = "$b" ] ||
    assertion_failed "$what: $k1 '$a' differs from $k2 '$b'" "record: $line"
}

require_diff() {
  local line="$1" k1="$2" k2="$3" what="$4" a b
  a="$(field "$line" "$k1")"
  b="$(field "$line" "$k2")"
  [ "$a" != "$b" ] ||
    assertion_failed "$what: $k1 and $k2 are both '$a'" "record: $line"
}

require_not_none() {
  local line="$1" key="$2" what="$3" v
  v="$(field "$line" "$key")"
  [ "$v" != "none" ] && [ -n "$v" ] ||
    assertion_failed "$what: $key did not record a value" "record: $line"
}

# ----------------------------------------------------------------------------------------------------------
# CW7 — pure text documentation, awaitability-table and selector detector (no Lean build).
# ----------------------------------------------------------------------------------------------------------

cw7_append() {
  printf '%s\n' "$1" >>"$tmp/cw7.fail"
}

cw7_para_has_all() {
  # cw7_para_has_all <file> <label> <regex>...
  local file="$1" label="$2"
  shift 2
  local -a pats=("$@")
  local line pat ok found=0
  while IFS= read -r line; do
    ok=1
    for pat in "${pats[@]}"; do
      if ! printf '%s\n' "$line" | grep -Eiq -- "$pat"; then ok=0; break; fi
    done
    if [ "$ok" -eq 1 ]; then found=1; break; fi
  done < <(awk 'BEGIN { RS = ""; ORS = "\n" } { gsub(/\n/, " "); print }' "$file")
  if [ "$found" -ne 1 ]; then
    cw7_append "$label: no paragraph contains all of: $*"
  fi
}

cw7_text_has() {
  # cw7_text_has <file> <label> <extended-regex>
  local file="$1" label="$2" pattern="$3" text
  if ! text="$(awk 'BEGIN { RS = ""; ORS = "\n" } { gsub(/\n/, " "); print }' "$file")"; then
    cw7_append "$label: missing pattern $pattern"
    return
  fi
  if ! grep -Eiq -- "$pattern" <<< "$text"; then
    cw7_append "$label: missing pattern $pattern"
  fi
}

cw7_row_class() {
  # cw7_row_class <tsv> <name> <label> <expected-class>
  local tsv="$1" name="$2" label="$3" want="$4" count cls
  count="$(awk -F'\t' -v n="$name" '$1 == n { c++ } END { print c + 0 }' "$tsv")"
  if [ "$count" -ne 1 ]; then
    cw7_append "$label: awaitability row $name appears $count time(s), expected 1"
    return
  fi
  cls="$(awk -F'\t' -v n="$name" '$1 == n { print $2; exit }' "$tsv")"
  if [ "$cls" != "$want" ]; then
    cw7_append "$label: awaitability row $name has class '$cls', expected '$want'"
  fi
}

cw7_row_present() {
  # cw7_row_present <tsv> <name>
  awk -F'\t' -v n="$2" '$1 == n { found = 1 } END { exit found ? 0 : 1 }' "$1"
}

run_cw7() {
  local file
  for file in docs/interface.md docs/design/04-pinning.md docs/PERFORMANCE.md README.md AGENTS.md \
    tests/chosen-worker-placement-contract.md tests/chosen-worker-placement-contract.sh \
    tests/pinned-placement-entry-contract.sh tests/machine-direct-connection-contract.sh; do
    [ -f "$file" ] || setup_error "CW7 required file is absent: $file"
  done
  : >"$tmp/cw7.fail"

  # Same-run affirmative controls: existing headings and rows in the documentation.
  grep -q '^### Awaitability table$' docs/interface.md ||
    cw7_append "control: existing heading '### Awaitability table' is absent"
  grep -q '^## 9\. Refusal messages$' docs/interface.md ||
    cw7_append "control: existing heading '## 9. Refusal messages' is absent"
  grep -q 'PE1' tests/pinned-placement-entry-contract.sh ||
    cw7_append "control: existing fixture selector PE1 is absent"
  grep -q 'MD1' tests/machine-direct-connection-contract.sh ||
    cw7_append "control: existing fixture selector MD1 is absent"

  # Awaitability table region and rows.
  awk '/^### Awaitability table$/{f=1;next} f && /^### /{exit} f && (/^#### / || /^\| /){print}' \
    docs/interface.md >"$tmp/iface.table"
  local region_rows region_sha headings leanin_rows
  region_rows="$(grep -c '^| ' "$tmp/iface.table" || true)"
  region_sha="$(sha256sum "$tmp/iface.table" | awk '{print $1}')"
  headings="$(grep -c '^#### ' "$tmp/iface.table" || true)"
  awk -F'|' '
    /^\|/ {
      name=$2; cls=$3
      gsub(/^[ \t]+|[ \t]+$/, "", name); gsub(/`/, "", name)
      gsub(/^[ \t]+|[ \t]+$/, "", cls)
      if (name ~ /^LeanIn\./) print name "\t" cls
    }' "$tmp/iface.table" >"$tmp/iface.rows.tsv"
  leanin_rows="$(wc -l <"$tmp/iface.rows.tsv" | tr -d ' ')"
  [ "$region_rows" -eq 688 ] ||
    cw7_append "awaitability table region row count is $region_rows, expected 688 (sha256=$region_sha)"
  [ "$headings" -eq 10 ] ||
    cw7_append "awaitability table class heading count is $headings, expected 10"
  [ "$leanin_rows" -eq 668 ] ||
    cw7_append "awaitability table LeanIn data rows are $leanin_rows, expected 668"

  cw7_row_class "$tmp/iface.rows.tsv" "LeanIn.Runtime.Spawn.spawnOn" "required row" "task-op"
  cw7_row_class "$tmp/iface.rows.tsv" "LeanIn.Runtime.serveRehomed" "required row" "io"
  cw7_row_class "$tmp/iface.rows.tsv" "LeanIn.Runtime.Carriers.homeWakeCounts" "required row" "io"
  cw7_row_class "$tmp/iface.rows.tsv" "LeanIn.Runtime.wakeCarrierLoopIfRegistered" "required row" "plumbing"
  cw7_row_class "$tmp/iface.rows.tsv" "LeanIn.Runtime.Carriers.loopObservations" "control row" "io"
  cw7_row_class "$tmp/iface.rows.tsv" "LeanIn.Runtime.serveSingleOwner" "control row" "io"

  # Same-run affirmative controls for the row-absence queries: the same row detector must find a
  # fixture-owned row carrying the name before it asserts absence in docs/interface.md.
  printf 'LeanIn.Runtime.Carriers.loopFor?\tpure\n' >"$tmp/cw7.row.loopfor"
  cw7_row_present "$tmp/cw7.row.loopfor" "LeanIn.Runtime.Carriers.loopFor?" ||
    setup_error "CW7 detector self-control: row query did not find a fixture-owned Carriers.loopFor? row"
  if cw7_row_present "$tmp/iface.rows.tsv" "LeanIn.Runtime.Carriers.loopFor?"; then
    cw7_append "Carriers.loopFor? must not appear as an awaitability effect row"
  fi
  local helper
  for helper in installHomeWake clearHomeWake 'startedLoopHandle?' tryPushHomeRaw pushHome homeWakeCount; do
    printf 'LeanIn.Sched.Executor.%s\tio\n' "$helper" >"$tmp/cw7.row.helper"
    cw7_row_present "$tmp/cw7.row.helper" "LeanIn.Sched.Executor.$helper" ||
      setup_error "CW7 detector self-control: row query did not find a fixture-owned LeanIn.Sched.Executor.$helper row"
    if cw7_row_present "$tmp/iface.rows.tsv" "LeanIn.Sched.Executor.$helper"; then
      cw7_append "internal plumbing LeanIn.Sched.Executor.$helper must not appear as an awaitability row"
    fi
  done

  # docs/interface.md narrative passages.
  local iface="docs/interface.md"
  cw7_para_has_all "$iface" "interface loopFor? narrative" \
    'Carriers\.loopFor\?' 'exact' 'no modulo'
  cw7_para_has_all "$iface" "interface homeWakeCounts narrative" \
    'Carriers\.homeWakeCounts' 'read-only' 'started carrier' '(dispatch|wake) count'
  cw7_para_has_all "$iface" "interface home-lane reuse narrative" \
    'PinnedCell' '(single owner|owner consumer|one owner)' 'notifyAll' '(single-waiter|single waiter|shared-condvar|shared condvar)'
  cw7_para_has_all "$iface" "interface targeted wake narrative" \
    'wakeCarrierLoopIfRegistered' '(registry-guarded|registry guarded)' '(released-loop|released loop)' 'clearHomeWake'
  cw7_para_has_all "$iface" "interface spawnOn refusal narrative" \
    'Spawn\.spawnOn' 'invalidWorker' 'stoppedLane'
  cw7_para_has_all "$iface" "interface spawnOn firing-index narrative" \
    'Spawn\.spawnOn' '(firing index|firing-index)'
  cw7_para_has_all "$iface" "interface serveRehomed round-robin narrative" \
    'serveRehomed' 'round-robin' 'accepted ordinal' '(worker 0|worker-0)'
  cw7_para_has_all "$iface" "interface serveRehomed body narrative" \
    'serveRehomed' 'CompletionOf IO\.Error Unit' 'IO Unit' 'inline' 'async'
  cw7_para_has_all "$iface" "interface direct/fallback narrative" \
    'serveRehomed' 'direct' 'fallback' 'MD'
  cw7_para_has_all "$iface" "interface owner-poll session narrative" \
    'serveRehomed' '(owner-poll|owner poll)' '(worker 0|worker-0)'
  cw7_text_has "$iface" "interface no-throughput-guarantee narrative" 'no throughput guarantee'

  # docs/design/04-pinning.md narrative.
  local design="docs/design/04-pinning.md"
  cw7_para_has_all "$design" "design chosen-worker placement narrative" \
    'spawnOn' '(PinnedCell|pinned cell)' '(wakeCarrierLoopIfRegistered|targeted wake|targeted per-worker wake)'
  cw7_para_has_all "$design" "design serveRehomed narrative" \
    'serveRehomed' 'round-robin' '(target|targets)'
  cw7_para_has_all "$design" "design worker-0 acceptor narrative" \
    'serveRehomed' '(worker 0|worker-0)' '(acceptor|reserv)'
  cw7_para_has_all "$design" "design inline body narrative" \
    'serveRehomed' 'CompletionOf IO\.Error Unit'
  cw7_para_has_all "$design" "design direct/fallback narrative" \
    'serveRehomed' 'direct' 'fallback'
  cw7_para_has_all "$design" "design owner-poll narrative" \
    'serveRehomed' '(owner-poll|owner poll)'
  cw7_para_has_all "$design" "design limits narrative" \
    '(serveRehomed|spawnOn)' '(limit|limits)'

  # docs/PERFORMANCE.md: 22 numbered headings 1..22, unique A255, one unnumbered L293 section with commit and limits.
  local perf="docs/PERFORMANCE.md" numbered perf_numbers want_numbers a255_count
  numbered="$(grep -c '^## [0-9][0-9]*\. ' "$perf" || true)"
  perf_numbers="$(grep -E '^## [0-9]+\. ' "$perf" | sed -E 's/^## ([0-9]+)\..*/\1/' | tr '\n' ' ' | sed 's/ $//')"
  want_numbers="1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20 21 22"
  [ "$numbered" -eq 22 ] && [ "$perf_numbers" = "$want_numbers" ] ||
    cw7_append "PERFORMANCE numbered section headings are [$perf_numbers] (count $numbered), expected 1..22 in order"
  a255_count="$(grep -c '^## A255:' "$perf" || true)"
  [ "$a255_count" -eq 1 ] ||
    cw7_append "PERFORMANCE ## A255: heading occurs $a255_count time(s), expected 1"
  if ! grep -q '^## .*L293' "$perf"; then
    cw7_append "PERFORMANCE lacks an unnumbered L293 section heading"
  else
    awk '/^## .*L293/{f=1} f && /^## / && !/L293/{exit} f {print}' "$perf" >"$tmp/perf.l293"
    grep -Eiq 'measured on.*[0-9a-f]{7,40}|[0-9a-f]{7,40}.*measured' "$tmp/perf.l293" ||
      cw7_append "PERFORMANCE L293 section lacks a measured commit"
    grep -Eiq 'limit|limits' "$tmp/perf.l293" ||
      cw7_append "PERFORMANCE L293 section lacks limits"
  fi
  if grep -Eq '^## .*chosen-worker|^## .*chosen worker' "$perf"; then
    if grep -Eq '^## [0-9][0-9]*\..*(chosen-worker|chosen worker)' "$perf"; then
      cw7_append "PERFORMANCE chosen-worker section is numbered; it must be unnumbered"
    fi
  fi

  # README.md carries no new headline ratio or route-name headline. The single exact historical 0.29.0
  # changelog bullet line carrying chosen-worker (present at base) is excluded by exact full-line equality;
  # the forbidden-token regex itself is unchanged. Same-run controls: the regex matches a fixture token
  # line and a near-miss historical line, and the exact-line filter removes only an exact historical line.
  local readme_forbidden='L293|Spawn\.spawnOn|serveRehomed|chosen-worker'
  local readme_history_line='- **0.29.0** — downstream performance follow-ups: netuv event-ready/parked wake handshake (#291), owner-origin commit/TLS lane/targeted wake (#290), pinned owner-lane primitives (#292), chosen-worker placement/rehome/direct-slot lanes (#293), async/executor primitives (#294), plus the `leanin-core`/`leanin-core-proofs` package split (#285) and carried 0.28.1 patch; #278 formalization deferred. Released as `v0.29.0` ([`docs/releases/0.29.0.md`](docs/releases/0.29.0.md)).'
  local readme_history_0300_line='- **0.30.0** — proxy and streaming primitives: owner-lane non-blocking readiness/select over socket events and stream queues (#303), public Pinned owner-lane client streaming exchange (#304), per-carrier client actor/session ownership and chosen-worker stream jobs (#305), bounded native stream-job queue (#298), plus the v0.29.3 eager receive/settlement patch (#300). Released as `v0.30.0` ([`docs/releases/0.30.0.md`](docs/releases/0.30.0.md)).'
  printf '%s\n' 'chosen-worker' >"$tmp/cw7.readme.probe"
  grep -Eq -- "$readme_forbidden" "$tmp/cw7.readme.probe" ||
    setup_error "CW7 detector self-control: README forbidden-token regex did not match a fixture-owned token line"
  local readme_history_count
  readme_history_count="$(grep -Fxc -- "$readme_history_line" README.md || true)"
  [ "$readme_history_count" -eq 1 ] ||
    cw7_append "README.md historical 0.29.0 release-note line appears $readme_history_count time(s), expected exactly 1"
  local readme_history_0300_count
  readme_history_0300_count="$(grep -Fxc -- "$readme_history_0300_line" README.md || true)"
  [ "$readme_history_0300_count" -eq 1 ] ||
    cw7_append "README.md historical 0.30.0 release-note line appears $readme_history_0300_count time(s), expected exactly 1"
  printf '%s\n' "$readme_history_line" >"$tmp/cw7.readme.history"
  if grep -Fvx -- "$readme_history_line" "$tmp/cw7.readme.history" | grep -Eq -- "$readme_forbidden"; then
    setup_error "CW7 detector self-control: historical-only README control did not pass"
  fi
  { printf '%s\n' "$readme_history_line"; printf '%s\n' 'chosen-worker headline'; } >"$tmp/cw7.readme.history.plus"
  if ! grep -Fvx -- "$readme_history_line" "$tmp/cw7.readme.history.plus" | grep -Eq -- "$readme_forbidden"; then
    setup_error "CW7 detector self-control: history-plus-new-forbidden README control did not fail"
  fi
  printf '%s' "$readme_history_line" | sed 's/#293/#294/' >"$tmp/cw7.readme.nearmiss"
  [ "$(cat "$tmp/cw7.readme.nearmiss")" != "$readme_history_line" ] ||
    setup_error "CW7 detector self-control: README near-miss line equals the historical exclusion line"
  grep -Eq -- "$readme_forbidden" "$tmp/cw7.readme.nearmiss" ||
    setup_error "CW7 detector self-control: README forbidden-token regex did not match a near-miss historical line"
  printf '%s\n%s\n' "$readme_history_line" 'chosen-worker' >"$tmp/cw7.readme.mixed"
  grep -Fxv -- "$readme_history_line" "$tmp/cw7.readme.mixed" | grep -Eq -- "$readme_forbidden" ||
    setup_error "CW7 detector self-control: exact historical line exclusion dropped the accompanying forbidden line"
  [ "$(grep -Fxc -- "$readme_history_line" "$tmp/cw7.readme.mixed" || true)" -eq 1 ] ||
    setup_error "CW7 detector self-control: exact historical line count did not find the seeded line once"
  if grep -Fxv -e "$readme_history_line" -e "$readme_history_0300_line" README.md | grep -Eq -- "$readme_forbidden"; then
    cw7_append "README.md carries a new chosen-worker headline or ratio"
  fi

  # AGENTS.md test decisions.
  grep -q 'chosen-worker-placement-contract' AGENTS.md ||
    cw7_append "AGENTS.md does not name the chosen-worker-placement contract"
  grep -q 'bench/placement\.sh' AGENTS.md ||
    cw7_append "AGENTS.md does not name bench/placement.sh"
  grep -q 'CW1' AGENTS.md ||
    cw7_append "AGENTS.md does not name the CW selector fixture"

  # Refusal table unchanged: 82 rows and the existing identity hash.
  awk '/^## 9\. Refusal messages/{f=1} f && /^\| MT/{print}' docs/interface.md >"$tmp/refusal.mt"
  local mt_rows mt_sha
  mt_rows="$(wc -l <"$tmp/refusal.mt" | tr -d ' ')"
  mt_sha="$(sha256sum "$tmp/refusal.mt" | awk '{print $1}')"
  [ "$mt_rows" -eq 82 ] ||
    cw7_append "refusal table rows are $mt_rows, expected 82"
  [ "$mt_sha" = "1908c85047ba3591a8b2a0f37fdeff873e44cae29b477b81abc7a5d29e2fb719" ] ||
    cw7_append "refusal table identity hash changed: $mt_sha"

  # Fixture selectors: expose CW1-CW7 and refuse an unknown selector with exit 2.
  local self="$repo_root/tests/chosen-worker-placement-contract.sh" usage_out usage_rc=0
  usage_out="$(bash "$self" CW-BOGUS 2>&1)" || usage_rc=$?
  [ "$usage_rc" -eq 2 ] ||
    cw7_append "unknown selector exited $usage_rc, expected 2"
  local sel
  for sel in CW1 CW2 CW3 CW4 CW5 CW6 CW7; do
    printf '%s\n' "$usage_out" | grep -q "$sel" ||
      cw7_append "fixture usage does not expose selector $sel"
  done
  grep -q 'CW1|CW2|CW3|CW4|CW5|CW6|CW7' "$self" ||
    cw7_append "fixture usage/help line lacks the CW1-CW7 selector list"
  local bad_timing='mono''NanosNow|busy''Nanos|ns/''op|through''put='
  printf '%s\n' 'ns/''op' >"$tmp/cw7.timing.probe"
  if ! grep -Eq -- "$bad_timing" "$tmp/cw7.timing.probe"; then
    setup_error "CW7 detector self-control: timing token regex did not match a fixture-owned token line"
  fi
  if grep -Eq -- "$bad_timing" "$self"; then
    cw7_append "fixture carries a timing/throughput assertion token"
  fi

  if [ -s "$tmp/cw7.fail" ]; then
    local -a details=()
    local line
    while IFS= read -r line; do details+=("$line"); done <"$tmp/cw7.fail"
    assertion_failed "static documentation or selector check failed" "${details[@]}"
  fi
  printf 'chosen-worker-placement-contract|CW7|ok|awaitabilityRegionRows=%s|awaitabilityRows=%s|awaitabilitySha=%s\n' \
    "$region_rows" "$leanin_rows" "$region_sha"
}

if [ "$scenario" = "CW7" ]; then
  run_cw7
  exit 0
fi

# ----------------------------------------------------------------------------------------------------------
# CW1-CW6 — temporary public-API Lean caller.
# ----------------------------------------------------------------------------------------------------------

[[ -f lakefile.lean ]] || setup_error "lakefile.lean is absent"
[[ -f lake-manifest.json ]] || setup_error "lake-manifest.json is absent"
[[ -f LeanIn/Runtime/Basic.lean ]] || setup_error "LeanIn/Runtime/Basic.lean is absent"
[[ -f LeanIn/Runtime/Io.lean ]] || setup_error "LeanIn/Runtime/Io.lean is absent"
[[ -f LeanIn/Sched/Executor.lean ]] || setup_error "LeanIn/Sched/Executor.lean is absent"
[[ -d .lake ]] ||
  setup_error ".lake is absent; run 'nix develop -c lake build controls' in this checkout first"

caller_source() {
  cat >"$tmp/ChosenWorkerPlacementContract.lean" <<'LEAN'
module

import LeanIn.Runtime.Basic
import LeanIn.Runtime.Io
import LeanIn.Sched.Executor

open LeanIn

namespace ChosenWorkerPlacementContract

/-- One-shot event: a flag under a lock and a condition variable to park on. -/
private structure Event where
  state : Std.Mutex Bool
  cv    : Std.Condvar

private def Event.new : IO Event := do
  return { state := ← Std.Mutex.new false, cv := ← Std.Condvar.new }

private def Event.signal (ev : Event) : IO Unit := do
  ev.state.atomically do
    set true
    ev.cv.notifyAll

private def Event.wait (ev : Event) : IO Unit := do
  ev.state.atomicallyOnce ev.cv (pred := do return (← get)) (k := pure ())

private def bumpBase (m : Std.Mutex Nat) (n : Nat := 1) : BaseIO Unit := do
  let _ ← EIO.toBaseIO (show IO Unit from m.atomically do modify (fun x => x + n))
  pure ()

private def bumpIO (m : Std.Mutex Nat) (n : Nat := 1) : IO Nat := do
  m.atomically do
    let x ← get
    set (x + n)
    pure (x + n)

private def getMutex (m : Std.Mutex Nat) : IO Nat := m.atomically do pure (← get)

private def say (line : String) : IO Unit := do
  IO.println line
  (← IO.getStdout).flush

private def tidNow : IO Nat := do return (← IO.getTID).toNat

private def optNat : Option Nat → String
  | some n => toString n
  | none   => "none"

private def boolText (b : Bool) : String := if b then "yes" else "no"

private def errorText : IO.Error → String
  | .userError msg => msg
  | other          => toString other

private def listAt? {α : Type} : List α → Nat → Option α
  | [], _ => none
  | a :: _, 0 => some a
  | _ :: rest, n + 1 => listAt? rest n

private def refusalName : Runtime.WorkerPlacementRefusal → String
  | .invalidWorker => "invalidWorker"
  | .foreignWorker => "foreignWorker"
  | .stoppedLane   => "stoppedLane"

private def spawnOutcome {α : Type} :
    Except Runtime.WorkerPlacementRefusal (LeanIn.Task.Task α) → String
  | .ok _ => "ok"
  | .error r => "error:" ++ refusalName r

private def signalText : Option Runtime.Io.SignalWaiterObservation → String
  | none => "none"
  | some o =>
      let disp := match o.disposition with
        | .resolved => "resolved"
        | .refused  => "refused"
      s!"{o.signum}:{disp}:{o.resolutionCount}"

private def laneWorkerText : Option (Sched.Executor.OwnerToken × Nat) → String
  | some (_, w) => toString w
  | none => "none"

private def laneTokenSame {cap : Nat} (e : Runtime.Executor cap)
    (lane : Option (Sched.Executor.OwnerToken × Nat)) : Bool :=
  match lane with
  | some (tok, _) => Sched.Executor.OwnerToken.same tok (Sched.Executor.ownerToken e)
  | none => false

private def laneTokenSameToken (tok : Sched.Executor.OwnerToken)
    (lane : Option (Sched.Executor.OwnerToken × Nat)) : Bool :=
  match lane with
  | some (other, _) => Sched.Executor.OwnerToken.same tok other
  | none => false

private structure Rec where
  m : Std.Mutex (List (String × String))

private def Rec.new (keys : List String) : IO Rec := do
  return { m := ← Std.Mutex.new (keys.map (fun k => (k, "none"))) }

private def Rec.put (r : Rec) (k v : String) : IO Unit := do
  let clean := (v.replace "|" "/").replace "\n" " "
  r.m.atomically do
    set ((k, clean) :: (← get).filter (fun kv => kv.1 != k))

private def Rec.finding (r : Rec) (k : String) : IO String := do
  let found ← r.m.atomically do return (← get).find? (fun kv => kv.1 == k)
  match found with
  | some (_, v) => return v
  | none        => throw (IO.userError s!"missing observation: {k}")

private def emitRecord (head : String) (r : Rec) (keys : List String) : IO Unit := do
  let mut line := head
  for k in keys do
    line := line ++ "|" ++ k ++ "=" ++ (← r.finding k)
  say line

private def waitOwnerTid {cap : Nat} (c : Runtime.Carriers cap) (worker : Nat) : IO Nat := do
  let mut found : Option Nat := none
  let mut fuel := 30000
  while found.isNone && 0 < fuel do
    fuel := fuel - 1
    let obs ← Runtime.Carriers.loopObservations c
    match obs.find? (fun o => o.workerIndex == worker) with
    | some o =>
        match o.ownerTid with
        | some tid => found := some tid
        | none => IO.sleep 1
    | none => IO.sleep 1
  match found with
  | some tid => pure tid
  | none => throw (IO.userError s!"carrier worker {worker} did not record an owner tid")

private def obsFor (rows : List Runtime.CarrierLoopObservation) (w : Nat) :
    Option Runtime.CarrierLoopObservation :=
  rows.find? (fun o => o.workerIndex == w)

private def awaitJoin {α : Type} (j : LeanIn.Task.Join α) : LeanIn.Task.Async α :=
  ⟨fun k ctx => LeanIn.Task.Join.onReady j ctx k⟩

/-- A private counting push for Join waiter deliveries; it records each delivery and does not run the waiter
item, so the scenario observes the delivery count without needing a carrier. -/
private def countingPush (deliveries : Std.Mutex Nat) :
    LeanIn.Task.Item → BaseIO Unit :=
  fun _ => bumpBase deliveries

-- CW1 -------------------------------------------------------------------------------------------------------

private def runCW1 : IO UInt32 := do
  let keys := ["loop1", "loop2", "loop0", "loop3", "loop99", "loop1Handle", "loop2Handle",
    "handlesDistinct", "obs1Worker", "obs2Worker", "worker1OwnerTid", "worker2OwnerTid",
    "loop1OwnerTid", "loop2OwnerTid", "loop1Native", "obs1Native", "loop2Native", "obs2Native",
    "loop1Poll", "obs1Poll", "loop2Poll", "obs2Poll", "loop1Signal", "obs1Signal",
    "loop2Signal", "obs2Signal", "loop1ObsMatch", "loop2ObsMatch", "homeCount", "home1Worker",
    "home1Count", "home2Worker", "home2Count", "homeRepeatSame", "carrierCount", "tidsCount",
    "obsCount", "error"]
  let rec ← Rec.new keys
  try
    let e ← Sched.Executor.new LeanIn.Task.Item 0 3
    let c ← Runtime.startCarriersFrom e 1 2
    let _ ← waitOwnerTid c 1
    let _ ← waitOwnerTid c 2
    let l1 := Runtime.Carriers.loopFor? c 1
    let l2 := Runtime.Carriers.loopFor? c 2
    let l0 := Runtime.Carriers.loopFor? c 0
    let l3 := Runtime.Carriers.loopFor? c 3
    let l99 := Runtime.Carriers.loopFor? c 99
    let h1 ← Runtime.Carriers.homeWakeCounts c
    let h2 ← Runtime.Carriers.homeWakeCounts c
    let cnt := Runtime.Carriers.count c
    let tids ← Runtime.Carriers.tids c
    Runtime.Carriers.stop c
    Runtime.Carriers.join c
    let obs ← Runtime.Carriers.loopObservations c
    rec.put "loop1" (match l1 with | some _ => "some" | none => "none")
    rec.put "loop2" (match l2 with | some _ => "some" | none => "none")
    rec.put "loop0" (match l0 with | some _ => "some" | none => "none")
    rec.put "loop3" (match l3 with | some _ => "some" | none => "none")
    rec.put "loop99" (match l99 with | some _ => "some" | none => "none")
    let hText (l : Option Runtime.Io.CarrierLoop) : String :=
      match l with
      | some lp => toString (Runtime.Io.CarrierLoop.nativeHandle lp)
      | none => "none"
    rec.put "loop1Handle" (hText l1)
    rec.put "loop2Handle" (hText l2)
    rec.put "handlesDistinct" (boolText (hText l1 != hText l2 && hText l1 != "none"))
    let o1? := obsFor obs 1
    let o2? := obsFor obs 2
    rec.put "obs1Worker" (match o1? with | some o => toString o.workerIndex | none => "none")
    rec.put "obs2Worker" (match o2? with | some o => toString o.workerIndex | none => "none")
    rec.put "worker1OwnerTid" (match o1? with | some o => optNat o.ownerTid | none => "none")
    rec.put "worker2OwnerTid" (match o2? with | some o => optNat o.ownerTid | none => "none")
    let checkLoop (lpOpt : Option Runtime.Io.CarrierLoop) (oOpt : Option Runtime.CarrierLoopObservation)
        (pfx : String) (expectedW : Nat) : IO Unit := do
      match lpOpt, oOpt with
      | some lp, some o =>
          let owner ← Runtime.Io.CarrierLoop.ownerTid? lp
          let polls ← Runtime.Io.CarrierLoop.pollCount lp
          let sig ← Runtime.Io.CarrierLoop.signalWaiterObservation lp
          let native := Runtime.Io.CarrierLoop.nativeHandle lp
          rec.put (pfx ++ "OwnerTid") (optNat owner)
          rec.put (pfx ++ "Native") (toString native)
          rec.put (pfx ++ "Poll") (toString polls)
          rec.put (pfx ++ "Signal") (signalText sig)
          rec.put ("obs" ++ toString expectedW ++ "Native") (toString o.nativeHandle)
          rec.put ("obs" ++ toString expectedW ++ "Poll") (toString o.pollCount)
          rec.put ("obs" ++ toString expectedW ++ "Signal") (signalText o.signalWaiter)
          let ok := o.workerIndex == expectedW && o.ownerTid == owner &&
            o.nativeHandle == native && o.pollCount == polls &&
            signalText o.signalWaiter == signalText sig
          rec.put (pfx ++ "ObsMatch") (boolText ok)
      | _, _ => pure ()
    checkLoop l1 o1? "loop1" 1
    checkLoop l2 o2? "loop2" 2
    rec.put "homeCount" (toString h1.length)
    match listAt? h1 0 with
    | some (w, n) =>
        rec.put "home1Worker" (toString w)
        rec.put "home1Count" (toString n)
    | none => pure ()
    match listAt? h1 1 with
    | some (w, n) =>
        rec.put "home2Worker" (toString w)
        rec.put "home2Count" (toString n)
    | none => pure ()
    rec.put "homeRepeatSame" (boolText (h1 == h2))
    rec.put "carrierCount" (toString cnt)
    rec.put "tidsCount" (toString tids.length)
    rec.put "obsCount" (toString obs.length)
    rec.put "error" "none"
  catch err =>
    rec.put "error" ("setup:" ++ errorText err)
  emitRecord "cw1" rec keys
  return 0

-- CW2 -------------------------------------------------------------------------------------------------------

private def cw2Body {cap : Nat} (e : Runtime.Executor cap) (rec : Rec)
    (order : Std.Mutex (List String)) (laneCounts : Std.Mutex (Nat × Nat))
    (id : String) (pfx : String) : LeanIn.Task.Async String := do
  let tid ← LeanIn.Task.Async.ofIO tidNow
  let lane ← LeanIn.Task.Async.currentOwnerLane?
  LeanIn.Task.Async.ofIO do
    order.atomically do modify (fun xs => xs ++ [id])
    laneCounts.atomically do
      let (w0, w1) ← get
      match lane with
      | some (_, 0) => set (w0 + 1, w1)
      | some (_, 1) => set (w0, w1 + 1)
      | _ => pure ()
    rec.put (pfx ++ "Tid") (toString tid)
    rec.put (pfx ++ "LaneWorker") (laneWorkerText lane)
    rec.put (pfx ++ "TokenSame") (boolText (laneTokenSame e lane))
  let childInfo ← LeanIn.Task.Async.spawn (do
    let ctid ← LeanIn.Task.Async.ofIO tidNow
    let clane ← LeanIn.Task.Async.currentOwnerLane?
    pure (toString ctid, laneWorkerText clane, boolText (laneTokenSame e clane)))
  let (ctid, claneW, ctoken) ← LeanIn.Task.Async.await childInfo
  let contTid ← LeanIn.Task.Async.ofIO tidNow
  let contLane ← LeanIn.Task.Async.currentOwnerLane?
  let v := s!"{id}-{tid}"
  LeanIn.Task.Async.ofIO do
    rec.put (pfx ++ "ChildTid") ctid
    rec.put (pfx ++ "ChildLaneWorker") claneW
    rec.put (pfx ++ "ChildTokenSame") ctoken
    rec.put (pfx ++ "ContTid") (toString contTid)
    rec.put (pfx ++ "ContLaneWorker") (laneWorkerText contLane)
    rec.put (pfx ++ "ContTokenSame") (boolText (laneTokenSame e contLane))
    rec.put (pfx ++ "Value") v
  pure v

private def runCW2 : IO UInt32 := do
  let keys := ["spawn1", "spawn2", "waiter", "order", "body1Tid", "body1LaneWorker",
    "body1TokenSame", "body1ChildTid", "body1ChildLaneWorker", "body1ChildTokenSame",
    "body1ContTid", "body1ContLaneWorker", "body1ContTokenSame", "body1Value", "await1",
    "body2Tid", "body2LaneWorker", "body2TokenSame", "body2ChildTid", "body2ChildLaneWorker",
    "body2ChildTokenSame", "body2ContTid", "body2ContLaneWorker", "body2ContTokenSame",
    "body2Value", "await2", "worker1OwnerTid", "worker1ObsCount", "worker1ObsWorker",
    "w0PinnedTaken", "w1PinnedTaken", "bodiesOnWorker0", "bodiesOnWorker1", "controlSpawn",
    "controlOwnerTid", "controlTid", "controlLaneWorker", "controlTokenSame", "controlValue",
    "controlAwait", "controlObsCount", "controlObsWorker", "error"]
  let rec ← Rec.new keys
  try
    let e ← Sched.Executor.new LeanIn.Task.Item 0 2
    let order ← Std.Mutex.new ([] : List String)
    let laneCounts ← Std.Mutex.new ((0 : Nat), (0 : Nat))
    let r1 ← Runtime.Spawn.spawnOn e 1 (cw2Body e rec order laneCounts "a1" "body1")
    let r2 ← Runtime.Spawn.spawnOn e 1 (cw2Body e rec order laneCounts "a2" "body2")
    rec.put "spawn1" (spawnOutcome r1)
    rec.put "spawn2" (spawnOutcome r2)
    match r1, r2 with
    | .ok h1, .ok h2 =>
        let c ← Runtime.startCarriersFrom e 1 1
        let w1tid ← waitOwnerTid c 1
        rec.put "worker1OwnerTid" (toString w1tid)
        let doneEv ← Event.new
        let waiter : LeanIn.Task.Async Unit := do
          let v1 ← LeanIn.Task.Async.await h1
          let v2 ← LeanIn.Task.Async.await h2
          LeanIn.Task.Async.ofIO do
            rec.put "await1" v1
            rec.put "await2" v2
            Event.signal doneEv
        let rw ← Runtime.Spawn.spawnOn e 1 waiter
        rec.put "waiter" (spawnOutcome rw)
        match rw with
        | .error _ => pure ()
        | .ok _ =>
            Event.wait doneEv
            let snap ← Sched.Executor.snapshot e
            let w0Taken := match listAt? snap.pinnedTaken 0 with | some n => n | none => 999
            let w1Taken := match listAt? snap.pinnedTaken 1 with | some n => n | none => 999
            rec.put "w0PinnedTaken" (toString w0Taken)
            rec.put "w1PinnedTaken" (toString w1Taken)
            let (b0, b1) ← laneCounts.atomically do pure (← get)
            rec.put "bodiesOnWorker0" (toString b0)
            rec.put "bodiesOnWorker1" (toString b1)
            let o ← order.atomically do pure (← get)
            rec.put "order" (String.intercalate "," o)
            let obs ← Runtime.Carriers.loopObservations c
            rec.put "worker1ObsCount" (toString obs.length)
            rec.put "worker1ObsWorker"
              (match obsFor obs 1 with | some o => toString o.workerIndex | none => "none")
        Runtime.Carriers.stop c
        Runtime.Carriers.join c
    | _, _ => pure ()

    -- Same-run control: existing public Spawn.spawn on worker 0 of a separate executor.
    let e0 ← Sched.Executor.new LeanIn.Task.Item 0 2
    let c0 ← Runtime.startCarriersFrom e0 0 1
    let w0tid ← waitOwnerTid c0 0
    rec.put "controlOwnerTid" (toString w0tid)
    let controlBody : LeanIn.Task.Async String := do
      let tid ← LeanIn.Task.Async.ofIO tidNow
      let lane ← LeanIn.Task.Async.currentOwnerLane?
      let v := s!"a0-{tid}"
      LeanIn.Task.Async.ofIO do
        rec.put "controlTid" (toString tid)
        rec.put "controlLaneWorker" (laneWorkerText lane)
        rec.put "controlTokenSame" (boolText (laneTokenSame e0 lane))
        rec.put "controlValue" v
      pure v
    rec.put "controlSpawn" "ok"
    let h0 ← Runtime.Spawn.spawn e0 .normal controlBody
    let done0 ← Event.new
    let waiter0 : LeanIn.Task.Async Unit := do
      let v ← LeanIn.Task.Async.await h0
      LeanIn.Task.Async.ofIO do
        rec.put "controlAwait" v
        Event.signal done0
    let _ ← Runtime.Spawn.spawn e0 .normal waiter0
    Event.wait done0
    let obs0 ← Runtime.Carriers.loopObservations c0
    rec.put "controlObsCount" (toString obs0.length)
    rec.put "controlObsWorker"
      (match obsFor obs0 0 with | some o => toString o.workerIndex | none => "none")
    Runtime.Carriers.stop c0
    Runtime.Carriers.join c0
    rec.put "error" "none"
  catch err =>
    rec.put "error" ("setup:" ++ errorText err)
  emitRecord "cw2" rec keys
  return 0

-- CW3 -------------------------------------------------------------------------------------------------------

private def readHome {cap : Nat} (c : Runtime.Carriers cap) : IO (Nat × Nat × String) := do
  let rows ← Runtime.Carriers.homeWakeCounts c
  let w0 := match rows.find? (fun r => r.1 == 0) with | some r => r.2 | none => 999
  let w1 := match rows.find? (fun r => r.1 == 1) with | some r => r.2 | none => 999
  let workers := String.intercalate "," (rows.map (fun r => toString r.1))
  pure (w0, w1, workers)

private def runCW3 : IO UInt32 := do
  let keys := ["worker0OwnerTid", "worker1OwnerTid", "homeWorkers", "w0Before", "w1Before",
    "wrapBefore", "spawnA", "w0AfterA", "w1AfterA", "wrapAfterA", "spawnA2", "w0AfterA2",
    "w1AfterA2", "wrapAfterA2", "waiterA", "acceptedPinned", "wrapAfterPinned", "stopDone",
    "wrapAfterStop", "bodyATid", "bodyALaneWorker", "bodyATokenSame", "bodyA2Tid",
    "bodyA2LaneWorker", "bodyA2TokenSame", "bodiesOnWorker0", "bodiesOnWorker1", "awaitAValue",
    "awaitA2Value", "lifecycleJoined", "lifecycleSpawnB", "lifecycleOldTid",
    "lifecycleNewWorker1Tid", "lifecycleBTid", "lifecycleBLaneWorker", "lifecycleBTokenSame",
    "lifecycleBRuns", "lifecycleBValue", "error"]
  let rec ← Rec.new keys
  try
    let e ← Sched.Executor.new LeanIn.Task.Item 0 2
    let c ← Runtime.startCarriersFrom e 0 2
    let w0tid ← waitOwnerTid c 0
    let w1tid ← waitOwnerTid c 1
    rec.put "worker0OwnerTid" (toString w0tid)
    rec.put "worker1OwnerTid" (toString w1tid)
    let wrapCount ← Std.Mutex.new (0 : Nat)
    let wrap : BaseIO Unit := do
      bumpBase wrapCount
      Runtime.wakeOwnerLoops
    Sched.Executor.setCarrierWake e wrap
    let (w0b, w1b, workers0) ← readHome c
    rec.put "homeWorkers" workers0
    rec.put "w0Before" (toString w0b)
    rec.put "w1Before" (toString w1b)
    rec.put "wrapBefore" (toString (← getMutex wrapCount))
    let gateReleased ← Event.new
    let bodiesOn0 ← Std.Mutex.new (0 : Nat)
    let bodiesOn1 ← Std.Mutex.new (0 : Nat)
    let bodyA : LeanIn.Task.Async String := do
      let tid ← LeanIn.Task.Async.ofIO tidNow
      let lane ← LeanIn.Task.Async.currentOwnerLane?
      LeanIn.Task.Async.ofIO do
        rec.put "bodyATid" (toString tid)
        rec.put "bodyALaneWorker" (laneWorkerText lane)
        rec.put "bodyATokenSame" (boolText (laneTokenSame e lane))
        match lane with
        | some (_, 0) => let _ ← bumpIO bodiesOn0; pure ()
        | some (_, 1) => let _ ← bumpIO bodiesOn1; pure ()
        | _ => pure ()
      LeanIn.Task.Async.ofIO (Event.wait gateReleased)
      pure "a-value"
    let bodyA2 : LeanIn.Task.Async String := do
      let tid ← LeanIn.Task.Async.ofIO tidNow
      let lane ← LeanIn.Task.Async.currentOwnerLane?
      LeanIn.Task.Async.ofIO do
        rec.put "bodyA2Tid" (toString tid)
        rec.put "bodyA2LaneWorker" (laneWorkerText lane)
        rec.put "bodyA2TokenSame" (boolText (laneTokenSame e lane))
        match lane with
        | some (_, 0) => let _ ← bumpIO bodiesOn0; pure ()
        | some (_, 1) => let _ ← bumpIO bodiesOn1; pure ()
        | _ => pure ()
      pure "a2-value"
    let rA ← Runtime.Spawn.spawnOn e 1 bodyA
    rec.put "spawnA" (spawnOutcome rA)
    let (w0a, w1a, _) ← readHome c
    rec.put "w0AfterA" (toString w0a)
    rec.put "w1AfterA" (toString w1a)
    rec.put "wrapAfterA" (toString (← getMutex wrapCount))
    let rA2 ← Runtime.Spawn.spawnOn e 1 bodyA2
    rec.put "spawnA2" (spawnOutcome rA2)
    let (w0a2, w1a2, _) ← readHome c
    rec.put "w0AfterA2" (toString w0a2)
    rec.put "w1AfterA2" (toString w1a2)
    rec.put "wrapAfterA2" (toString (← getMutex wrapCount))
    match rA, rA2 with
    | .ok hA, .ok hA2 =>
        let waitDone ← Event.new
        let waiter : LeanIn.Task.Async Unit := do
          let v1 ← LeanIn.Task.Async.await hA
          let v2 ← LeanIn.Task.Async.await hA2
          LeanIn.Task.Async.ofIO do
            rec.put "awaitAValue" v1
            rec.put "awaitA2Value" v2
            Event.signal waitDone
        let rw ← Runtime.Spawn.spawnOn e 1 waiter
        rec.put "waiterA" (spawnOutcome rw)
        let item := LeanIn.Task.Item.ofAction (pure ())
        let admitted ← Sched.Executor.tryPushPinnedRaw e 0 (LeanIn.Task.Item.sendable item).val
        rec.put "acceptedPinned" (match admitted with | .accepted => "accepted" | .refused => "refused")
        rec.put "wrapAfterPinned" (toString (← getMutex wrapCount))
        Sched.Executor.stop e
        rec.put "stopDone" "yes"
        rec.put "wrapAfterStop" (toString (← getMutex wrapCount))
        Event.signal gateReleased
        match rw with
        | .ok _ => Event.wait waitDone
        | .error _ => pure ()
    | _, _ => pure ()
    let b0 ← getMutex bodiesOn0
    let b1 ← getMutex bodiesOn1
    rec.put "bodiesOnWorker0" (toString b0)
    rec.put "bodiesOnWorker1" (toString b1)
    Runtime.Carriers.stop c
    Runtime.Carriers.join c

    -- Released-loop lifecycle check on a fresh, not-stopped executor.
    let e2 ← Sched.Executor.new LeanIn.Task.Item 0 2
    let c2 ← Runtime.startCarriersWith e2 1 1 (fun _ => throw (.userError "cw3-hook-fail"))
    let joined ← try
      Runtime.Carriers.join c2
      pure "ok"
    catch err => pure ("error:" ++ errorText err)
    rec.put "lifecycleJoined" joined
    let oldTids ← Runtime.Carriers.tids c2
    rec.put "lifecycleOldTid"
      (match listAt? oldTids 0 with | some t => toString t.toNat | none => "none")
    let bRuns ← Std.Mutex.new (0 : Nat)
    let bodyB : LeanIn.Task.Async String := do
      let tid ← LeanIn.Task.Async.ofIO tidNow
      let lane ← LeanIn.Task.Async.currentOwnerLane?
      let n ← LeanIn.Task.Async.ofIO (bumpIO bRuns)
      LeanIn.Task.Async.ofIO do
        rec.put "lifecycleBTid" (toString tid)
        rec.put "lifecycleBLaneWorker" (laneWorkerText lane)
        rec.put "lifecycleBTokenSame" (boolText (laneTokenSame e2 lane))
        rec.put "lifecycleBRuns" (toString n)
      pure "b-value"
    let rB ← Runtime.Spawn.spawnOn e2 1 bodyB
    rec.put "lifecycleSpawnB" (spawnOutcome rB)
    match rB with
    | .ok hB =>
        let c3 ← Runtime.startCarriersFrom e2 1 1
        let newTid ← waitOwnerTid c3 1
        rec.put "lifecycleNewWorker1Tid" (toString newTid)
        let done2 ← Event.new
        let waiter2 : LeanIn.Task.Async Unit := do
          let v ← LeanIn.Task.Async.await hB
          LeanIn.Task.Async.ofIO do
            rec.put "lifecycleBValue" v
            Event.signal done2
        match ← Runtime.Spawn.spawnOn e2 1 waiter2 with
        | .ok _ => Event.wait done2
        | .error _ => pure ()
        rec.put "lifecycleBRuns" (toString (← getMutex bRuns))
        Runtime.Carriers.stop c3
        Runtime.Carriers.join c3
    | .error _ => pure ()
    rec.put "error" "none"
  catch err =>
    rec.put "error" ("setup:" ++ errorText err)
  emitRecord "cw3" rec keys
  return 0

-- CW4 -------------------------------------------------------------------------------------------------------

private def runCW4 : IO UInt32 := do
  let keys := ["outRange2", "outRange99", "postStop", "refusedBodyRuns", "controlSpawn",
    "controlOwnerTid", "controlTid", "controlLaneWorker", "controlTokenSame", "controlBodyValue",
    "controlAwaitValue", "controlBodyRuns", "error"]
  let rec ← Rec.new keys
  try
    let e ← Sched.Executor.new LeanIn.Task.Item 0 2
    let c ← Runtime.startCarriers e 1
    let w0tid ← waitOwnerTid c 0
    rec.put "controlOwnerTid" (toString w0tid)
    let refusedRuns ← Std.Mutex.new (0 : Nat)
    let controlRuns ← Std.Mutex.new (0 : Nat)
    let refusedBody : LeanIn.Task.Async Unit := do
      let tid ← LeanIn.Task.Async.ofIO tidNow
      let _ ← LeanIn.Task.Async.ofIO (bumpIO refusedRuns)
      LeanIn.Task.Async.ofIO (rec.put "error" ("refused-body-ran:" ++ toString tid))
    let controlBody : LeanIn.Task.Async String := do
      let tid ← LeanIn.Task.Async.ofIO tidNow
      let lane ← LeanIn.Task.Async.currentOwnerLane?
      let n ← LeanIn.Task.Async.ofIO (bumpIO controlRuns)
      let v := s!"control-{tid}"
      LeanIn.Task.Async.ofIO do
        rec.put "controlTid" (toString tid)
        rec.put "controlLaneWorker" (laneWorkerText lane)
        rec.put "controlTokenSame" (boolText (laneTokenSame e lane))
        rec.put "controlBodyRuns" (toString n)
        rec.put "controlBodyValue" v
      pure v
    let r2 ← Runtime.Spawn.spawnOn e 2 refusedBody
    let r99 ← Runtime.Spawn.spawnOn e 99 refusedBody
    rec.put "outRange2" (spawnOutcome r2)
    rec.put "outRange99" (spawnOutcome r99)
    let rc ← Runtime.Spawn.spawnOn e 0 controlBody
    rec.put "controlSpawn" (spawnOutcome rc)
    match rc with
    | .ok h =>
        let doneEv ← Event.new
        let waiter : LeanIn.Task.Async Unit := do
          let v ← LeanIn.Task.Async.await h
          LeanIn.Task.Async.ofIO do
            rec.put "controlAwaitValue" v
            Event.signal doneEv
        let _ ← Runtime.Spawn.spawnOn e 0 waiter
        Event.wait doneEv
    | .error _ => pure ()
    Sched.Executor.stop e
    let rp ← Runtime.Spawn.spawnOn e 1 refusedBody
    rec.put "postStop" (spawnOutcome rp)
    rec.put "refusedBodyRuns" (toString (← getMutex refusedRuns))
    rec.put "controlBodyRuns" (toString (← getMutex controlRuns))
    Runtime.Carriers.stop c
    Runtime.Carriers.join c
    rec.put "error" "none"
  catch err =>
    rec.put "error" ("setup:" ++ errorText err)
  emitRecord "cw4" rec keys
  return 0

-- CW5 -------------------------------------------------------------------------------------------------------

private def runCW5 : IO UInt32 := do
  let keys := ["aSpawn", "aWaiterBefore", "aWaiterAfter", "aCancel", "aValue", "aDeliveries",
    "aSecondCancel", "aSecondValue", "aSecondDeliveries", "aBodyRuns", "aFollowupRan",
    "bSpawn", "bStarted", "bTid", "bLaneWorker", "bTokenSame", "bCancel", "bCleanupRuns",
    "bAwaitRuns", "bValue", "bPostCancelRuns", "cSpawn", "cStarted", "cTid", "cLaneWorker",
    "cTokenSame", "c2Spawn", "c2Tid", "c2LaneWorker", "c2TokenSame", "stopDone",
    "cAwaitRuns", "c2AwaitRuns", "cValue", "c2Value", "postStopSpawn", "postStopBodyRuns",
    "error"]
  let rec ← Rec.new keys
  try
    -- Phase A: cancel before the worker takes the item.
    let e1 ← Sched.Executor.new LeanIn.Task.Item 0 2
    let aRuns ← Std.Mutex.new (0 : Nat)
    let bodyA : LeanIn.Task.Async String := do
      let _ ← LeanIn.Task.Async.ofIO (bumpIO aRuns)
      pure "a-value"
    let ra ← Runtime.Spawn.spawnOn e1 1 bodyA
    rec.put "aSpawn" (spawnOutcome ra)
    match ra with
    | .error _ => pure ()
    | .ok hA =>
        let deliveries ← Std.Mutex.new (0 : Nat)
        let awaitCtx := LeanIn.Task.Ctx.unbound (← LeanIn.Task.Cancel.new) (countingPush deliveries)
        LeanIn.Task.Join.onReady hA.cell awaitCtx (fun _ _ => pure ())
        rec.put "aWaiterBefore" (toString (← LeanIn.Task.Join.waiterCount hA.cell))
        let cancel1 ← try
          LeanIn.Task.Task.cancel hA (countingPush deliveries) "cancelled-a"
          pure "ok"
        catch err => pure ("error:" ++ errorText err)
        rec.put "aCancel" cancel1
        rec.put "aValue" (match ← LeanIn.Task.Join.value? hA.cell with
          | some v => v | none => "none")
        rec.put "aDeliveries" (toString (← getMutex deliveries))
        rec.put "aWaiterAfter" (toString (← LeanIn.Task.Join.waiterCount hA.cell))
        let cancel2 ← try
          LeanIn.Task.Task.cancel hA (countingPush deliveries) "cancelled-a-2"
          pure "ok"
        catch err => pure ("error:" ++ errorText err)
        rec.put "aSecondCancel" cancel2
        rec.put "aSecondValue" (match ← LeanIn.Task.Join.value? hA.cell with
          | some v => v | none => "none")
        rec.put "aSecondDeliveries" (toString (← getMutex deliveries))
        let c1 ← Runtime.startCarriersFrom e1 1 1
        let _ ← waitOwnerTid c1 1
        let followEv ← Event.new
        let followup : LeanIn.Task.Async Unit := do
          LeanIn.Task.Async.ofIO do
            rec.put "aFollowupRan" "1"
            Event.signal followEv
        let _ ← Runtime.Spawn.spawnOn e1 1 followup
        Event.wait followEv
        rec.put "aBodyRuns" (toString (← getMutex aRuns))
        Runtime.Carriers.stop c1
        Runtime.Carriers.join c1

    -- Phase B: cancel after start with a registered finalizer.
    let e2 ← Sched.Executor.new LeanIn.Task.Item 0 2
    let c2 ← Runtime.startCarriersFrom e2 1 1
    let _ ← waitOwnerTid c2 1
    let bStarts ← Std.Mutex.new (0 : Nat)
    let bCleanups ← Std.Mutex.new (0 : Nat)
    let bAwaitRuns ← Std.Mutex.new (0 : Nat)
    let bPostRuns ← Std.Mutex.new (0 : Nat)
    let bStartedEv ← Event.new
    let bDoneEv ← Event.new
    let gateCell ← (LeanIn.Task.Join.new : IO (LeanIn.Task.Join Unit))
    let bodyBase : LeanIn.Task.Async String := do
      let tid ← LeanIn.Task.Async.ofIO tidNow
      let lane ← LeanIn.Task.Async.currentOwnerLane?
      let _ ← LeanIn.Task.Async.ofIO (bumpIO bStarts)
      LeanIn.Task.Async.ofIO do
        rec.put "bStarted" (toString (← getMutex bStarts))
        rec.put "bTid" (toString tid)
        rec.put "bLaneWorker" (laneWorkerText lane)
        rec.put "bTokenSame" (boolText (laneTokenSame e2 lane))
        Event.signal bStartedEv
      let _ ← awaitJoin gateCell
      let _ ← LeanIn.Task.Async.ofIO (bumpIO bPostRuns)
      pure "b-completed"
    let fin : LeanIn.Task.Async Unit := do
      let _ ← LeanIn.Task.Async.ofIO (bumpIO bCleanups)
      pure ()
    let bodyB := LeanIn.Task.Async.finally bodyBase fin
    let rb ← Runtime.Spawn.spawnOn e2 1 bodyB
    rec.put "bSpawn" (spawnOutcome rb)
    match rb with
    | .error _ => pure ()
    | .ok hB =>
        Event.wait bStartedEv
        let waiterB : LeanIn.Task.Async Unit := do
          let v ← LeanIn.Task.Async.await hB
          let _ ← LeanIn.Task.Async.ofIO (bumpIO bAwaitRuns)
          LeanIn.Task.Async.ofIO do
            rec.put "bValue" v
            Event.signal bDoneEv
        let rw ← Runtime.Spawn.spawnOn e2 1 waiterB
        match rw with
        | .error _ => rec.put "bCancel" "error:waiter-not-accepted"
        | .ok _ =>
            let cb ← try
              LeanIn.Task.Task.cancel hB (Runtime.sharedPush e2) "cancelled-b"
              pure "ok"
            catch err => pure ("error:" ++ errorText err)
            rec.put "bCancel" cb
            Event.wait bDoneEv
        rec.put "bCleanupRuns" (toString (← getMutex bCleanups))
        rec.put "bAwaitRuns" (toString (← getMutex bAwaitRuns))
        rec.put "bPostCancelRuns" (toString (← getMutex bPostRuns))
    Runtime.Carriers.stop c2
    Runtime.Carriers.join c2

    -- Phase C: stop drain with queued accepted home work and post-stop refusal.
    let e3 ← Sched.Executor.new LeanIn.Task.Item 0 2
    let c3 ← Runtime.startCarriersFrom e3 1 1
    let _ ← waitOwnerTid c3 1
    let cStartedEv ← Event.new
    let cReleaseEv ← Event.new
    let cDoneEv ← Event.new
    let cAwaitRuns ← Std.Mutex.new (0 : Nat)
    let c2AwaitRuns ← Std.Mutex.new (0 : Nat)
    let dRuns ← Std.Mutex.new (0 : Nat)
    let bodyC : LeanIn.Task.Async String := do
      let tid ← LeanIn.Task.Async.ofIO tidNow
      let lane ← LeanIn.Task.Async.currentOwnerLane?
      LeanIn.Task.Async.ofIO do
        rec.put "cStarted" "1"
        rec.put "cTid" (toString tid)
        rec.put "cLaneWorker" (laneWorkerText lane)
        rec.put "cTokenSame" (boolText (laneTokenSame e3 lane))
        Event.signal cStartedEv
      LeanIn.Task.Async.ofIO (Event.wait cReleaseEv)
      pure "c-value"
    let bodyC2 : LeanIn.Task.Async String := do
      let tid ← LeanIn.Task.Async.ofIO tidNow
      let lane ← LeanIn.Task.Async.currentOwnerLane?
      LeanIn.Task.Async.ofIO do
        rec.put "c2Tid" (toString tid)
        rec.put "c2LaneWorker" (laneWorkerText lane)
        rec.put "c2TokenSame" (boolText (laneTokenSame e3 lane))
      pure "c2-value"
    let bodyD : LeanIn.Task.Async String := do
      let _ ← LeanIn.Task.Async.ofIO (bumpIO dRuns)
      pure "d-value"
    let rc1 ← Runtime.Spawn.spawnOn e3 1 bodyC
    rec.put "cSpawn" (spawnOutcome rc1)
    match rc1 with
    | .error _ => pure ()
    | .ok hC =>
        Event.wait cStartedEv
        let rc2 ← Runtime.Spawn.spawnOn e3 1 bodyC2
        rec.put "c2Spawn" (spawnOutcome rc2)
        match rc2 with
        | .error _ => pure ()
        | .ok hC2 =>
            let waiterC : LeanIn.Task.Async Unit := do
              let v1 ← LeanIn.Task.Async.await hC
              let _ ← LeanIn.Task.Async.ofIO (bumpIO cAwaitRuns)
              let v2 ← LeanIn.Task.Async.await hC2
              let _ ← LeanIn.Task.Async.ofIO (bumpIO c2AwaitRuns)
              LeanIn.Task.Async.ofIO do
                rec.put "cValue" v1
                rec.put "c2Value" v2
                Event.signal cDoneEv
            let _ ← Runtime.Spawn.spawnOn e3 1 waiterC
            Sched.Executor.stop e3
            rec.put "stopDone" "yes"
            Event.signal cReleaseEv
            Event.wait cDoneEv
            rec.put "cAwaitRuns" (toString (← getMutex cAwaitRuns))
            rec.put "c2AwaitRuns" (toString (← getMutex c2AwaitRuns))
    let rd ← Runtime.Spawn.spawnOn e3 1 bodyD
    rec.put "postStopSpawn" (spawnOutcome rd)
    rec.put "postStopBodyRuns" (toString (← getMutex dRuns))
    Runtime.Carriers.stop c3
    Runtime.Carriers.join c3
    rec.put "error" "none"
  catch err =>
    rec.put "error" ("setup:" ++ errorText err)
  emitRecord "cw5" rec keys
  return 0

-- CW6 -------------------------------------------------------------------------------------------------------

private def runCW6 : IO UInt32 := do
  let keys := ["aTid", "aLaneWorker", "aTokenSameA", "aTokenSameB", "bSpawn", "bTid",
    "bLaneWorker", "bTokenSameB", "bTokenSameA", "cSpawn", "cTid", "cLaneWorker",
    "cTokenSameB", "cTokenSameA", "bValue", "cValue", "workerA1Tid", "workerB0Tid",
    "workerB1Tid", "obsACount", "obsBCount", "error"]
  let rec ← Rec.new keys
  try
    let eA ← Sched.Executor.new LeanIn.Task.Item 0 2
    let eB ← Sched.Executor.new LeanIn.Task.Item 0 2
    let cA ← Runtime.startCarriersFrom eA 1 1
    let cB ← Runtime.startCarriersFrom eB 0 2
    let a1tid ← waitOwnerTid cA 1
    let b0tid ← waitOwnerTid cB 0
    let b1tid ← waitOwnerTid cB 1
    rec.put "workerA1Tid" (toString a1tid)
    rec.put "workerB0Tid" (toString b0tid)
    rec.put "workerB1Tid" (toString b1tid)
    let obsA ← Runtime.Carriers.loopObservations cA
    let obsB ← Runtime.Carriers.loopObservations cB
    rec.put "obsACount" (toString obsA.length)
    rec.put "obsBCount" (toString obsB.length)
    let bBody : LeanIn.Task.Async String := do
      let tid ← LeanIn.Task.Async.ofIO tidNow
      let lane ← LeanIn.Task.Async.currentOwnerLane?
      LeanIn.Task.Async.ofIO do
        rec.put "bTid" (toString tid)
        rec.put "bLaneWorker" (laneWorkerText lane)
        rec.put "bTokenSameB" (boolText (laneTokenSame eB lane))
        rec.put "bTokenSameA" (boolText (laneTokenSame eA lane))
      pure "b-value"
    let cBody : LeanIn.Task.Async String := do
      let tid ← LeanIn.Task.Async.ofIO tidNow
      let lane ← LeanIn.Task.Async.currentOwnerLane?
      LeanIn.Task.Async.ofIO do
        rec.put "cTid" (toString tid)
        rec.put "cLaneWorker" (laneWorkerText lane)
        rec.put "cTokenSameB" (boolText (laneTokenSame eB lane))
        rec.put "cTokenSameA" (boolText (laneTokenSame eA lane))
      pure "c-value"
    let doneEv ← Event.new
    let aStep : LeanIn.Task.Async Unit := do
      let tid ← LeanIn.Task.Async.ofIO tidNow
      let lane ← LeanIn.Task.Async.currentOwnerLane?
      LeanIn.Task.Async.ofIO do
        rec.put "aTid" (toString tid)
        rec.put "aLaneWorker" (laneWorkerText lane)
        rec.put "aTokenSameA" (boolText (laneTokenSame eA lane))
        rec.put "aTokenSameB" (boolText (laneTokenSame eB lane))
      let rb ← LeanIn.Task.Async.ofIO (Runtime.Spawn.spawnOn eB 1 bBody)
      match rb with
      | .error r =>
          LeanIn.Task.Async.ofIO do
            rec.put "bSpawn" ("error:" ++ refusalName r)
            Event.signal doneEv
      | .ok hB =>
          LeanIn.Task.Async.ofIO (rec.put "bSpawn" "ok")
          let hC ← LeanIn.Task.Async.ofIO (Runtime.Spawn.spawn eB .normal cBody)
          LeanIn.Task.Async.ofIO (rec.put "cSpawn" "ok")
          let vb ← LeanIn.Task.Async.await hB
          let vc ← LeanIn.Task.Async.await hC
          LeanIn.Task.Async.ofIO do
            rec.put "bValue" vb
            rec.put "cValue" vc
            Event.signal doneEv
    let ra ← Runtime.Spawn.spawnOn eA 1 aStep
    match ra with
    | .error r => rec.put "error" ("aStep:" ++ refusalName r)
    | .ok _ =>
        Event.wait doneEv
    Runtime.Carriers.stop cA
    Runtime.Carriers.join cA
    Runtime.Carriers.stop cB
    Runtime.Carriers.join cB
  catch err =>
    rec.put "error" ("setup:" ++ errorText err)
  emitRecord "cw6" rec keys
  return 0

public def main (args : List String) : IO UInt32 := do
  match args with
  | ["CW1"] => runCW1
  | ["CW2"] => runCW2
  | ["CW3"] => runCW3
  | ["CW4"] => runCW4
  | ["CW5"] => runCW5
  | ["CW6"] => runCW6
  | _ =>
      say "cw|usage=CW1|CW2|CW3|CW4|CW5|CW6|CW7"
      return 2

end ChosenWorkerPlacementContract

public def main (args : List String) : IO UInt32 :=
  try
    ChosenWorkerPlacementContract.main args
  catch err =>
    IO.eprintln s!"chosen-worker-placement-contract: setup failure: {err}"
    IO.Process.exit 2
LEAN
}

build_driver() {
  local rsp="$repo_root/.lake/build/bin/controls.rsp"
  local link="$tmp/link.rsp" obj name atomic_obj netuv_lib loader
  bounded_build lake build controls >"$tmp/build.log" 2>&1 ||
    setup_error "the controls executable did not build" "$(tail -n 30 "$tmp/build.log")"
  [ -f "$rsp" ] ||
    setup_error "missing link response file: $rsp" "run: nix develop -c lake build controls"
  grep -v 'LeanIn/Exe/Controls\.c\.o\.export' "$rsp" >"$link" ||
    setup_error "could not read the link response file: $rsp"
  for name in Runtime/Net Runtime/Basic Runtime/Io Runtime/Multi Runtime/VM Runtime/Leaf \
    Runtime/Clock Runtime/Time Runtime/AtomicUInt64 Task/Basic Task/Send Task/Error \
    Sched/Basic Sched/Executor; do
    if ! grep -q "LeanIn/$name\.c\.o\.export" "$link"; then
      obj="$repo_root/.lake/build/ir/LeanIn/$name.c.o.export"
      [ -f "$obj" ] ||
        setup_error "the $name object is absent from the link response and the build tree" "$obj"
      printf '"%s"\n' "$obj" >>"$link"
    fi
  done
  atomic_obj="$repo_root/.lake/build/ir/LeanIn/Runtime/AtomicUInt64.c.o.export"
  netuv_lib="$repo_root/.lake/build/lib/libnetuv.a"
  [ -f "$atomic_obj" ] ||
    setup_error "missing interpreter object: $atomic_obj" "run: nix develop -c lake build controls"
  [ -f "$netuv_lib" ] ||
    setup_error "missing socket shim archive: $netuv_lib" "run: nix develop -c lake build controls"
  loader="$tmp/lp-atomic.so"
  bounded_build "${CC:-cc}" -shared -fPIC -o "$loader" "$atomic_obj" "$netuv_lib" -luv \
    >"$tmp/dynlib.log" 2>&1 ||
    setup_error "the fixture's interpreter library did not build" "$(tail -n 20 "$tmp/dynlib.log")"
  caller_source
  bounded_build lake env lean --load-dynlib="$loader" --stdin -c \
    "$tmp/ChosenWorkerPlacementContract.c" \
    <"$tmp/ChosenWorkerPlacementContract.lean" >"$tmp/lean.log" 2>&1 ||
    setup_error "the scenario caller did not compile" "$(tail -n 60 "$tmp/lean.log")"
  [ -s "$tmp/ChosenWorkerPlacementContract.c" ] ||
    setup_error "the scenario caller produced no C output"
  bounded_build lake env leanc -o "$tmp/chosenWorkerPlacement" \
    "$tmp/ChosenWorkerPlacementContract.c" "@$link" >"$tmp/link.log" 2>&1 ||
    setup_error "the scenario caller did not link" "$(tail -n 30 "$tmp/link.log")"
  [ -x "$tmp/chosenWorkerPlacement" ] ||
    setup_error "the scenario caller was not produced"
  driver="$tmp/chosenWorkerPlacement"
}

# The Lean caller is compiled once per invocation; run it and capture its record.
driver=""
build_driver
out="$tmp/$scenario.log"
: >"$out"
timeout "$watchdog" "$driver" "$scenario" >"$out" 2>&1
rc=$?
if [ "$rc" -eq 124 ]; then
  setup_error "the scenario caller did not finish within ${watchdog}s" "$(tail -n 20 "$out")"
fi
[ "$rc" -eq 0 ] ||
  setup_error "the scenario caller exited $rc" "$(tail -n 30 "$out")"

case "$scenario" in
CW1)
  line="$(one_row '^cw1\|' "CW1 record")"
  require_shape "$line" cw1 loop1 loop2 loop0 loop3 loop99 loop1Handle loop2Handle handlesDistinct \
    obs1Worker obs2Worker worker1OwnerTid worker2OwnerTid loop1OwnerTid loop2OwnerTid loop1Native \
    obs1Native loop2Native obs2Native loop1Poll obs1Poll loop2Poll obs2Poll loop1Signal obs1Signal \
    loop2Signal obs2Signal loop1ObsMatch loop2ObsMatch homeCount home1Worker home1Count home2Worker \
    home2Count homeRepeatSame carrierCount tidsCount obsCount error
  require_eq "$line" error none "CW1 recorded a setup error"
  require_eq "$line" loop1 some "CW1 loopFor? worker 1 did not return a started handle"
  require_eq "$line" loop2 some "CW1 loopFor? worker 2 did not return a started handle"
  require_eq "$line" loop0 none "CW1 loopFor? worker 0 must return none (unstarted)"
  require_eq "$line" loop3 none "CW1 loopFor? worker 3 must return none (out of range)"
  require_eq "$line" loop99 none "CW1 loopFor? worker 99 must return none (no modulo)"
  require_eq "$line" handlesDistinct yes "CW1 started loops do not have distinct native handles"
  require_not_none "$line" loop1Handle "CW1 loop1 handle"
  require_not_none "$line" loop2Handle "CW1 loop2 handle"
  require_nat "$line" "CW1 record" obs1Worker obs2Worker worker1OwnerTid worker2OwnerTid \
    loop1OwnerTid loop2OwnerTid loop1Native obs1Native loop2Native obs2Native loop1Poll obs1Poll \
    loop2Poll obs2Poll homeCount home1Worker home1Count home2Worker home2Count carrierCount \
    tidsCount obsCount
  require_eq "$line" obs1Worker 1 "CW1 observation row for worker 1 is misbound"
  require_eq "$line" obs2Worker 2 "CW1 observation row for worker 2 is misbound"
  require_same "$line" loop1OwnerTid worker1OwnerTid "CW1 loop 1 owner tid does not match its observation"
  require_same "$line" loop2OwnerTid worker2OwnerTid "CW1 loop 2 owner tid does not match its observation"
  require_same "$line" loop1Native obs1Native "CW1 loop 1 native handle does not match its observation"
  require_same "$line" loop2Native obs2Native "CW1 loop 2 native handle does not match its observation"
  require_same "$line" loop1Poll obs1Poll "CW1 loop 1 poll count does not match its observation"
  require_same "$line" loop2Poll obs2Poll "CW1 loop 2 poll count does not match its observation"
  require_same "$line" loop1Signal obs1Signal "CW1 loop 1 signal waiter observation does not match"
  require_same "$line" loop2Signal obs2Signal "CW1 loop 2 signal waiter observation does not match"
  require_eq "$line" loop1ObsMatch yes "CW1 loop 1 public observation does not match its worker row"
  require_eq "$line" loop2ObsMatch yes "CW1 loop 2 public observation does not match its worker row"
  require_eq "$line" homeCount 2 "CW1 homeWakeCounts did not return one row per started carrier"
  require_eq "$line" home1Worker 1 "CW1 homeWakeCounts first worker is not the first started carrier"
  require_eq "$line" home2Worker 2 "CW1 homeWakeCounts second worker is not the second started carrier"
  require_eq "$line" home1Count 0 "CW1 first home wake count is not initially zero"
  require_eq "$line" home2Count 0 "CW1 second home wake count is not initially zero"
  require_eq "$line" homeRepeatSame yes "CW1 repeated homeWakeCounts read changed the rows"
  require_eq "$line" carrierCount 2 "CW1 Carriers.count is not two"
  require_eq "$line" tidsCount 2 "CW1 Carriers.tids did not return two thread ids"
  require_eq "$line" obsCount 2 "CW1 Carriers.loopObservations did not return two rows"
  printf 'chosen-worker-placement-contract|CW1|ok|loop1Handle=%s|loop2Handle=%s|homeWorkers=%s,%s\n' \
    "$(field "$line" loop1Handle)" "$(field "$line" loop2Handle)" \
    "$(field "$line" home1Worker)" "$(field "$line" home2Worker)"
  ;;
CW2)
  line="$(one_row '^cw2\|' "CW2 record")"
  require_shape "$line" cw2 spawn1 spawn2 waiter order body1Tid body1LaneWorker body1TokenSame \
    body1ChildTid body1ChildLaneWorker body1ChildTokenSame body1ContTid body1ContLaneWorker \
    body1ContTokenSame body1Value await1 body2Tid body2LaneWorker body2TokenSame body2ChildTid \
    body2ChildLaneWorker body2ChildTokenSame body2ContTid body2ContLaneWorker body2ContTokenSame \
    body2Value await2 worker1OwnerTid worker1ObsCount worker1ObsWorker w0PinnedTaken \
    w1PinnedTaken bodiesOnWorker0 bodiesOnWorker1 controlSpawn controlOwnerTid controlTid \
    controlLaneWorker controlTokenSame controlValue controlAwait controlObsCount \
    controlObsWorker error
  require_eq "$line" error none "CW2 recorded a setup error"
  require_eq "$line" spawn1 ok "CW2 first spawnOn was not accepted"
  require_eq "$line" spawn2 ok "CW2 second spawnOn was not accepted"
  require_eq "$line" waiter ok "CW2 waiter spawnOn was not accepted"
  require_eq "$line" order "a1,a2" "CW2 bodies ran in a different order than the accepted FIFO order"
  require_nat "$line" "CW2 worker1 body" body1Tid body1LaneWorker body1ChildTid body1ChildLaneWorker \
    body1ContTid body1ContLaneWorker worker1OwnerTid worker1ObsCount worker1ObsWorker w0PinnedTaken \
    w1PinnedTaken bodiesOnWorker0 bodiesOnWorker1
  require_nat "$line" "CW2 worker2 body" body2Tid body2LaneWorker body2ChildTid body2ChildLaneWorker \
    body2ContTid body2ContLaneWorker
  require_eq "$line" worker1ObsWorker 1 "CW2 loop observation row is not worker 1"
  require_eq "$line" worker1ObsCount 1 "CW2 expected one started carrier observation"
  require_eq "$line" body1LaneWorker 1 "CW2 first body lane worker is not 1"
  require_eq "$line" body1TokenSame yes "CW2 first body lane token is not e's"
  require_eq "$line" body2LaneWorker 1 "CW2 second body lane worker is not 1"
  require_eq "$line" body2TokenSame yes "CW2 second body lane token is not e's"
  require_same "$line" body1Tid worker1OwnerTid "CW2 first body did not run on worker 1's carrier"
  require_same "$line" body2Tid worker1OwnerTid "CW2 second body did not run on worker 1's carrier"
  require_eq "$line" body1ChildLaneWorker 1 "CW2 first body child lane worker is not 1"
  require_eq "$line" body1ChildTokenSame yes "CW2 first body child token is not e's"
  require_same "$line" body1ChildTid worker1OwnerTid "CW2 first body child did not run on worker 1"
  require_eq "$line" body2ChildLaneWorker 1 "CW2 second body child lane worker is not 1"
  require_eq "$line" body2ChildTokenSame yes "CW2 second body child token is not e's"
  require_same "$line" body2ChildTid worker1OwnerTid "CW2 second body child did not run on worker 1"
  require_eq "$line" body1ContLaneWorker 1 "CW2 first body continuation lane worker is not 1"
  require_eq "$line" body1ContTokenSame yes "CW2 first body continuation token is not e's"
  require_same "$line" body1ContTid worker1OwnerTid "CW2 first body continuation did not run on worker 1"
  require_eq "$line" body2ContLaneWorker 1 "CW2 second body continuation lane worker is not 1"
  require_eq "$line" body2ContTokenSame yes "CW2 second body continuation token is not e's"
  require_same "$line" body2ContTid worker1OwnerTid "CW2 second body continuation did not run on worker 1"
  require_eq "$line" body1Value "a1-$(field "$line" body1Tid)" "CW2 first body value is not derived from id and tid"
  require_eq "$line" body2Value "a2-$(field "$line" body2Tid)" "CW2 second body value is not derived from id and tid"
  require_same "$line" await1 body1Value "CW2 first awaited value does not cross unchanged"
  require_same "$line" await2 body2Value "CW2 second awaited value does not cross unchanged"
  require_eq "$line" bodiesOnWorker0 0 "CW2 a body ran on worker 0"
  require_eq "$line" bodiesOnWorker1 2 "CW2 both bodies did not record worker 1"
  require_eq "$line" w0PinnedTaken 0 "CW2 worker 0's pinned lane took work"
  [ "$(field "$line" w1PinnedTaken)" -ge 2 ] ||
    assertion_failed "CW2 worker 1's pinned lane took fewer than two items" "record: $line"
  require_eq "$line" controlSpawn ok "CW2 control Spawn.spawn was not accepted"
  require_eq "$line" controlObsCount 1 "CW2 control executor expected one loop observation"
  require_eq "$line" controlObsWorker 0 "CW2 control loop observation row is not worker 0"
  require_eq "$line" controlLaneWorker 0 "CW2 control body lane worker is not 0"
  require_eq "$line" controlTokenSame yes "CW2 control body lane token is not e0's"
  require_same "$line" controlTid controlOwnerTid "CW2 control body did not run on worker 0's carrier"
  require_eq "$line" controlValue "a0-$(field "$line" controlTid)" "CW2 control body value is not derived from id and tid"
  require_same "$line" controlAwait controlValue "CW2 control awaited value does not cross unchanged"
  printf 'chosen-worker-placement-contract|CW2|ok|order=%s|bodyTid=%s|worker1OwnerTid=%s|controlTid=%s\n' \
    "$(field "$line" order)" "$(field "$line" body1Tid)" "$(field "$line" worker1OwnerTid)" \
    "$(field "$line" controlTid)"
  ;;
CW3)
  line="$(one_row '^cw3\|' "CW3 record")"
  require_shape "$line" cw3 worker0OwnerTid worker1OwnerTid homeWorkers w0Before w1Before wrapBefore \
    spawnA w0AfterA w1AfterA wrapAfterA spawnA2 w0AfterA2 w1AfterA2 wrapAfterA2 waiterA \
    acceptedPinned wrapAfterPinned stopDone wrapAfterStop bodyATid bodyALaneWorker bodyATokenSame \
    bodyA2Tid bodyA2LaneWorker bodyA2TokenSame bodiesOnWorker0 bodiesOnWorker1 awaitAValue \
    awaitA2Value lifecycleJoined lifecycleSpawnB lifecycleOldTid lifecycleNewWorker1Tid \
    lifecycleBTid lifecycleBLaneWorker lifecycleBTokenSame lifecycleBRuns lifecycleBValue error
  require_eq "$line" error none "CW3 recorded a setup error"
  require_eq "$line" homeWorkers "0,1" "CW3 homeWakeCounts did not return workers in started order"
  require_nat "$line" "CW3 counters" worker0OwnerTid worker1OwnerTid w0Before w1Before wrapBefore \
    w0AfterA w1AfterA wrapAfterA w0AfterA2 w1AfterA2 wrapAfterA2 wrapAfterPinned wrapAfterStop
  require_eq "$line" spawnA ok "CW3 first spawnOn was not accepted"
  require_eq "$line" spawnA2 ok "CW3 second spawnOn was not accepted"
  require_eq "$line" waiterA ok "CW3 waiter spawnOn was not accepted"
  require_eq "$line" acceptedPinned accepted "CW3 affirmative pinned push was not accepted"
  require_eq "$line" stopDone yes "CW3 executor stop did not return"
  w0a=""; w1a=""; wrapa=""; w0b=""; w1b=""; wrapb=""; w0c=""; w1c=""; wrapc=""; wrapp=""; wraps=""
  w0b="$(field "$line" w0Before)"; w1b="$(field "$line" w1Before)"; wrapb="$(field "$line" wrapBefore)"
  w0a="$(field "$line" w0AfterA)"; w1a="$(field "$line" w1AfterA)"; wrapa="$(field "$line" wrapAfterA)"
  w0c="$(field "$line" w0AfterA2)"; w1c="$(field "$line" w1AfterA2)"; wrapc="$(field "$line" wrapAfterA2)"
  wrapp="$(field "$line" wrapAfterPinned)"; wraps="$(field "$line" wrapAfterStop)"
  [ "$w1a" -eq "$((w1b + 1))" ] ||
    assertion_failed "CW3 first spawnOn did not move worker 1's home wake count by +1" "record: $line"
  [ "$w0a" -eq "$w0b" ] ||
    assertion_failed "CW3 first spawnOn moved worker 0's home wake count" "record: $line"
  [ "$wrapa" -eq "$wrapb" ] ||
    assertion_failed "CW3 first spawnOn moved the process-wide carrier wake" "record: $line"
  [ "$w1c" -eq "$((w1a + 1))" ] ||
    assertion_failed "CW3 second spawnOn did not move worker 1's home wake count by +1" "record: $line"
  [ "$w0c" -eq "$w0a" ] ||
    assertion_failed "CW3 second spawnOn moved worker 0's home wake count" "record: $line"
  [ "$wrapc" -eq "$wrapa" ] ||
    assertion_failed "CW3 second spawnOn moved the process-wide carrier wake" "record: $line"
  [ "$wrapp" -ge "$((wrapc + 1))" ] ||
    assertion_failed "CW3 tryPushPinnedRaw did not move the process-wide wrapper" "record: $line"
  [ "$wraps" -ge "$((wrapp + 1))" ] ||
    assertion_failed "CW3 Executor.stop did not move the process-wide wrapper" "record: $line"
  require_nat "$line" "CW3 bodies" bodyATid bodyALaneWorker bodyA2Tid bodyA2LaneWorker \
    bodiesOnWorker0 bodiesOnWorker1 lifecycleBTid lifecycleBLaneWorker lifecycleBRuns \
    lifecycleOldTid lifecycleNewWorker1Tid
  require_eq "$line" bodyALaneWorker 1 "CW3 first body lane worker is not 1"
  require_eq "$line" bodyATokenSame yes "CW3 first body lane token is not e's"
  require_same "$line" bodyATid worker1OwnerTid "CW3 first body did not run on worker 1's carrier"
  require_eq "$line" bodyA2LaneWorker 1 "CW3 second body lane worker is not 1"
  require_eq "$line" bodyA2TokenSame yes "CW3 second body lane token is not e's"
  require_same "$line" bodyA2Tid worker1OwnerTid "CW3 second body did not run on worker 1's carrier"
  require_eq "$line" bodiesOnWorker0 0 "CW3 a body ran on worker 0"
  require_eq "$line" bodiesOnWorker1 2 "CW3 bodies did not record worker 1"
  require_eq "$line" awaitAValue a-value "CW3 first awaited value did not cross unchanged"
  require_eq "$line" awaitA2Value a2-value "CW3 second awaited value did not cross unchanged"
  require_eq "$line" lifecycleJoined "error:cw3-hook-fail" "CW3 failed carrier join did not report the hook error"
  require_eq "$line" lifecycleSpawnB ok "CW3 spawnOn after released-loop failed carrier was refused"
  require_eq "$line" lifecycleBLaneWorker 1 "CW3 lifecycle body lane worker is not 1"
  require_eq "$line" lifecycleBTokenSame yes "CW3 lifecycle body lane token is not e2's"
  require_eq "$line" lifecycleBRuns 1 "CW3 lifecycle body did not run exactly once"
  require_same "$line" lifecycleBTid lifecycleNewWorker1Tid "CW3 lifecycle body did not run on the restarted carrier"
  require_eq "$line" lifecycleBValue b-value "CW3 lifecycle awaited value did not cross unchanged"
  printf 'chosen-worker-placement-contract|CW3|ok|w1Before=%s|w1AfterA=%s|w1AfterA2=%s|wrapBefore=%s|wrapAfterA=%s|wrapAfterPinned=%s|wrapAfterStop=%s\n' \
    "$w1b" "$w1a" "$w1c" "$wrapb" "$wrapa" "$wrapp" "$wraps"
  ;;
CW4)
  line="$(one_row '^cw4\|' "CW4 record")"
  require_shape "$line" cw4 outRange2 outRange99 postStop refusedBodyRuns controlSpawn \
    controlOwnerTid controlTid controlLaneWorker controlTokenSame controlBodyValue \
    controlAwaitValue controlBodyRuns error
  require_eq "$line" error none "CW4 recorded a setup error"
  require_eq "$line" outRange2 "error:invalidWorker" "CW4 worker == workerCount did not return invalidWorker"
  require_eq "$line" outRange99 "error:invalidWorker" "CW4 worker 99 did not return invalidWorker"
  require_eq "$line" postStop "error:stoppedLane" "CW4 post-stop spawnOn did not return stoppedLane"
  require_eq "$line" refusedBodyRuns 0 "CW4 a refused spawnOn ran its body"
  require_eq "$line" controlSpawn ok "CW4 accepted control was refused"
  require_nat "$line" "CW4 control" controlOwnerTid controlTid controlLaneWorker controlBodyRuns
  require_eq "$line" controlLaneWorker 0 "CW4 control body lane worker is not 0"
  require_eq "$line" controlTokenSame yes "CW4 control body lane token is not e's"
  require_eq "$line" controlBodyRuns 1 "CW4 control body did not run exactly once"
  require_same "$line" controlTid controlOwnerTid "CW4 control body did not run on worker 0's carrier"
  require_eq "$line" controlBodyValue "control-$(field "$line" controlTid)" "CW4 control body value"
  require_same "$line" controlAwaitValue controlBodyValue "CW4 control awaited value did not cross unchanged"
  printf 'chosen-worker-placement-contract|CW4|ok|outRange2=%s|outRange99=%s|postStop=%s|refusedBodyRuns=%s|controlBodyRuns=%s\n' \
    "$(field "$line" outRange2)" "$(field "$line" outRange99)" "$(field "$line" postStop)" \
    "$(field "$line" refusedBodyRuns)" "$(field "$line" controlBodyRuns)"
  ;;
CW5)
  line="$(one_row '^cw5\|' "CW5 record")"
  require_shape "$line" cw5 aSpawn aWaiterBefore aWaiterAfter aCancel aValue aDeliveries \
    aSecondCancel aSecondValue aSecondDeliveries aBodyRuns aFollowupRan bSpawn bStarted bTid \
    bLaneWorker bTokenSame bCancel bCleanupRuns bAwaitRuns bValue bPostCancelRuns cSpawn \
    cStarted cTid cLaneWorker cTokenSame c2Spawn c2Tid c2LaneWorker c2TokenSame stopDone \
    cAwaitRuns c2AwaitRuns cValue c2Value postStopSpawn postStopBodyRuns error
  require_eq "$line" error none "CW5 recorded a setup error"
  require_eq "$line" aSpawn ok "CW5 cancel-before-run spawnOn was not accepted"
  require_nat "$line" "CW5 phase A" aWaiterBefore aWaiterAfter aDeliveries aSecondDeliveries \
    aBodyRuns aFollowupRan
  require_eq "$line" aWaiterBefore 1 "CW5 pre-cancel waiter was not registered"
  require_eq "$line" aWaiterAfter 0 "CW5 waiter remained registered after settlement"
  require_eq "$line" aCancel ok "CW5 first cancel did not return"
  require_eq "$line" aValue cancelled-a "CW5 cancel-before-run value is not the first cancel value"
  require_eq "$line" aDeliveries 1 "CW5 cancel-before-run did not deliver its waiter exactly once"
  require_eq "$line" aSecondCancel ok "CW5 second cancel did not return"
  require_eq "$line" aSecondValue cancelled-a "CW5 second cancel overwrote the first settlement"
  require_eq "$line" aSecondDeliveries 1 "CW5 second cancel delivered a duplicate waiter"
  require_eq "$line" aBodyRuns 0 "CW5 cancel-before-run body ran"
  require_eq "$line" aFollowupRan 1 "CW5 follow-up home item did not run after skipped item drain"
  require_eq "$line" bSpawn ok "CW5 cancel-after-start spawnOn was not accepted"
  require_nat "$line" "CW5 phase B" bStarted bTid bLaneWorker bCleanupRuns bAwaitRuns bPostCancelRuns
  require_eq "$line" bStarted 1 "CW5 phase B body did not start"
  require_eq "$line" bLaneWorker 1 "CW5 phase B body lane worker is not 1"
  require_eq "$line" bTokenSame yes "CW5 phase B body lane token is not e2's"
  require_eq "$line" bCancel ok "CW5 phase B cancel did not return"
  require_eq "$line" bCleanupRuns 1 "CW5 phase B finalizer did not run exactly once"
  require_eq "$line" bAwaitRuns 1 "CW5 phase B waiter continuation did not run exactly once"
  require_eq "$line" bValue cancelled-b "CW5 phase B settlement is not the cancel value"
  require_eq "$line" bPostCancelRuns 0 "CW5 phase B body continuation ran after cancel"
  require_eq "$line" cSpawn ok "CW5 phase C first spawnOn was not accepted"
  require_eq "$line" cStarted 1 "CW5 phase C body did not start"
  require_nat "$line" "CW5 phase C" cTid cLaneWorker c2Tid c2LaneWorker cAwaitRuns c2AwaitRuns \
    postStopBodyRuns
  require_eq "$line" cLaneWorker 1 "CW5 phase C body lane worker is not 1"
  require_eq "$line" cTokenSame yes "CW5 phase C body lane token is not e3's"
  require_eq "$line" c2Spawn ok "CW5 phase C second spawnOn was not accepted"
  require_eq "$line" c2LaneWorker 1 "CW5 phase C second body lane worker is not 1"
  require_eq "$line" c2TokenSame yes "CW5 phase C second body lane token is not e3's"
  require_eq "$line" stopDone yes "CW5 phase C stop did not return"
  require_eq "$line" cAwaitRuns 1 "CW5 phase C first waiter continuation did not run once"
  require_eq "$line" c2AwaitRuns 1 "CW5 phase C second waiter continuation did not run once"
  require_eq "$line" cValue c-value "CW5 phase C first value did not cross unchanged"
  require_eq "$line" c2Value c2-value "CW5 phase C second value did not cross unchanged"
  require_eq "$line" postStopSpawn "error:stoppedLane" "CW5 post-stop spawnOn did not return stoppedLane"
  require_eq "$line" postStopBodyRuns 0 "CW5 post-stop refused body ran"
  printf 'chosen-worker-placement-contract|CW5|ok|aValue=%s|aDeliveries=%s|bCleanupRuns=%s|bValue=%s|cValue=%s|c2Value=%s|postStopSpawn=%s\n' \
    "$(field "$line" aValue)" "$(field "$line" aDeliveries)" "$(field "$line" bCleanupRuns)" \
    "$(field "$line" bValue)" "$(field "$line" cValue)" "$(field "$line" c2Value)" \
    "$(field "$line" postStopSpawn)"
  ;;
CW6)
  line="$(one_row '^cw6\|' "CW6 record")"
  require_shape "$line" cw6 aTid aLaneWorker aTokenSameA aTokenSameB bSpawn bTid bLaneWorker \
    bTokenSameB bTokenSameA cSpawn cTid cLaneWorker cTokenSameB cTokenSameA bValue cValue \
    workerA1Tid workerB0Tid workerB1Tid obsACount obsBCount error
  require_eq "$line" error none "CW6 recorded a setup error"
  require_eq "$line" aLaneWorker 1 "CW6 A step lane worker is not 1"
  require_eq "$line" aTokenSameA yes "CW6 A step lane token is not eA's"
  require_eq "$line" aTokenSameB no "CW6 A step lane token matches eB"
  require_nat "$line" "CW6 tids" aTid workerA1Tid workerB0Tid workerB1Tid obsACount obsBCount
  require_same "$line" aTid workerA1Tid "CW6 A step did not run on A worker 1's carrier thread"
  require_eq "$line" bSpawn ok "CW6 cross-executor spawnOn was refused"
  require_nat "$line" "CW6 bodies" bTid bLaneWorker cTid cLaneWorker
  require_eq "$line" bLaneWorker 1 "CW6 b body lane worker is not 1"
  require_eq "$line" bTokenSameB yes "CW6 b body lane token is not eB's"
  require_eq "$line" bTokenSameA no "CW6 b body lane token matches eA"
  require_same "$line" bTid workerB1Tid "CW6 b body did not run on B worker 1's carrier thread"
  require_diff "$line" bTid workerA1Tid "CW6 b body ran on A's carrier thread"
  require_eq "$line" cSpawn ok "CW6 control Spawn.spawn did not return"
  require_eq "$line" cLaneWorker 0 "CW6 control body lane worker is not 0"
  require_eq "$line" cTokenSameB yes "CW6 control body lane token is not eB's"
  require_eq "$line" cTokenSameA no "CW6 control body lane token matches eA"
  require_same "$line" cTid workerB0Tid "CW6 control body did not run on B worker 0's carrier thread"
  require_diff "$line" cTid workerA1Tid "CW6 control body ran on A's carrier thread"
  require_eq "$line" bValue b-value "CW6 b awaited value did not cross unchanged"
  require_eq "$line" cValue c-value "CW6 c awaited value did not cross unchanged"
  require_eq "$line" obsACount 1 "CW6 A expected one started carrier observation"
  require_eq "$line" obsBCount 2 "CW6 B expected two started carrier observations"
  printf 'chosen-worker-placement-contract|CW6|ok|aTid=%s|bTid=%s|cTid=%s|workerA1Tid=%s|workerB0Tid=%s|workerB1Tid=%s\n' \
    "$(field "$line" aTid)" "$(field "$line" bTid)" "$(field "$line" cTid)" \
    "$(field "$line" workerA1Tid)" "$(field "$line" workerB0Tid)" "$(field "$line" workerB1Tid)"
  ;;
esac

exit 0
