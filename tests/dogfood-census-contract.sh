#!/usr/bin/env bash
#
# DC1 — the internal CPS census count matches the pinned values. See tests/dogfood-census-contract.md.
# DC2 — the retired pinned-selection symbols and contract tokens are absent, and the retirement reason is
#       recorded in the TCP client contract page. See tests/dogfood-census-contract.md.
# DC3 — the migrated TcpClient programs carry authored machine-form declarations, their plain-def forms are
#       absent, and the retained per-file marker arm equals its pinned values. See tests/dogfood-census-contract.md.
# DC4 — the migrated StreamContract programs carry authored machine-form declarations, their plain-def forms
#       are absent, and the retained per-file marker arm equals its pinned values. See tests/dogfood-census-contract.md.
#
# A pure text scan over LeanIn/Exe/*.lean, LeanIn/Test/*.lean, tests/*.lean and tests/*.sh under LC_ALL=C.
# Four per-marker line counts (grep -c, summed):
#   M1  continuation lambdas
#   M2  direct continuation invocations
#   M3a typed Task.EAsync program declarations
#   M3b typed Task.Async program declarations
#
# Usage, from the repository root:
#   nix develop -c bash tests/dogfood-census-contract.sh DC1
#   nix develop -c bash tests/dogfood-census-contract.sh DC2
#   nix develop -c bash tests/dogfood-census-contract.sh DC3
#   nix develop -c bash tests/dogfood-census-contract.sh DC4
#
# Exit 0 when every pinned value, declaration-form assertion, absence assertion, retirement-content check and
# affirmative control holds; exit 1 when the selected scenario's own Then fails (a divergence is reported with
# the marker class, needle, name, pattern or missing content, found vs expected); exit 2 on a setup failure
# (unknown usage, a missing or empty scope glob family, a missing scan file, or a detector read error).

set -uo pipefail
export LC_ALL=C

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)" || {
  printf 'dogfood-census-contract: SETUP ERROR: cannot resolve the repository root\n' >&2
  exit 2
}
cd "$repo_root" || {
  printf 'dogfood-census-contract: SETUP ERROR: cannot enter %s\n' "$repo_root" >&2
  exit 2
}

setup_error() {
  printf 'dogfood-census-contract: SETUP ERROR: %s\n' "$1" >&2
  shift
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 2
}

assertion_failed() {
  printf 'dogfood-census-contract: %s assertion failed:\n' "${scenario:-DC1}" >&2
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 1
}

scenario="${1:-}"
case "$scenario" in
  DC1|DC2|DC3|DC4) ;;
  *)
    setup_error "usage: $0 DC1|DC2|DC3|DC4"
    ;;
esac

if [ "$scenario" = DC2 ]; then
  # DC2 — absence scan over the Lean tree and the TCP client contract fixture, with the retirement reason
  # required in the contract page. Every scanned token and synthetic control string is assembled from split
  # quoted fragments so this fixture's own bytes never carry one contiguously.
  tok_word="ra""ce""2"
  tok_pin="pin""ned"
  tok_Pin="Pin""ned"
  tok_Race2="Ra""ce""2"
  tok_pinrace="${tok_pin}${tok_word}"
  tok_run="run""Pin""ned${tok_Race2}"
  tok_arm="${tok_word}""Read""Arm"
  tok_prs="PR""S2"
  tok_prs_low="pr""s2"
  tok_prs1="PR""S1"
  tok_prs1_low="pr""s1"
  tok_pinspawn="Pin""ned.spawn"
  tok_pinrace_dot="${tok_Pin}.${tok_word}"

  pat_word="(^|[^A-Za-z0-9_])${tok_word}([^A-Za-z0-9_]|\$)"
  pat_deleted="${tok_pinrace}|${tok_run}|${tok_arm}"
  pat_contract="${tok_prs}|${tok_prs_low}|${tok_pinrace}"
  pat_spawn="${tok_Pin}"'\.'"spawn"
  heading_pat="^## Retired: ${tok_prs}"

  shopt -s globstar nullglob
  lean_files=(LeanIn/**/*.lean)
  if [ "${#lean_files[@]}" -eq 0 ]; then
    setup_error "DC2 scan scope is missing or empty" "scope: LeanIn/**/*.lean"
  fi
  for file in "${lean_files[@]}" tests/tcp-client-contract.sh tests/tcp-client-contract.md; do
    [ -r "$file" ] || setup_error "DC2 scan file is missing or unreadable: $file"
  done

  dc2_scan() { # <extended:0|1> <pattern> <file...>
    local ext="$1" pat="$2"
    shift 2
    if [ "$ext" = 1 ]; then
      grep -nHE -e "$pat" -- "$@"
    else
      grep -nH -e "$pat" -- "$@"
    fi
  }

  dc2_read() { # <extended:0|1> <pattern> <file...>; sets dc2_out and dc2_status
    local ext="$1" pat="$2"
    shift 2
    dc2_out="$(dc2_scan "$ext" "$pat" "$@")"
    dc2_status=$?
  }

  dc2_count_lines() { # <string>
    if [ -z "$1" ]; then
      printf '0'
    else
      printf '%s\n' "$1" | wc -l | tr -d ' '
    fi
  }

  dc2_hit_lines() { # <string>
    if [ -n "$1" ]; then
      printf '%s\n' "$1" | cut -d: -f1,2
    fi
  }

  dc2_synth_matches() { # <extended:0|1> <pattern> <text>
    local ext="$1" pat="$2" text="$3"
    if [ "$ext" = 1 ]; then
      grep -qE -e "$pat" <<< "$text"
    else
      grep -q -e "$pat" <<< "$text"
    fi
  }

  dc2_require_hit() { # <label> <extended:0|1> <pattern> <text>
    if ! dc2_synth_matches "$2" "$3" "$4"; then
      setup_error "DC2 detector-validity control failed: $1 was not flagged by the absence detector"
    fi
  }

  dc2_require_nohit() { # <label> <extended:0|1> <pattern> <text>
    if dc2_synth_matches "$2" "$3" "$4"; then
      setup_error "DC2 detector-validity control failed: $1 was flagged by the absence detector"
    fi
  }

  # --- Same-run affirmative and synthetic detector-validity controls, before absence readings -----------
  dc2_read 1 "$pat_spawn" "${lean_files[@]}"
  if [ "$dc2_status" -gt 1 ]; then
    setup_error "DC2 affirmative control detector failed to read LeanIn/**/*.lean (grep status $dc2_status)"
  fi
  spawn_hits="$(dc2_hit_lines "$dc2_out")"
  spawn_count="$(dc2_count_lines "$dc2_out")"
  if [ "$spawn_count" -lt 1 ]; then
    setup_error "DC2 affirmative control failed: pattern [$pat_spawn] found no hit in LeanIn/**/*.lean"
  fi
  if ! grep -q '^LeanIn/Runtime/Net\.lean:' <<< "$spawn_hits"; then
    setup_error "DC2 affirmative control failed: pattern [$pat_spawn] has no hit in LeanIn/Runtime/Net.lean"
  fi

  dc2_read 1 "$tok_prs1" tests/tcp-client-contract.sh
  if [ "$dc2_status" -gt 1 ]; then
    setup_error "DC2 affirmative control detector failed to read tests/tcp-client-contract.sh (grep status $dc2_status)"
  fi
  if [ "$(dc2_count_lines "$dc2_out")" -lt 1 ]; then
    setup_error "DC2 affirmative control failed: pattern [$tok_prs1] found no hit in tests/tcp-client-contract.sh"
  fi

  syn_def="def ${tok_word}"
  syn_runtime="Run""time.${tok_Pin}.${tok_word}"
  syn_pinrace="${tok_pinrace}"
  syn_run="${tok_run}"
  syn_arm="${tok_arm}"
  syn_benign_word="tr""ace""2_""unowned_failure_adoption_witness"
  syn_spawn="${tok_pinspawn}"
  syn_contract_both="${tok_prs}) ${tok_prs_low}"
  syn_contract_pinrace="${tok_pinrace}"
  syn_contract_retained="${tok_prs1}) ${tok_prs1_low}"

  dc2_require_hit "near-miss word-boundary #1" 1 "$pat_word" "$syn_def"
  dc2_require_hit "near-miss word-boundary #2" 1 "$pat_word" "$syn_runtime"
  dc2_require_hit "near-miss deleted-name #1" 1 "$pat_deleted" "$syn_pinrace"
  dc2_require_hit "near-miss deleted-name #2" 1 "$pat_deleted" "$syn_run"
  dc2_require_hit "near-miss deleted-name #3" 1 "$pat_deleted" "$syn_arm"
  dc2_require_nohit "benign word-boundary #1" 1 "$pat_word" "$syn_benign_word"
  dc2_require_nohit "benign word-boundary #2" 1 "$pat_word" "$syn_spawn"
  dc2_require_hit "near-miss contract-script #1" 1 "$pat_contract" "$syn_contract_both"
  dc2_require_hit "near-miss contract-script #2" 1 "$pat_contract" "$syn_contract_pinrace"
  dc2_require_nohit "benign contract-script #1" 1 "$pat_contract" "$syn_contract_retained"

  # --- DC2 Then assertions: absence hits and the recorded retirement reason ------------------------------
  failures=()

  dc2_read 1 "$pat_word" "${lean_files[@]}"
  if [ "$dc2_status" -gt 1 ]; then
    setup_error "DC2 detector failed to read LeanIn/**/*.lean (grep status $dc2_status)"
  fi
  hit_count="$(dc2_count_lines "$dc2_out")"
  if [ "$hit_count" != 0 ]; then
    failures+=("assertion 1: LeanIn/**/*.lean pattern [$pat_word]: found=$hit_count expected=0")
    while IFS= read -r hit; do
      [ -n "$hit" ] && failures+=("  hit: $hit")
    done <<< "$(dc2_hit_lines "$dc2_out")"
  fi

  dc2_read 1 "$pat_deleted" "${lean_files[@]}"
  if [ "$dc2_status" -gt 1 ]; then
    setup_error "DC2 detector failed to read LeanIn/**/*.lean (grep status $dc2_status)"
  fi
  hit_count="$(dc2_count_lines "$dc2_out")"
  if [ "$hit_count" != 0 ]; then
    failures+=("assertion 2: LeanIn/**/*.lean pattern [$pat_deleted]: found=$hit_count expected=0")
    while IFS= read -r hit; do
      [ -n "$hit" ] && failures+=("  hit: $hit")
    done <<< "$(dc2_hit_lines "$dc2_out")"
  fi

  dc2_read 1 "$pat_contract" tests/tcp-client-contract.sh
  if [ "$dc2_status" -gt 1 ]; then
    setup_error "DC2 detector failed to read tests/tcp-client-contract.sh (grep status $dc2_status)"
  fi
  hit_count="$(dc2_count_lines "$dc2_out")"
  if [ "$hit_count" != 0 ]; then
    failures+=("assertion 3: tests/tcp-client-contract.sh pattern [$pat_contract]: found=$hit_count expected=0")
    while IFS= read -r hit; do
      [ -n "$hit" ] && failures+=("  hit: $hit")
    done <<< "$(dc2_hit_lines "$dc2_out")"
  fi

  dc2_read 1 "$heading_pat" tests/tcp-client-contract.md
  if [ "$dc2_status" -gt 1 ]; then
    setup_error "DC2 detector failed to read tests/tcp-client-contract.md (grep status $dc2_status)"
  fi
  if [ "$(dc2_count_lines "$dc2_out")" -lt 1 ]; then
    failures+=("assertion 4: tests/tcp-client-contract.md missing line matching [$heading_pat] (found=0 expected>=1)")
  fi
  for needle in "persistent-read-probe" "$tok_pinrace_dot"; do
    found="$(grep -cF -e "$needle" -- tests/tcp-client-contract.md)"
    grep_status=$?
    if [ "$grep_status" -gt 1 ]; then
      setup_error "DC2 detector failed to read tests/tcp-client-contract.md (grep status $grep_status)"
    fi
    if [ "$found" -lt 1 ]; then
      failures+=("assertion 4: tests/tcp-client-contract.md missing required content [$needle] (found=$found expected>=1)")
    fi
  done

  if [ "${#failures[@]}" -ne 0 ]; then
    assertion_failed "${failures[@]}"
  fi

  printf 'dc2 ok: LeanIn/**/*.lean absence 0/0; contract-script absence 0; retirement reason recorded; controls hold\n'
  exit 0
fi

if [ "$scenario" = DC3 ]; then
  # DC3 — migrated TcpClient machine-form declarations, plain-def absence, and per-file marker arm.
  # Marker patterns, declaration patterns and synthetic strings are assembled from split fragments so this
  # fixture's own bytes carry none of the scanned patterns contiguously.
  m1_pat="$(printf '\342\237\250')fun"
  m2_pat="$(printf '\\.')step "
  m3a_pat=': (LeanIn\.)?Task\.EAsync'
  m3b_pat=': (LeanIn\.)?Task\.Async'

  dc3_target="LeanIn/Exe/TcpClient.lean"
  dc3_control="LeanIn/Test/Control.lean"
  dc3_echo="LeanIn/Exe/DefuncEcho.lean"
  for file in "$dc3_target" "$dc3_control" "$dc3_echo"; do
    [ -r "$file" ] || setup_error "DC3 scan file is missing or unreadable: $file"
  done

  dc3_names=(exchange v6Program hostProgram reportConnect refusedProgram deadlineProgram closeSerialProgram)

  dc3_scan() { # <extended:0|1> <pattern> <file>; sets dc3_out and dc3_status
    local ext="$1" pat="$2" file="$3"
    if [ "$ext" = 1 ]; then
      dc3_out="$(grep -nHE -e "$pat" -- "$file")"
    else
      dc3_out="$(grep -nH -e "$pat" -- "$file")"
    fi
    dc3_status=$?
  }

  dc3_count_lines() { # <string>
    if [ -z "$1" ]; then
      printf '0'
    else
      printf '%s\n' "$1" | wc -l | tr -d ' '
    fi
  }

  dc3_hit_lines() { # <string>
    if [ -n "$1" ]; then
      printf '%s\n' "$1" | cut -d: -f1,2
    fi
  }

  dc3_marker_count() { # <extended:0|1> <pattern> <file>; sets dc3_marker_out/dc3_marker_status
    local ext="$1" pat="$2" file="$3"
    if [ "$ext" = 1 ]; then
      dc3_marker_out="$(grep -cE -e "$pat" -- "$file")"
    else
      dc3_marker_out="$(grep -c -e "$pat" -- "$file")"
    fi
    dc3_marker_status=$?
  }

  dc3_require_marker_read() { # <label> <value> <status>
    if [ "$3" -gt 1 ]; then
      setup_error "DC3 detector failed to read $1 (grep status $3)"
    fi
    case "$2" in
      '' | *[!0-9]*)
        setup_error "DC3 detector returned a non-numeric count for $1: '$2'"
        ;;
    esac
  }

  dc3_synth_matches() { # <extended:0|1> <pattern> <text>
    local ext="$1" pat="$2" text="$3"
    if [ "$ext" = 1 ]; then
      grep -qE -e "$pat" <<< "$text"
    else
      grep -q -e "$pat" <<< "$text"
    fi
  }

  dc3_require_hit() { # <label> <extended:0|1> <pattern> <text>
    if ! dc3_synth_matches "$2" "$3" "$4"; then
      setup_error "DC3 detector-validity control failed: $1 was not flagged"
    fi
  }

  dc3_require_nohit() { # <label> <extended:0|1> <pattern> <text>
    if dc3_synth_matches "$2" "$3" "$4"; then
      setup_error "DC3 detector-validity control failed: $1 was flagged"
    fi
  }

  # --- Same-run affirmative and synthetic detector-validity controls, before assertions -----------------
  pat_async_control="^private[[:space:]]+async[[:space:]]+def[[:space:]]+miTwoWrapperHost([^A-Za-z0-9_]|\$)"
  dc3_scan 1 "$pat_async_control" "$dc3_control"
  if [ "$dc3_status" -gt 1 ]; then
    setup_error "DC3 affirmative control detector failed to read $dc3_control (grep status $dc3_status)"
  fi
  ctrl_async_count="$(dc3_count_lines "$dc3_out")"
  if [ "$ctrl_async_count" -lt 1 ]; then
    setup_error "DC3 affirmative control failed: async-def detector found no miTwoWrapperHost hit in $dc3_control"
  fi

  pat_plain_control="^private[[:space:]]+def[[:space:]]+runTyped([^A-Za-z0-9_]|\$)"
  dc3_scan 1 "$pat_plain_control" "$dc3_target"
  if [ "$dc3_status" -gt 1 ]; then
    setup_error "DC3 affirmative control detector failed to read $dc3_target (grep status $dc3_status)"
  fi
  ctrl_plain_count="$(dc3_count_lines "$dc3_out")"
  if [ "$ctrl_plain_count" -lt 1 ]; then
    setup_error "DC3 affirmative control failed: plain-def detector found no runTyped hit in $dc3_target"
  fi

  dc3_marker_count 0 "$m1_pat" "$dc3_control"
  dc3_require_marker_read "$dc3_control M1" "$dc3_marker_out" "$dc3_marker_status"
  if [ "$dc3_marker_out" != 48 ]; then
    setup_error "DC3 marker affirmative control failed: $dc3_control M1 found=$dc3_marker_out expected=48"
  fi

  echo_line="$(sed -n '113p' "$dc3_echo")"
  if ! grep -qE -e "$m3a_pat" <<< "$echo_line" || ! grep -qF -e 'cpsEcho' <<< "$echo_line"; then
    setup_error "DC3 marker affirmative control failed: $dc3_echo:113 does not match M3a and name cpsEcho"
  fi

  syn_m1_hit="let f := ""$(printf '\342\237\250')fun"" x => x"
  syn_m1_benign="fun ""k ctx =>"
  syn_m2_hit="a.st""ep k ctx"
  syn_m2_benign="a.st""epX k ctx"
  syn_m3a_hit="let x : ""LeanIn.Ta""sk.EAs""ync IO.Error Unit"
  syn_m3a_benign="let x : Ex""cept LeanIn.Net.Error Unit"
  syn_m3b_hit="let x : ""LeanIn.Ta""sk.As""ync Unit"
  syn_m3b_benign="async de""f x"
  syn_async_exchange="private ""async def ""exchange (u : Unit)"
  syn_plain_exchange="private ""def exchange (label : String)"
  syn_async_exchange_bare="private ""async def ""exchange"
  syn_m3a_def="private de""f x : ""LeanIn.Ta""sk.EAs""ync"

  syn_async_exchange_pat="^private[[:space:]]+async[[:space:]]+def[[:space:]]+exchange([^A-Za-z0-9_]|\$)"
  syn_plain_exchange_pat="^private[[:space:]]+def[[:space:]]+exchange([^A-Za-z0-9_]|\$)"

  dc3_require_hit "synthetic M1 near-miss" 0 "$m1_pat" "$syn_m1_hit"
  dc3_require_nohit "synthetic M1 benign" 0 "$m1_pat" "$syn_m1_benign"
  dc3_require_hit "synthetic M2 near-miss" 1 "$m2_pat" "$syn_m2_hit"
  dc3_require_nohit "synthetic M2 benign" 1 "$m2_pat" "$syn_m2_benign"
  dc3_require_hit "synthetic M3a near-miss" 1 "$m3a_pat" "$syn_m3a_hit"
  dc3_require_nohit "synthetic M3a benign" 1 "$m3a_pat" "$syn_m3a_benign"
  dc3_require_hit "synthetic M3b near-miss" 1 "$m3b_pat" "$syn_m3b_hit"
  dc3_require_nohit "synthetic M3b benign" 1 "$m3b_pat" "$syn_m3b_benign"
  dc3_require_hit "synthetic async declaration" 1 "$syn_async_exchange_pat" "$syn_async_exchange"
  dc3_require_nohit "synthetic async detector on plain declaration" 1 "$syn_async_exchange_pat" "$syn_plain_exchange"
  dc3_require_hit "synthetic plain declaration" 1 "$syn_plain_exchange_pat" "$syn_plain_exchange"
  dc3_require_nohit "synthetic plain detector on async declaration" 1 "$syn_plain_exchange_pat" "$syn_async_exchange_bare"
  dc3_require_hit "synthetic M3a declaration" 1 "$m3a_pat" "$syn_m3a_def"
  dc3_require_nohit "synthetic benign typed declaration" 1 "$m3a_pat" "$syn_m3a_benign"

  # --- DC3 Then assertions: machine declarations, plain-def absence, retained marker arm ----------------
  failures=()

  for name in "${dc3_names[@]}"; do
    pat_async="^private[[:space:]]+async[[:space:]]+def[[:space:]]+${name}([^A-Za-z0-9_]|\$)"
    dc3_scan 1 "$pat_async" "$dc3_target"
    if [ "$dc3_status" -gt 1 ]; then
      setup_error "DC3 detector failed to read $dc3_target (grep status $dc3_status)"
    fi
    found="$(dc3_count_lines "$dc3_out")"
    if [ "$found" != 1 ]; then
      failures+=("assertion 1: name=$name found=$found expected=1")
      while IFS= read -r hit; do
        [ -n "$hit" ] && failures+=("  hit: $hit")
      done <<< "$(dc3_hit_lines "$dc3_out")"
    fi
  done

  for name in "${dc3_names[@]}"; do
    pat_plain="^private[[:space:]]+def[[:space:]]+${name}([^A-Za-z0-9_]|\$)"
    dc3_scan 1 "$pat_plain" "$dc3_target"
    if [ "$dc3_status" -gt 1 ]; then
      setup_error "DC3 detector failed to read $dc3_target (grep status $dc3_status)"
    fi
    found="$(dc3_count_lines "$dc3_out")"
    if [ "$found" != 0 ]; then
      failures+=("assertion 2: name=$name found=$found expected=0")
      while IFS= read -r hit; do
        [ -n "$hit" ] && failures+=("  hit: $hit")
      done <<< "$(dc3_hit_lines "$dc3_out")"
    fi
  done

  dc3_marker_count 0 "$m1_pat" "$dc3_target"
  dc3_require_marker_read "$dc3_target M1" "$dc3_marker_out" "$dc3_marker_status"
  if [ "$dc3_marker_out" != 7 ]; then
    failures+=("assertion 3: $dc3_target marker M1: found=$dc3_marker_out expected=7")
  fi
  dc3_marker_count 1 "$m2_pat" "$dc3_target"
  dc3_require_marker_read "$dc3_target M2" "$dc3_marker_out" "$dc3_marker_status"
  if [ "$dc3_marker_out" != 5 ]; then
    failures+=("assertion 3: $dc3_target marker M2: found=$dc3_marker_out expected=5")
  fi
  dc3_marker_count 1 "$m3a_pat" "$dc3_target"
  dc3_require_marker_read "$dc3_target M3a" "$dc3_marker_out" "$dc3_marker_status"
  if [ "$dc3_marker_out" != 8 ]; then
    failures+=("assertion 3: $dc3_target marker M3a: found=$dc3_marker_out expected=8")
  fi
  dc3_marker_count 1 "$m3b_pat" "$dc3_target"
  dc3_require_marker_read "$dc3_target M3b" "$dc3_marker_out" "$dc3_marker_status"
  if [ "$dc3_marker_out" != 4 ]; then
    failures+=("assertion 3: $dc3_target marker M3b: found=$dc3_marker_out expected=4")
  fi

  if [ "${#failures[@]}" -ne 0 ]; then
    assertion_failed "${failures[@]}"
  fi

  printf 'dc3 ok: TcpClient machine declarations 7/7, plain-def absence 7/7, marker arm 7/5/8/4; controls hold\n'
  exit 0
fi

if [ "$scenario" = DC4 ]; then
  # DC4 — migrated StreamContract machine-form declarations, plain-def absence, and per-file marker arm.
  # Marker patterns, declaration patterns and synthetic strings are assembled from split fragments so this
  # fixture's own bytes carry none of the scanned patterns contiguously.
  m1_pat="$(printf '\342\237\250')fun"
  m2_pat="$(printf '\\.')step "
  m3a_pat=': (LeanIn\.)?Task\.EAsync'
  m3b_pat=': (LeanIn\.)?Task\.Async'

  dc4_target="LeanIn/Exe/StreamContract.lean"
  dc4_control="LeanIn/Test/Control.lean"
  dc4_echo="LeanIn/Exe/DefuncEcho.lean"
  for file in "$dc4_target" "$dc4_control" "$dc4_echo"; do
    [ -r "$file" ] || setup_error "DC4 scan file is missing or unreadable: $file"
  done

  dc4_names=(fakeCloseRefusedProgram fakeProgram runTcpProgram)

  dc4_scan() { # <extended:0|1> <pattern> <file>; sets dc4_out and dc4_status
    local ext="$1" pat="$2" file="$3"
    if [ "$ext" = 1 ]; then
      dc4_out="$(grep -nHE -e "$pat" -- "$file")"
    else
      dc4_out="$(grep -nH -e "$pat" -- "$file")"
    fi
    dc4_status=$?
  }

  dc4_count_lines() { # <string>
    if [ -z "$1" ]; then
      printf '0'
    else
      printf '%s\n' "$1" | wc -l | tr -d ' '
    fi
  }

  dc4_hit_lines() { # <string>
    if [ -n "$1" ]; then
      printf '%s\n' "$1" | cut -d: -f1,2
    fi
  }

  dc4_marker_count() { # <extended:0|1> <pattern> <file>; sets dc4_marker_out/dc4_marker_status
    local ext="$1" pat="$2" file="$3"
    if [ "$ext" = 1 ]; then
      dc4_marker_out="$(grep -cE -e "$pat" -- "$file")"
    else
      dc4_marker_out="$(grep -c -e "$pat" -- "$file")"
    fi
    dc4_marker_status=$?
  }

  dc4_require_marker_read() { # <label> <value> <status>
    if [ "$3" -gt 1 ]; then
      setup_error "DC4 detector failed to read $1 (grep status $3)"
    fi
    case "$2" in
      '' | *[!0-9]*)
        setup_error "DC4 detector returned a non-numeric count for $1: '$2'"
        ;;
    esac
  }

  dc4_synth_matches() { # <extended:0|1> <pattern> <text>
    local ext="$1" pat="$2" text="$3"
    if [ "$ext" = 1 ]; then
      grep -qE -e "$pat" <<< "$text"
    else
      grep -q -e "$pat" <<< "$text"
    fi
  }

  dc4_require_hit() { # <label> <extended:0|1> <pattern> <text>
    if ! dc4_synth_matches "$2" "$3" "$4"; then
      setup_error "DC4 detector-validity control failed: $1 was not flagged"
    fi
  }

  dc4_require_nohit() { # <label> <extended:0|1> <pattern> <text>
    if dc4_synth_matches "$2" "$3" "$4"; then
      setup_error "DC4 detector-validity control failed: $1 was flagged"
    fi
  }

  # --- Same-run affirmative and synthetic detector-validity controls, before assertions -----------------
  pat_async_control="^private[[:space:]]+async[[:space:]]+def[[:space:]]+miTwoWrapperHost([^A-Za-z0-9_]|\$)"
  dc4_scan 1 "$pat_async_control" "$dc4_control"
  if [ "$dc4_status" -gt 1 ]; then
    setup_error "DC4 affirmative control detector failed to read $dc4_control (grep status $dc4_status)"
  fi
  ctrl_async_count="$(dc4_count_lines "$dc4_out")"
  if [ "$ctrl_async_count" -lt 1 ]; then
    setup_error "DC4 affirmative control failed: async-def detector found no miTwoWrapperHost hit in $dc4_control"
  fi

  pat_plain_control="^private[[:space:]]+def[[:space:]]+runTcpRecv([^A-Za-z0-9_]|\$)"
  dc4_scan 1 "$pat_plain_control" "$dc4_target"
  if [ "$dc4_status" -gt 1 ]; then
    setup_error "DC4 affirmative control detector failed to read $dc4_target (grep status $dc4_status)"
  fi
  ctrl_plain_count="$(dc4_count_lines "$dc4_out")"
  if [ "$ctrl_plain_count" -lt 1 ]; then
    setup_error "DC4 affirmative control failed: plain-def detector found no runTcpRecv hit in $dc4_target"
  fi

  dc4_marker_count 0 "$m1_pat" "$dc4_control"
  dc4_require_marker_read "$dc4_control M1" "$dc4_marker_out" "$dc4_marker_status"
  if [ "$dc4_marker_out" != 48 ]; then
    setup_error "DC4 marker affirmative control failed: $dc4_control M1 found=$dc4_marker_out expected=48"
  fi

  echo_line="$(sed -n '113p' "$dc4_echo")"
  if ! grep -qE -e "$m3a_pat" <<< "$echo_line" || ! grep -qF -e 'cpsEcho' <<< "$echo_line"; then
    setup_error "DC4 marker affirmative control failed: $dc4_echo:113 does not match M3a and name cpsEcho"
  fi

  syn_m1_hit="let f := ""$(printf '\342\237\250')fun"" x => x"
  syn_m1_benign="fun ""k ctx =>"
  syn_m2_hit="a.st""ep k ctx"
  syn_m2_benign="a.st""epX k ctx"
  syn_m3a_hit="let x : ""LeanIn.Ta""sk.EAs""ync IO.Error Unit"
  syn_m3a_benign="let x : Ex""cept LeanIn.Net.Error Unit"
  syn_m3b_hit="let x : ""LeanIn.Ta""sk.As""ync Unit"
  syn_m3b_benign="async de""f x"
  syn_async_run="private ""async def ""runTcpProgram (u : Unit)"
  syn_plain_run="private ""def runTcpProgram (port : UInt16)"
  syn_async_run_bare="private ""async def ""runTcpProgram"
  syn_m3a_prog="let prog : ""LeanIn.Ta""sk.EAs""ync IO.Error Unit"
  syn_m3a_prog_benign="let prog : Ex""cept LeanIn.Net.Error Unit"

  syn_async_run_pat="^private[[:space:]]+async[[:space:]]+def[[:space:]]+runTcpProgram([^A-Za-z0-9_]|\$)"
  syn_plain_run_pat="^private[[:space:]]+def[[:space:]]+runTcpProgram([^A-Za-z0-9_]|\$)"

  dc4_require_hit "synthetic M1 near-miss" 0 "$m1_pat" "$syn_m1_hit"
  dc4_require_nohit "synthetic M1 benign" 0 "$m1_pat" "$syn_m1_benign"
  dc4_require_hit "synthetic M2 near-miss" 1 "$m2_pat" "$syn_m2_hit"
  dc4_require_nohit "synthetic M2 benign" 1 "$m2_pat" "$syn_m2_benign"
  dc4_require_hit "synthetic M3a near-miss" 1 "$m3a_pat" "$syn_m3a_hit"
  dc4_require_nohit "synthetic M3a benign" 1 "$m3a_pat" "$syn_m3a_benign"
  dc4_require_hit "synthetic M3b near-miss" 1 "$m3b_pat" "$syn_m3b_hit"
  dc4_require_nohit "synthetic M3b benign" 1 "$m3b_pat" "$syn_m3b_benign"
  dc4_require_hit "synthetic async declaration" 1 "$syn_async_run_pat" "$syn_async_run"
  dc4_require_nohit "synthetic async detector on plain declaration" 1 "$syn_async_run_pat" "$syn_plain_run"
  dc4_require_hit "synthetic plain declaration" 1 "$syn_plain_run_pat" "$syn_plain_run"
  dc4_require_nohit "synthetic plain detector on async declaration" 1 "$syn_plain_run_pat" "$syn_async_run_bare"
  dc4_require_hit "synthetic M3a program declaration" 1 "$m3a_pat" "$syn_m3a_prog"
  dc4_require_nohit "synthetic benign program declaration" 1 "$m3a_pat" "$syn_m3a_prog_benign"

  # --- DC4 Then assertions: machine declarations, plain-def absence, retained marker arm ----------------
  failures=()

  for name in "${dc4_names[@]}"; do
    pat_async="^private[[:space:]]+async[[:space:]]+def[[:space:]]+${name}([^A-Za-z0-9_]|\$)"
    dc4_scan 1 "$pat_async" "$dc4_target"
    if [ "$dc4_status" -gt 1 ]; then
      setup_error "DC4 detector failed to read $dc4_target (grep status $dc4_status)"
    fi
    found="$(dc4_count_lines "$dc4_out")"
    if [ "$found" != 1 ]; then
      failures+=("assertion 1: name=$name found=$found expected=1")
      while IFS= read -r hit; do
        [ -n "$hit" ] && failures+=("  hit: $hit")
      done <<< "$(dc4_hit_lines "$dc4_out")"
    fi
  done

  for name in "${dc4_names[@]}"; do
    pat_plain="^private[[:space:]]+def[[:space:]]+${name}([^A-Za-z0-9_]|\$)"
    dc4_scan 1 "$pat_plain" "$dc4_target"
    if [ "$dc4_status" -gt 1 ]; then
      setup_error "DC4 detector failed to read $dc4_target (grep status $dc4_status)"
    fi
    found="$(dc4_count_lines "$dc4_out")"
    if [ "$found" != 0 ]; then
      failures+=("assertion 2: name=$name found=$found expected=0")
      while IFS= read -r hit; do
        [ -n "$hit" ] && failures+=("  hit: $hit")
      done <<< "$(dc4_hit_lines "$dc4_out")"
    fi
  done

  dc4_marker_count 0 "$m1_pat" "$dc4_target"
  dc4_require_marker_read "$dc4_target M1" "$dc4_marker_out" "$dc4_marker_status"
  if [ "$dc4_marker_out" != 3 ]; then
    failures+=("assertion 3: $dc4_target marker M1: found=$dc4_marker_out expected=3")
  fi
  dc4_marker_count 1 "$m2_pat" "$dc4_target"
  dc4_require_marker_read "$dc4_target M2" "$dc4_marker_out" "$dc4_marker_status"
  if [ "$dc4_marker_out" != 3 ]; then
    failures+=("assertion 3: $dc4_target marker M2: found=$dc4_marker_out expected=3")
  fi
  dc4_marker_count 1 "$m3a_pat" "$dc4_target"
  dc4_require_marker_read "$dc4_target M3a" "$dc4_marker_out" "$dc4_marker_status"
  if [ "$dc4_marker_out" != 13 ]; then
    failures+=("assertion 3: $dc4_target marker M3a: found=$dc4_marker_out expected=13")
  fi
  dc4_marker_count 1 "$m3b_pat" "$dc4_target"
  dc4_require_marker_read "$dc4_target M3b" "$dc4_marker_out" "$dc4_marker_status"
  if [ "$dc4_marker_out" != 1 ]; then
    failures+=("assertion 3: $dc4_target marker M3b: found=$dc4_marker_out expected=1")
  fi

  if [ "${#failures[@]}" -ne 0 ]; then
    assertion_failed "${failures[@]}"
  fi

  printf 'dc4 ok: StreamContract machine declarations 3/3, plain-def absence 3/3, marker arm 3/3/13/1; controls hold\n'
  exit 0
fi

# Constructed so this fixture's own bytes under tests/*.sh carry none of the four marker patterns.
m1_pat="$(printf '\342\237\250')fun"
m2_pat="$(printf '\\.')step "
m3a_pat=': (LeanIn\.)?Task\.EAsync'
m3b_pat=': (LeanIn\.)?Task\.Async'

count_marker() { # <extended:0|1> <pattern> <file>
  local ext="$1" pat="$2" file="$3" out st
  if [ "$ext" = 1 ]; then
    out="$(grep -cE -e "$pat" -- "$file")"
  else
    out="$(grep -c -e "$pat" -- "$file")"
  fi
  st=$?
  if [ "$st" -gt 1 ]; then
    setup_error "detector failed to read $file (grep status $st)"
  fi
  case "$out" in
    '' | *[!0-9]*)
      setup_error "detector returned a non-numeric count for $file: '$out'"
      ;;
  esac
  printf '%s' "$out"
}

lines_matching() { # <extended:0|1> <pattern> <file>
  local ext="$1" pat="$2" file="$3" out
  if [ ! -r "$file" ]; then
    printf ''
    return 0
  fi
  if [ "$ext" = 1 ]; then
    out="$(grep -nE -e "$pat" -- "$file" | cut -d: -f1 | paste -sd' ' -)"
  else
    out="$(grep -n -e "$pat" -- "$file" | cut -d: -f1 | paste -sd' ' -)"
  fi
  printf '%s' "$out"
}

line_matches() { # <extended:0|1> <pattern> <file> <line-number>
  local ext="$1" pat="$2" file="$3" lineno="$4" line
  [ -r "$file" ] || return 1
  line="$(sed -n "${lineno}p" "$file")"
  if [ "$ext" = 1 ]; then
    printf '%s\n' "$line" | grep -qE -e "$pat"
  else
    printf '%s\n' "$line" | grep -q -e "$pat"
  fi
}

shopt -s nullglob
exe_lean=(LeanIn/Exe/*.lean)
test_lean=(LeanIn/Test/*.lean)
tests_lean=(tests/*.lean)
tests_sh=(tests/*.sh)
if [ "${#exe_lean[@]}" -eq 0 ] || [ "${#test_lean[@]}" -eq 0 ] ||
   [ "${#tests_lean[@]}" -eq 0 ] || [ "${#tests_sh[@]}" -eq 0 ]; then
  setup_error "detector scope is missing or empty" \
    "scope: LeanIn/Exe/*.lean LeanIn/Test/*.lean tests/*.lean tests/*.sh"
fi
scope=("${exe_lean[@]}" "${test_lean[@]}" "${tests_lean[@]}" "${tests_sh[@]}")

declare -A m1_count=() m2_count=() m3a_count=() m3b_count=()
total_m1=0
total_m2=0
total_m3a=0
total_m3b=0

for file in "${scope[@]}"; do
  m1_count["$file"]="$(count_marker 0 "$m1_pat" "$file")"
  m2_count["$file"]="$(count_marker 1 "$m2_pat" "$file")"
  m3a_count["$file"]="$(count_marker 1 "$m3a_pat" "$file")"
  m3b_count["$file"]="$(count_marker 1 "$m3b_pat" "$file")"
  total_m1=$((total_m1 + ${m1_count["$file"]}))
  total_m2=$((total_m2 + ${m2_count["$file"]}))
  total_m3a=$((total_m3a + ${m3a_count["$file"]}))
  total_m3b=$((total_m3b + ${m3b_count["$file"]}))
done

failures=()
check_equal() { # <label> <found> <expected>
  if [ "$2" != "$3" ]; then
    failures+=("$1: found=$2, expected=$3")
  fi
}

# --- Affirmative needles: read before the absence arms so a detector matching nothing cannot pass ---------
needle_failures=()
check_needle() { # <label> <found> <expected>
  if [ "$2" != "$3" ]; then
    needle_failures+=("$1: found=$2, expected=$3")
  fi
}

if line_matches 1 "$m3a_pat" LeanIn/Exe/DefuncEcho.lean 113; then
  cps_hit=1
else
  cps_hit=0
fi
check_needle "needle (a) cpsEcho M3a declaration at LeanIn/Exe/DefuncEcho.lean:113" "$cps_hit" 1
if [ -r LeanIn/Exe/DefuncEcho.lean ] && sed -n '113p' LeanIn/Exe/DefuncEcho.lean | grep -qF 'cpsEcho'; then
  cps_name=1
else
  cps_name=0
fi
check_needle "needle (a) LeanIn/Exe/DefuncEcho.lean:113 names cpsEcho" "$cps_name" 1

check_needle "needle (b) LeanIn/Test/Control.lean M1" \
  "${m1_count["LeanIn/Test/Control.lean"]:-missing}" 48

typed_lines_expected="411 463 499 504 567 574 583 713 779 811"
typed_lines_found="$(lines_matching 1 "$m3a_pat|$m3b_pat" LeanIn/Test/AwaitControl.lean)"
check_needle "needle (c) LeanIn/Test/AwaitControl.lean typed-declaration lines" \
  "${typed_lines_found:-missing}" "$typed_lines_expected"

mc_file="tests/multi-chunk-read-contract.sh"
check_needle "needle (d) tests/multi-chunk-read-contract.sh M1" "${m1_count["$mc_file"]:-missing}" 1
check_needle "needle (d) tests/multi-chunk-read-contract.sh M1 line" \
  "$(lines_matching 0 "$m1_pat" "$mc_file")" "162"
check_needle "needle (d) tests/multi-chunk-read-contract.sh M2" "${m2_count["$mc_file"]:-missing}" 1
check_needle "needle (d) tests/multi-chunk-read-contract.sh M2 line" \
  "$(lines_matching 1 "$m2_pat" "$mc_file")" "162"
check_needle "needle (d) tests/multi-chunk-read-contract.sh M3a" "${m3a_count["$mc_file"]:-missing}" 5
check_needle "needle (d) tests/multi-chunk-read-contract.sh M3a lines" \
  "$(lines_matching 1 "$m3a_pat" "$mc_file")" "151 154 157 160 199"

if [ "${#needle_failures[@]}" -ne 0 ]; then
  assertion_failed "${needle_failures[@]}"
fi

# --- Pinned totals -----------------------------------------------------------------------------------------
check_equal "total M1" "$total_m1" 142
check_equal "total M2" "$total_m2" 134
check_equal "total M3a" "$total_m3a" 518
check_equal "total M3b" "$total_m3b" 261

# --- Ported-file arms --------------------------------------------------------------------------------------
arm() { # <file> <marker-class> <expected>
  local file="$1" marker="$2" expected="$3" found
  case "$marker" in
    M1) found="${m1_count["$file"]:-missing}" ;;
    M2) found="${m2_count["$file"]:-missing}" ;;
    M3a) found="${m3a_count["$file"]:-missing}" ;;
    M3b) found="${m3b_count["$file"]:-missing}" ;;
    *) setup_error "unknown marker class: $marker" ;;
  esac
  check_equal "$file $marker (ported-file arm)" "$found" "$expected"
}

for file in LeanIn/Exe/AsyncFailure.lean LeanIn/Exe/AsyncRelay.lean; do
  arm "$file" M1 0
  arm "$file" M2 0
  arm "$file" M3a 0
  arm "$file" M3b 0
done
arm LeanIn/Exe/HandlerService.lean M1 0
arm LeanIn/Exe/HandlerService.lean M2 0
arm LeanIn/Exe/HandlerService.lean M3a 7
arm LeanIn/Exe/HandlerService.lean M3b 1

if [ "${#failures[@]}" -ne 0 ]; then
  assertion_failed "${failures[@]}"
fi

printf 'dc1 ok: M1=%s M2=%s M3a=%s M3b=%s; ported-file arms and affirmative needles hold\n' \
  "$total_m1" "$total_m2" "$total_m3a" "$total_m3b"
exit 0
