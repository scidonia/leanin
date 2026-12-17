#!/usr/bin/env bash
#
# Lower-layer runtime contract checks. See tests/lower-layer-contract.md.
#
# The selected scenario reads the contract/model/documentation bytes or builds and
# compiles a temporary Lean checker against LeanIn.Model.RuntimeContract.  Every
# temporary copy, synthetic control, extracted section and log lives under `mktemp -d`;
# no tracked file is written outside this fixture and its Markdown page.  Exit 0:
# every relation of the selected scenario holds; exit 1: the selected scenario's own
# Then relation failed; exit 2: a setup failure before the Then (missing/repeated/
# malformed record, failed detector control, build/compile failure, or watchdog);
# exit 3: the base absence observation on an isolated base archive whose candidate
# paths are absent.
#
# Usage, from the repository root:
#   nix develop -c bash tests/lower-layer-contract.sh LL1
#   nix develop -c bash tests/lower-layer-contract.sh LL2
#   nix develop -c bash tests/lower-layer-contract.sh LL3
#   nix develop -c bash tests/lower-layer-contract.sh LL4
#   nix develop -c bash tests/lower-layer-contract.sh LL5
#   nix develop -c bash tests/lower-layer-contract.sh base
#   nix develop -c bash tests/lower-layer-contract.sh base --base-root /absolute/base/archive

set -uo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)" ||
  {
    printf 'lower-layer-contract: SETUP ERROR: cannot locate the repository root\n' >&2
    exit 2
  }
cd "$repo_root" || {
  printf 'lower-layer-contract: SETUP ERROR: cannot enter %s\n' "$repo_root" >&2
  exit 2
}

readonly base_commit="d881a86cdc12686f1e4464161604eec9bcb9d1fa"
readonly watchdog="${LEANIN_LOWER_LAYER_WATCHDOG:-300}"
readonly build_watchdog="${LEANIN_LOWER_LAYER_BUILD_WATCHDOG:-1800}"

readonly contract_rel="docs/design/13-runtime-contract.md"
readonly model_rel="LeanIn/Model/RuntimeContract.lean"
readonly interface_rel="docs/interface.md"
readonly primitive_rel="docs/primitive-theory.md"
readonly proof_rel="docs/proof-strategy.md"
readonly decisions_rel="docs/decisions.md"

scenario="${1:-}"
shift || true
base_root=""
while [ "$#" -gt 0 ]; do
  case "$1" in
  --base-root)
    shift
    [ "$#" -gt 0 ] || {
      printf 'lower-layer-contract: SETUP ERROR: --base-root requires an archive path\n' >&2
      exit 2
    }
    base_root="$1"
    ;;
  *)
    printf 'lower-layer-contract: SETUP ERROR: unexpected argument: %s\n' "$1" >&2
    exit 2
    ;;
  esac
  shift
done

setup_error() {
  printf 'lower-layer-contract: SETUP ERROR: %s\n' "$1" >&2
  shift
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 2
}

assertion_failed() {
  printf 'lower-layer-contract: %s assertion failed: %s\n' "$scenario" "$1" >&2
  shift
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 1
}

case "$scenario" in
LL1 | LL2 | LL3 | LL4 | LL5 | base) ;;
*) setup_error "usage: nix develop -c bash tests/lower-layer-contract.sh LL1|LL2|LL3|LL4|LL5|base [--base-root <absolute path>]" ;;
esac

require_file() {
  local path="$1" label="${2:-$1}"
  [ -f "$path" ] || setup_error "required file is absent: $label ($path)"
}

tmp="$(mktemp -d)" || setup_error "cannot create a temporary directory"
case "$tmp" in
"$repo_root" | "$repo_root"/*) setup_error "temporary directory lies inside the repository: $tmp" ;;
esac
trap 'rm -rf "$tmp"' EXIT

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

assert_field() {
  local rec="$1" key="$2" want="$3" got
  got="$(field "$rec" "$key")" || setup_error "$scenario record has no single nonempty $key field" "record: [$rec]"
  [ "$got" = "$want" ] || assertion_failed "$key=$got, expected $want" "record: [$rec]"
}

count_fixed() {
  local file="$1" literal="$2"
  grep -F -- "$literal" "$file" 2>/dev/null | wc -l | tr -d ' '
}

section_body() {
  # section_body <file> <exact heading> <out>
  local file="$1" heading="$2" out="$3"
  awk -v h="$heading" '
    $0 == h { captured = 1; next }
    captured && /^## / { exit }
    captured { print }
    END { if (!captured) exit 2 }
  ' "$file" >"$out"
}

extract_paragraph() {
  # extract_paragraph <file> <leading literal> <out>
  local file="$1" lead="$2" out="$3"
  awk -v s="$lead" '
    index($0, s) == 1 { captured = 1; print; next }
    captured && /^$/ { exit }
    captured { print }
    END { if (!captured) exit 2 }
  ' "$file" >"$out"
}

strip_lean_comments() {
  # strip_lean_comments <in> <out>
  perl -0777 -e '
    local $/;
    my $s = <STDIN>;
    my $out = "";
    my $i = 0;
    my $n = length($s);
    my $depth = 0;
    while ($i < $n) {
      my $c = substr($s, $i, 1);
      my $c2 = substr($s, $i, 2);
      if ($depth > 0) {
        if ($c2 eq "/-") { $depth++; $i += 2; next; }
        if ($c2 eq "-/") { $depth--; $i += 2; next; }
        $i++; next;
      }
      if ($c2 eq "--") {
        while ($i < $n && substr($s, $i, 1) ne "\n") { $i++; }
        next;
      }
      if ($c2 eq "/-") { $depth++; $out .= " "; $i += 2; next; }
      if ($c eq "\"") {
        $out .= "\"";
        $i++;
        while ($i < $n) {
          my $ch = substr($s, $i, 1);
          $out .= $ch;
          $i++;
          if ($ch eq "\\") {
            if ($i < $n) { $out .= substr($s, $i, 1); $i++; }
            next;
          }
          last if $ch eq "\"";
        }
        next;
      }
      $out .= $c;
      $i++;
    }
    print $out;
  ' <"$1" >"$2"
}

# =====================================================================================================
# LL1 — contract sections and section-scoped term/fragment relations
# =====================================================================================================

readonly frag_s2="A refused borrowed publication neither retains nor drops the borrowed reference; an owned-argument refusal hands the same reference back without dropping it, and a pre-mark before admission may leave the MT bit set with the reference count unchanged."
readonly frag_s4a="Only the generic WakeTarget.deliver route falls back to its shared fallback on a refused owner push; strict owner routes (WakeRegistration.target, Mpsc.attachOwner and SpscConsumer.deliverWake) carry no shared fallback, never invoke a shared fallback for pinned work, and record a refusal instead."
readonly frag_s4b="A Task.Sync waiter with a recorded owner route whose owner push refuses enqueues no retry and does not fall back to a shared route; an ownerless waiter uses the delivering step's or captured shared route."
readonly frag_s5="A mutex/semaphore stores an available permit count only: no held count and no owner check are kept. A release increments the available permit count unconditionally while the primitive is live; a release without a matching acquire is undetected and is not refused. Mutual exclusion (at most one holder) is caller discipline, not enforced by the primitive."
readonly frag_s6a="The open → closing → closed close phase is the contract lifecycle convention; a primitive whose public surface exposes only closed admission is represented as closing while accepted buffered items remain drainable and closed only once drained, without adding a public phase accessor."
readonly frag_s6b="Drain/settlement results are settled, notSealed and blocked; accepted work still pending under closing maps to blocked, not a separate public pending result."
readonly frag_s7="The SPSC fast path must not take a mutex, allocate a Lean object, create a per-item ticket, Join, waiter or result cell, drop a reference, or invoke Lean-level code/callbacks (lean_apply_*); the required one-time lean_mark_mt/lean_inc on an accepted borrowed payload is ownership work, not an allocation."

ll1_match() {
  # ll1_match <doc> <workdir> <log> — 0 all relations hold; 1 some relation failed.
  local doc="$1" work="$2" log="$3"
  mkdir -p "$work" || return 2
  : >"$log"
  local failed=0
  local -a headings=(
    "## 1. Scope, orientation, and the Lean/native boundary"
    "## 2. Lean object ownership and reference counting"
    "## 3. Atomic publication and slot reuse"
    "## 4. Waiter registration, park/unpark and targeted wake"
    "## 5. Bounded primitives: queue/ring, lock/mutex, channel, semaphore"
    "## 6. Close, drain, backpressure, refusal and result vocabulary"
    "## 7. Callback and threading boundaries; no-allocation fast-path expectations"
    "## 8. Backend-neutral event-loop/I/O capability seam"
    "## 9. Trusted-base assumptions and refinement obligations"
    "## 10. Non-goals and boundary"
  )
  local heading idx=0 prev=0 n line
  for heading in "${headings[@]}"; do
    idx=$((idx + 1))
    n="$(grep -Fx -c -- "$heading" "$doc" || true)"
    if [ "$n" -ne 1 ]; then
      printf 'section %s heading count=%s expected 1: %s\n' "$idx" "$n" "$heading" >>"$log"
      failed=1
    fi
    line="$(grep -nFx -- "$heading" "$doc" | head -n 1 | cut -d: -f1)"
    [ -n "$line" ] || line=0
    if [ "$line" -le "$prev" ] || [ "$line" -eq 0 ]; then
      printf 'section %s heading out of order at line=%s (previous %s)\n' "$idx" "$line" "$prev" >>"$log"
      failed=1
    else
      prev="$line"
    fi
    if ! section_body "$doc" "$heading" "$work/sec$idx"; then
      : >"$work/sec$idx"
      printf 'section %s body is absent\n' "$idx" >>"$log"
      failed=1
    fi
    tr '\n\t' '  ' <"$work/sec$idx" | tr -s ' ' >"$work/sec$idx.norm"
  done

  need() {
    local sec="$1" lit="$2" norm
    norm="$(printf '%s' "$lit" | tr '\n\t' '  ' | tr -s ' ')"
    if ! grep -Fiq -- "$norm" "$work/$sec.norm"; then
      printf '§%s missing term: %s\n' "${sec#sec}" "$lit" >>"$log"
      failed=1
    fi
  }
  need_exact() {
    local sec="$1" lit="$2" norm
    norm="$(printf '%s' "$lit" | tr '\n\t' '  ' | tr -s ' ')"
    if ! grep -Fq -- "$norm" "$work/$sec.norm"; then
      printf '§%s missing exact fragment: %s\n' "${sec#sec}" "$lit" >>"$log"
      failed=1
    fi
  }
  forbid() {
    local sec="$1" lit="$2" norm
    norm="$(printf '%s' "$lit" | tr '\n\t' '  ' | tr -s ' ')"
    if grep -Fiq -- "$norm" "$work/$sec.norm"; then
      printf '§%s contains forbidden wording: %s\n' "${sec#sec}" "$lit" >>"$log"
      failed=1
    fi
  }

  # §1: Lean-native boundary and the policy that stays in Lean.
  local lit
  for lit in "scheduler policy" "cancellation claims" "typed outcomes" "route selection" "lifecycle" "stay in Lean"; do
    need sec1 "$lit"
  done

  # §2: ownership/refcounting and corrected refusal wording.
  for lit in "borrowed" "owned" "lean_mark_mt" "lean_inc" "lean_dec" "destroy" "idempotent" "finalizer" "exactly-once"; do
    need sec2 "$lit"
  done
  need_exact sec2 "$frag_s2"
  forbid sec2 "dropped on refusal"

  # §3: slot lifecycle, ordering, reuse and tombstone.
  for lit in "empty" "claimed" "ready" "closed" "release" "acquire" "mark before release" "Slot reuse preconditions" "close" "tombstone" "destroy"; do
    need sec3 "$lit"
  done

  # §4: waiter phases, wake hint, no-lost-wake, arm bit and both route fragments.
  for lit in "preparing" "parked" "taken" "cancelled" "done" "Wake is a hint" "No-lost-wake invariants" "arm bit"; do
    need sec4 "$lit"
  done
  need_exact sec4 "$frag_s4a"
  need_exact sec4 "$frag_s4b"

  # §5: capacity/accounting and corrected mutex/semaphore discipline.
  for lit in "positive capacity" "accepted = drained + buffered" "mutex" "semaphore"; do
    need sec5 "$lit"
  done
  need_exact sec5 "$frag_s5"
  forbid sec5 "release_without_permit_refused"
  forbid sec5 "refusedReleases"
  forbid sec5 "held ≤"
  forbid sec5 "held <="

  # §6: close ordering, idempotence, refusal classes and both corrected fragments.
  for lit in "open" "closing" "closed" "never reopen" "idempotent and never" "sticky" "recoverable"; do
    need sec6 "$lit"
  done
  need_exact sec6 "$frag_s6a"
  need_exact sec6 "$frag_s6b"
  forbid sec6 "(a closed handoff still drained)"

  # §7: callback/threading boundary and no-allocation fast path.
  for lit in "permitted boundary" "native lock" "MUST NOT" "lean_apply_*"; do
    need sec7 "$lit"
  done
  need_exact sec7 "$frag_s7"

  # §8: backend-neutral capability seam names and adapter statement.
  for lit in "No adapter type appears in the seam" "libuv is one adapter" "epoll" "io_uring" "kqueue"; do
    need sec8 "$lit"
  done
  local cap
  for cap in readinessRegister readinessCancel cancel closeHandle timerArm timerCancel clockNow wakeCrossThread listenerBind listenerAccept streamConnect streamRead streamWrite streamClose; do
    need sec8 "$cap"
  done

  # §9: trusted-base/obligation ids, undischarged wording and issue links.
  local id
  for id in c11AtomicOrdering c11AtomicLifetime pthreadMutex pthreadCondvar pthreadThreads leanRuntimeRefcount leanMarkMt leanExternalClass leanRuntimeAllocatorGc leanRuntimeFinalizer; do
    need sec9 "$id"
  done
  for id in objectOwnership atomicPublication waiterProtocol boundedPrimitives closeDrainVocabulary callbackBoundary ioCapabilitySeam leanPolicyBoundary; do
    need sec9 "$id"
  done
  for lit in "not discharged" "#125" "#188" "#214" "#215" "#216"; do
    need sec9 "$lit"
  done

  # §10: non-goals and boundary.
  for lit in \
    "No Sealean/zigolean" \
    "No scheduler or cancellation policy moved out of Lean" \
    "scheduler policy" \
    "cancellation claims" \
    "typed outcomes" \
    "route selection" \
    "lifecycle" \
    "No libuv replacement" \
    "no libuv types" \
    "Libuv is one adapter" \
    "epoll/io_uring/kqueue" \
    "No runtime implementation edits" \
    "No new Lean axioms" \
    "propext" \
    "Classical.choice" \
    "Quot.sound" \
    "sorry" \
    "@[extern]" \
    "FFI/IO" \
    "No public API route" \
    "README/CLI help" \
    "performance claim" \
    "weak-memory or refinement proof"; do
    need sec10 "$lit"
  done
  return "$failed"
}

run_ll1() {
  require_file "$contract_rel" "$contract_rel"
  local work="$tmp/ll1"
  mkdir -p "$work" || setup_error "cannot create LL1 scratch directory"
  local log="$work/real.log"
  if ! ll1_match "$contract_rel" "$work/real" "$log"; then
    assertion_failed "one or more section-scoped contract relations failed" "$(cat "$log")"
  fi
  printf 'll1|role=positive-control|file=%s|scopedRelations=accepted|done=1\n' "$contract_rel"

  # Negative near-miss: move the corrected §5 fragment out of §5 into §10.  A whole-file
  # token scan accepts the copy; the section-scoped matcher must reject it.
  if ! FRAG="$frag_s5" perl -0777 -pe 's/\Q$ENV{FRAG}\E/A mutex stores a held count only./g' "$contract_rel" >"$work/miss.md"; then
    setup_error "LL1 near-miss copy could not be written"
  fi
  printf '\n%s\n' "$frag_s5" >>"$work/miss.md"
  if ll1_match "$work/miss.md" "$work/miss" "$work/miss.log"; then
    setup_error "LL1 near-miss control moved the §5 fragment out of §5 and the matcher accepted it" \
      "$(cat "$work/miss.log")"
  fi
  printf 'll1|role=detector-control|case=scoped-near-miss|rejected=1|done=1\n'

  # Negative control for contradictory wording: inject the retired phrase into §2.
  awk '
    { print }
    $0 == "## 2. Lean object ownership and reference counting" {
      print "The payload is dropped on refusal."
    }
  ' "$contract_rel" >"$work/contradiction.md"
  if ll1_match "$work/contradiction.md" "$work/contradiction" "$work/contradiction.log"; then
    setup_error "LL1 contradictory-wording control was not rejected" "$(cat "$work/contradiction.log")"
  fi
  printf 'll1|role=detector-control|case=contradictory-wording|rejected=1|done=1\n'
  printf 'lower-layer-contract: LL1 assertions hold\n'
}

# =====================================================================================================
# LL2 — backend-neutral capability seam with no adapter types and libuv only as adapter
# =====================================================================================================

uv_identifier_count() {
  local file="$1"
  grep -Eo '(^|[^[:alnum:]_])(uv_[[:alnum:]_]+|[Ll]ibuv)' "$file" 2>/dev/null | wc -l | tr -d ' '
}

model_capability_region() {
  local model="$1" out="$2"
  awk '
    /^\/-! ## Backend-neutral event-loop and I\/O capability seam -\/$/ { captured = 1; print; next }
    captured && /^\/-! ## / { exit }
    captured { print }
    END { if (!captured) exit 2 }
  ' "$model" >"$out"
}

split_section8() {
  # split_section8 <section8-file> <seam-out> <adapter-out>
  local sec="$1" seam="$2" adapter="$3"
  local marker="**What is not in the seam.**"
  local n
  n="$(count_fixed "$sec" "$marker")"
  if [ "$n" -ne 1 ]; then
    printf 'malformed §8 adapter marker count=%s expected 1\n' "$n" >&2
    return 2
  fi
  awk -v m="$marker" 'index($0, m) == 1 { exit } { print }' "$sec" >"$seam"
  awk -v m="$marker" 'found { print } index($0, m) == 1 { found = 1; print }' "$sec" >"$adapter"
  return 0
}

ll2_adapter_note_ok() {
  local file="$1" log="$2"
  local ok=0 lit
  for lit in "libuv is one adapter" "c/netuv.c" "LeanIn/Runtime/Io.lean" "epoll" "io_uring" "kqueue" "future"; do
    if ! grep -Fq -- "$lit" "$file"; then
      printf 'adapter note missing literal: %s\n' "$lit" >>"$log"
      ok=1
    fi
  done
  return "$ok"
}

run_ll2() {
  require_file "$contract_rel" "$contract_rel"
  require_file "$model_rel" "$model_rel"
  local work="$tmp/ll2"
  mkdir -p "$work" || setup_error "cannot create LL2 scratch directory"
  local heading="## 8. Backend-neutral event-loop/I/O capability seam"
  section_body "$contract_rel" "$heading" "$work/sec8" ||
    setup_error "contract §8 could not be extracted"
  split_section8 "$work/sec8" "$work/seam" "$work/adapter" ||
    setup_error "contract §8 has no single adapter-note boundary"
  model_capability_region "$model_rel" "$work/modelcap" ||
    setup_error "the model capability seam region could not be extracted"

  local real_log="$work/real.log"
  : >"$real_log"
  local failed=0

  local seam_uv model_uv
  seam_uv="$(uv_identifier_count "$work/seam")"
  model_uv="$(uv_identifier_count "$work/modelcap")"
  [ "$seam_uv" -eq 0 ] || {
    printf '§8 seam definitions contain %s adapter-library identifier(s)\n' "$seam_uv" >>"$real_log"
    failed=1
  }
  [ "$model_uv" -eq 0 ] || {
    printf 'model capability seam contains %s adapter-library identifier(s)\n' "$model_uv" >>"$real_log"
    failed=1
  }

  # Abstract type parameters in the contract seam and the model structure.
  local param
  for param in Loop Handle Token Listener Stream Bytes; do
    if ! grep -Fq -- "\`$param\`" "$work/seam"; then
      printf '§8 seam missing abstract parameter %s\n' "$param" >>"$real_log"
      failed=1
    fi
  done
  local model_flat
  model_flat="$(tr '\n' ' ' <"$work/modelcap" | tr -s ' ')"
  if ! printf '%s\n' "$model_flat" | grep -Eq 'structure CapabilitySeam \(Loop Handle Token Listener Stream Bytes : Type\)'; then
    printf 'model CapabilitySeam does not declare (Loop Handle Token Listener Stream Bytes : Type)\n' >>"$real_log"
    failed=1
  fi

  # Bind the 14 capability operations across the §8 table and the model declarations.
  local -a capabilities=(
    readinessRegister readinessCancel cancel closeHandle timerArm timerCancel clockNow
    wakeCrossThread listenerBind listenerAccept streamConnect streamRead streamWrite streamClose
  )
  local cap missing=0 missing_list=""
  for cap in "${capabilities[@]}"; do
    if ! grep -Eq "^\|.*\`$cap\`" "$work/seam"; then
      missing=$((missing + 1))
      missing_list="$missing_list $cap:§8"
    fi
    if ! grep -Eq "^[[:space:]]+$cap[[:space:]]*:" "$work/modelcap"; then
      missing=$((missing + 1))
      missing_list="$missing_list $cap:CapabilitySeam"
    fi
    if ! grep -Eq "^[[:space:]]*\|[[:space:]]*$cap[[:space:]]*$" "$work/modelcap"; then
      missing=$((missing + 1))
      missing_list="$missing_list $cap:CapabilityKind"
    fi
  done
  [ "$missing" -eq 0 ] ||
    setup_error "capability record is missing required binding(s):$missing_list"

  # Cancellation/close ordering in the contract and I/O state vocabulary in the model.
  local lit
  for lit in "Cancellation/close ordering" "Close refuses new submissions" "terminal closed state" "exactly one settlement" "no post-close submission accepted"; do
    if ! grep -Fq -- "$lit" "$work/seam"; then
      printf '§8 cancellation/close ordering missing literal: %s\n' "$lit" >>"$real_log"
      failed=1
    fi
  done
  for lit in "IoPhase" "IoHandleState" "close" "closing"; do
    if ! grep -Fq -- "$lit" "$work/modelcap"; then
      printf 'model capability region missing I/O closure vocabulary: %s\n' "$lit" >>"$real_log"
      failed=1
    fi
  done

  if ! ll2_adapter_note_ok "$work/adapter" "$real_log"; then
    failed=1
  fi
  if grep -Fq -- "**What is not in the seam.**" "$work/seam"; then
    printf 'adapter note leaked into the seam definitions\n' >>"$real_log"
    failed=1
  fi
  [ "$failed" -eq 0 ] || assertion_failed "capability seam relations failed" "$(cat "$real_log")"
  printf 'll2|role=positive-control|file=%s|seamAdapterIdentifiers=%s|modelAdapterIdentifiers=%s|capabilities=14|params=6|done=1\n' \
    "$contract_rel" "$seam_uv" "$model_uv"

  # Same-run positive/negative controls on synthetic copies.
  cat >"$work/synth-bad.txt" <<'EOF'
The seam is abstract over (Loop, Handle, Token, Listener, Stream, Bytes).
| Capability | Contract |
| --- | --- |
| `readinessRegister` | Register with `uv_loop_t` on the handle. |
**What is not in the seam.** libuv is one adapter (`c/netuv.c`, `LeanIn/Runtime/Io.lean`); epoll/io_uring/kqueue remain future.
EOF
  split_section8 "$work/synth-bad.txt" "$work/synth-bad-seam" "$work/synth-bad-adapter" ||
    setup_error "LL2 synthetic bad seam control could not be split"
  if [ "$(uv_identifier_count "$work/synth-bad-seam")" -eq 0 ]; then
    setup_error "LL2 adapter-identifier control failed to detect uv_loop_t in a synthetic seam"
  fi
  printf 'll2|role=detector-control|case=uv-loop-in-seam|rejected=1|done=1\n'

  cat >"$work/synth-good.txt" <<'EOF'
The seam is abstract over (Loop, Handle, Token, Listener, Stream, Bytes).
| Capability | Contract |
| --- | --- |
| `readinessRegister` | Register readiness. |
| `readinessCancel` | Cancel readiness. |
| `cancel` | Cancel a request. |
| `closeHandle` | Close a handle. |
| `timerArm` / `timerCancel` | Arm and cancel timers. |
| `clockNow` | Read a monotone clock. |
| `wakeCrossThread` | Wake a loop. |
| `listenerBind` / `listenerAccept` | Bind and accept. |
| `streamConnect` | Connect a stream. |
| `streamRead` / `streamWrite` | Read and write bytes. |
| `streamClose` | Close a stream. |
**What is not in the seam.** libuv is one adapter (`c/netuv.c`, `LeanIn/Runtime/Io.lean`); an epoll, io_uring or kqueue backend remains a future possibility.
EOF
  split_section8 "$work/synth-good.txt" "$work/synth-good-seam" "$work/synth-good-adapter" ||
    setup_error "LL2 synthetic valid seam control could not be split"
  [ "$(uv_identifier_count "$work/synth-good-seam")" -eq 0 ] ||
    setup_error "LL2 valid seam control was rejected by the adapter-identifier detector"
  : >"$work/synth-good.log"
  if ! ll2_adapter_note_ok "$work/synth-good-adapter" "$work/synth-good.log"; then
    setup_error "LL2 valid seam control's adapter note was not accepted" "$(cat "$work/synth-good.log")"
  fi
  [ "$(uv_identifier_count "$work/synth-good-adapter")" -gt 0 ] ||
    setup_error "LL2 adapter-identifier detector did not detect the adapter note's libuv mention"
  printf 'll2|role=detector-control|case=adapter-mention-outside-seam|accepted=1|done=1\n'
  printf 'lower-layer-contract: LL2 assertions hold\n'
}

# =====================================================================================================
# LL3 — linked owned documents agree with contract/model references and preserved anchors
# =====================================================================================================

markdown_targets() {
  # markdown_targets <block-file> — one link target per line.
  perl -ne 'while (/\[[^\]]*\]\(([^)]+)\)/g) { print "$1\n" }' "$1"
}

check_block_links() {
  # check_block_links <block-file> <base-dir> <log> <required target...>
  local block="$1" base_dir="$2" log="$3"
  shift 3
  local failed=0 t path missing_required
  local -a targets=()
  local line
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    targets+=("$line")
    case "$line" in
    http://* | https://* | mailto:* | '#'*) continue ;;
    esac
    t="${line%%#*}"
    [ -n "$t" ] || continue
    path="$base_dir/$t"
    if [ ! -e "$path" ]; then
      printf 'broken relative link target from %s: %s (resolved %s)\n' "$block" "$line" "$path" >>"$log"
      failed=1
    fi
  done < <(markdown_targets "$block")
  local req found
  for req in "$@"; do
    found=0
    for t in "${targets[@]}"; do
      if [ "$t" = "$req" ]; then found=1; break; fi
    done
    if [ "$found" -ne 1 ]; then
      printf 'required link target absent from %s: %s\n' "$block" "$req" >>"$log"
      failed=1
    fi
  done
  return "$failed"
}

check_fixed_terms() {
  # check_fixed_terms <file> <log> <term...> — whitespace-normalized, case-insensitive terms.
  local file="$1" log="$2"
  shift 2
  local failed=0 lit norm normfile
  normfile="$(mktemp "$tmp/norm.XXXXXX")" || return 2
  tr '\n\t' '  ' <"$file" | tr -s ' ' >"$normfile"
  for lit in "$@"; do
    norm="$(printf '%s' "$lit" | tr '\n\t' '  ' | tr -s ' ')"
    if ! grep -Fiq -- "$norm" "$normfile"; then
      printf 'missing term %s in %s\n' "$lit" "$file" >>"$log"
      failed=1
    fi
  done
  rm -f "$normfile"
  return "$failed"
}

check_interface_anchors() {
  local file="$1" log="$2"
  local failed=0 lit
  for lit in \
    "### Naming and awaitability" \
    "### Awaitability table" \
    "| \`LeanIn.Task.Sync.Mutex.lock\` |" \
    "| \`LeanIn.Task.Sync.Semaphore.acquire\` |" \
    "| \`LeanIn.Task.Sync.Mutex.unlock\` |" \
    "## 9. Refusal messages" \
    "| Row | Instance | New stable voice | Recorded old voice | Unchanged |" \
    "| MT01 | Io.connect |"; do
    if ! grep -Fq -- "$lit" "$file"; then
      printf 'interface anchor missing: %s\n' "$lit" >>"$log"
      failed=1
    fi
  done
  return "$failed"
}

check_decisions_heading_order() {
  # check_decisions_heading_order <file> <log> — D0..D39 each once, ascending, D38 after D37 and D39 after D38.
  local file="$1" log="$2"
  local nums
  nums="$(grep -E '^### D[0-9]+ ' "$file" | sed -E 's/^### D([0-9]+) .*/\1/' || true)"
  local expected idx=0 got n failed=0
  local -a arr=()
  while IFS= read -r n; do [ -n "$n" ] && arr+=("$n"); done < <(printf '%s\n' "$nums")
  if [ "${#arr[@]}" -ne 40 ]; then
    printf 'decisions D headings count=%s expected 40\n' "${#arr[@]}" >>"$log"
    failed=1
  fi
  for n in "${arr[@]}"; do
    if [ "$n" -ne "$idx" ]; then
      printf 'decisions heading order: expected D%s got D%s\n' "$idx" "$n" >>"$log"
      failed=1
      break
    fi
    idx=$((idx + 1))
  done
  local d37 d38 d39
  d37="$(grep -nE '^### D37 ' "$file" | head -n 1 | cut -d: -f1)"
  d38="$(grep -nE '^### D38 ' "$file" | head -n 1 | cut -d: -f1)"
  d39="$(grep -nE '^### D39 ' "$file" | head -n 1 | cut -d: -f1)"
  [ -n "$d37" ] && [ -n "$d38" ] && [ "$d38" -gt "$d37" ] || {
    printf 'D38 is not after D37 (d37=%s d38=%s)\n' "$d37" "$d38" >>"$log"
    failed=1
  }
  [ -n "$d38" ] && [ -n "$d39" ] && [ "$d39" -gt "$d38" ] || {
    printf 'D39 is not after D38 (d38=%s d39=%s)\n' "$d38" "$d39" >>"$log"
    failed=1
  }
  return "$failed"
}

check_interface_no_replacement() {
  # check_interface_no_replacement <paragraph-file> <log> — 0 accepted, 1 rejected.
  local file="$1" log="$2" failed=0 norm flags bad good
  norm="$(tr '\n\t' '  ' <"$file" | tr -s ' ')"
  flags="$(printf '%s\n' "$norm" | perl -ne '
    my $s = $_;
    my ($bad, $good) = (0, 0);
    while ($s =~ /replac/ig) {
      my $pos = $-[0];
      my $prefix = substr($s, 0, $pos);
      $prefix =~ s{^.*[.;:,]}{ }s;
      my $neg_end = -1;
      while ($prefix =~ /(?:^|[^A-Za-z0-9_])(?:no|not|never|without|none|neither)(?:[^A-Za-z0-9_]|$)/ig) {
        $neg_end = pos($prefix);
      }
      my $negated = 0;
      if ($neg_end >= 0) {
        my $between = substr($prefix, $neg_end);
        if (length($between) <= 40 && $between !~ /\b(?:and|but|or|yet|however)\b/i) { $negated = 1; }
      }
      my $before = substr($s, 0, $pos);
      $before =~ s{^.*[.;:,]}{ }s;
      my $after = substr($s, $pos);
      $after =~ s{[.;:,].*$}{}s;
      my $clause = $before . $after;
      if (!$negated) {
        $bad = 1;
      } elsif ($clause =~ /libuv/i) {
        $good = 1;
      }
    }
    print "$bad $good\n";
  ')"
  bad="${flags%% *}"
  good="${flags##* }"
  if [ "$good" != "1" ]; then
    printf 'interface lower-layer paragraph lacks a no-libuv-replacement claim\n' >>"$log"
    failed=1
  fi
  if [ "$bad" = "1" ]; then
    printf 'interface lower-layer paragraph makes a positive replacement claim\n' >>"$log"
    failed=1
  fi
  return "$failed"
}

decisions_last_dxx_before_open() {
  # decisions_last_dxx_before_open <file> — print the last Dxx number before `## Open`.
  local file="$1"
  awk '
    $0 == "## Open" { found = 1; exit }
    /^### D[0-9]+ / {
      num = $0
      sub(/^### D/, "", num)
      sub(/ .*/, "", num)
      last = num
    }
    END {
      if (!found) exit 2
      if (last != "") print last
    }
  ' "$file"
}

check_decisions_open_last_entry() {
  # check_decisions_open_last_entry <file> <log> — 0 accepted, 1 rejected.
  local file="$1" log="$2" failed=0 last open_block
  open_block="$(mktemp "$tmp/open.XXXXXX")" || return 2
  if ! last="$(decisions_last_dxx_before_open "$file")"; then
    printf '## Open heading is absent\n' >>"$log"
    rm -f "$open_block"
    return 1
  fi
  if [ "$last" != "39" ]; then
    printf 'D39 is not the last Dxx heading before ## Open (last=D%s)\n' "$last" >>"$log"
    failed=1
  fi
  awk '/^## Open$/ { captured = 1 } captured { print }' "$file" >"$open_block"
  if ! grep -Fq -- "D39 is this register's last entry" "$open_block"; then
    printf '## Open does not name D39 as the last entry\n' >>"$log"
    failed=1
  fi
  rm -f "$open_block"
  return "$failed"
}

decisions_fallback_phrases_ok() {
  # decisions_fallback_phrases_ok <decisions-file> <log> — 0 accepted, 1 rejected.
  local file="$1" log="$2" failed=0 norm
  norm="$(tr '\n\t' '  ' <"$file" | tr -s ' ')"
  if printf '%s\n' "$norm" | grep -Fq -- "targeted wake with shared fallback/refusal"; then
    printf 'decisions contains the retired contradictory fallback phrase\n' >>"$log"
    failed=1
  fi
  if ! printf '%s\n' "$norm" | grep -Fq -- "targeted wake with per-route fallback/refusal (strict owner routes never shared fallback)"; then
    printf 'decisions missing the corrected per-route/strict-owner fallback phrase\n' >>"$log"
    failed=1
  fi
  return "$failed"
}

run_ll3() {
  require_file "$interface_rel" "$interface_rel"
  require_file "$primitive_rel" "$primitive_rel"
  require_file "$proof_rel" "$proof_rel"
  require_file "$decisions_rel" "$decisions_rel"
  require_file "$contract_rel" "$contract_rel"
  require_file "$model_rel" "$model_rel"
  local work="$tmp/ll3"
  mkdir -p "$work" || setup_error "cannot create LL3 scratch directory"
  local real_log="$work/real.log"
  : >"$real_log"
  local failed=0

  # --- docs/interface.md -------------------------------------------------------------
  extract_paragraph "$interface_rel" "**Lower-layer runtime contract.**" "$work/interface-block" ||
    { printf 'interface lower-layer paragraph is absent\n' >>"$real_log"; failed=1; }
  if [ -s "$work/interface-block" ]; then
    check_block_links "$work/interface-block" "$repo_root/docs" "$real_log" \
      "design/13-runtime-contract.md" "../LeanIn/Model/RuntimeContract.lean" || failed=1
    check_fixed_terms "$work/interface-block" "$real_log" \
      "design documentation" "not a new public API route" \
      "scheduler policy" "cancellation claims" "typed outcomes" "route selection" "lifecycle" \
      "stay in Lean" "no libuv types" "one adapter" "epoll/io_uring/kqueue" || failed=1
    check_interface_no_replacement "$work/interface-block" "$real_log" || failed=1
  fi
  check_interface_anchors "$interface_rel" "$real_log" || failed=1

  # --- docs/primitive-theory.md ------------------------------------------------------
  local primitive_heading="## Lower-layer runtime contract and assumption register"
  section_body "$primitive_rel" "$primitive_heading" "$work/primitive-section" ||
    { printf 'primitive-theory lower-layer section is absent\n' >>"$real_log"; failed=1; }
  if [ -s "$work/primitive-section" ]; then
    check_block_links "$work/primitive-section" "$repo_root/docs" "$real_log" \
      "design/13-runtime-contract.md" "../LeanIn/Model/RuntimeContract.lean" "decisions.md" || failed=1
    check_fixed_terms "$work/primitive-section" "$real_log" \
      "assumptionRegister" "obligationRegister" \
      "assumptionRegister_nodup" "assumptionRegister_complete" \
      "obligationRegister_nodup" "obligationRegister_complete" \
      "obligationDischarged" "no_obligation_discharged" "undischarged" || failed=1
    local id
    for id in c11AtomicOrdering c11AtomicLifetime pthreadMutex pthreadCondvar pthreadThreads leanRuntimeRefcount leanMarkMt leanExternalClass leanRuntimeAllocatorGc leanRuntimeFinalizer; do
      grep -Fq -- "$id" "$work/primitive-section" || {
        printf 'primitive-theory section missing assumption id %s\n' "$id" >>"$real_log"; failed=1
      }
    done
    for id in objectOwnership atomicPublication waiterProtocol boundedPrimitives closeDrainVocabulary callbackBoundary ioCapabilitySeam leanPolicyBoundary; do
      grep -Fq -- "$id" "$work/primitive-section" || {
        printf 'primitive-theory section missing obligation id %s\n' "$id" >>"$real_log"; failed=1
      }
    done
  fi
  local model_flat
  model_flat="$(tr '\n' ' ' <"$model_rel" | tr -s ' ')"
  local decl
  for decl in \
    "inductive AssumptionId where" \
    "def assumptionRegister : List AssumptionId :=" \
    "inductive ObligationId where" \
    "def obligationRegister : List ObligationId :="; do
    if ! printf '%s\n' "$model_flat" | grep -Fq -- "$decl"; then
      printf 'model register declaration missing: %s\n' "$decl" >>"$real_log"
      failed=1
    fi
  done
  check_fixed_terms "$primitive_rel" "$real_log" \
    "## Native sync core" "## Lane-handoff native cores and wake adapters" \
    "| A1 " "| A2 " "| A3 " "| A4 " "| A5 " "| A6 " "| A7 " || failed=1

  # --- docs/proof-strategy.md --------------------------------------------------------
  extract_paragraph "$proof_rel" "**The lower-layer runtime contract adds" "$work/proof-block" ||
    { printf 'proof-strategy D38 paragraph is absent\n' >>"$real_log"; failed=1; }
  if [ -s "$work/proof-block" ]; then
    check_block_links "$work/proof-block" "$repo_root/docs" "$real_log" \
      "design/13-runtime-contract.md" "../LeanIn/Model/RuntimeContract.lean" || failed=1
    check_fixed_terms "$work/proof-block" "$real_log" \
      "object ownership" "atomic publication" "waiter protocol" "bounded primitives" \
      "close/drain vocabulary" "callback boundary" "I/O capability seam" "Lean policy boundary" \
      "later cleanroom" "not** discharged by this model" "D38" || failed=1
  fi
  check_fixed_terms "$proof_rel" "$real_log" \
    "## 2. The TCB, stated plainly" \
    "**The native sync core adds one bounded trusted row" \
    "**The lane-handoff native cores and wake adapters add one bounded trusted row" \
    "| **The refinement from the proven model to the running Lean code**" \
    "| **P8** | Refinement" \
    "## 4. Recommended proof architecture" || failed=1

  # --- docs/decisions.md -------------------------------------------------------------
  check_decisions_heading_order "$decisions_rel" "$real_log" || failed=1
  local d38_heading
  d38_heading="$(grep -E '^### D38 ' "$decisions_rel" | head -n 1)"
  [ -n "$d38_heading" ] || { printf 'D38 heading is absent\n' >>"$real_log"; failed=1; }
  awk '
    /^### D38 / { captured = 1 }
    captured && /^### D[0-9]+ / && !/^### D38 / { exit }
    captured && /^## / { exit }
    captured { print }
  ' "$decisions_rel" >"$work/d38-block"
  if [ -s "$work/d38-block" ]; then
    check_block_links "$work/d38-block" "$repo_root/docs" "$real_log" \
      "design/13-runtime-contract.md" "../LeanIn/Model/RuntimeContract.lean" || failed=1
    check_fixed_terms "$work/d38-block" "$real_log" \
      "Sealean/zigolean" "no scheduler policy" "cancellation claims" "typed outcomes" \
      "route selection" "lifecycle" "no libuv replacement" \
      "libuv is recorded only as one adapter" "no libuv type" || failed=1
    decisions_fallback_phrases_ok "$work/d38-block" "$real_log" || failed=1
    local issue
    for issue in 125 188 214 215 216; do
      if ! grep -Eq "(#|issues/)${issue}([^0-9]|$)" "$work/d38-block"; then
        printf 'D38 missing issue reference #%s\n' "$issue" >>"$real_log"
        failed=1
      fi
    done
  fi
  decisions_fallback_phrases_ok "$decisions_rel" "$real_log" || failed=1
  check_decisions_open_last_entry "$decisions_rel" "$real_log" || failed=1
  local last_dxx=""
  last_dxx="$(decisions_last_dxx_before_open "$decisions_rel")" || last_dxx=""

  [ "$failed" -eq 0 ] || assertion_failed "linked-document relations failed" "$(cat "$real_log")"
  printf 'll3|role=positive-control|interfaceLink=resolved|interfaceNoReplacement=accepted|primitiveLink=resolved|proofLink=resolved|decisionsD38=present|decisionsD39=present|decisionsLastDxx=D%s|decisionsFallbackPhrases=corrected|done=1\n' "$last_dxx"

  # Same-run controls: valid copy accepted; broken relative link rejected; missing heading rejected.
  cp "$interface_rel" "$work/valid-interface.md" || setup_error "cannot copy interface for control"
  : >"$work/control.log"
  extract_paragraph "$work/valid-interface.md" "**Lower-layer runtime contract.**" "$work/valid-block" ||
    setup_error "LL3 valid control paragraph extraction failed"
  if ! check_block_links "$work/valid-block" "$repo_root/docs" "$work/control.log" \
    "design/13-runtime-contract.md" "../LeanIn/Model/RuntimeContract.lean"; then
    setup_error "LL3 valid link control was not accepted" "$(cat "$work/control.log")"
  fi
  printf 'll3|role=detector-control|case=valid-copy|accepted=1|done=1\n'

  cp "$work/valid-block" "$work/broken-block"
  printf '\n[broken contract](missing-runtime-contract.md)\n' >>"$work/broken-block"
  : >"$work/broken.log"
  if check_block_links "$work/broken-block" "$repo_root/docs" "$work/broken.log" >/dev/null 2>&1; then
    setup_error "LL3 broken relative-link control was not rejected"
  fi
  printf 'll3|role=detector-control|case=broken-relative-link|rejected=1|done=1\n'

  grep -v '^### Awaitability table$' "$interface_rel" >"$work/missing-heading.md" ||
    setup_error "LL3 missing-heading control copy failed"
  : >"$work/missing-heading.log"
  if check_interface_anchors "$work/missing-heading.md" "$work/missing-heading.log"; then
    setup_error "LL3 missing-heading control was not rejected"
  fi
  printf 'll3|role=detector-control|case=missing-heading|rejected=1|done=1\n'

  # Same-run controls for the interface no-replacement relation.
  cat >"$work/interface-positive.md" <<'EOF'
**Lower-layer runtime contract.** This contract makes no libuv replacement claim, and it replaces libuv with its own implementation.
EOF
  : >"$work/interface-positive.log"
  if check_interface_no_replacement "$work/interface-positive.md" "$work/interface-positive.log"; then
    setup_error "LL3 positive replacement-claim control was not rejected" "$(cat "$work/interface-positive.log")"
  fi
  printf 'll3|role=detector-control|case=positive-replacement-claim|rejected=1|done=1\n'

  cat >"$work/interface-corrected.md" <<'EOF'
**Lower-layer runtime contract.** This contract makes no libuv replacement claim and keeps libuv as one adapter with no libuv types in the seam.
EOF
  : >"$work/interface-corrected.log"
  if ! check_interface_no_replacement "$work/interface-corrected.md" "$work/interface-corrected.log"; then
    setup_error "LL3 corrected no-replacement control was not accepted" "$(cat "$work/interface-corrected.log")"
  fi
  printf 'll3|role=detector-control|case=no-replacement-claim|accepted=1|done=1\n'

  cat >"$work/interface-missing-negative.md" <<'EOF'
**Lower-layer runtime contract.** This contract describes libuv as one adapter with no libuv types in the seam.
EOF
  : >"$work/interface-missing-negative.log"
  if check_interface_no_replacement "$work/interface-missing-negative.md" "$work/interface-missing-negative.log"; then
    setup_error "LL3 missing no-replacement statement control was not rejected" "$(cat "$work/interface-missing-negative.log")"
  fi
  printf 'll3|role=detector-control|case=missing-no-replacement-claim|rejected=1|done=1\n'

  # Same-run controls for the decisions fallback-phrase relation.
  cp "$decisions_rel" "$work/old-phrase.md" || setup_error "cannot copy decisions for control"
  printf '\n%s\n' "targeted wake with shared fallback/refusal" >>"$work/old-phrase.md"
  : >"$work/old-phrase.log"
  if decisions_fallback_phrases_ok "$work/old-phrase.md" "$work/old-phrase.log"; then
    setup_error "LL3 old-fallback-phrase control was not rejected" "$(cat "$work/old-phrase.log")"
  fi
  printf 'll3|role=detector-control|case=old-fallback-phrase|rejected=1|done=1\n'

  cp "$decisions_rel" "$work/corrected-phrase.md" || setup_error "cannot copy decisions for correction control"
  : >"$work/corrected-phrase.log"
  if ! decisions_fallback_phrases_ok "$work/corrected-phrase.md" "$work/corrected-phrase.log"; then
    setup_error "LL3 corrected-fallback-phrase control was not accepted" "$(cat "$work/corrected-phrase.log")"
  fi
  printf 'll3|role=detector-control|case=corrected-fallback-phrase|accepted=1|done=1\n'

  perl -0777 -pe 's{\Qtargeted wake with per-route fallback/refusal (strict owner routes never shared fallback)\E}{}g' "$decisions_rel" >"$work/missing-corrected-phrase.md" ||
    setup_error "cannot copy decisions for missing-corrected-phrase control"
  if cmp -s "$decisions_rel" "$work/missing-corrected-phrase.md"; then
    setup_error "LL3 missing-corrected-phrase control did not remove the corrected phrase"
  fi
  : >"$work/missing-corrected-phrase.log"
  if decisions_fallback_phrases_ok "$work/missing-corrected-phrase.md" "$work/missing-corrected-phrase.log"; then
    setup_error "LL3 missing-corrected-phrase control was not rejected" "$(cat "$work/missing-corrected-phrase.log")"
  fi
  printf 'll3|role=detector-control|case=missing-corrected-fallback-phrase|rejected=1|done=1\n'

  # Same-run controls for the decisions heading order and Open last-entry relation.
  cp "$decisions_rel" "$work/missing-d38-heading.md" || setup_error "cannot copy decisions for missing-d38-heading control"
  grep -v '^### D38 ' "$work/missing-d38-heading.md" >"$work/missing-d38-heading.tmp" ||
    setup_error "LL3 missing-d38-heading control copy failed"
  mv "$work/missing-d38-heading.tmp" "$work/missing-d38-heading.md" ||
    setup_error "cannot update missing-d38-heading control copy"
  if cmp -s "$decisions_rel" "$work/missing-d38-heading.md"; then
    setup_error "LL3 missing-d38-heading control did not remove the D38 heading"
  fi
  : >"$work/missing-d38-heading.log"
  if check_decisions_heading_order "$work/missing-d38-heading.md" "$work/missing-d38-heading.log"; then
    setup_error "LL3 missing-d38-heading control was not rejected" "$(cat "$work/missing-d38-heading.log")"
  fi
  printf 'll3|role=detector-control|case=missing-d38-heading|rejected=1|done=1\n'

  cp "$decisions_rel" "$work/missing-d39-heading.md" || setup_error "cannot copy decisions for missing-d39-heading control"
  grep -v '^### D39 ' "$work/missing-d39-heading.md" >"$work/missing-d39-heading.tmp" ||
    setup_error "LL3 missing-d39-heading control copy failed"
  mv "$work/missing-d39-heading.tmp" "$work/missing-d39-heading.md" ||
    setup_error "cannot update missing-d39-heading control copy"
  if cmp -s "$decisions_rel" "$work/missing-d39-heading.md"; then
    setup_error "LL3 missing-d39-heading control did not remove the D39 heading"
  fi
  : >"$work/missing-d39-heading.log"
  if check_decisions_heading_order "$work/missing-d39-heading.md" "$work/missing-d39-heading.log"; then
    setup_error "LL3 missing-d39-heading control was not rejected by heading order" "$(cat "$work/missing-d39-heading.log")"
  fi
  : >"$work/missing-d39-heading-open.log"
  if check_decisions_open_last_entry "$work/missing-d39-heading.md" "$work/missing-d39-heading-open.log"; then
    setup_error "LL3 missing-d39-heading control was not rejected by Open last entry" "$(cat "$work/missing-d39-heading-open.log")"
  fi
  printf 'll3|role=detector-control|case=missing-d39-heading|rejected=1|done=1\n'

  awk '
    /^## Open$/ && !inserted { print "### D40 - Synthetic"; print ""; inserted = 1 }
    { print }
  ' "$decisions_rel" >"$work/later-dxx-before-open.md" ||
    setup_error "LL3 later-dxx-before-open control copy failed"
  if cmp -s "$decisions_rel" "$work/later-dxx-before-open.md"; then
    setup_error "LL3 later-dxx-before-open control did not insert the synthetic later heading"
  fi
  : >"$work/later-dxx-before-open.log"
  if check_decisions_heading_order "$work/later-dxx-before-open.md" "$work/later-dxx-before-open.log"; then
    setup_error "LL3 later-dxx-before-open control was not rejected by heading order" "$(cat "$work/later-dxx-before-open.log")"
  fi
  : >"$work/later-dxx-before-open-open.log"
  if check_decisions_open_last_entry "$work/later-dxx-before-open.md" "$work/later-dxx-before-open-open.log"; then
    setup_error "LL3 later-dxx-before-open control was not rejected by Open last entry" "$(cat "$work/later-dxx-before-open-open.log")"
  fi
  printf 'll3|role=detector-control|case=later-dxx-before-open|rejected=1|done=1\n'

  cp "$decisions_rel" "$work/open-last-entry-changed.md" ||
    setup_error "cannot copy decisions for open-last-entry-changed control"
  sed "s/D39 is this register's last entry/D38 is this register's last entry/" \
    "$work/open-last-entry-changed.md" >"$work/open-last-entry-changed.tmp" ||
    setup_error "LL3 open-last-entry-changed control copy failed"
  mv "$work/open-last-entry-changed.tmp" "$work/open-last-entry-changed.md" ||
    setup_error "cannot update open-last-entry-changed control copy"
  if cmp -s "$decisions_rel" "$work/open-last-entry-changed.md"; then
    setup_error "LL3 open-last-entry-changed control did not change the Open last-entry literal"
  fi
  : >"$work/open-last-entry-changed.log"
  if check_decisions_open_last_entry "$work/open-last-entry-changed.md" "$work/open-last-entry-changed.log"; then
    setup_error "LL3 open-last-entry-changed control was not rejected" "$(cat "$work/open-last-entry-changed.log")"
  fi
  printf 'll3|role=detector-control|case=open-last-entry-changed|rejected=1|done=1\n'

  cp "$decisions_rel" "$work/valid-decisions-copy.md" ||
    setup_error "cannot copy decisions for valid-decisions-copy control"
  if ! cmp -s "$decisions_rel" "$work/valid-decisions-copy.md"; then
    setup_error "LL3 valid-decisions-copy control does not match the decisions document"
  fi
  : >"$work/valid-decisions-copy.log"
  if ! check_decisions_heading_order "$work/valid-decisions-copy.md" "$work/valid-decisions-copy.log"; then
    setup_error "LL3 valid-decisions-copy control was not accepted by heading order" "$(cat "$work/valid-decisions-copy.log")"
  fi
  : >"$work/valid-decisions-copy-open.log"
  if ! check_decisions_open_last_entry "$work/valid-decisions-copy.md" "$work/valid-decisions-copy-open.log"; then
    setup_error "LL3 valid-decisions-copy control was not accepted by Open last entry" "$(cat "$work/valid-decisions-copy-open.log")"
  fi
  printf 'll3|role=detector-control|case=valid-decisions-copy|accepted=1|done=1\n'
  printf 'lower-layer-contract: LL3 assertions hold\n'
}

# =====================================================================================================
# LL4 — Lean model builds, required declarations and behavior hold, axiom audit is built-in only
# =====================================================================================================

audit_record() {
  # audit_record <log> <printed-name> <out-axioms> — 0 parsed, 2 absent/malformed.
  local log="$1" name="$2" out="$3"
  local matches count line inner
  matches="$(grep -F -- "'$name'" "$log" || true)"
  [ -n "$matches" ] || return 2
  count="$(printf '%s\n' "$matches" | grep -F -c -- "'$name'" || true)"
  [ "$count" -eq 1 ] || return 2
  line="$matches"
  if [[ "$line" == *"does not depend on any axioms"* ]]; then
    : >"$out"
    return 0
  fi
  if [[ "$line" =~ depends\ on\ axioms:\ \[([^]]*)\] ]]; then
    inner="${BASH_REMATCH[1]}"
    printf '%s' "$inner" >"$out"
    return 0
  fi
  return 2
}

audit_allowed() {
  # audit_allowed <axioms-file> <bad-out> — 0 all built-ins, 1 non-built-in present.
  local file="$1" bad="$2" content raw ax
  : >"$bad"
  content="$(cat "$file")"
  [ -n "$content" ] || return 0
  local -a axs=()
  IFS=',' read -r -a axs <<<"$content"
  for raw in "${axs[@]}"; do
    ax="$(printf '%s' "$raw" | sed -E 's/^[[:space:]]+//; s/[[:space:]]+$//')"
    [ -n "$ax" ] || continue
    case "$ax" in
    propext | Classical.choice | Quot.sound) ;;
    *) printf '%s\n' "$ax" >>"$bad" ;;
    esac
  done
  [ ! -s "$bad" ]
}

run_ll4() {
  require_file "$model_rel" "$model_rel"
  local work="$tmp/ll4"
  mkdir -p "$work" || setup_error "cannot create LL4 scratch directory"

  # Focused build of the pure model module under the pinned toolchain.
  local build_rc=0
  timeout "$build_watchdog" lake build LeanIn.Model.RuntimeContract >"$work/build.log" 2>&1
  build_rc=$?
  if [ "$build_rc" -eq 124 ]; then
    setup_error "lake build LeanIn.Model.RuntimeContract exceeded its watchdog ($build_watchdog s)"
  fi
  [ "$build_rc" -eq 0 ] ||
    setup_error "lake build LeanIn.Model.RuntimeContract failed (exit $build_rc)" "$(tail -n 40 "$work/build.log")"
  printf 'll4|role=build|target=LeanIn.Model.RuntimeContract|exit=%s|done=1\n' "$build_rc"

  # Source detector over stripped Lean code.
  strip_lean_comments "$model_rel" "$work/model.stripped"
  local sorry_ax_ffi_io_libuv
  sorry_ax_ffi_io_libuv="$(grep -En '(^|[^[:alnum:]_])sorry([^[:alnum:]_]|$)|(^|[^[:alnum:]_])axiom[[:space:]]+[[:alnum:]_]|@\[extern|(^|[^[:alnum:]_])FFI([^[:alnum:]_]|$)|(^|[^[:alnum:]_])IO([^[:alnum:]_]|$)|libuv|(^|[^[:alnum:]_])uv_[[:alnum:]_]+' "$work/model.stripped" || true)"
  if [ -n "$sorry_ax_ffi_io_libuv" ]; then
    assertion_failed "model source contains a forbidden token (sorry/axiom/@[extern]/FFI/IO/libuv/uv_)" "$sorry_ax_ffi_io_libuv"
  fi

  # Affirmative source-detector controls: @[extern] in Task/Sync.lean and sorry in a synthetic file.
  require_file "LeanIn/Task/Sync.lean" "LeanIn/Task/Sync.lean"
  strip_lean_comments "LeanIn/Task/Sync.lean" "$work/sync.stripped"
  local sync_extern control_sorry
  sync_extern="$(grep -cF -- '@[extern' "$work/sync.stripped" || true)"
  [ "$sync_extern" -gt 0 ] ||
    setup_error "source detector failed to find @[extern] in LeanIn/Task/Sync.lean"
  printf 'theorem syntheticSorry : True := by sorry\n' >"$work/synthetic-sorry.lean"
  strip_lean_comments "$work/synthetic-sorry.lean" "$work/synthetic-sorry.stripped"
  control_sorry="$(grep -Ec '(^|[^[:alnum:]_])sorry([^[:alnum:]_]|$)' "$work/synthetic-sorry.stripped" || true)"
  [ "$control_sorry" -gt 0 ] ||
    setup_error "source detector failed to find sorry in a synthetic file"
  printf 'll4|role=detector-control|case=source-forbidden-tokens|externControl=%s|sorryControl=%s|done=1\n' "$sync_extern" "$control_sorry"

  # Required vocabulary and declarations.
  local -a vocab=(
    RefKind ObjState ObjOp ObjStep ObjInv ObjReachable
    HandoffOutcome HandoffResult HandoffStep HandoffInv
    badBorrowedRefusalDrop badOwnedAcceptDoubleStore
    SlotState SlotTable SlotOp SlotStep SlotInv SlotReachable
    WaiterPhase Waiter RoutePolicy WakeState WakeOp WakeStep
    WakeState.NoLostWake WakeState.StrictNoFallback WakeState.refuseOwnerWithFallback WakeInv WakeReachable
    OfferOutcome TakeOutcome QueueState QueueInv QueueReachable SemState SemInv SemReachable SemState.outstanding
    ClosePhase RefusalClass Outcome DrainResult MailboxState MailboxInv MailboxReachable
    Boundary OperationSpec OperationSpec.NativeLockSafe OperationSpec.FastPath
    spscOfferFast spscTakeFast mpscCoordinatorLocked badLockedLean
    ThreadingState ThreadOp ThreadStep ThreadingInv ThreadReachable
    CapabilitySeam CapabilityKind capabilityRegister
    IoPhase IoHandleState IoOp IoStep IoInv IoReachable
    AssumptionId assumptionRegister ObligationId obligationRegister obligationDischarged
  )
  local -a theorems=(
    destroy_idempotent finalize_idempotent publish_unmarked_refused obj_reachable_inv
    obj_residual_release_once_witness
    handoff_step_inv borrowed_publish_retains_once_witness
    borrowed_refusal_keeps_reference_witness owned_publish_stores_once_witness
    owned_refusal_returns_reference_witness handoff_unmarked_publish_refused
    borrowed_refusal_drop_breaks_invariant owned_accept_double_store_breaks_invariant
    slot_destroy_idempotent slot_claim_ready_refused slot_publish_unmarked_refused
    slot_reachable_inv slot_reuse_witness
    wake_no_lost_wake wake_hint_preserves_ready wake_shared_preserves_ready
    wake_targeted_witness wake_refusal_fallback_witness wake_strict_refusal_witness
    wake_ownerless_fallback_witness park_requires_not_ready
    park_ignoring_ready_breaks_no_lost_wake strict_refusal_fallback_breaks_strict_inv
    queue_reachable_inv queue_closed_refuses_offer queue_buffered_values_drain_after_close
    queue_full_refuses queue_witness sem_reachable_inv mutex_at_most_one_holder
    sem_mutex_witness sem_unmatched_release_witness
    closed_sticky unrecoverable_sticky backpressure_recoverable offer_refusal_classification
    close_phase_monotone mailbox_reachable_inv mailbox_close_refuses_offer
    mailbox_close_idempotent mailbox_drain_witness mailbox_closing_blocked_witness
    fast_paths_take_no_lock_no_alloc spsc_fast_path_ownership_work_not_allocation
    mpsc_coordinator_safe bad_locked_lean_violates no_lean_under_native_lock
    invoke_lean_under_lock_refused invokeUnderLock_breaks_invariant
    capabilityRegister_nodup capabilityRegister_complete
    io_reachable_inv io_close_idempotent io_close_refuses_submit io_cancel_close_witness
    io_closing_refuses_and_settles_witness
    assumptionRegister_nodup assumptionRegister_complete
    obligationRegister_nodup obligationRegister_complete no_obligation_discharged register_sizes
  )

  {
    printf 'import LeanIn.Model.RuntimeContract\n\nopen LeanIn.Model.RuntimeContract\n\n'
    local name
    for name in "${vocab[@]}" "${theorems[@]}"; do
      printf '#check %s\n' "$name"
    done
    cat <<'LEAN'

-- Wake route policy behavior: strict refusal records a refusal and no shared fallback;
-- generic fallback refusal records both the refusal and one shared fallback.
example {s t : WakeState} {owner : Nat}
    (h : WakeStep (.wakeOwner false) s t) (strict : s.policy = .strict)
    (parked : s.waiter = some { phase := .parked, owner := some owner }) :
    t.refusedOwnerWakes = s.refusedOwnerWakes + 1 ∧ t.fallbackWakes = s.fallbackWakes := by
  cases h with
  | wakeOwnerRefused _ pol =>
      rw [strict] at pol
      cases pol
  | wakeOwnerRefusedStrict _ _ => exact ⟨rfl, rfl⟩
  | wakeOwnerOwnerless _ _ =>
      simp [parked] at *

example {s t : WakeState} {owner : Nat}
    (h : WakeStep (.wakeOwner false) s t) (fallback : s.policy = .fallback)
    (parked : s.waiter = some { phase := .parked, owner := some owner }) :
    t.refusedOwnerWakes = s.refusedOwnerWakes + 1 ∧ t.fallbackWakes = s.fallbackWakes + 1 := by
  cases h with
  | wakeOwnerRefused _ _ => exact ⟨rfl, rfl⟩
  | wakeOwnerRefusedStrict _ pol =>
      rw [fallback] at pol
      cases pol
  | wakeOwnerOwnerless _ _ =>
      simp [parked] at *

def rcSemRecord : String :=
  let s0 := SemState.initial 1
  let s1 := s0.release
  let (s2, ok1) := s1.acquire
  let (s3, ok2) := s2.acquire
  let (s4, ok3) := s3.acquire
  s!"rc|role=model-behavior|case=sem|releasePermits={s1.permits}|releaseReleased={s1.released}|firstAccept={ok1}|secondAccept={ok2}|permits={s4.permits}|thirdAccept={ok3}|blocked={s4.blocked}"

def rcMailboxRecord : String :=
  let m0 := mailboxInitial
  let (m1, offer1) := m0.offer
  let m2 := m1.close
  let (m3, settle1) := m2.settle
  let offerTag := match offer1 with | .accepted => "accepted" | .full => "full" | .closed => "closed"
  let phaseTag := match m3.phase with | .open => "open" | .closing => "closing" | .closed => "closed"
  let settleTag := match settle1 with | .settled => "settled" | .notSealed => "notSealed" | .blocked => "blocked"
  s!"rc|role=model-behavior|case=mailbox-closing|offer={offerTag}|phase={phaseTag}|buffered={m3.buffered}|settle={settleTag}"

def rcWakeRecord : String :=
  let badState : WakeState :=
    { wakeInitial with policy := .strict, waiter := some { phase := .parked, owner := some 7 } }
  let broken := badState.refuseOwnerWithFallback
  let polTag := match broken.policy with | .strict => "strict" | .fallback => "fallback"
  s!"rc|role=model-behavior|case=wake-breaking|policy={polTag}|fallbackWakes={broken.fallbackWakes}|refusedOwnerWakes={broken.refusedOwnerWakes}|breaksStrict={broken.fallbackWakes != 0}"

-- Borrowed/owned handoff behavior: every step of each branch has the branch's accounting fields.
example {s : ObjState} {r : HandoffResult} (h : HandoffStep .borrowed true s r) :
    r.outcome = .accepted ∧ r.retained = 1 ∧ r.stored = 1 ∧ r.dropped = 0 ∧
      r.returned = false ∧ r.state.refs = s.refs + 1 ∧
      r.state.published = true ∧ r.state.marked = true := by
  cases h with
  | borrowedAccepted _ _ marked _ =>
      exact ⟨rfl, rfl, rfl, rfl, rfl, rfl, rfl, marked⟩

example {s : ObjState} {r : HandoffResult} (h : HandoffStep .owned true s r) :
    r.outcome = .accepted ∧ r.retained = 0 ∧ r.stored = 1 ∧ r.dropped = 0 ∧
      r.returned = false ∧ r.state.refs = s.refs ∧
      r.state.published = true ∧ r.state.marked = true := by
  cases h with
  | ownedAccepted _ _ marked _ =>
      exact ⟨rfl, rfl, rfl, rfl, rfl, rfl, rfl, marked⟩

example {s : ObjState} {r : HandoffResult} (h : HandoffStep .borrowed false s r) :
    r.outcome = .refused ∧ r.retained = 0 ∧ r.dropped = 0 ∧ r.stored = 0 ∧
      r.returned = true ∧ r.state.refs = s.refs ∧ r.state.drops = s.drops ∧
      r.state.published = s.published := by
  cases h with
  | borrowedRefused _ => exact ⟨rfl, rfl, rfl, rfl, rfl, rfl, rfl, rfl⟩

example {s : ObjState} {r : HandoffResult} (h : HandoffStep .owned false s r) :
    r.outcome = .refused ∧ r.retained = 0 ∧ r.dropped = 0 ∧ r.stored = 0 ∧
      r.returned = true ∧ r.state.refs = s.refs ∧ r.state.drops = s.drops ∧
      r.state.published = s.published := by
  cases h with
  | ownedRefused _ => exact ⟨rfl, rfl, rfl, rfl, rfl, rfl, rfl, rfl⟩

example (live : objInitial.destroyed = false) :
    ∃ r : HandoffResult,
      HandoffStep .borrowed false objInitial r ∧ r.outcome = .refused ∧
        r.state.marked = true ∧ r.state.refs = objInitial.refs ∧
        r.retained = 0 ∧ r.dropped = 0 ∧ r.stored = 0 ∧ r.returned = true := by
  refine ⟨{ state := { objInitial with marked := objInitial.marked || true },
            outcome := .refused, retained := 0, dropped := 0, stored := 0, returned := true },
          ?_, rfl, rfl, rfl, rfl, rfl, rfl, rfl⟩
  exact HandoffStep.borrowedRefused (s := objInitial) (preMark := true) (by intro _; exact live)

example : badBorrowedRefusalDrop.dropped = 1 := rfl
example : badOwnedAcceptDoubleStore.stored = 2 := rfl

def rcHandoffSampleState : ObjState := { objInitial with marked := true, initialized := true }

def rcHandoffBorrowedAccepted : HandoffResult :=
  { state := { rcHandoffSampleState with published := true, refs := rcHandoffSampleState.refs + 1 }
    outcome := .accepted
    retained := 1
    dropped := 0
    stored := 1
    returned := false }

example : HandoffStep .borrowed true rcHandoffSampleState rcHandoffBorrowedAccepted :=
  HandoffStep.borrowedAccepted (by decide) (by decide) (by decide) (by decide)

def rcHandoffOwnedAccepted : HandoffResult :=
  { state := { rcHandoffSampleState with published := true }
    outcome := .accepted
    retained := 0
    dropped := 0
    stored := 1
    returned := false }

example : HandoffStep .owned true rcHandoffSampleState rcHandoffOwnedAccepted :=
  HandoffStep.ownedAccepted (by decide) (by decide) (by decide) (by decide)

def rcHandoffBorrowedRefused : HandoffResult :=
  { state := { rcHandoffSampleState with marked := rcHandoffSampleState.marked || false }
    outcome := .refused
    retained := 0
    dropped := 0
    stored := 0
    returned := true }

example : HandoffStep .borrowed false rcHandoffSampleState rcHandoffBorrowedRefused :=
  HandoffStep.borrowedRefused (preMark := false) (by decide)

def rcHandoffBorrowedPreMark : HandoffResult :=
  { state := { objInitial with marked := objInitial.marked || true }
    outcome := .refused
    retained := 0
    dropped := 0
    stored := 0
    returned := true }

example : HandoffStep .borrowed false objInitial rcHandoffBorrowedPreMark :=
  HandoffStep.borrowedRefused (s := objInitial) (preMark := true) (by decide)

def rcHandoffOwnedRefused : HandoffResult :=
  { state := { rcHandoffSampleState with marked := rcHandoffSampleState.marked || false }
    outcome := .refused
    retained := 0
    dropped := 0
    stored := 0
    returned := true }

example : HandoffStep .owned false rcHandoffSampleState rcHandoffOwnedRefused :=
  HandoffStep.ownedRefused (preMark := false) (by decide)

def rcHandoffRecord : String :=
  let outcomeTag : HandoffOutcome → String
    | .accepted => "accepted"
    | .refused => "refused"
  s!"rc|role=model-behavior|case=obj-handoff|borrowedOutcome={outcomeTag rcHandoffBorrowedAccepted.outcome}|borrowedRetained={rcHandoffBorrowedAccepted.retained}|borrowedStored={rcHandoffBorrowedAccepted.stored}|borrowedDropped={rcHandoffBorrowedAccepted.dropped}|borrowedReturned={rcHandoffBorrowedAccepted.returned}|borrowedRefsDelta={rcHandoffBorrowedAccepted.state.refs - rcHandoffSampleState.refs}|borrowedPublished={rcHandoffBorrowedAccepted.state.published}|borrowedMarked={rcHandoffBorrowedAccepted.state.marked}|ownedOutcome={outcomeTag rcHandoffOwnedAccepted.outcome}|ownedRetained={rcHandoffOwnedAccepted.retained}|ownedStored={rcHandoffOwnedAccepted.stored}|ownedDropped={rcHandoffOwnedAccepted.dropped}|ownedReturned={rcHandoffOwnedAccepted.returned}|ownedRefsDelta={rcHandoffOwnedAccepted.state.refs - rcHandoffSampleState.refs}|ownedPublished={rcHandoffOwnedAccepted.state.published}|ownedMarked={rcHandoffOwnedAccepted.state.marked}|borrowedRefusedOutcome={outcomeTag rcHandoffBorrowedRefused.outcome}|borrowedRefusedRetained={rcHandoffBorrowedRefused.retained}|borrowedRefusedDropped={rcHandoffBorrowedRefused.dropped}|borrowedRefusedStored={rcHandoffBorrowedRefused.stored}|borrowedRefusedReturned={rcHandoffBorrowedRefused.returned}|borrowedRefusedRefsDelta={rcHandoffBorrowedRefused.state.refs - rcHandoffSampleState.refs}|borrowedRefusedDropsDelta={rcHandoffBorrowedRefused.state.drops - rcHandoffSampleState.drops}|borrowedRefusedPublishedUnchanged={rcHandoffBorrowedRefused.state.published == rcHandoffSampleState.published}|borrowedPreMarkMarked={rcHandoffBorrowedPreMark.state.marked}|borrowedPreMarkRefsDelta={rcHandoffBorrowedPreMark.state.refs - objInitial.refs}|ownedRefusedOutcome={outcomeTag rcHandoffOwnedRefused.outcome}|ownedRefusedRetained={rcHandoffOwnedRefused.retained}|ownedRefusedDropped={rcHandoffOwnedRefused.dropped}|ownedRefusedStored={rcHandoffOwnedRefused.stored}|ownedRefusedReturned={rcHandoffOwnedRefused.returned}|ownedRefusedRefsDelta={rcHandoffOwnedRefused.state.refs - rcHandoffSampleState.refs}|ownedRefusedDropsDelta={rcHandoffOwnedRefused.state.drops - rcHandoffSampleState.drops}|ownedRefusedPublishedUnchanged={rcHandoffOwnedRefused.state.published == rcHandoffSampleState.published}|badBorrowedRefusalDropDropped={badBorrowedRefusalDrop.dropped}|badOwnedAcceptDoubleStoreStored={badOwnedAcceptDoubleStore.stored}|branchExamples=checked|breakingControlExamples=checked"

#eval IO.println rcSemRecord
#eval IO.println rcMailboxRecord
#eval IO.println rcWakeRecord
#eval IO.println rcHandoffRecord

LEAN
    for name in "${theorems[@]}"; do
      printf '#print axioms %s\n' "$name"
    done
  } >"$work/LL4Checker.lean"

  local checker_rc=0
  timeout "$build_watchdog" lake env lean "$work/LL4Checker.lean" >"$work/checker.log" 2>&1
  checker_rc=$?
  if [ "$checker_rc" -eq 124 ]; then
    setup_error "the temporary LL4 checker exceeded its watchdog ($build_watchdog s)"
  fi
  [ "$checker_rc" -eq 0 ] ||
    setup_error "the temporary LL4 checker did not compile (missing declaration or failed proof)" "$(tail -n 60 "$work/checker.log")"

  # Model behavior records from #eval.
  local sem_rec mailbox_rec breaking_rec handoff_rec
  sem_rec="$(grep -F 'rc|role=model-behavior|case=sem|' "$work/checker.log" || true)"
  mailbox_rec="$(grep -F 'rc|role=model-behavior|case=mailbox-closing|' "$work/checker.log" || true)"
  breaking_rec="$(grep -F 'rc|role=model-behavior|case=wake-breaking|' "$work/checker.log" || true)"
  handoff_rec="$(grep -F 'rc|role=model-behavior|case=obj-handoff|' "$work/checker.log" || true)"
  local n
  for n in "sem:$sem_rec" "mailbox:$mailbox_rec" "wake:$breaking_rec" "handoff:$handoff_rec"; do
    local label="${n%%:*}" rec="${n#*:}"
    if [ -z "$rec" ]; then
      setup_error "LL4 checker produced no model-behavior record for $label" "$(tail -n 30 "$work/checker.log")"
    fi
    if [ "$(printf '%s\n' "$rec" | grep -c '^' || true)" -ne 1 ]; then
      setup_error "LL4 checker produced multiple model-behavior records for $label"
    fi
  done
  assert_field "$sem_rec" releasePermits 2
  assert_field "$sem_rec" releaseReleased 1
  assert_field "$sem_rec" firstAccept true
  assert_field "$sem_rec" secondAccept true
  assert_field "$sem_rec" permits 0
  assert_field "$sem_rec" thirdAccept false
  assert_field "$sem_rec" blocked 1
  printf 'll4|role=model-behavior|case=sem|releasePermits=2|firstAccept=true|secondAccept=true|permits=0|thirdAccept=false|blocked=1|done=1\n'

  assert_field "$mailbox_rec" offer accepted
  assert_field "$mailbox_rec" phase closing
  assert_field "$mailbox_rec" buffered 1
  assert_field "$mailbox_rec" settle blocked
  printf 'll4|role=model-behavior|case=mailbox-closing|offer=accepted|phase=closing|buffered=1|settle=blocked|done=1\n'

  assert_field "$breaking_rec" policy strict
  assert_field "$breaking_rec" fallbackWakes 1
  assert_field "$breaking_rec" refusedOwnerWakes 1
  assert_field "$breaking_rec" breaksStrict true
  printf 'll4|role=model-behavior|case=wake-breaking|policy=strict|fallbackWakes=1|breaksStrict=true|done=1\n'

  assert_field "$handoff_rec" borrowedOutcome accepted
  assert_field "$handoff_rec" borrowedRetained 1
  assert_field "$handoff_rec" borrowedStored 1
  assert_field "$handoff_rec" borrowedDropped 0
  assert_field "$handoff_rec" borrowedReturned false
  assert_field "$handoff_rec" borrowedRefsDelta 1
  assert_field "$handoff_rec" borrowedPublished true
  assert_field "$handoff_rec" borrowedMarked true
  assert_field "$handoff_rec" ownedOutcome accepted
  assert_field "$handoff_rec" ownedRetained 0
  assert_field "$handoff_rec" ownedStored 1
  assert_field "$handoff_rec" ownedDropped 0
  assert_field "$handoff_rec" ownedReturned false
  assert_field "$handoff_rec" ownedRefsDelta 0
  assert_field "$handoff_rec" ownedPublished true
  assert_field "$handoff_rec" ownedMarked true
  assert_field "$handoff_rec" borrowedRefusedOutcome refused
  assert_field "$handoff_rec" borrowedRefusedRetained 0
  assert_field "$handoff_rec" borrowedRefusedDropped 0
  assert_field "$handoff_rec" borrowedRefusedStored 0
  assert_field "$handoff_rec" borrowedRefusedReturned true
  assert_field "$handoff_rec" borrowedRefusedRefsDelta 0
  assert_field "$handoff_rec" borrowedRefusedDropsDelta 0
  assert_field "$handoff_rec" borrowedRefusedPublishedUnchanged true
  assert_field "$handoff_rec" borrowedPreMarkMarked true
  assert_field "$handoff_rec" borrowedPreMarkRefsDelta 0
  assert_field "$handoff_rec" ownedRefusedOutcome refused
  assert_field "$handoff_rec" ownedRefusedRetained 0
  assert_field "$handoff_rec" ownedRefusedDropped 0
  assert_field "$handoff_rec" ownedRefusedStored 0
  assert_field "$handoff_rec" ownedRefusedReturned true
  assert_field "$handoff_rec" ownedRefusedRefsDelta 0
  assert_field "$handoff_rec" ownedRefusedDropsDelta 0
  assert_field "$handoff_rec" ownedRefusedPublishedUnchanged true
  assert_field "$handoff_rec" badBorrowedRefusalDropDropped 1
  assert_field "$handoff_rec" badOwnedAcceptDoubleStoreStored 2
  assert_field "$handoff_rec" branchExamples checked
  assert_field "$handoff_rec" breakingControlExamples checked
  printf 'll4|role=model-behavior|case=obj-handoff|borrowedOutcome=accepted|borrowedRetained=1|borrowedStored=1|borrowedDropped=0|borrowedReturned=false|borrowedRefsDelta=1|borrowedPublished=true|borrowedMarked=true|ownedOutcome=accepted|ownedRetained=0|ownedStored=1|ownedDropped=0|ownedReturned=false|ownedRefsDelta=0|ownedPublished=true|ownedMarked=true|borrowedRefusedOutcome=refused|borrowedRefusedRetained=0|borrowedRefusedDropped=0|borrowedRefusedStored=0|borrowedRefusedReturned=true|borrowedRefusedRefsDelta=0|borrowedRefusedDropsDelta=0|borrowedRefusedPublishedUnchanged=true|borrowedPreMarkMarked=true|borrowedPreMarkRefsDelta=0|ownedRefusedOutcome=refused|ownedRefusedRetained=0|ownedRefusedDropped=0|ownedRefusedStored=0|ownedRefusedReturned=true|ownedRefusedRefsDelta=0|ownedRefusedDropsDelta=0|ownedRefusedPublishedUnchanged=true|badBorrowedRefusalDropDropped=1|badOwnedAcceptDoubleStoreStored=2|branchExamples=checked|breakingControlExamples=checked|done=1\n'
  printf 'll4|role=model-behavior|case=wake-route-proofs|strictNoFallback=checked|genericFallback=checked|strictBreakingControl=checked|done=1\n'

  # Axiom audit over every required theorem/witness.
  local theorem axioms_file bad_file audit_rc killed=0
  for theorem in "${theorems[@]}"; do
    axioms_file="$work/ax-$theorem"
    bad_file="$work/bad-$theorem"
    audit_rc=0
    audit_record "$work/checker.log" "LeanIn.Model.RuntimeContract.$theorem" "$axioms_file" || audit_rc=$?
    if [ "$audit_rc" -eq 2 ]; then
      setup_error "axiom audit record absent or malformed for $theorem" "$(tail -n 20 "$work/checker.log")"
    fi
    if ! audit_allowed "$axioms_file" "$bad_file"; then
      assertion_failed "theorem $theorem depends on non-built-in axiom(s)" "$(cat "$bad_file")"
    fi
    grep -Fq -- 'sorryAx' "$axioms_file" && assertion_failed "theorem $theorem depends on sorryAx"
  done
  printf 'll4|role=axiom-audit|theorems=%s|allowed=propext,Classical.choice,Quot.sound|sorryAx=absent|done=1\n' "${#theorems[@]}"

  # Negative control: a custom axiom is detected and rejected by the same auditor.
  cat >"$work/custom-axiom.lean" <<'LEAN'
axiom customBadAxiom : False
theorem customAxiomTheorem : False := customBadAxiom
#print axioms customAxiomTheorem
LEAN
  local ctl_rc=0
  timeout "$watchdog" lake env lean "$work/custom-axiom.lean" >"$work/custom-axiom.log" 2>&1
  ctl_rc=$?
  [ "$ctl_rc" -eq 124 ] && setup_error "custom-axiom control exceeded its watchdog"
  [ "$ctl_rc" -eq 0 ] || setup_error "custom-axiom control did not compile" "$(tail -n 20 "$work/custom-axiom.log")"
  audit_rc=0
  audit_record "$work/custom-axiom.log" "customAxiomTheorem" "$work/custom-axiom.ax" || audit_rc=$?
  [ "$audit_rc" -eq 0 ] || setup_error "custom-axiom control produced no parseable axiom record"
  if audit_allowed "$work/custom-axiom.ax" "$work/custom-axiom.bad"; then
    setup_error "the axiom auditor accepted the synthetic customBadAxiom control"
  fi
  printf 'll4|role=detector-control|case=custom-axiom|rejected=1|axiom=%s|done=1\n' "$(head -n 1 "$work/custom-axiom.bad")"

  # Negative control: a synthetic sorry is detected by the same auditor.
  cat >"$work/sorry-axiom.lean" <<'LEAN'
theorem syntheticSorryTheorem : True := by sorry
#print axioms syntheticSorryTheorem
LEAN
  ctl_rc=0
  timeout "$watchdog" lake env lean "$work/sorry-axiom.lean" >"$work/sorry-axiom.log" 2>&1
  ctl_rc=$?
  [ "$ctl_rc" -eq 124 ] && setup_error "sorry-axiom control exceeded its watchdog"
  [ "$ctl_rc" -eq 0 ] || setup_error "sorry-axiom control did not compile" "$(tail -n 20 "$work/sorry-axiom.log")"
  audit_rc=0
  audit_record "$work/sorry-axiom.log" "syntheticSorryTheorem" "$work/sorry-axiom.ax" || audit_rc=$?
  [ "$audit_rc" -eq 0 ] || setup_error "sorry-axiom control produced no parseable axiom record"
  if audit_allowed "$work/sorry-axiom.ax" "$work/sorry-axiom.bad"; then
    setup_error "the axiom auditor accepted the synthetic sorryAx control"
  fi
  grep -Fq -- 'sorryAx' "$work/sorry-axiom.ax" ||
    setup_error "sorry-axiom control did not report sorryAx" "$(cat "$work/sorry-axiom.ax")"
  printf 'll4|role=detector-control|case=sorry-axiom|rejected=1|axiom=sorryAx|done=1\n'

  # Control: a nonexistent theorem-name probe must fail compilation.
  cat >"$work/missing-probe.lean" <<'LEAN'
import LeanIn.Model.RuntimeContract
#check LeanIn.Model.RuntimeContract.noSuchTheoremForLL4
LEAN
  ctl_rc=0
  timeout "$watchdog" lake env lean "$work/missing-probe.lean" >"$work/missing-probe.log" 2>&1
  ctl_rc=$?
  [ "$ctl_rc" -eq 124 ] && setup_error "nonexistent-theorem probe exceeded its watchdog"
  [ "$ctl_rc" -ne 0 ] ||
    setup_error "nonexistent-theorem probe compiled; the declaration-existence detector is ineffective"
  printf 'll4|role=detector-control|case=nonexistent-theorem|rejected=1|exit=%s|done=1\n' "$ctl_rc"
  printf 'll4|role=axiom-audit-control|case=known-good|theorem=destroy_idempotent|accepted=1|done=1\n'
  printf 'lower-layer-contract: LL4 assertions hold\n'
}

# =====================================================================================================
# LL5 — assumption/obligation register completeness and non-goals
# =====================================================================================================

extract_inductive_ctors() {
  # extract_inductive_ctors <model> <inductive-name> <out>
  local model="$1" name="$2" out="$3"
  awk -v n="$name" '
    $0 == "inductive " n " where" { captured = 1; next }
    captured && /^deriving/ { exit }
    captured && /^  \| [A-Za-z0-9_]+$/ {
      line = $0
      sub(/^  \| /, "", line)
      print line
    }
  ' "$model" >"$out"
}

extract_register_list() {
  # extract_register_list <model> <def-name> <out>
  local model="$1" name="$2" out="$3"
  awk -v n="$name" '
    index($0, "def " n " :") == 1 { captured = 1; next }
    captured && /^theorem / { exit }
    captured { print }
  ' "$model" | grep -oE '\.[A-Za-z][A-Za-z0-9_]*' | sed 's/^\.//' >"$out" || true
}

sorted_set_of_file() {
  local file="$1"
  sort "$file" | paste -sd, -
}

expected_set() {
  printf '%s\n' "$@" | sort | paste -sd, -
}

check_ll5() {
  # check_ll5 <contract> <model> <workdir> <log> — 0 all relations hold, 1 relation failed.
  local contract="$1" model="$2" work="$3" log="$4"
  mkdir -p "$work" || return 2
  : >"$log"
  local failed=0

  local sec9_heading="## 9. Trusted-base assumptions and refinement obligations"
  local sec10_heading="## 10. Non-goals and boundary"
  if ! section_body "$contract" "$sec9_heading" "$work/sec9"; then
    printf 'contract §9 is absent\n' >>"$log"
    return 1
  fi
  if ! section_body "$contract" "$sec10_heading" "$work/sec10"; then
    printf 'contract §10 is absent\n' >>"$log"
    return 1
  fi

  local -a assumptions=(
    c11AtomicOrdering c11AtomicLifetime pthreadMutex pthreadCondvar pthreadThreads
    leanRuntimeRefcount leanMarkMt leanExternalClass leanRuntimeAllocatorGc leanRuntimeFinalizer
  )
  local -a obligations=(
    objectOwnership atomicPublication waiterProtocol boundedPrimitives closeDrainVocabulary
    callbackBoundary ioCapabilitySeam leanPolicyBoundary
  )

  # Contract §9 table rows bind the 10 assumption ids; the numbered list binds 8 obligations.
  grep -oE '^\| `[A-Za-z0-9_]+` \|' "$work/sec9" | sed -E 's/^\| `([^`]+)` \|/\1/' >"$work/contract-assumptions" || true
  grep -E '^[0-9]+\. `[A-Za-z0-9_]+`' "$work/sec9" | sed -E 's/^[0-9]+\. `([^`]+)`.*/\1/' >"$work/contract-obligations" || true
  local got_assumptions got_obligations want_assumptions want_obligations
  got_assumptions="$(sorted_set_of_file "$work/contract-assumptions")"
  got_obligations="$(sorted_set_of_file "$work/contract-obligations")"
  want_assumptions="$(expected_set "${assumptions[@]}")"
  want_obligations="$(expected_set "${obligations[@]}")"
  [ "$got_assumptions" = "$want_assumptions" ] || {
    printf '§9 assumption rows [%s], expected [%s]\n' "$got_assumptions" "$want_assumptions" >>"$log"
    failed=1
  }
  [ "$got_obligations" = "$want_obligations" ] || {
    printf '§9 obligation list [%s], expected [%s]\n' "$got_obligations" "$want_obligations" >>"$log"
    failed=1
  }

  # Lean constructors and register lists bind the same ids item-for-item.
  extract_inductive_ctors "$model" AssumptionId "$work/model-assumption-ctors"
  extract_register_list "$model" assumptionRegister "$work/model-assumption-register"
  extract_inductive_ctors "$model" ObligationId "$work/model-obligation-ctors"
  extract_register_list "$model" obligationRegister "$work/model-obligation-register"
  local check_pair name got want
  for check_pair in \
    "assumption-ctors:$work/model-assumption-ctors:$want_assumptions" \
    "assumption-register:$work/model-assumption-register:$want_assumptions" \
    "obligation-ctors:$work/model-obligation-ctors:$want_obligations" \
    "obligation-register:$work/model-obligation-register:$want_obligations"; do
    name="${check_pair%%:*}"
    local rest="${check_pair#*:}"
    got="$(sorted_set_of_file "${rest%%:*}")"
    want="${rest#*:}"
    [ "$got" = "$want" ] || {
      printf 'model %s [%s], expected [%s]\n' "$name" "$got" "$want" >>"$log"
      failed=1
    }
  done

  # Register theorem declarations, sizes and undischarged facts.
  local lit
  for lit in \
    "theorem assumptionRegister_nodup" \
    "theorem assumptionRegister_complete" \
    "theorem obligationRegister_nodup" \
    "theorem obligationRegister_complete" \
    "theorem no_obligation_discharged" \
    "theorem register_sizes" \
    "assumptionRegister.length = 10" \
    "obligationRegister.length = 8"; do
    if ! grep -Fq -- "$lit" "$model"; then
      printf 'model missing register theorem/size literal: %s\n' "$lit" >>"$log"
      failed=1
    fi
  done
  if ! grep -Eq 'def obligationDischarged.*:= fun _ => false' "$model"; then
    printf 'model obligationDischarged does not return false\n' >>"$log"
    failed=1
  fi
  if ! grep -Fq -- 'obligationDischarged o = false' "$model"; then
    printf 'model no_obligation_discharged does not state obligationDischarged o = false\n' >>"$log"
    failed=1
  fi

  # Contract §9 undischarged wording and non-claims; model docstring non-claims.
  check_fixed_terms "$work/sec9" "$log" \
    "not discharged" "obligationDischarged" "false" "remain open" \
    "No weak-memory proof" "refinement proof" \
    "#125" "#188" "#214" "#215" "#216" \
    "../interface.md" "../primitive-theory.md" "../proof-strategy.md" "../decisions.md" || failed=1
  check_fixed_terms "$model" "$log" \
    "a proof of the existing C implementation" \
    "not a refinement claim" \
    "not a weak-memory proof" \
    "all marked undischarged" || failed=1

  # §10 non-goals and boundaries.
  check_fixed_terms "$work/sec10" "$log" \
    "No Sealean/zigolean implementation" \
    "No scheduler or cancellation policy moved out of Lean" \
    "scheduler policy" "cancellation claims" "typed outcomes" "route selection" "lifecycle" \
    "No libuv replacement and no libuv types in the backend seam" \
    "Libuv is one adapter" \
    "epoll/io_uring/kqueue" \
    "No runtime implementation edits" \
    "No new Lean axioms" "propext" "Classical.choice" "Quot.sound" \
    "sorry" "@[extern]" "FFI/IO" \
    "No public API route" "README/CLI help" "performance claim" || failed=1
  return "$failed"
}

run_ll5() {
  require_file "$contract_rel" "$contract_rel"
  require_file "$model_rel" "$model_rel"
  local work="$tmp/ll5"
  mkdir -p "$work" || setup_error "cannot create LL5 scratch directory"
  local log="$work/real.log"
  if ! check_ll5 "$contract_rel" "$model_rel" "$work/real" "$log"; then
    assertion_failed "assumption/obligation register or non-goal relations failed" "$(cat "$log")"
  fi
  printf 'll5|role=positive-control|contract=%s|model=%s|assumptions=10|obligations=8|done=1\n' "$contract_rel" "$model_rel"

  # Negative control: remove one assumption row from a temporary copy.
  grep -v -F -- '| `leanMarkMt` |' "$contract_rel" >"$work/neg-assume.md" ||
    setup_error "LL5 removed-row control copy failed"
  if [ "$(count_fixed "$contract_rel" '| `leanMarkMt` |')" -eq "$(count_fixed "$work/neg-assume.md" '| `leanMarkMt` |')" ]; then
    setup_error "LL5 removed-row control did not remove the assumption row"
  fi
  : >"$work/neg-assume.log"
  if check_ll5 "$work/neg-assume.md" "$model_rel" "$work/neg-assume" "$work/neg-assume.log"; then
    setup_error "LL5 removed-assumption-row control was not rejected"
  fi
  printf 'll5|role=detector-control|case=removed-assumption-row|rejected=1|done=1\n'

  # Negative control: mark obligations discharged in a temporary model copy.
  sed 's/fun _ => false/fun _ => true/g' "$model_rel" >"$work/neg-discharged.lean" ||
    setup_error "LL5 discharged-marker control copy failed"
  if cmp -s "$model_rel" "$work/neg-discharged.lean"; then
    setup_error "LL5 discharged-marker control did not change obligationDischarged"
  fi
  : >"$work/neg-discharged.log"
  if check_ll5 "$contract_rel" "$work/neg-discharged.lean" "$work/neg-discharged" "$work/neg-discharged.log"; then
    setup_error "LL5 discharged-marker control was not rejected"
  fi
  printf 'll5|role=detector-control|case=discharged-marker|rejected=1|done=1\n'
  printf 'lower-layer-contract: LL5 assertions hold\n'
}

# =====================================================================================================
# base — absence observation on an isolated base archive, with same-detector control and exposure check
# =====================================================================================================

scoped_count() {
  # scoped_count <root> <fixed literal>
  local root="$1" literal="$2"
  grep -rIF -- "$literal" "$root/docs" "$root/LeanIn" "$root/c" "$root/tests" "$root/lakefile.lean" 2>/dev/null | wc -l | tr -d ' '
}

scoped_regex_count() {
  local root="$1" regex="$2"
  grep -rIE -- "$regex" "$root/docs" "$root/LeanIn" "$root/c" "$root/tests" "$root/lakefile.lean" 2>/dev/null | wc -l | tr -d ' '
}

file_present() {
  [ -e "$1" ] && printf '1' || printf '0'
}

primitive_axiom_rows() {
  # The A1-A7 register rows in §3 "The axioms" of primitive-theory.md.
  awk '
    /^## 3\. The axioms$/ { in_section = 1; next }
    in_section && /^## / { exit }
    in_section && /^\| A[1-7] / { n++ }
    END { print n + 0 }
  ' "$1"
}

run_base() {
  local root="$base_root"
  if [ -z "$root" ]; then
    command -v git >/dev/null 2>&1 || setup_error "git is unavailable and no --base-root was supplied"
    command -v tar >/dev/null 2>&1 || setup_error "tar is unavailable and no --base-root was supplied"
    root="$tmp/base-archive"
    mkdir -p "$root" || setup_error "cannot create the isolated base archive directory"
    if ! git archive "$base_commit" 2>"$tmp/base-archive.err" | tar -x -C "$root"; then
      setup_error "could not extract the isolated base archive for $base_commit" "$(cat "$tmp/base-archive.err")"
    fi
  else
    case "$root" in
    /*) ;;
    *) setup_error "--base-root must be an absolute path: $root" ;;
    esac
    [ -d "$root" ] || setup_error "base archive directory is missing: $root"
  fi
  [ -d "$root/docs" ] || setup_error "base archive has no docs directory: $root"
  [ -d "$root/LeanIn" ] || setup_error "base archive has no LeanIn directory: $root"

  local contract_present model_present fixture_md fixture_sh
  contract_present="$(file_present "$root/$contract_rel")"
  model_present="$(file_present "$root/$model_rel")"
  fixture_md="$(file_present "$root/tests/lower-layer-contract.md")"
  fixture_sh="$(file_present "$root/tests/lower-layer-contract.sh")"
  [ "$contract_present" -eq 0 ] || setup_error "base archive contains $contract_rel; it is not the absent base"
  [ "$model_present" -eq 0 ] || setup_error "base archive contains $model_rel; it is not the absent base"
  [ "$fixture_md" -eq 0 ] || setup_error "base archive contains tests/lower-layer-contract.md; it is not the absent base"
  [ "$fixture_sh" -eq 0 ] || setup_error "base archive contains tests/lower-layer-contract.sh; it is not the absent base"

  # Role 1: absence evidence on the same file/section/literal/search detectors.
  local heading_matches namespace_matches assumption_id_matches assumption_register_matches
  local obligation_id_matches obligation_register_matches capability_seam_matches
  local source_name_matches roadmap_name_matches tree_name_matches
  heading_matches="$(scoped_regex_count "$root" '^# 13([^0-9]|$)|^#+ .*[Ll]ower-layer runtime contract')"
  namespace_matches="$(scoped_count "$root" 'LeanIn.Model.RuntimeContract')"
  assumption_id_matches="$(scoped_count "$root" 'AssumptionId')"
  assumption_register_matches="$(scoped_count "$root" 'assumptionRegister')"
  obligation_id_matches="$(scoped_count "$root" 'ObligationId')"
  obligation_register_matches="$(scoped_count "$root" 'obligationRegister')"
  capability_seam_matches="$(scoped_count "$root" 'CapabilitySeam')"
  source_name_matches="$(scoped_count "$root" '13-runtime-contract.md')"
  roadmap_name_matches="$(grep -rIF -- '13-runtime-contract.md' "$root/ROADMAP.md" 2>/dev/null | wc -l | tr -d ' ' || true)"
  tree_name_matches="$(grep -rIF -- '13-runtime-contract.md' "$root" 2>/dev/null | wc -l | tr -d ' ' || true)"
  local -a absence_pairs=(
    "sectionHeadingMatches=$heading_matches"
    "namespaceMatches=$namespace_matches"
    "assumptionIdMatches=$assumption_id_matches"
    "assumptionRegisterMatches=$assumption_register_matches"
    "obligationIdMatches=$obligation_id_matches"
    "obligationRegisterMatches=$obligation_register_matches"
    "capabilitySeamMatches=$capability_seam_matches"
    "sourceContractNameMatches=$source_name_matches"
  )
  local pair
  for pair in "${absence_pairs[@]}"; do
    if [ "${pair#*=}" -ne 0 ]; then
      setup_error "base absence detector did not find zero: ${pair} ($root)"
    fi
  done
  printf 'lower-layer-contract|role=absence-evidence|baseRoot=%s|baseCommit=%s|contractDocPresent=%s|modelPresent=%s|fixtureMdPresent=%s|fixtureShPresent=%s|sectionHeadingMatches=%s|namespaceMatches=%s|assumptionIdMatches=%s|assumptionRegisterMatches=%s|obligationIdMatches=%s|obligationRegisterMatches=%s|capabilitySeamMatches=%s|sourceContractNameMatches=%s|roadmapContractNameMatches=%s|treeContractNameMatches=%s|done=1\n' \
    "$root" "$base_commit" "$contract_present" "$model_present" "$fixture_md" "$fixture_sh" \
    "$heading_matches" "$namespace_matches" "$assumption_id_matches" "$assumption_register_matches" \
    "$obligation_id_matches" "$obligation_register_matches" "$capability_seam_matches" \
    "$source_name_matches" "$roadmap_name_matches" "$tree_name_matches"

  # Role 2: detector-validity control on the same file/section/literal/identifier detectors.
  [ -f "$root/docs/design/12-machine-spec.md" ] ||
    setup_error "base detector-validity control lacks docs/design/12-machine-spec.md"
  [ -f "$root/$model_rel" ] && setup_error "base model path unexpectedly present"
  [ -f "$root/LeanIn/Model/Ordering.lean" ] ||
    setup_error "base detector-validity control lacks LeanIn/Model/Ordering.lean"
  local machine_present ordering_present machine_heading machine_literal
  local ordering_module ordering_namespace ordering_theorem
  machine_present="$(file_present "$root/docs/design/12-machine-spec.md")"
  ordering_present="$(file_present "$root/LeanIn/Model/Ordering.lean")"
  machine_heading="$(grep -Fc -- '## What this chapter is' "$root/docs/design/12-machine-spec.md" || true)"
  machine_literal="$(grep -Fc -- "The machine entry is the compiler's target." "$root/docs/design/12-machine-spec.md" || true)"
  ordering_module="$(grep -Ec '^module$' "$root/LeanIn/Model/Ordering.lean" || true)"
  ordering_namespace="$(grep -Fc -- 'namespace LeanIn.Model.Ordering' "$root/LeanIn/Model/Ordering.lean" || true)"
  ordering_theorem="$(grep -Fc -- 'theorem foreign_push_keeps_ticket_queued_ready_or_resolved' "$root/LeanIn/Model/Ordering.lean" || true)"
  local d37_present interface_headings primitive_a_rows netuv_present netuv_loop_matches
  d37_present="$(grep -Ec '^### D37 ' "$root/$decisions_rel" || true)"
  interface_headings="$(grep -Fc -- '### Awaitability table' "$root/$interface_rel" || true)"
  primitive_a_rows="$(primitive_axiom_rows "$root/$primitive_rel")"
  netuv_present="$(file_present "$root/c/netuv.c")"
  netuv_loop_matches="$(grep -Fc -- 'uv_loop_t' "$root/c/netuv.c" || true)"
  [ "$machine_present" -eq 1 ] && [ "$ordering_present" -eq 1 ] || setup_error "file-presence control did not resolve existing base files"
  [ "$machine_heading" -gt 0 ] && [ "$machine_literal" -gt 0 ] || setup_error "section/literal control did not resolve 12-machine-spec.md"
  [ "$ordering_module" -gt 0 ] && [ "$ordering_namespace" -gt 0 ] && [ "$ordering_theorem" -gt 0 ] || setup_error "module/namespace/theorem control did not resolve Ordering.lean"
  [ "$d37_present" -gt 0 ] || setup_error "heading control did not resolve base decisions D37"
  [ "$interface_headings" -gt 0 ] || setup_error "heading control did not resolve base interface awaitability table"
  [ "$primitive_a_rows" -eq 7 ] || setup_error "base primitive-theory A1-A7 rows count=$primitive_a_rows expected 7"
  [ "$netuv_present" -eq 1 ] && [ "$netuv_loop_matches" -gt 0 ] || setup_error "identifier control did not resolve uv_loop_t in base c/netuv.c"
  printf 'lower-layer-contract|role=detector-validity-control|baseRoot=%s|fileDetectorMachineSpec=%s|fileDetectorOrdering=%s|machineSpecHeadingMatches=%s|machineSpecLiteralMatches=%s|orderingModuleMatches=%s|orderingNamespaceMatches=%s|orderingTheoremMatches=%s|decisionsD37HeadingMatches=%s|interfaceAwaitabilityHeadingMatches=%s|primitiveA1A7Rows=%s|netuvPresent=%s|netuvUvLoopTMatches=%s|done=1\n' \
    "$root" "$machine_present" "$ordering_present" "$machine_heading" "$machine_literal" \
    "$ordering_module" "$ordering_namespace" "$ordering_theorem" "$d37_present" "$interface_headings" \
    "$primitive_a_rows" "$netuv_present" "$netuv_loop_matches"

  # Role 3: equivalent exposure under another name.
  local primitive_native primitive_lane primitive_lower primitive_a_total
  local decisions_d36 decisions_d37 decisions_d38
  local native_test lane_test io_lean io_uv_matches
  primitive_native="$(grep -Fc -- '## Native sync core' "$root/$primitive_rel" || true)"
  primitive_lane="$(grep -Fc -- '## Lane-handoff native cores and wake adapters' "$root/$primitive_rel" || true)"
  primitive_lower="$(grep -Ec '^## Lower-layer runtime contract' "$root/$primitive_rel" || true)"
  primitive_a_total="$(primitive_axiom_rows "$root/$primitive_rel")"
  decisions_d36="$(grep -Ec '^### D36 ' "$root/$decisions_rel" || true)"
  decisions_d37="$(grep -Ec '^### D37 ' "$root/$decisions_rel" || true)"
  decisions_d38="$(grep -Ec '^### D38 ' "$root/$decisions_rel" || true)"
  native_test="$(file_present "$root/tests/native-sync-contract.md")"
  lane_test="$(file_present "$root/tests/lane-handoff-core-contract.md")"
  io_lean="$(file_present "$root/LeanIn/Runtime/Io.lean")"
  io_uv_matches="$(grep -Ec 'uv_|libuv' "$root/LeanIn/Runtime/Io.lean" || true)"
  [ "$primitive_native" -gt 0 ] && [ "$primitive_lane" -gt 0 ] && [ "$primitive_a_total" -eq 7 ] ||
    setup_error "equivalent-exposure check did not resolve base primitive-theory native sections/A1-A7 rows"
  [ "$decisions_d36" -gt 0 ] && [ "$decisions_d37" -gt 0 ] || setup_error "equivalent-exposure check did not resolve base D36/D37"
  [ "$native_test" -eq 1 ] && [ "$lane_test" -eq 1 ] || setup_error "equivalent-exposure check did not resolve base implementation tests"
  [ "$io_lean" -eq 1 ] && [ "$io_uv_matches" -gt 0 ] || setup_error "equivalent-exposure check did not resolve libuv-backed base Io.lean"
  [ "$primitive_lower" -eq 0 ] && [ "$decisions_d38" -eq 0 ] && [ "$capability_seam_matches" -eq 0 ] && [ "$model_present" -eq 0 ] ||
    setup_error "base archive exposes an equivalent lower-layer contract/model under another name"
  printf 'lower-layer-contract|role=equivalent-exposure|baseRoot=%s|machineSpecHeadingMatches=%s|primitiveNativeCoreHeadingMatches=%s|primitiveLaneHandoffHeadingMatches=%s|primitiveLowerLayerHeadingMatches=%s|primitiveA1A7Rows=%s|decisionsD36Matches=%s|decisionsD37Matches=%s|decisionsD38Matches=%s|nativeSyncContractPresent=%s|laneHandoffContractPresent=%s|lowerLayerFixturePresent=%s|ioLeanPresent=%s|ioLeanUvMatches=%s|netuvUvLoopTMatches=%s|capabilitySeamMatches=%s|runtimeContractModelPresent=%s|equivalentExposure=absent|equivalentUnderAnotherName=none|done=1\n' \
    "$root" "$machine_heading" "$primitive_native" "$primitive_lane" "$primitive_lower" \
    "$primitive_a_total" "$decisions_d36" "$decisions_d37" "$decisions_d38" "$native_test" \
    "$lane_test" "$fixture_md" "$io_lean" "$io_uv_matches" "$netuv_loop_matches" \
    "$capability_seam_matches" "$model_present"
  printf 'lower-layer-contract: base absence observation complete (not a scenario red)\n'
  exit 3
}

case "$scenario" in
LL1) run_ll1 ;;
LL2) run_ll2 ;;
LL3) run_ll3 ;;
LL4) run_ll4 ;;
LL5) run_ll5 ;;
base) run_base ;;
esac
