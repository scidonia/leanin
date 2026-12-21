#!/usr/bin/env bash
#
# Source-boundary contract for the wait paths that must not poll with `IO.sleep`. See
# tests/async-wait-contract.md.
#
# Usage, from the repository root:
#   nix develop -c bash tests/async-wait-contract.sh AP1
#   bash tests/async-wait-contract.sh AP1
#
# The fixture is a pure shell text scan over repository source: no Lean build, executable, network,
# live clock or external service is reached. It locates the repository root from its own path and may
# be pointed at another tree with `LEANIN_ROOT=<tree>`; it does not change directory.
#
# Exit status: 0 when all seven targeted blocks have zero code `IO.sleep` hits and both same-run
# controls hold; 1 when the well-formed record's assertion fails; 2 on a setup error before the
# assertion (missing, duplicate or empty block, failed control or parser self-test, malformed record,
# missing source file, or unknown selector).

set -uo pipefail
export LC_ALL=C

script_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)" || {
  printf 'async-wait-contract: SETUP ERROR: cannot locate the repository root from the script path\n' >&2
  exit 2
}
readonly script_root
readonly root="${LEANIN_ROOT:-$script_root}"

readonly scenario="${1:-}"
case "$scenario" in
  AP1) ;;
  *)
    printf 'async-wait-contract: SETUP ERROR: usage: %s AP1\n' "$0" >&2
    exit 2
    ;;
esac

setup_error() {
  printf 'async-wait-contract: SETUP ERROR: %s\n' "$1" >&2
  shift
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 2
}

assertion_failed() {
  printf 'async-wait-contract: %s assertion failed: %s\n' "$scenario" "$1" >&2
  shift
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 1
}

printf 'async-wait-contract: %s root=%s\n' "$scenario" "$root" >&2
[ -d "$root" ] || setup_error "repository root does not exist: $root"

# field <record> <key> — the record's single nonempty `key=` value; exits nonzero when absent or repeated.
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

# record_is <body> <key>... — true when the `|`-separated body splits into exactly those keys, in that
# order, each nonempty and unique. An extra, missing, reordered, duplicated or empty field is rejected.
record_is() {
  local body="$1"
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
  done < <(printf '%s\n' "$body" | tr '|' '\n')
  [ "$n" -eq "${#want[@]}" ]
}

# record_shape_ok <record> <head> <key>... — true when the head matches and the body has exactly the
# named fields in order.
record_shape_ok() {
  local rec="$1" head="$2"
  shift 2
  [ "${rec%%|*}" = "$head" ] || return 1
  [ "$rec" != "$head" ] || return 1
  record_is "${rec#*|}" "$@"
}

# Self-test the record parser so a malformed record cannot pass as a well-formed observation. The
# canonical record must be accepted and every malformed near miss rejected; a failure is a setup error.
self_test_record_parser() {
  local canonical="record:asyncwait|case=AP1|targeted=7|clean=7|sleepHits=0|affirmative=yes|nearMiss=clean"
  local keys=(case targeted clean sleepHits affirmative nearMiss)
  local bad
  record_shape_ok "$canonical" "record:asyncwait" "${keys[@]}" ||
    setup_error "record parser self-test: canonical record was rejected" "record: $canonical"
  [ "$(field "$canonical" case)" = "AP1" ] ||
    setup_error "record parser self-test: case field did not bind"
  [ "$(field "$canonical" targeted)" = "7" ] ||
    setup_error "record parser self-test: targeted field did not bind"
  for bad in \
    "record:asyncwait|case=AP1|targeted=7|clean=7|sleepHits=0|affirmative=yes" \
    "record:asyncwait|targeted=7|case=AP1|clean=7|sleepHits=0|affirmative=yes|nearMiss=clean" \
    "record:asyncwait|case=AP1|targeted=7|clean=7|clean=1|sleepHits=0|affirmative=yes|nearMiss=clean" \
    "record:asyncwait|case=AP1|targeted=7|clean=|sleepHits=0|affirmative=yes|nearMiss=clean" \
    "record:asyncwait|case=AP1|targeted=7|clean=7|sleepHits=0|affirmative=yes|nearMiss=clean|" \
    "record:other|case=AP1|targeted=7|clean=7|sleepHits=0|affirmative=yes|nearMiss=clean"; do
    if record_shape_ok "$bad" "record:asyncwait" "${keys[@]}"; then
      setup_error "record parser self-test: malformed record was accepted" "record: $bad"
    fi
  done
}

# extract_block <file> <declaration> — print the block beginning at the single column-0 declaration
# line and ending immediately before the next non-empty column-0 top-level command or comment. Exit 3
# when the declaration is absent, 4 when it occurs more than once, 1 on an awk failure.
extract_block() {
  local file="$1" decl="$2"
  [ -f "$file" ] || return 5
  awk -v decl="$decl" '
    function decl_match(line,   rest) {
      if (substr(line, 1, length(decl)) != decl) return 0
      rest = substr(line, length(decl) + 1, 1)
      if (rest == "") return 1
      return rest ~ /[[:space:](]/
    }
    function is_top(line) {
      if (line == "") return 0
      if (line ~ /^(def |private def |partial def |protected def |theorem |lemma |structure |inductive |opaque |abbrev |instance |namespace |end |section |mutual |@\[|\/--|\/-!|#)/) return 1
      return 0
    }
    BEGIN { count = 0; started = 0; done = 0 }
    {
      line = $0
      if (decl_match(line)) {
        count++
        if (count == 1) {
          started = 1
          print line
          next
        }
      }
      if (started && !done) {
        if (is_top(line)) {
          done = 1
          next
        }
        print line
      }
    }
    END {
      if (count == 0) exit 3
      if (count > 1) exit 4
    }
  ' "$file"
}

# strip_comments — read a block on stdin and print its code lines with `--` line comments and
# `/- ... -/` block comments removed (nested block comments per Lean syntax). Blocks may span lines.
strip_comments() {
  awk '
    BEGIN { depth = 0 }
    {
      line = $0
      out = ""
      i = 1
      n = length(line)
      while (i <= n) {
        two = substr(line, i, 2)
        if (depth > 0) {
          if (two == "/-") {
            depth++
            i += 2
            out = out " "
          } else if (two == "-/") {
            depth--
            i += 2
            out = out " "
          } else {
            i++
          }
        } else {
          if (two == "--") {
            break
          } else if (two == "/-") {
            depth = 1
            i += 2
            out = out " "
          } else {
            out = out substr(line, i, 1)
            i++
          }
        }
      }
      print out
    }
  '
}

# count_sleep_hits — read a block on stdin and print the number of comment-stripped lines matching the
# `IO.sleep` call token.
count_sleep_hits() {
  local hits
  hits="$(strip_comments | grep -Ec '(^|[^A-Za-z0-9_])IO\.sleep([^A-Za-z0-9_]|$)' || true)"
  printf '%s' "${hits:-0}"
}

self_test_record_parser

# Same-run affirmative control: a synthetic Lean-shaped block with `IO.sleep 1` in code must yield
# exactly one hit on the same scanner.
affirmative_block='def syntheticWaitBlock : IO Unit := do
  IO.sleep 1'
affirmative_hits="$(printf '%s\n' "$affirmative_block" | count_sleep_hits)"
is_nat "$affirmative_hits" ||
  setup_error "affirmative control: hit count is not a decimal observation (got '$affirmative_hits')"
[ "$affirmative_hits" -eq 1 ] ||
  setup_error "affirmative control: expected 1 code IO.sleep hit, got $affirmative_hits" \
    "snippet: $affirmative_block"

# Same-run near-miss control: a comment-only `-- IO.sleep 1` plus an `IO.sleepy` identifier must
# yield zero hits on the same scanner.
near_miss_block='-- IO.sleep 1
def nearMissBlock : IO Unit := do
  pure IO.sleepy'
near_miss_hits="$(printf '%s\n' "$near_miss_block" | count_sleep_hits)"
is_nat "$near_miss_hits" ||
  setup_error "near-miss control: hit count is not a decimal observation (got '$near_miss_hits')"
[ "$near_miss_hits" -eq 0 ] ||
  setup_error "near-miss control: expected 0 code IO.sleep hits, got $near_miss_hits" \
    "snippet: $near_miss_block"

readonly affirmative="yes"
readonly near_miss="clean"

target_files=(
  "LeanIn/Runtime/Driver.lean"
  "LeanIn/Runtime/Driver.lean"
  "LeanIn/Runtime/Driver.lean"
  "LeanIn/Runtime/Net.lean"
  "LeanIn/Runtime/Net.lean"
  "LeanIn/Sched/Executor.lean"
  "LeanIn/Sched/Executor.lean"
)
target_decls=(
  "def blockOnWith"
  "def blockOnIo"
  "def blockOnCarrierLoop"
  "private def waitCarriers"
  "private def blockOnPinnedCarrierLoop"
  "def Executor.waitFinished"
  "def Executor.drainAfterStop"
)
target_labels=(
  "Driver.blockOnWith"
  "Driver.blockOnIo"
  "Driver.blockOnCarrierLoop"
  "Net.waitCarriers"
  "Net.blockOnPinnedCarrierLoop"
  "Executor.waitFinished"
  "Executor.drainAfterStop"
)

readonly targeted=7
[ "${#target_files[@]}" -eq "$targeted" ] ||
  setup_error "the fixture lists ${#target_files[@]} target blocks, not $targeted"

clean=0
sleep_hits=0
dirty_blocks=""

for idx in "${!target_files[@]}"; do
  rel="${target_files[$idx]}"
  decl="${target_decls[$idx]}"
  label="${target_labels[$idx]}"
  file="$root/$rel"

  block="$(extract_block "$file" "$decl")"
  rc=$?
  case "$rc" in
    0) ;;
    3) setup_error "target declaration '$decl' is absent from $file" "root: $root" ;;
    4) setup_error "target declaration '$decl' occurs more than once in $file" "root: $root" ;;
    5) setup_error "target source file is absent: $file" "root: $root" ;;
    *) setup_error "cannot extract '$decl' from $file (status $rc)" "root: $root" ;;
  esac

  non_space="${block//[[:space:]]/}"
  [ -n "$non_space" ] ||
    setup_error "target block '$decl' in $file is empty" "root: $root"

  hits="$(printf '%s\n' "$block" | count_sleep_hits)"
  is_nat "$hits" ||
    setup_error "target block '$label': hit count is not a decimal observation (got '$hits')"

  printf 'async-wait-contract: %s block=%s file=%s hits=%s\n' \
    "$scenario" "$label" "$rel" "$hits" >&2

  if [ "$hits" -eq 0 ]; then
    clean=$((clean + 1))
  else
    if [ -z "$dirty_blocks" ]; then
      dirty_blocks="$label=$hits"
    else
      dirty_blocks="$dirty_blocks,$label=$hits"
    fi
  fi
  sleep_hits=$((sleep_hits + hits))
done

record="record:asyncwait|case=AP1|targeted=$targeted|clean=$clean|sleepHits=$sleep_hits|affirmative=$affirmative|nearMiss=$near_miss"

readonly record_fields=(case targeted clean sleepHits affirmative nearMiss)
if ! record_shape_ok "$record" "record:asyncwait" "${record_fields[@]}"; then
  setup_error "the observed record does not have the contract's shape" "record: $record"
fi
[ "$(field "$record" case)" = "AP1" ] ||
  setup_error "the observed record names the wrong scenario" "record: $record"
[ "$(field "$record" targeted)" = "$targeted" ] ||
  setup_error "the observed record has an unexpected targeted count" "record: $record"
is_nat "$(field "$record" clean)" ||
  setup_error "the observed record has a non-decimal clean count" "record: $record"
is_nat "$(field "$record" sleepHits)" ||
  setup_error "the observed record has a non-decimal sleepHits count" "record: $record"
case "$(field "$record" affirmative)" in
  yes | no) ;;
  *) setup_error "the observed record has an invalid affirmative field" "record: $record" ;;
esac
case "$(field "$record" nearMiss)" in
  clean | flagged) ;;
  *) setup_error "the observed record has an invalid nearMiss field" "record: $record" ;;
esac

printf '%s\n' "$record"

if [ "$clean" -eq "$targeted" ] && [ "$sleep_hits" -eq 0 ] &&
  [ "$affirmative" = "yes" ] && [ "$near_miss" = "clean" ]; then
  exit 0
fi

assertion_failed "not every targeted block is free of code IO.sleep calls" \
  "expected clean=$targeted sleepHits=0 affirmative=yes nearMiss=clean" \
  "observed clean=$clean sleepHits=$sleep_hits affirmative=$affirmative nearMiss=$near_miss" \
  "dirty blocks: ${dirty_blocks:-none}"
