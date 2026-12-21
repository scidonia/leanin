#!/usr/bin/env bash
#
# The owner-lane non-multi-threaded mutable cell contract. See tests/pinned-owner-cell-contract.md.
#
# One selector per invocation:
#   OC1   owner roundtrip over `Nat` through the public Lean API and the direct native export lifecycle
#   OC2   unpublished marking rule, `IO.Ref` affirmative control, mark-on-publish, published writes and worker
#         release of a published value and a published shell
#   OC3   production, test and bench symbol boundary and existing pinned-cell preservation
#   base  isolated absence observation at ed65612c4a2e2929de0f86f3d0786d706f84092a
#
# The fixture builds temporary artifacts into a mktemp directory, runs the scenario under a watchdog, loads and
# validates the single structured record, and owns the scenario assertions. Exit 0 is every relation of the
# selected scenario holding; exit 1 is one of the scenario's own relations failing; exit 2 is a setup failure
# (usage, missing source or built tree, build/compile/link failure, watchdog expiry, caller nonzero exit, a
# missing/repeated/extra/malformed record or field, or a record-loader self-test failure).

set -uo pipefail

setup_error() {
  printf 'pinned-owner-cell-contract: SETUP ERROR: %s\n' "$1" >&2
  shift
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 2
}

assertion_failed() {
  printf 'pinned-owner-cell-contract: %s assertion failed: %s\n' "$scenario" "$1" >&2
  shift
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 1
}

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)" ||
  setup_error "cannot locate the repository root"
cd "$repo_root" || setup_error "cannot enter $repo_root"

readonly scenario="${1:-}"
if [ "$scenario" = "OC4" ]; then
  oc4_setup_error() {
    printf 'pinned-owner-cell-contract: SETUP ERROR: %s\n' "$1" >&2
    shift
    for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
    exit 2
  }

  oc4_assertion_failed() {
    printf 'pinned-owner-cell-contract: OC4 assertion failed: %s\n' "$1" >&2
    shift
    for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
    exit 1
  }

  readonly -a OC4_KEYS=(
    ctlIfacePinnedCellModel ctlIfacePinnedCellCore ctlIfacePinnedCellContract
    ctlIfacePinnedCellObligations ctlPinPinnedCellModel ctlPinPinnedCellContract
    ctlPinPinnedCellShape ctlPinPinnedCellPushAfterClose ctlPinPinnedCellPark
    ctlProofPinnedCellModel ctlProofPinnedCellContract ctlDesign18PinnedCellCore
    ctlDesign18Pcc1 ctlDesign18Pcc3 ctlDesign18Pcc6 ctlReleasePpl ctlAgentsPinnedCellCore
    ctlPerfP280Heading ctlPerfA255Heading ctlPerfSection20
    ifaceOwnerCellHeading ifaceOwnerCellSlot ifaceOwnerCellOps ifaceOwnerCellExcluded
    ifaceOwnerCellOwnerOnly ifaceOwnerCellUnpubDrop ifaceOwnerCellPublishRelease
    ifaceOwnerCellUnpubNoMark ifaceOwnerCellMarkPublish ifaceOwnerCellDestroy
    ifaceOwnerCellPostDestroy ifaceOwnerCellLimitWeak ifaceOwnerCellLimitOrdering
    ifaceOwnerCellLimitLinear ifaceOwnerCellLimitNoOffOwner ifaceOwnerCellQueueRetained
    asyncOwnerCellHeading asyncOwnerCellOwnerOnly asyncOwnerCellUnpubNoMark
    asyncOwnerCellMarkPublish asyncOwnerCellUnpubDrop asyncOwnerCellDestroy
    asyncOwnerCellLimit asyncOwnerCellQueueRetained
    specOwnerCellHeading specOwnerCellOwnerOnly specOwnerCellExterns specOwnerCellExcluded
    specOwnerCellUnpubNoMark specOwnerCellMarkPublish specOwnerCellUnpubDrop specOwnerCellDestroy
    specOwnerCellNoGuard specOwnerCellNoWeak specOwnerCellQueueRetained
    pinOwnerCellHeading pinOwnerCellOwnerOnly pinOwnerCellExcluded pinOwnerCellNoGuard
    pinOwnerCellUnpubNoMark pinOwnerCellMarkPublish pinOwnerCellUnpubDrop pinOwnerCellDestroy
    pinOwnerCellNoWeak pinOwnerCellNoOffOwner pinOwnerCellQueueRetained
    perfP292Heading perfP280BeforeP292 perfP292BeforeA255 perfCommit perfDate perfPaired
    perfAlternating perfOrdered perfReversed perfSlopes perfS1Decision perfS2Decision
    perfS3Decision perfS4Decision perfSliceLimits perfNoThresholdS1 perfNoThresholdS2
    perfNoThresholdS3 perfNoThresholdS4 perfNoThresholdCommon perfCommonLimitsHeading
    perfCommonCellLimits perfCommonCellNoGuard perfCommonCellCrossThreadLimit
    agentsLaneEntry agentsCellEntry
    ifaceOwnerCellNoAwaitabilityRow perfA255BeforeSec21 perfSec22Last
  )

  oc4_tmp=""

  oc4_require_file() {
    [ -f "$1" ] || oc4_setup_error "required documentation file is absent: $1"
  }

  oc4_load_record() {
    local file="$1" case_id="$2"
    local -a lines=() tokens=()
    local line i key tok val
    [ -f "$file" ] || oc4_setup_error "stdout capture is absent: $file"
    mapfile -t lines <"$file" || oc4_setup_error "cannot read stdout capture: $file"
    [ "${#lines[@]}" -eq 1 ] ||
      oc4_setup_error "expected exactly one stdout line, found ${#lines[@]}" \
        "$(head -n 5 "$file" 2>/dev/null)"
    line="${lines[0]}"
    [ -n "$line" ] || oc4_setup_error "record line is empty"
    case "$line" in
      '|'* | *'|' | *'||'*) oc4_setup_error "record has an empty member" "record=[$line]" ;;
    esac
    IFS='|' read -r -a tokens <<<"$line"
    [ "${tokens[0]:-}" = "record:pinnedOwnerCell" ] ||
      oc4_setup_error "record does not begin with record:pinnedOwnerCell" "record=[$line]"
    [ "${tokens[1]:-}" = "case=$case_id" ] ||
      oc4_setup_error "record does not carry case=$case_id" "record=[$line]"
    [ "${#tokens[@]}" -eq "$((2 + ${#OC4_KEYS[@]} + 1))" ] ||
      oc4_setup_error "record has ${#tokens[@]} members, expected $((2 + ${#OC4_KEYS[@]} + 1))" \
        "record=[$line]"
    [ "${tokens[${#tokens[@]}-1]:-}" = "done=1" ] ||
      oc4_setup_error "record does not end with done=1" "record=[$line]"
    for i in "${!OC4_KEYS[@]}"; do
      key="${OC4_KEYS[$i]}"
      tok="${tokens[$((i + 2))]}"
      case "$tok" in
        "$key="*) val="${tok#"$key="}" ;;
        *) oc4_setup_error "record member $((i + 2)) is not a $key field" "record=[$line]" ;;
      esac
      case "$val" in
        0 | 1) ;;
        *) oc4_setup_error "record field '$key' is '$val', not 0 or 1" "record=[$line]" ;;
      esac
    done
    oc4_record="$line"
  }

  oc4_record_loader_selftest() {
    local dir="$oc4_tmp/selftest" valid key
    mkdir -p "$dir" || oc4_setup_error "cannot create the record-loader self-test directory"
    valid='record:pinnedOwnerCell|case=OC4'
    for key in "${OC4_KEYS[@]}"; do valid="$valid|$key=1"; done
    valid="$valid|done=1"

    oc4_selftest_case() {
      local file="$1" desc="$2" expect="$3" rc
      ( oc4_load_record "$file" OC4 ) >/dev/null 2>&1
      rc=$?
      if [ "$expect" = "reject" ]; then
        [ "$rc" -eq 2 ] ||
          oc4_setup_error "record-loader self-test: $desc was not rejected with exit 2 (got $rc)"
      else
        [ "$rc" -eq 0 ] ||
          oc4_setup_error "record-loader self-test: $desc was rejected with exit $rc"
      fi
    }

    printf '%s\n' "$valid" >"$dir/valid"
    oc4_selftest_case "$dir/valid" "a well-formed record" accept

    oc4_selftest_case "$dir/absent_record" "a missing record file" reject
    : >"$dir/empty_record"
    oc4_selftest_case "$dir/empty_record" "an empty record file" reject

    printf '%s\n%s\n' "$valid" "$valid" >"$dir/repeated_record"
    oc4_selftest_case "$dir/repeated_record" "a repeated record" reject
    printf '%s\nextra\n' "$valid" >"$dir/extra_line"
    oc4_selftest_case "$dir/extra_line" "an extra stdout line" reject

    printf '%s\n' "${valid/record:pinnedOwnerCell/record:pinnedOwnerCellX}" >"$dir/wrong_prefix"
    oc4_selftest_case "$dir/wrong_prefix" "a wrong record prefix" reject
    printf '%s\n' "${valid/case=OC4/case=OC5}" >"$dir/wrong_case"
    oc4_selftest_case "$dir/wrong_case" "a wrong case id" reject

    printf '%s\n' "${valid/|ctlIfacePinnedCellModel=1/}" >"$dir/missing_key"
    oc4_selftest_case "$dir/missing_key" "a missing key" reject
    printf '%s\n' "${valid/|ctlIfacePinnedCellModel=1/|ctlIfacePinnedCellModel=1|ctlIfacePinnedCellModel=1}" \
      >"$dir/repeated_key"
    oc4_selftest_case "$dir/repeated_key" "a repeated key" reject
    printf '%s\n' "${valid/|done=1/|extra=1|done=1}" >"$dir/extra_key"
    oc4_selftest_case "$dir/extra_key" "an extra key" reject
    printf '%s\n' "${valid/|ctlIfacePinnedCellModel=1|ctlIfacePinnedCellCore=1/|ctlIfacePinnedCellCore=1|ctlIfacePinnedCellModel=1}" \
      >"$dir/out_of_order"
    oc4_selftest_case "$dir/out_of_order" "keys out of order" reject

    printf '%s\n' "${valid/|ctlIfacePinnedCellModel=1/|ctlIfacePinnedCellModel=1|}" >"$dir/empty_member"
    oc4_selftest_case "$dir/empty_member" "an empty member" reject
    printf '%s\n' "${valid/|ctlIfacePinnedCellModel=1/|ctlIfacePinnedCellModel=2}" >"$dir/non_bit_2"
    oc4_selftest_case "$dir/non_bit_2" "a non-bit value 2" reject
    printf '%s\n' "${valid/|ctlIfacePinnedCellModel=1/|ctlIfacePinnedCellModel=yes}" >"$dir/non_bit_yes"
    oc4_selftest_case "$dir/non_bit_yes" "a non-bit value yes" reject
    printf '%s\n' "${valid/|ctlIfacePinnedCellModel=1/|ctlIfacePinnedCellModel=}" >"$dir/empty_value"
    oc4_selftest_case "$dir/empty_value" "an empty field value" reject

    printf '%s\n' "${valid/|done=1/|done=0}" >"$dir/wrong_done"
    oc4_selftest_case "$dir/wrong_done" "done=0" reject
    printf '%s\n' "${valid/|done=1/}" >"$dir/missing_done"
    oc4_selftest_case "$dir/missing_done" "a missing done member" reject
  }

  oc4_check_field() {
    local file="$1" mode="$2" literal="$3"
    case "$mode" in
      fq) grep -Fq -- "$literal" "$file" ;;
      fxq) grep -Fxq -- "$literal" "$file" ;;
      absence)
        if grep -Fq -- "$literal" "$file"; then return 1; else return 0; fi
        ;;
      p292)
        OC4_LIT="$literal" awk '
          BEGIN { insec = 0; found = 0 }
          /^## P292:/ { insec = 1; next }
          insec && /^## / { exit }
          insec && index($0, ENVIRON["OC4_LIT"]) > 0 { found = 1 }
          END { exit found ? 0 : 1 }
        ' "$file"
        ;;
      p292count)
        OC4_LIT="$literal" awk '
          BEGIN { insec = 0; n = 0 }
          /^## P292:/ { insec = 1; next }
          insec && /^## / { exit }
          insec && index($0, ENVIRON["OC4_LIT"]) > 0 { n++ }
          END { exit (n >= 4) ? 0 : 1 }
        ' "$file"
        ;;
      p280p292)
        awk '
          BEGIN { fence = 0; n = 0; p280 = 0; p292 = 0 }
          /^```/ { fence = !fence; next }
          fence { next }
          /^## / {
            n++
            if (substr($0, 1, 8) == "## P280:") p280 = n
            if (substr($0, 1, 8) == "## P292:") p292 = n
          }
          END { exit (p280 > 0 && p292 > 0 && p280 < p292) ? 0 : 1 }
        ' "$file"
        ;;
      p292a255)
        awk '
          BEGIN { fence = 0; n = 0; p292 = 0; a255 = 0 }
          /^```/ { fence = !fence; next }
          fence { next }
          /^## / {
            n++
            if (substr($0, 1, 8) == "## P292:") p292 = n
            if (substr($0, 1, 8) == "## A255:") a255 = n
          }
          END { exit (p292 > 0 && a255 > 0 && p292 < a255) ? 0 : 1 }
        ' "$file"
        ;;
      a255sec21)
        awk '
          BEGIN { fence = 0; n = 0; a255 = 0; sec21 = 0 }
          /^```/ { fence = !fence; next }
          fence { next }
          /^## / {
            n++
            if (substr($0, 1, 8) == "## A255:") a255 = n
            if ($0 == "## 21. Async and executor primitives: paired measurements (measured on 0a295a9c66317cc1e21aa9dcf69091522dad7075)") sec21 = n
          }
          END { exit (a255 > 0 && sec21 > 0 && a255 < sec21) ? 0 : 1 }
        ' "$file"
        ;;
      sec22last)
        awk '
          BEGIN { fence = 0; last = "" }
          /^```/ { fence = !fence; next }
          fence { next }
          /^## / { last = $0 }
          END { exit (last == "## 22. Wake handshake, event-ready loop iteration and write-request allocation (measured on 02b4c9c against 0ced2e6)") ? 0 : 1 }
        ' "$file"
        ;;
      *) oc4_setup_error "unknown detector mode: $mode" ;;
    esac
  }

  oc4_main() {
    [ "$#" -eq 1 ] || oc4_setup_error "unexpected argument: ${2:-}" "usage: $0 OC4"
    oc4_require_file "docs/interface.md"
    oc4_require_file "docs/async-guide.md"
    oc4_require_file "docs/design/12-machine-spec.md"
    oc4_require_file "docs/design/04-pinning.md"
    oc4_require_file "docs/PERFORMANCE.md"
    oc4_require_file "AGENTS.md"
    oc4_require_file "docs/proof-strategy.md"
    oc4_require_file "docs/design/18-pinned-cell-refinement.md"
    oc4_require_file "docs/releases/0.22.0.md"

    oc4_tmp="$(mktemp -d)" || oc4_setup_error "cannot create a temporary directory"
    trap 'rm -rf "$oc4_tmp"' EXIT
    oc4_record_loader_selftest

    local rec="record:pinnedOwnerCell|case=OC4"
    local -a oc4_values=()
    local key file mode literal val i=0
    while IFS=$'\t' read -r key file mode literal; do
      [ -n "$key" ] || continue
      if oc4_check_field "$file" "$mode" "$literal"; then val=1; else val=0; fi
      oc4_values+=("$val")
      rec="$rec|$key=$val"
    done <<'OC4_FIELDS_EOF'
ctlIfacePinnedCellModel	docs/interface.md	fq	**Concrete pinned-cell model.**
ctlIfacePinnedCellCore	docs/interface.md	fq	LeanIn/Model/PinnedCellCore.lean
ctlIfacePinnedCellContract	docs/interface.md	fq	tests/pinned-cell-core-refinement-contract.md
ctlIfacePinnedCellObligations	docs/interface.md	fq	eight obligations remaining undischarged.
ctlPinPinnedCellModel	docs/design/04-pinning.md	fq	LeanIn/Model/PinnedCellCore.lean
ctlPinPinnedCellContract	docs/design/04-pinning.md	fq	tests/pinned-cell-core-refinement-contract.md
ctlPinPinnedCellShape	docs/design/04-pinning.md	fq	A pinned cell has three lists, one submission mutex and one native readiness word
ctlPinPinnedCellPushAfterClose	docs/design/04-pinning.md	fq	uses `pushAfterClose` instead
ctlPinPinnedCellPark	docs/design/04-pinning.md	fq	the park path reads it without taking that mutex
ctlProofPinnedCellModel	docs/proof-strategy.md	fq	LeanIn/Model/PinnedCellCore.lean
ctlProofPinnedCellContract	docs/proof-strategy.md	fq	tests/pinned-cell-core-refinement-contract.md
ctlDesign18PinnedCellCore	docs/design/18-pinned-cell-refinement.md	fq	LeanIn.Model.PinnedCellCore
ctlDesign18Pcc1	docs/design/18-pinned-cell-refinement.md	fq	The harness includes scripted traces (PCC1)
ctlDesign18Pcc3	docs/design/18-pinned-cell-refinement.md	fq	bounded deterministic exhaustive and seeded schedules (PCC3)
ctlDesign18Pcc6	docs/design/18-pinned-cell-refinement.md	fq	a production/test/bench archive boundary check (PCC6)
ctlReleasePpl	docs/releases/0.22.0.md	fq	PL3-PL5/PPL1-PPL3 and PA1-PA4 contracts pass
ctlAgentsPinnedCellCore	AGENTS.md	fq	The pinned-cell core refinement contract is `tests/pinned-cell-core-refinement-contract.md`
ctlPerfP280Heading	docs/PERFORMANCE.md	fxq	## P280: shared-executor inject-cell hot/cold split (measured on `f6d09da` and `de2c552`)
ctlPerfA255Heading	docs/PERFORMANCE.md	fxq	## A255: compiled async echo allocation, refcount and GC reductions (measured against `c4373a6`)
ctlPerfSection20	docs/PERFORMANCE.md	fxq	## 20. 64-connection and multi-worker saturation profile (measured on 3bd6967)
ifaceOwnerCellHeading	docs/interface.md	fq	**The owner-lane mutable cell is not a general concurrent cell.**
ifaceOwnerCellSlot	docs/interface.md	fq	is the opaque owner-thread-only mutable slot declared in `LeanIn/Runtime/OwnerLaneCell.lean`
ifaceOwnerCellOps	docs/interface.md	fq	synchronous operations `new` (owned initial value stored unmarked), `get [Nonempty α]` (an owned reference via `lean_inc`, no mark or lock), `set` (consumes a new owned value, releases the replaced value on the calling thread), `swap [Nonempty α]` (consumes a new owned value and returns the replaced owned reference), `markOnPublish` and `destroy`.
ifaceOwnerCellExcluded	docs/interface.md	fq	excluded from the awaitability enumeration like `AtomicUInt64` and `PinnedCell`, so they add no awaitability table row.
ifaceOwnerCellOwnerOnly	docs/interface.md	fq	**Owner-thread-only contract:** every operation is the owner thread's, with no runtime foreign-thread guard and no refusal voice
ifaceOwnerCellUnpubDrop	docs/interface.md	fq	a cell whose stored value has not been published must be dropped or destroyed on its owner thread
ifaceOwnerCellPublishRelease	docs/interface.md	fq	and after `markOnPublish` the stored value and values later stored through `set`/`swap` may be released on another thread, including by the shell finalizer.
ifaceOwnerCellUnpubNoMark	docs/interface.md	fq	In unpublished mode `set` and `swap` store the new owned value without calling `lean_mark_mt`
ifaceOwnerCellMarkPublish	docs/interface.md	fq	`markOnPublish` calls `lean_mark_mt` on the currently stored value and switches the cell to published mode, where every later `set` and `swap` marks its new owned value before storing, and it is idempotent.
ifaceOwnerCellDestroy	docs/interface.md	fq	`destroy` is an idempotent tombstone that detaches and releases the stored value once; a repeated destroy and the shell finalizer release nothing further
ifaceOwnerCellPostDestroy	docs/interface.md	fq	every operation other than `destroy` and the finalizer after `destroy` is outside the contract
ifaceOwnerCellLimitWeak	docs/interface.md	fq	**Limits:** the cell makes no general weak-memory proof
ifaceOwnerCellLimitOrdering	docs/interface.md	fq	publication is marking plus an ordinary field write with no release/acquire or other ordering guarantee
ifaceOwnerCellLimitLinear	docs/interface.md	fq	and no linearizability, progress or general concurrent-safety claim
ifaceOwnerCellLimitNoOffOwner	docs/interface.md	fq	does not support releasing an unpublished value or dropping or destroying an unpublished cell off its owner thread
ifaceOwnerCellQueueRetained	docs/interface.md	fq	The existing `PinnedCell` queue operations, marking and teardown are unchanged.
asyncOwnerCellHeading	docs/async-guide.md	fq	**Owner-lane non-multi-threaded cell.**
asyncOwnerCellOwnerOnly	docs/async-guide.md	fq	Every operation is the owner thread's: there is no runtime foreign-thread guard, refusal voice, lock or atomic field.
asyncOwnerCellUnpubNoMark	docs/async-guide.md	fq	In unpublished mode `set` and `swap` store the new owned value without calling `lean_mark_mt`
asyncOwnerCellMarkPublish	docs/async-guide.md	fq	`markOnPublish` calls `lean_mark_mt` on the stored value and switches the cell to published mode, where every later `set`/`swap` marks its new value before storing, and it is idempotent.
asyncOwnerCellUnpubDrop	docs/async-guide.md	fq	An unpublished cell must be dropped or destroyed on its owner thread; after publication the stored value and later values may be released on another thread, including by the shell finalizer.
asyncOwnerCellDestroy	docs/async-guide.md	fq	`destroy` is an idempotent tombstone releasing the stored value once, and operations after it other than repeated `destroy` and the finalizer are outside the contract.
asyncOwnerCellLimit	docs/async-guide.md	fq	**Limits:** publication is marking plus an ordinary field write with no release/acquire ordering, so the cell makes no general weak-memory proof and no linearizability, progress or general concurrent-safety claim
asyncOwnerCellQueueRetained	docs/async-guide.md	fq	existing `PinnedCell` queue behavior is unchanged
specOwnerCellHeading	docs/design/12-machine-spec.md	fq	**Pinned owner-lane cell status.**
specOwnerCellOwnerOnly	docs/design/12-machine-spec.md	fq	is an owner-thread-only mutable slot
specOwnerCellExterns	docs/design/12-machine-spec.md	fq	synchronous `new`/`get`/`set`/`swap`/`markOnPublish`/`destroy` externs
specOwnerCellExcluded	docs/design/12-machine-spec.md	fq	the externs are excluded like `AtomicUInt64` and `PinnedCell`
specOwnerCellUnpubNoMark	docs/design/12-machine-spec.md	fq	Unpublished `set`/`swap` never call `lean_mark_mt`
specOwnerCellMarkPublish	docs/design/12-machine-spec.md	fq	`markOnPublish` marks the stored value and switches to published mode, after which new values are marked before storing
specOwnerCellUnpubDrop	docs/design/12-machine-spec.md	fq	an unpublished cell must be dropped or destroyed on its owner thread, while published values may be released cross-thread
specOwnerCellDestroy	docs/design/12-machine-spec.md	fq	`destroy` is an idempotent tombstone and operations after it except repeated destroy and the finalizer are outside the contract.
specOwnerCellNoGuard	docs/design/12-machine-spec.md	fq	It has no runtime foreign guard or refusal voice, no lock or atomic field
specOwnerCellNoWeak	docs/design/12-machine-spec.md	fq	makes no general weak-memory, linearizability, progress or general concurrent-safety claim
specOwnerCellQueueRetained	docs/design/12-machine-spec.md	fq	existing `PinnedCell` queue behavior is unchanged
pinOwnerCellHeading	docs/design/04-pinning.md	fq	**An owner-lane mutable cell avoids per-write marking until publication.**
pinOwnerCellOwnerOnly	docs/design/04-pinning.md	fq	is an opaque owner-thread-only mutable slot
pinOwnerCellExcluded	docs/design/04-pinning.md	fq	excluded from the awaitability table like `AtomicUInt64` and `PinnedCell`
pinOwnerCellNoGuard	docs/design/04-pinning.md	fq	Every operation is the owner thread's, with no runtime foreign-thread guard and no refusal voice.
pinOwnerCellUnpubNoMark	docs/design/04-pinning.md	fq	In unpublished mode `set` and `swap` store the new owned value without calling `lean_mark_mt`
pinOwnerCellMarkPublish	docs/design/04-pinning.md	fq	`markOnPublish` calls `lean_mark_mt` on the stored value and switches the cell to published mode, where later `set`/`swap` calls mark their new value before storing, and it is idempotent.
pinOwnerCellUnpubDrop	docs/design/04-pinning.md	fq	An unpublished cell must be dropped or destroyed on its owner thread; after publication the stored value and later values may be released on another thread, including by the shell finalizer.
pinOwnerCellDestroy	docs/design/04-pinning.md	fq	`destroy` is an idempotent tombstone releasing the stored value once; operations after `destroy` other than repeated destroy and the shell finalizer are outside the contract.
pinOwnerCellNoWeak	docs/design/04-pinning.md	fq	The cell has no lock or atomic field and makes no general weak-memory proof (publication is marking plus an ordinary field write), no linearizability, progress or general concurrent-safety claim
pinOwnerCellNoOffOwner	docs/design/04-pinning.md	fq	does not support releasing an unpublished value or dropping or destroying an unpublished cell off its owner thread
pinOwnerCellQueueRetained	docs/design/04-pinning.md	fq	existing `PinnedCell` queue operations, marking and teardown are unchanged
perfP292Heading	docs/PERFORMANCE.md	fxq	## P292: pinned owner-lane measurement campaign (measured on `2119db6`, bases `260dfda` and `d90ca0e`)
perfP280BeforeP292	docs/PERFORMANCE.md	p280p292	top-level heading "## P280:" precedes top-level heading "## P292:"
perfP292BeforeA255	docs/PERFORMANCE.md	p292a255	top-level heading "## P292:" precedes top-level heading "## A255:"
perfCommit	docs/PERFORMANCE.md	p292	The measured code commit is `2119db604f0b520f0bc17d962f4838e32d46fd28` (`2119db6`).
perfDate	docs/PERFORMANCE.md	p292	measurements were taken on 2026-12-21 UTC
perfPaired	docs/PERFORMANCE.md	p292	the paired measurement observed an increase
perfAlternating	docs/PERFORMANCE.md	p292	alternating base/head direct runs at N=10000 in one host chunk
perfOrdered	docs/PERFORMANCE.md	p292	N=0/N=10000 runs in the ordered sequence below; the wall measurement was five
perfReversed	docs/PERFORMANCE.md	p292	reversed order
perfSlopes	docs/PERFORMANCE.md	p292	Raw callgrind totals and slopes
perfS1Decision	docs/PERFORMANCE.md	p292	**Decision (reject; removed):**
perfS2Decision	docs/PERFORMANCE.md	p292	**Decision (keep):** the no-controls fast path
perfS3Decision	docs/PERFORMANCE.md	p292	**Decision (reject as an Ir improvement; inconclusive):**
perfS4Decision	docs/PERFORMANCE.md	p292	**Decision (keep):** keep the unpublished owner-lane cell
perfSliceLimits	docs/PERFORMANCE.md	p292count	- **Limits:** shared-host load
perfNoThresholdS1	docs/PERFORMANCE.md	p292	or ratio claim is asserted beyond the observed paired samples.
perfNoThresholdS2	docs/PERFORMANCE.md	p292	No threshold asserted.
perfNoThresholdS3	docs/PERFORMANCE.md	p292	threshold or ratio asserted.
perfNoThresholdS4	docs/PERFORMANCE.md	p292	No threshold or
perfNoThresholdCommon	docs/PERFORMANCE.md	p292	No threshold, ratio or
perfCommonLimitsHeading	docs/PERFORMANCE.md	p292	### P292.6 Common limits
perfCommonCellLimits	docs/PERFORMANCE.md	p292	- **Owner-lane cell limits:** `OwnerLaneCell` is owner-thread-only with no
perfCommonCellNoGuard	docs/PERFORMANCE.md	p292	runtime foreign-thread guard; an unpublished cell must be dropped or destroyed
perfCommonCellCrossThreadLimit	docs/PERFORMANCE.md	p292	on its owner thread, and cross-thread release of an unpublished value is
agentsLaneEntry	AGENTS.md	fq	The pinned owner-lane primitive contract is `tests/pinned-owner-lane-contract.md` with `tests/pinned-owner-lane-contract.sh`
agentsCellEntry	AGENTS.md	fq	The owner-lane mutable-cell contract is `tests/pinned-owner-cell-contract.md` with `tests/pinned-owner-cell-contract.sh`
ifaceOwnerCellNoAwaitabilityRow	docs/interface.md	absence	| `LeanIn.Runtime.OwnerLaneCell
perfA255BeforeSec21	docs/PERFORMANCE.md	a255sec21	top-level heading "## A255:" precedes the exact top-level heading "## 21. Async and executor primitives: paired measurements (measured on 0a295a9c66317cc1e21aa9dcf69091522dad7075)"
perfSec22Last	docs/PERFORMANCE.md	sec22last	the exact top-level heading "## 22. Wake handshake, event-ready loop iteration and write-request allocation (measured on 02b4c9c against 0ced2e6)" is the last top-level "## " heading
OC4_FIELDS_EOF
    rec="$rec|done=1"
    printf '%s\n' "$rec" >"$oc4_tmp/record"
    oc4_load_record "$oc4_tmp/record" OC4

    i=0
    while IFS=$'\t' read -r key file mode literal; do
      [ -n "$key" ] || continue
      val="${oc4_values[$i]}"
      if [ "$val" -ne 1 ]; then
        oc4_assertion_failed "$key=0: documentation claim does not hold" \
          "claim: $literal" "file: $file" "mode: $mode"
      fi
      i=$((i + 1))
    done <<'OC4_FIELDS_EOF'
ctlIfacePinnedCellModel	docs/interface.md	fq	**Concrete pinned-cell model.**
ctlIfacePinnedCellCore	docs/interface.md	fq	LeanIn/Model/PinnedCellCore.lean
ctlIfacePinnedCellContract	docs/interface.md	fq	tests/pinned-cell-core-refinement-contract.md
ctlIfacePinnedCellObligations	docs/interface.md	fq	eight obligations remaining undischarged.
ctlPinPinnedCellModel	docs/design/04-pinning.md	fq	LeanIn/Model/PinnedCellCore.lean
ctlPinPinnedCellContract	docs/design/04-pinning.md	fq	tests/pinned-cell-core-refinement-contract.md
ctlPinPinnedCellShape	docs/design/04-pinning.md	fq	A pinned cell has three lists, one submission mutex and one native readiness word
ctlPinPinnedCellPushAfterClose	docs/design/04-pinning.md	fq	uses `pushAfterClose` instead
ctlPinPinnedCellPark	docs/design/04-pinning.md	fq	the park path reads it without taking that mutex
ctlProofPinnedCellModel	docs/proof-strategy.md	fq	LeanIn/Model/PinnedCellCore.lean
ctlProofPinnedCellContract	docs/proof-strategy.md	fq	tests/pinned-cell-core-refinement-contract.md
ctlDesign18PinnedCellCore	docs/design/18-pinned-cell-refinement.md	fq	LeanIn.Model.PinnedCellCore
ctlDesign18Pcc1	docs/design/18-pinned-cell-refinement.md	fq	The harness includes scripted traces (PCC1)
ctlDesign18Pcc3	docs/design/18-pinned-cell-refinement.md	fq	bounded deterministic exhaustive and seeded schedules (PCC3)
ctlDesign18Pcc6	docs/design/18-pinned-cell-refinement.md	fq	a production/test/bench archive boundary check (PCC6)
ctlReleasePpl	docs/releases/0.22.0.md	fq	PL3-PL5/PPL1-PPL3 and PA1-PA4 contracts pass
ctlAgentsPinnedCellCore	AGENTS.md	fq	The pinned-cell core refinement contract is `tests/pinned-cell-core-refinement-contract.md`
ctlPerfP280Heading	docs/PERFORMANCE.md	fxq	## P280: shared-executor inject-cell hot/cold split (measured on `f6d09da` and `de2c552`)
ctlPerfA255Heading	docs/PERFORMANCE.md	fxq	## A255: compiled async echo allocation, refcount and GC reductions (measured against `c4373a6`)
ctlPerfSection20	docs/PERFORMANCE.md	fxq	## 20. 64-connection and multi-worker saturation profile (measured on 3bd6967)
ifaceOwnerCellHeading	docs/interface.md	fq	**The owner-lane mutable cell is not a general concurrent cell.**
ifaceOwnerCellSlot	docs/interface.md	fq	is the opaque owner-thread-only mutable slot declared in `LeanIn/Runtime/OwnerLaneCell.lean`
ifaceOwnerCellOps	docs/interface.md	fq	synchronous operations `new` (owned initial value stored unmarked), `get [Nonempty α]` (an owned reference via `lean_inc`, no mark or lock), `set` (consumes a new owned value, releases the replaced value on the calling thread), `swap [Nonempty α]` (consumes a new owned value and returns the replaced owned reference), `markOnPublish` and `destroy`.
ifaceOwnerCellExcluded	docs/interface.md	fq	excluded from the awaitability enumeration like `AtomicUInt64` and `PinnedCell`, so they add no awaitability table row.
ifaceOwnerCellOwnerOnly	docs/interface.md	fq	**Owner-thread-only contract:** every operation is the owner thread's, with no runtime foreign-thread guard and no refusal voice
ifaceOwnerCellUnpubDrop	docs/interface.md	fq	a cell whose stored value has not been published must be dropped or destroyed on its owner thread
ifaceOwnerCellPublishRelease	docs/interface.md	fq	and after `markOnPublish` the stored value and values later stored through `set`/`swap` may be released on another thread, including by the shell finalizer.
ifaceOwnerCellUnpubNoMark	docs/interface.md	fq	In unpublished mode `set` and `swap` store the new owned value without calling `lean_mark_mt`
ifaceOwnerCellMarkPublish	docs/interface.md	fq	`markOnPublish` calls `lean_mark_mt` on the currently stored value and switches the cell to published mode, where every later `set` and `swap` marks its new owned value before storing, and it is idempotent.
ifaceOwnerCellDestroy	docs/interface.md	fq	`destroy` is an idempotent tombstone that detaches and releases the stored value once; a repeated destroy and the shell finalizer release nothing further
ifaceOwnerCellPostDestroy	docs/interface.md	fq	every operation other than `destroy` and the finalizer after `destroy` is outside the contract
ifaceOwnerCellLimitWeak	docs/interface.md	fq	**Limits:** the cell makes no general weak-memory proof
ifaceOwnerCellLimitOrdering	docs/interface.md	fq	publication is marking plus an ordinary field write with no release/acquire or other ordering guarantee
ifaceOwnerCellLimitLinear	docs/interface.md	fq	and no linearizability, progress or general concurrent-safety claim
ifaceOwnerCellLimitNoOffOwner	docs/interface.md	fq	does not support releasing an unpublished value or dropping or destroying an unpublished cell off its owner thread
ifaceOwnerCellQueueRetained	docs/interface.md	fq	The existing `PinnedCell` queue operations, marking and teardown are unchanged.
asyncOwnerCellHeading	docs/async-guide.md	fq	**Owner-lane non-multi-threaded cell.**
asyncOwnerCellOwnerOnly	docs/async-guide.md	fq	Every operation is the owner thread's: there is no runtime foreign-thread guard, refusal voice, lock or atomic field.
asyncOwnerCellUnpubNoMark	docs/async-guide.md	fq	In unpublished mode `set` and `swap` store the new owned value without calling `lean_mark_mt`
asyncOwnerCellMarkPublish	docs/async-guide.md	fq	`markOnPublish` calls `lean_mark_mt` on the stored value and switches the cell to published mode, where every later `set`/`swap` marks its new value before storing, and it is idempotent.
asyncOwnerCellUnpubDrop	docs/async-guide.md	fq	An unpublished cell must be dropped or destroyed on its owner thread; after publication the stored value and later values may be released on another thread, including by the shell finalizer.
asyncOwnerCellDestroy	docs/async-guide.md	fq	`destroy` is an idempotent tombstone releasing the stored value once, and operations after it other than repeated `destroy` and the finalizer are outside the contract.
asyncOwnerCellLimit	docs/async-guide.md	fq	**Limits:** publication is marking plus an ordinary field write with no release/acquire ordering, so the cell makes no general weak-memory proof and no linearizability, progress or general concurrent-safety claim
asyncOwnerCellQueueRetained	docs/async-guide.md	fq	existing `PinnedCell` queue behavior is unchanged
specOwnerCellHeading	docs/design/12-machine-spec.md	fq	**Pinned owner-lane cell status.**
specOwnerCellOwnerOnly	docs/design/12-machine-spec.md	fq	is an owner-thread-only mutable slot
specOwnerCellExterns	docs/design/12-machine-spec.md	fq	synchronous `new`/`get`/`set`/`swap`/`markOnPublish`/`destroy` externs
specOwnerCellExcluded	docs/design/12-machine-spec.md	fq	the externs are excluded like `AtomicUInt64` and `PinnedCell`
specOwnerCellUnpubNoMark	docs/design/12-machine-spec.md	fq	Unpublished `set`/`swap` never call `lean_mark_mt`
specOwnerCellMarkPublish	docs/design/12-machine-spec.md	fq	`markOnPublish` marks the stored value and switches to published mode, after which new values are marked before storing
specOwnerCellUnpubDrop	docs/design/12-machine-spec.md	fq	an unpublished cell must be dropped or destroyed on its owner thread, while published values may be released cross-thread
specOwnerCellDestroy	docs/design/12-machine-spec.md	fq	`destroy` is an idempotent tombstone and operations after it except repeated destroy and the finalizer are outside the contract.
specOwnerCellNoGuard	docs/design/12-machine-spec.md	fq	It has no runtime foreign guard or refusal voice, no lock or atomic field
specOwnerCellNoWeak	docs/design/12-machine-spec.md	fq	makes no general weak-memory, linearizability, progress or general concurrent-safety claim
specOwnerCellQueueRetained	docs/design/12-machine-spec.md	fq	existing `PinnedCell` queue behavior is unchanged
pinOwnerCellHeading	docs/design/04-pinning.md	fq	**An owner-lane mutable cell avoids per-write marking until publication.**
pinOwnerCellOwnerOnly	docs/design/04-pinning.md	fq	is an opaque owner-thread-only mutable slot
pinOwnerCellExcluded	docs/design/04-pinning.md	fq	excluded from the awaitability table like `AtomicUInt64` and `PinnedCell`
pinOwnerCellNoGuard	docs/design/04-pinning.md	fq	Every operation is the owner thread's, with no runtime foreign-thread guard and no refusal voice.
pinOwnerCellUnpubNoMark	docs/design/04-pinning.md	fq	In unpublished mode `set` and `swap` store the new owned value without calling `lean_mark_mt`
pinOwnerCellMarkPublish	docs/design/04-pinning.md	fq	`markOnPublish` calls `lean_mark_mt` on the stored value and switches the cell to published mode, where later `set`/`swap` calls mark their new value before storing, and it is idempotent.
pinOwnerCellUnpubDrop	docs/design/04-pinning.md	fq	An unpublished cell must be dropped or destroyed on its owner thread; after publication the stored value and later values may be released on another thread, including by the shell finalizer.
pinOwnerCellDestroy	docs/design/04-pinning.md	fq	`destroy` is an idempotent tombstone releasing the stored value once; operations after `destroy` other than repeated destroy and the shell finalizer are outside the contract.
pinOwnerCellNoWeak	docs/design/04-pinning.md	fq	The cell has no lock or atomic field and makes no general weak-memory proof (publication is marking plus an ordinary field write), no linearizability, progress or general concurrent-safety claim
pinOwnerCellNoOffOwner	docs/design/04-pinning.md	fq	does not support releasing an unpublished value or dropping or destroying an unpublished cell off its owner thread
pinOwnerCellQueueRetained	docs/design/04-pinning.md	fq	existing `PinnedCell` queue operations, marking and teardown are unchanged
perfP292Heading	docs/PERFORMANCE.md	fxq	## P292: pinned owner-lane measurement campaign (measured on `2119db6`, bases `260dfda` and `d90ca0e`)
perfP280BeforeP292	docs/PERFORMANCE.md	p280p292	top-level heading "## P280:" precedes top-level heading "## P292:"
perfP292BeforeA255	docs/PERFORMANCE.md	p292a255	top-level heading "## P292:" precedes top-level heading "## A255:"
perfCommit	docs/PERFORMANCE.md	p292	The measured code commit is `2119db604f0b520f0bc17d962f4838e32d46fd28` (`2119db6`).
perfDate	docs/PERFORMANCE.md	p292	measurements were taken on 2026-12-21 UTC
perfPaired	docs/PERFORMANCE.md	p292	the paired measurement observed an increase
perfAlternating	docs/PERFORMANCE.md	p292	alternating base/head direct runs at N=10000 in one host chunk
perfOrdered	docs/PERFORMANCE.md	p292	N=0/N=10000 runs in the ordered sequence below; the wall measurement was five
perfReversed	docs/PERFORMANCE.md	p292	reversed order
perfSlopes	docs/PERFORMANCE.md	p292	Raw callgrind totals and slopes
perfS1Decision	docs/PERFORMANCE.md	p292	**Decision (reject; removed):**
perfS2Decision	docs/PERFORMANCE.md	p292	**Decision (keep):** the no-controls fast path
perfS3Decision	docs/PERFORMANCE.md	p292	**Decision (reject as an Ir improvement; inconclusive):**
perfS4Decision	docs/PERFORMANCE.md	p292	**Decision (keep):** keep the unpublished owner-lane cell
perfSliceLimits	docs/PERFORMANCE.md	p292count	- **Limits:** shared-host load
perfNoThresholdS1	docs/PERFORMANCE.md	p292	or ratio claim is asserted beyond the observed paired samples.
perfNoThresholdS2	docs/PERFORMANCE.md	p292	No threshold asserted.
perfNoThresholdS3	docs/PERFORMANCE.md	p292	threshold or ratio asserted.
perfNoThresholdS4	docs/PERFORMANCE.md	p292	No threshold or
perfNoThresholdCommon	docs/PERFORMANCE.md	p292	No threshold, ratio or
perfCommonLimitsHeading	docs/PERFORMANCE.md	p292	### P292.6 Common limits
perfCommonCellLimits	docs/PERFORMANCE.md	p292	- **Owner-lane cell limits:** `OwnerLaneCell` is owner-thread-only with no
perfCommonCellNoGuard	docs/PERFORMANCE.md	p292	runtime foreign-thread guard; an unpublished cell must be dropped or destroyed
perfCommonCellCrossThreadLimit	docs/PERFORMANCE.md	p292	on its owner thread, and cross-thread release of an unpublished value is
agentsLaneEntry	AGENTS.md	fq	The pinned owner-lane primitive contract is `tests/pinned-owner-lane-contract.md` with `tests/pinned-owner-lane-contract.sh`
agentsCellEntry	AGENTS.md	fq	The owner-lane mutable-cell contract is `tests/pinned-owner-cell-contract.md` with `tests/pinned-owner-cell-contract.sh`
ifaceOwnerCellNoAwaitabilityRow	docs/interface.md	absence	| `LeanIn.Runtime.OwnerLaneCell
perfA255BeforeSec21	docs/PERFORMANCE.md	a255sec21	top-level heading "## A255:" precedes the exact top-level heading "## 21. Async and executor primitives: paired measurements (measured on 0a295a9c66317cc1e21aa9dcf69091522dad7075)"
perfSec22Last	docs/PERFORMANCE.md	sec22last	the exact top-level heading "## 22. Wake handshake, event-ready loop iteration and write-request allocation (measured on 02b4c9c against 0ced2e6)" is the last top-level "## " heading
OC4_FIELDS_EOF

    [ "${oc4_record##*|}" = "done=1" ] ||
      oc4_assertion_failed "done=1 is not set" "record: [$oc4_record]"
    printf '%s\n' "$oc4_record"
    exit 0
  }

  oc4_main "$@"
  exit 0
fi
shift || true
[ "$#" -eq 0 ] || setup_error "unexpected argument: $1"
case "$scenario" in
OC1 | OC2 | OC3 | base) ;;
*) setup_error "usage: $0 OC1|OC2|OC3|OC4|base" ;;
esac

readonly watchdog="${LEANIN_PINNED_OWNER_CELL_WATCHDOG:-300}"
readonly build_watchdog="${LEANIN_PINNED_OWNER_CELL_BUILD_WATCHDOG:-1800}"

bounded_build() {
  timeout "$build_watchdog" "$@"
}

tmp="$(mktemp -d)" || setup_error "cannot create a temporary directory"
trap 'rm -rf "$tmp"' EXIT

# field <record> <key> - the single nonempty `key=value` member of a `|`-separated record. A missing, repeated
# or empty key fails, so a value is never bound from a neighbouring field or from a longer key's tail.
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

is_bit() {
  [ "$1" = "0" ] || [ "$1" = "1" ]
}

readonly -a OC1_KEYS=(
  leanNewGet leanSetGet leanSwapOld leanSwapNew leanSameSetGet leanPublishedSwapOld leanPublishedGet
  nativeGetTag nativeGetMt nativeGetRc nativeStoredRcAfterAliasDrop
  nativeSetTag nativeSetFinalized
  nativeSwapOldTag nativeSwapOldRc nativeSwapOldMt nativeSwapFinalized
  nativeDestroyFinalized nativeRepeatDestroyFinalized nativeShellAfterDestroyFinalized
  nativeLiteralShellBefore nativeLiteralShellAfter done
)
readonly -a OC1_BITS=(nativeGetMt nativeSwapOldMt)

readonly -a OC2_KEYS=(
  unpubOps unpubUnmarkedStored unpubRcInvariant unpubFinalized unpubStoredTag unpubStoredMt
  unpubGetAliasRc unpubSecondGetAliasRc unpubDestroyFinalized unpubRepeatDestroyFinalized unpubShellFinalized
  ioRefShellMt ioRefStoredTag ioRefStoredMt ioRefSwapOldTag ioRefSwapOldMt ioRefSwapNewTag ioRefSwapNewMt
  publishBeforeMt publishAfterMt publishGetMt publishSecondMarkMt
  publishSetTag publishSetMt publishSwapOldTag publishSwapOldMt publishSwapNewMt
  publishBaseFinalized publishSetFinalized publishSwapFinalized publishDestroyFinalized
  publishRepeatDestroyFinalized publishShellFinalized
  workerValueMt workerValueDifferentThread workerValueBeforeFinalized workerValueAfterFinalized
  workerCellStoredMt workerCellDifferentThread workerCellBeforeFinalized workerCellAfterFinalized done
)
readonly -a OC2_BITS=(
  unpubRcInvariant unpubStoredMt
  ioRefShellMt ioRefStoredMt ioRefSwapOldMt ioRefSwapNewMt
  publishBeforeMt publishAfterMt publishGetMt publishSecondMarkMt publishSetMt
  publishSwapOldMt publishSwapNewMt
  workerValueMt workerValueDifferentThread workerCellStoredMt workerCellDifferentThread
)

readonly -a OC3_KEYS=(
  prodArchivePinned prodArchiveOwner prodArchiveTest prodArchiveProbe prodArchiveBench
  prodObjectPinned prodObjectOwner prodObjectTest prodObjectProbe prodObjectBench
  testObjectPinned testObjectProbes testObjectOwner testObjectBench testObjectProbe
  benchArchiveCell benchArchiveProbes benchArchivePinned benchArchiveOwner benchArchiveTest
  benchObjectCell benchObjectProbes benchObjectPinned benchObjectOwner benchObjectTest
  ownerMissing ownerExtra done
)
readonly -a OC3_BITS=()

# load_record_file <file> <case-id> - exactly one stdout line carrying exactly one record:pinnedOwnerCell record
# for the case with the exact expected keys in exact expected order, a final done=1, every numeric field a
# non-negative decimal and every bit field 0 or 1. A missing, repeated, extra, out-of-order or malformed record
# or field is a setup error (exit 2). On success the line is left in the global `record`.
load_record_file() {
  local file="$1" case_id="$2"
  local -a keys=() bits=()
  case "$case_id" in
  OC1) keys=("${OC1_KEYS[@]}"); bits=("${OC1_BITS[@]}") ;;
  OC2) keys=("${OC2_KEYS[@]}"); bits=("${OC2_BITS[@]}") ;;
  OC3) keys=("${OC3_KEYS[@]}"); bits=() ;;
  *) setup_error "unknown scenario id for a record: $case_id" ;;
  esac
  local -a lines=() tokens=()
  [ -f "$file" ] || setup_error "stdout capture is absent: $file"
  mapfile -t lines <"$file" || setup_error "cannot read stdout capture: $file"
  [ "${#lines[@]}" -eq 1 ] ||
    setup_error "expected exactly one stdout line, found ${#lines[@]}" "$(head -n 5 "$file" 2>/dev/null)"
  local line="${lines[0]}"
  [ -n "$line" ] || setup_error "record line is empty"
  case "$line" in
  *'||'* | *'|') setup_error "record has an empty member" "record=[$line]" ;;
  esac
  IFS='|' read -r -a tokens <<<"$line"
  [ "${tokens[0]:-}" = "record:pinnedOwnerCell" ] ||
    setup_error "record does not begin with record:pinnedOwnerCell" "record=[$line]"
  [ "${tokens[1]:-}" = "case=$case_id" ] ||
    setup_error "record does not carry case=$case_id" "record=[$line]"
  local expected_total=$((2 + ${#keys[@]}))
  [ "${#tokens[@]}" -eq "$expected_total" ] ||
    setup_error "record has ${#tokens[@]} members, expected $expected_total" "record=[$line]"
  [ "${tokens[${#tokens[@]}-1]:-}" = "done=1" ] ||
    setup_error "record does not end with done=1" "record=[$line]"
  local i key tok val
  for i in "${!keys[@]}"; do
    key="${keys[$i]}"
    tok="${tokens[$((i + 2))]}"
    case "$tok" in
    "$key="*) val="${tok#"$key="}" ;;
    *) setup_error "record member $((i + 2)) is not a $key field" "record=[$line]" ;;
    esac
    [ -n "$val" ] || setup_error "record field '$key' is empty" "record=[$line]"
    case " ${bits[*]:-} " in
    *" $key "*)
      is_bit "$val" ||
        setup_error "record bit field '$key' is '$val', not 0 or 1" "record=[$line]"
      ;;
    *)
      if [ "$key" = "done" ]; then
        [ "$val" = "1" ] || setup_error "record done field is '$val', not 1" "record=[$line]"
      else
        is_nat "$val" ||
          setup_error "record numeric field '$key' is '$val', not a non-negative decimal" "record=[$line]"
      fi
      ;;
    esac
  done
  record="$line"
}

record_loader_selftest() {
  local dir="$tmp/selftest"
  mkdir -p "$dir" || setup_error "cannot create the record-loader self-test directory"

  mk_synthetic_record() {
    local case_id="$1"
    local key
    local out="record:pinnedOwnerCell|case=$case_id"
    local -a keys=()
    case "$case_id" in
    OC1) keys=("${OC1_KEYS[@]}") ;;
    OC2) keys=("${OC2_KEYS[@]}") ;;
    OC3) keys=("${OC3_KEYS[@]}") ;;
    esac
    for key in "${keys[@]}"; do out="$out|$key=1"; done
    printf '%s\n' "$out"
  }

  selftest_case() {
    local file="$1" case_id="$2" desc="$3" expect="$4" rc
    ( load_record_file "$file" "$case_id" ) >/dev/null 2>&1
    rc=$?
    if [ "$expect" = "reject" ]; then
      [ "$rc" -eq 2 ] ||
        setup_error "record-loader self-test: $desc was not rejected with exit 2 (got $rc)"
    else
      [ "$rc" -eq 0 ] ||
        setup_error "record-loader self-test: $desc was rejected with exit $rc"
    fi
  }

  local oc1_valid oc2_valid oc3_valid
  oc1_valid="$(mk_synthetic_record OC1)"
  oc2_valid="$(mk_synthetic_record OC2)"
  oc3_valid="$(mk_synthetic_record OC3)"

  printf '%s\n' "$oc1_valid" >"$dir/oc1_valid"
  selftest_case "$dir/oc1_valid" OC1 "a well-formed OC1 record" accept
  printf '%s\n' "$oc2_valid" >"$dir/oc2_valid"
  selftest_case "$dir/oc2_valid" OC2 "a well-formed OC2 record" accept
  printf '%s\n' "$oc3_valid" >"$dir/oc3_valid"
  selftest_case "$dir/oc3_valid" OC3 "a well-formed OC3 record" accept

  printf '%s\n' "${oc1_valid/case=OC1/case=OC2}" >"$dir/wrong_case"
  selftest_case "$dir/wrong_case" OC1 "a wrong case id" reject
  printf '%s\n' "${oc2_valid/case=OC2/case=OC1}" >"$dir/wrong_case_oc2"
  selftest_case "$dir/wrong_case_oc2" OC2 "a wrong case id on OC2" reject
  printf '%s\n' "${oc3_valid/case=OC3/case=OC1}" >"$dir/wrong_case_oc3"
  selftest_case "$dir/wrong_case_oc3" OC3 "a wrong case id on OC3" reject

  printf '%s\n' "${oc1_valid/|leanNewGet=1/}" >"$dir/missing_key"
  selftest_case "$dir/missing_key" OC1 "a missing key" reject
  printf '%s\n' "${oc2_valid/|unpubStoredTag=1/}" >"$dir/missing_key_oc2"
  selftest_case "$dir/missing_key_oc2" OC2 "a missing key on OC2" reject
  printf '%s\n' "${oc3_valid/|ownerMissing=1/}" >"$dir/missing_key_oc3"
  selftest_case "$dir/missing_key_oc3" OC3 "a missing key on OC3" reject

  printf '%s\n' "${oc1_valid/|leanNewGet=1/|leanNewGet=1|leanNewGet=1}" >"$dir/repeated_key"
  selftest_case "$dir/repeated_key" OC1 "a repeated key" reject
  printf '%s\n' "${oc2_valid/|workerCellAfterFinalized=1/|workerCellAfterFinalized=1|workerCellAfterFinalized=1}" \
    >"$dir/repeated_key_oc2"
  selftest_case "$dir/repeated_key_oc2" OC2 "a repeated key on OC2" reject

  printf '%s\n' "${oc1_valid/|done=1/|extra=1|done=1}" >"$dir/extra_key"
  selftest_case "$dir/extra_key" OC1 "an extra key" reject
  printf '%s\n' "${oc2_valid/|done=1/|extra=1|done=1}" >"$dir/extra_key_oc2"
  selftest_case "$dir/extra_key_oc2" OC2 "an extra key on OC2" reject
  printf '%s\n' "${oc3_valid/|done=1/|extra=1|done=1}" >"$dir/extra_key_oc3"
  selftest_case "$dir/extra_key_oc3" OC3 "an extra key on OC3" reject

  printf '%s\n' "${oc1_valid/|leanNewGet=1|leanSetGet=1/|leanSetGet=1|leanNewGet=1}" >"$dir/out_of_order"
  selftest_case "$dir/out_of_order" OC1 "keys out of order" reject
  printf '%s\n' "${oc2_valid/|unpubOps=1|unpubUnmarkedStored=1/|unpubUnmarkedStored=1|unpubOps=1}" \
    >"$dir/out_of_order_oc2"
  selftest_case "$dir/out_of_order_oc2" OC2 "keys out of order on OC2" reject
  printf '%s\n' "${oc3_valid/|prodArchivePinned=1|prodArchiveOwner=1/|prodArchiveOwner=1|prodArchivePinned=1}" \
    >"$dir/out_of_order_oc3"
  selftest_case "$dir/out_of_order_oc3" OC3 "keys out of order on OC3" reject

  printf '%s\n' "${oc1_valid/|leanNewGet=1/|leanNewGet=x1}" >"$dir/non_decimal"
  selftest_case "$dir/non_decimal" OC1 "a non-decimal numeric field" reject
  printf '%s\n' "${oc3_valid/|ownerMissing=1/|ownerMissing=-1}" >"$dir/negative_oc3"
  selftest_case "$dir/negative_oc3" OC3 "a negative numeric field on OC3" reject

  printf '%s\n' "${oc1_valid/|nativeGetMt=1/|nativeGetMt=2}" >"$dir/non_bit"
  selftest_case "$dir/non_bit" OC1 "a non-bit bit field on OC1" reject
  printf '%s\n' "${oc2_valid/|unpubRcInvariant=1/|unpubRcInvariant=2}" >"$dir/non_bit_oc2"
  selftest_case "$dir/non_bit_oc2" OC2 "a non-bit bit field on OC2" reject

  printf '%s\n' "${oc1_valid/|done=1/|done=0}" >"$dir/wrong_done"
  selftest_case "$dir/wrong_done" OC1 "a wrong done value" reject
  printf '%s\n' "${oc2_valid/|done=1/|done=0}" >"$dir/wrong_done_oc2"
  selftest_case "$dir/wrong_done_oc2" OC2 "a wrong done value on OC2" reject
  printf '%s\n' "${oc3_valid/|done=1/|done=0}" >"$dir/wrong_done_oc3"
  selftest_case "$dir/wrong_done_oc3" OC3 "a wrong done value on OC3" reject

  printf '%s\n' "${oc1_valid/record:pinnedOwnerCell/record:pinnedOwnerCellX}" >"$dir/wrong_prefix"
  selftest_case "$dir/wrong_prefix" OC1 "a wrong record prefix" reject
  printf '%s\n' "${oc1_valid/|leanNewGet=1/|leanNewGet=1|}" >"$dir/empty_member"
  selftest_case "$dir/empty_member" OC1 "an empty member" reject

  : >"$dir/missing_record"
  selftest_case "$dir/missing_record" OC1 "a missing record" reject
  printf '%s\n%s\n' "$oc1_valid" "$oc1_valid" >"$dir/duplicate_record"
  selftest_case "$dir/duplicate_record" OC1 "a duplicate trailing record" reject
  printf '%s\nextra\n' "$oc1_valid" >"$dir/extra_line"
  selftest_case "$dir/extra_line" OC1 "an extra stdout line" reject
}

# --- scenario assertions ---------------------------------------------------------------------------

assert_num_eq() {
  local rec="$1" key="$2" want="$3" got
  got="$(field "$rec" "$key")" || setup_error "record has no single $key field" "record: [$rec]"
  [ "$got" -eq "$want" ] || assertion_failed "$key=$got, expected $want" "record: [$rec]"
}

assert_fields_equal() {
  local rec="$1" lhs_key="$2" rhs_key="$3" lhs rhs
  lhs="$(field "$rec" "$lhs_key")" || setup_error "record has no single $lhs_key field" "record: [$rec]"
  rhs="$(field "$rec" "$rhs_key")" || setup_error "record has no single $rhs_key field" "record: [$rec]"
  [ "$lhs" -eq "$rhs" ] ||
    assertion_failed "$lhs_key=$lhs, expected $rhs_key=$rhs" "record: [$rec]"
}

assert_field_add() {
  local rec="$1" lhs_key="$2" rhs_key="$3" delta="$4" lhs rhs
  lhs="$(field "$rec" "$lhs_key")" || setup_error "record has no single $lhs_key field" "record: [$rec]"
  rhs="$(field "$rec" "$rhs_key")" || setup_error "record has no single $rhs_key field" "record: [$rec]"
  [ "$lhs" -eq $((rhs + delta)) ] ||
    assertion_failed "$lhs_key=$lhs, expected $rhs_key($rhs) + $delta" "record: [$rec]"
}

assert_oc1() {
  local rec="$record"
  # Present values through the public Lean path.
  assert_num_eq "$rec" leanNewGet 11
  assert_num_eq "$rec" leanSetGet 22
  assert_num_eq "$rec" leanSwapOld 22
  assert_num_eq "$rec" leanSwapNew 33
  assert_num_eq "$rec" leanSameSetGet 33
  assert_num_eq "$rec" leanPublishedSwapOld 33
  assert_num_eq "$rec" leanPublishedGet 44
  # Present values through the direct native path.
  assert_num_eq "$rec" nativeGetTag 100
  assert_num_eq "$rec" nativeGetMt 0
  assert_num_eq "$rec" nativeGetRc 2
  assert_num_eq "$rec" nativeStoredRcAfterAliasDrop 1
  assert_num_eq "$rec" nativeSetTag 101
  assert_num_eq "$rec" nativeSetFinalized 1
  assert_num_eq "$rec" nativeSwapOldTag 101
  assert_num_eq "$rec" nativeSwapOldRc 1
  assert_num_eq "$rec" nativeSwapOldMt 0
  assert_num_eq "$rec" nativeSwapFinalized 2
  assert_num_eq "$rec" nativeDestroyFinalized 3
  assert_num_eq "$rec" nativeLiteralShellBefore 5
  assert_num_eq "$rec" nativeLiteralShellAfter 6
  # Idempotent destroy and shell release after destroy release nothing further; the literal shell drop releases
  # its stored value exactly once.
  assert_fields_equal "$rec" nativeRepeatDestroyFinalized nativeDestroyFinalized
  assert_fields_equal "$rec" nativeShellAfterDestroyFinalized nativeDestroyFinalized
  assert_field_add "$rec" nativeLiteralShellAfter nativeLiteralShellBefore 1
}

assert_oc2() {
  local rec="$record"
  # The same-run IO.Ref affirmative control.
  assert_num_eq "$rec" ioRefShellMt 1
  assert_num_eq "$rec" ioRefStoredTag 2001
  assert_num_eq "$rec" ioRefStoredMt 1
  assert_num_eq "$rec" ioRefSwapOldTag 2001
  assert_num_eq "$rec" ioRefSwapOldMt 1
  assert_num_eq "$rec" ioRefSwapNewTag 2002
  assert_num_eq "$rec" ioRefSwapNewMt 1
  # Unpublished loop present observations.
  assert_num_eq "$rec" unpubOps 256
  assert_num_eq "$rec" unpubUnmarkedStored 256
  assert_num_eq "$rec" unpubRcInvariant 1
  assert_num_eq "$rec" unpubFinalized 256
  assert_num_eq "$rec" unpubStoredTag 1327
  assert_num_eq "$rec" unpubStoredMt 0
  assert_num_eq "$rec" unpubGetAliasRc 2
  assert_num_eq "$rec" unpubSecondGetAliasRc 2
  assert_num_eq "$rec" unpubDestroyFinalized 257
  # Explicit mark-on-publish and published writes.
  assert_num_eq "$rec" publishBeforeMt 0
  assert_num_eq "$rec" publishAfterMt 1
  assert_num_eq "$rec" publishGetMt 1
  assert_num_eq "$rec" publishSecondMarkMt 1
  assert_num_eq "$rec" publishSetTag 3001
  assert_num_eq "$rec" publishSetMt 1
  assert_num_eq "$rec" publishSwapOldTag 3001
  assert_num_eq "$rec" publishSwapOldMt 1
  assert_num_eq "$rec" publishSwapNewMt 1
  # Published value and published shell release on a worker thread.
  assert_num_eq "$rec" workerValueMt 1
  assert_num_eq "$rec" workerValueDifferentThread 1
  assert_num_eq "$rec" workerCellStoredMt 1
  assert_num_eq "$rec" workerCellDifferentThread 1
  # Exact single releases and idempotent repeat destroy / shell finalizer absence.
  assert_field_add "$rec" publishSetFinalized publishBaseFinalized 1
  assert_field_add "$rec" publishSwapFinalized publishBaseFinalized 2
  assert_field_add "$rec" publishDestroyFinalized publishBaseFinalized 3
  assert_field_add "$rec" workerValueAfterFinalized workerValueBeforeFinalized 1
  assert_field_add "$rec" workerCellAfterFinalized workerCellBeforeFinalized 1
  assert_fields_equal "$rec" unpubRepeatDestroyFinalized unpubDestroyFinalized
  assert_fields_equal "$rec" unpubShellFinalized unpubDestroyFinalized
  assert_fields_equal "$rec" publishRepeatDestroyFinalized publishDestroyFinalized
  assert_fields_equal "$rec" publishShellFinalized publishDestroyFinalized
}

assert_oc3() {
  local rec="$record"
  # Present production/test/bench symbol sets.
  assert_num_eq "$rec" prodArchivePinned 12
  assert_num_eq "$rec" prodArchiveOwner 6
  assert_num_eq "$rec" prodObjectPinned 12
  assert_num_eq "$rec" prodObjectOwner 6
  assert_num_eq "$rec" testObjectPinned 12
  assert_num_eq "$rec" testObjectProbes 8
  assert_num_eq "$rec" testObjectOwner 6
  assert_num_eq "$rec" benchArchiveCell 13
  assert_num_eq "$rec" benchArchiveProbes 18
  assert_num_eq "$rec" benchObjectCell 13
  assert_num_eq "$rec" benchObjectProbes 18
  [ "${oc3_missing_existing:-1}" -eq 0 ] ||
    assertion_failed "existing production/test/bench symbols are missing (${oc3_missing_existing})"
  # Absent foreign symbol families.
  assert_num_eq "$rec" prodArchiveTest 0
  assert_num_eq "$rec" prodArchiveProbe 0
  assert_num_eq "$rec" prodArchiveBench 0
  assert_num_eq "$rec" prodObjectTest 0
  assert_num_eq "$rec" prodObjectProbe 0
  assert_num_eq "$rec" prodObjectBench 0
  assert_num_eq "$rec" testObjectBench 0
  assert_num_eq "$rec" testObjectProbe 0
  assert_num_eq "$rec" benchArchivePinned 0
  assert_num_eq "$rec" benchArchiveOwner 0
  assert_num_eq "$rec" benchArchiveTest 0
  assert_num_eq "$rec" benchObjectPinned 0
  assert_num_eq "$rec" benchObjectOwner 0
  assert_num_eq "$rec" benchObjectTest 0
  # The six owner-lane exports are exactly the expected set in the production and test builds.
  assert_num_eq "$rec" ownerMissing 0
  assert_num_eq "$rec" ownerExtra 0
}

# --- OC1 / OC2 caller build and run ---------------------------------------------------------------

require_file() {
  [ -f "$1" ] || setup_error "required repository file is absent: $1"
}

run_caller_scenario() {
  local case_id="$1"
  require_file "lakefile.lean"
  require_file "lake-manifest.json"
  require_file "c/pinned_cell.c"
  require_file "LeanIn/Runtime/OwnerLaneCell.lean"
  require_file "LeanIn.lean"
  require_file "tests/pinned-owner-cell/OC-driver.c"
  require_file "tests/pinned-owner-cell/OC-caller.lean"

  bounded_build lake build LeanIn:static pinned_cell >"$tmp/build.log" 2>&1 ||
    setup_error "LeanIn:static or pinned_cell did not build" "$(tail -n 30 "$tmp/build.log")"

  local prefix inc
  prefix="$(bounded_build lean --print-prefix)" || setup_error "lean --print-prefix failed"
  inc="$prefix/include"
  [ -d "$inc" ] || setup_error "the Lean include directory is absent: $inc"

  bounded_build "${CC:-cc}" -c -O2 -fPIC -pthread -I"$inc" -o "$tmp/OC-driver.o" \
    tests/pinned-owner-cell/OC-driver.c >"$tmp/driver-compile.log" 2>&1 ||
    setup_error "the counted-payload driver did not compile" "$(tail -n 30 "$tmp/driver-compile.log")"
  [ -s "$tmp/OC-driver.o" ] || setup_error "the counted-payload driver object is empty"

  bounded_build lake env lean --stdin -c "$tmp/OC-caller.c" \
    <tests/pinned-owner-cell/OC-caller.lean >"$tmp/caller-lean.log" 2>&1 ||
    setup_error "the OC caller did not compile" "$(tail -n 60 "$tmp/caller-lean.log")"
  [ -s "$tmp/OC-caller.c" ] || setup_error "the OC caller produced no C output"

  local core_ir="$repo_root/leanin-core/.lake/build/ir"
  local sync_core_lib="$repo_root/leanin-core/.lake/build/lib/libsync_core.a"
  local sync_core_obj="$core_ir/LeanInCore/Native/SyncCore.c.o.export"
  local ops_obj="$core_ir/LeanInCore/Sync/Ops.c.o.export"
  if [ ! -f "$sync_core_obj" ] || [ ! -f "$ops_obj" ] || [ ! -f "$sync_core_lib" ]; then
    bounded_build lake build LeanIn:shared >"$tmp/core-build.log" 2>&1 ||
      setup_error "the dependency Lean objects needed to link the caller did not build" \
        "$(tail -n 30 "$tmp/core-build.log")"
  fi
  [ -f "$sync_core_obj" ] || setup_error "the SyncCore Lean object is absent: $sync_core_obj"
  [ -f "$ops_obj" ] || setup_error "the Ops Lean object is absent: $ops_obj"
  [ -f "$sync_core_lib" ] || setup_error "the sync_core native archive is absent: $sync_core_lib"

  bounded_build lake env leanc -o "$tmp/oc-caller" "$tmp/OC-caller.c" "$tmp/OC-driver.o" \
    -L .lake/build/lib -lleanin_LeanIn -lpinned_cell -lnetuv -luv -pthread \
    "$sync_core_obj" "$ops_obj" -L "$repo_root/leanin-core/.lake/build/lib" -lsync_core \
    >"$tmp/caller-link.log" 2>&1 ||
    setup_error "the OC caller did not link" "$(tail -n 40 "$tmp/caller-link.log")"
  [ -x "$tmp/oc-caller" ] || setup_error "the OC caller executable is absent"

  local rc=0
  timeout "$watchdog" "$tmp/oc-caller" "$case_id" >"$tmp/run.log" 2>"$tmp/run.err" || rc=$?
  if [ "$rc" -eq 124 ] || [ "$rc" -eq 137 ]; then
    setup_error "$case_id did not finish before the host watchdog" \
      "$(tail -n 20 "$tmp/run.log")" "$(tail -n 20 "$tmp/run.err")"
  fi
  if [ "$rc" -ne 0 ]; then
    setup_error "$case_id caller exited $rc" \
      "$(tail -n 30 "$tmp/run.log")" "$(tail -n 30 "$tmp/run.err")"
  fi

  load_record_file "$tmp/run.log" "$case_id"
  case "$case_id" in
  OC1) assert_oc1 ;;
  OC2) assert_oc2 ;;
  esac
  printf '%s\n' "$record"
}

# --- OC3 symbol boundary --------------------------------------------------------------------------

count_T() {
  local syms="$1" pattern="$2"
  printf '%s\n' "$syms" | grep -Ec "[[:space:]]T ${pattern}" || true
}

run_oc3() {
  require_file "lakefile.lean"
  require_file "c/pinned_cell.c"
  bounded_build lake build pinned_cell pinned_cell_bench >"$tmp/oc3-build.log" 2>&1 ||
    setup_error "pinned_cell or pinned_cell_bench did not build" "$(tail -n 30 "$tmp/oc3-build.log")"

  local prod_archive="$repo_root/.lake/build/lib/libpinned_cell.a"
  local bench_archive="$repo_root/.lake/build/lib/libpinned_cell_bench.a"
  [ -f "$prod_archive" ] || setup_error "the production archive is absent: $prod_archive"
  [ -f "$bench_archive" ] || setup_error "the bench archive is absent: $bench_archive"

  local objects
  objects="$(ar t "$prod_archive" 2>/dev/null)" || setup_error "ar could not read $prod_archive"
  printf '%s\n' "$objects" | grep -qx 'pinned_cell.o' ||
    assertion_failed "the production archive has no pinned_cell.o member" "members: $objects"
  objects="$(ar t "$bench_archive" 2>/dev/null)" || setup_error "ar could not read $bench_archive"
  printf '%s\n' "$objects" | grep -qx 'pinned_cell_bench.o' ||
    assertion_failed "the bench archive has no pinned_cell_bench.o member" "members: $objects"

  local prefix inc
  prefix="$(bounded_build lean --print-prefix)" || setup_error "lean --print-prefix failed"
  inc="$prefix/include"
  [ -d "$inc" ] || setup_error "the Lean include directory is absent: $inc"
  bounded_build "${CC:-cc}" -c -O2 -fPIC -pthread -I"$inc" -o "$tmp/oc3-prod.o" c/pinned_cell.c \
    >"$tmp/oc3-prod-compile.log" 2>&1 ||
    setup_error "the production object did not compile" "$(tail -n 30 "$tmp/oc3-prod-compile.log")"
  bounded_build "${CC:-cc}" -c -O2 -fPIC -pthread -DPINNED_CELL_TEST -I"$inc" -o "$tmp/oc3-test.o" \
    c/pinned_cell.c >"$tmp/oc3-test-compile.log" 2>&1 ||
    setup_error "the test object did not compile" "$(tail -n 30 "$tmp/oc3-test-compile.log")"
  bounded_build "${CC:-cc}" -c -O2 -fPIC -pthread -DPINNED_CELL_BENCH_ONLY -I"$inc" -o "$tmp/oc3-bench.o" \
    c/pinned_cell.c >"$tmp/oc3-bench-compile.log" 2>&1 ||
    setup_error "the bench object did not compile" "$(tail -n 30 "$tmp/oc3-bench-compile.log")"
  [ -s "$tmp/oc3-prod.o" ] || setup_error "the production object is empty"
  [ -s "$tmp/oc3-test.o" ] || setup_error "the test object is empty"
  [ -s "$tmp/oc3-bench.o" ] || setup_error "the bench object is empty"

  local prod_syms bench_syms prod_obj_syms test_obj_syms bench_obj_syms
  prod_syms="$(nm --defined-only "$prod_archive" 2>/dev/null)" || setup_error "nm could not read $prod_archive"
  bench_syms="$(nm --defined-only "$bench_archive" 2>/dev/null)" || setup_error "nm could not read $bench_archive"
  prod_obj_syms="$(nm --defined-only "$tmp/oc3-prod.o" 2>/dev/null)" ||
    setup_error "nm could not read the production object"
  test_obj_syms="$(nm --defined-only "$tmp/oc3-test.o" 2>/dev/null)" ||
    setup_error "nm could not read the test object"
  bench_obj_syms="$(nm --defined-only "$tmp/oc3-bench.o" 2>/dev/null)" ||
    setup_error "nm could not read the bench object"

  local -a prod_required=(
    np_pinned_cell_new np_pinned_cell_push_owner np_pinned_cell_try_push_foreign
    np_pinned_cell_push_after_close np_pinned_cell_take np_pinned_cell_depth
    np_pinned_cell_taken np_pinned_cell_ready np_pinned_cell_prefer
    np_pinned_cell_set_prefer np_pinned_cell_close np_pinned_cell_destroy
  )
  local -a owner_required=(
    np_owner_lane_cell_new np_owner_lane_cell_get np_owner_lane_cell_set
    np_owner_lane_cell_swap np_owner_lane_cell_mark_on_publish np_owner_lane_cell_destroy
  )
  local -a test_probes=(
    np_pinned_test_closed np_pinned_test_destroyed np_pinned_test_owner_len
    np_pinned_test_foreign_len np_pinned_test_backlog_len
    np_pinned_test_owner_at np_pinned_test_foreign_at np_pinned_test_backlog_at
  )
  local -a bench_cell=(
    np_pinned_bench_cell_new np_pinned_bench_cell_push_owner
    np_pinned_bench_cell_try_push_foreign np_pinned_bench_cell_push_after_close
    np_pinned_bench_cell_take np_pinned_bench_cell_depth np_pinned_bench_cell_taken
    np_pinned_bench_cell_ready np_pinned_bench_cell_prefer
    np_pinned_bench_cell_set_prefer np_pinned_bench_cell_close
    np_pinned_bench_cell_destroy np_pinned_bench_cell_is_destroyed
  )
  local -a bench_probes=(
    np_pinned_probe_payload_new np_pinned_probe_payload_tag
    np_pinned_probe_payload_finalizers np_pinned_probe_cell_finalizers
    np_pinned_probe_reset np_pinned_probe_push_mt_sample
    np_pinned_probe_lock_attempts np_pinned_probe_reset_lock_attempts
    np_pinned_probe_is_mt np_pinned_probe_rc np_pinned_probe_visit_new
    np_pinned_probe_mark_persistent np_pinned_probe_unmarked_shell_new
    np_pinned_probe_queue_unmarked np_pinned_probe_mark_mt np_pinned_probe_visits
    np_pinned_probe_hold_submission np_pinned_probe_release_submission
  )

  local prodArchivePinned prodArchiveOwner prodArchiveTest prodArchiveProbe prodArchiveBench
  prodArchivePinned="$(count_T "$prod_syms" 'np_pinned_cell_')"
  prodArchiveOwner="$(count_T "$prod_syms" 'np_owner_lane_cell_')"
  prodArchiveTest="$(count_T "$prod_syms" 'np_pinned_test_')"
  prodArchiveProbe="$(count_T "$prod_syms" 'np_pinned_probe_')"
  prodArchiveBench="$(count_T "$prod_syms" 'np_pinned_bench_cell_')"
  local prodObjectPinned prodObjectOwner prodObjectTest prodObjectProbe prodObjectBench
  prodObjectPinned="$(count_T "$prod_obj_syms" 'np_pinned_cell_')"
  prodObjectOwner="$(count_T "$prod_obj_syms" 'np_owner_lane_cell_')"
  prodObjectTest="$(count_T "$prod_obj_syms" 'np_pinned_test_')"
  prodObjectProbe="$(count_T "$prod_obj_syms" 'np_pinned_probe_')"
  prodObjectBench="$(count_T "$prod_obj_syms" 'np_pinned_bench_cell_')"
  local testObjectPinned testObjectProbes testObjectOwner testObjectBench testObjectProbe
  testObjectPinned="$(count_T "$test_obj_syms" 'np_pinned_cell_')"
  testObjectProbes="$(count_T "$test_obj_syms" 'np_pinned_test_')"
  testObjectOwner="$(count_T "$test_obj_syms" 'np_owner_lane_cell_')"
  testObjectBench="$(count_T "$test_obj_syms" 'np_pinned_bench_cell_')"
  testObjectProbe="$(count_T "$test_obj_syms" 'np_pinned_probe_')"
  local benchArchiveCell benchArchiveProbes benchArchivePinned benchArchiveOwner benchArchiveTest
  benchArchiveCell="$(count_T "$bench_syms" 'np_pinned_bench_cell_')"
  benchArchiveProbes="$(count_T "$bench_syms" 'np_pinned_probe_')"
  benchArchivePinned="$(count_T "$bench_syms" 'np_pinned_cell_')"
  benchArchiveOwner="$(count_T "$bench_syms" 'np_owner_lane_cell_')"
  benchArchiveTest="$(count_T "$bench_syms" 'np_pinned_test_')"
  local benchObjectCell benchObjectProbes benchObjectPinned benchObjectOwner benchObjectTest
  benchObjectCell="$(count_T "$bench_obj_syms" 'np_pinned_bench_cell_')"
  benchObjectProbes="$(count_T "$bench_obj_syms" 'np_pinned_probe_')"
  benchObjectPinned="$(count_T "$bench_obj_syms" 'np_pinned_cell_')"
  benchObjectOwner="$(count_T "$bench_obj_syms" 'np_owner_lane_cell_')"
  benchObjectTest="$(count_T "$bench_obj_syms" 'np_pinned_test_')"

  local ownerMissing=0 ownerExtra=0 s syms name known
  for syms in "$prod_syms" "$prod_obj_syms" "$test_obj_syms"; do
    for s in "${owner_required[@]}"; do
      printf '%s\n' "$syms" | grep -Eq "[[:space:]]T $s$" || ownerMissing=$((ownerMissing + 1))
    done
  done
  for syms in "$prod_syms" "$prod_obj_syms" "$test_obj_syms"; do
    while IFS= read -r name; do
      [ -n "$name" ] || continue
      known=0
      for s in "${owner_required[@]}"; do
        [ "$name" = "$s" ] && known=1
      done
      [ "$known" -eq 1 ] || ownerExtra=$((ownerExtra + 1))
    done < <(printf '%s\n' "$syms" | awk '$2 == "T" && $3 ~ /^np_owner_lane_cell_/ { print $3 }')
  done

  # Every existing production, test and bench symbol remains present in both archive and object forms.
  oc3_missing_existing=0
  for s in "${prod_required[@]}"; do
    printf '%s\n' "$prod_syms" | grep -Eq "[[:space:]]T $s$" ||
      oc3_missing_existing=$((oc3_missing_existing + 1))
    printf '%s\n' "$prod_obj_syms" | grep -Eq "[[:space:]]T $s$" ||
      oc3_missing_existing=$((oc3_missing_existing + 1))
  done
  for s in "${test_probes[@]}"; do
    printf '%s\n' "$test_obj_syms" | grep -Eq "[[:space:]]T $s$" ||
      oc3_missing_existing=$((oc3_missing_existing + 1))
  done
  for s in "${bench_cell[@]}" "${bench_probes[@]}"; do
    printf '%s\n' "$bench_syms" | grep -Eq "[[:space:]]T $s$" ||
      oc3_missing_existing=$((oc3_missing_existing + 1))
    printf '%s\n' "$bench_obj_syms" | grep -Eq "[[:space:]]T $s$" ||
      oc3_missing_existing=$((oc3_missing_existing + 1))
  done

  local rec="record:pinnedOwnerCell|case=OC3"
  rec="$rec|prodArchivePinned=$prodArchivePinned|prodArchiveOwner=$prodArchiveOwner|prodArchiveTest=$prodArchiveTest|prodArchiveProbe=$prodArchiveProbe|prodArchiveBench=$prodArchiveBench"
  rec="$rec|prodObjectPinned=$prodObjectPinned|prodObjectOwner=$prodObjectOwner|prodObjectTest=$prodObjectTest|prodObjectProbe=$prodObjectProbe|prodObjectBench=$prodObjectBench"
  rec="$rec|testObjectPinned=$testObjectPinned|testObjectProbes=$testObjectProbes|testObjectOwner=$testObjectOwner|testObjectBench=$testObjectBench|testObjectProbe=$testObjectProbe"
  rec="$rec|benchArchiveCell=$benchArchiveCell|benchArchiveProbes=$benchArchiveProbes|benchArchivePinned=$benchArchivePinned|benchArchiveOwner=$benchArchiveOwner|benchArchiveTest=$benchArchiveTest"
  rec="$rec|benchObjectCell=$benchObjectCell|benchObjectProbes=$benchObjectProbes|benchObjectPinned=$benchObjectPinned|benchObjectOwner=$benchObjectOwner|benchObjectTest=$benchObjectTest"
  rec="$rec|ownerMissing=$ownerMissing|ownerExtra=$ownerExtra|done=1"
  printf '%s\n' "$rec" >"$tmp/OC3.record"
  load_record_file "$tmp/OC3.record" OC3
  assert_oc3
  printf '%s\n' "$record"
}

# --- base absence observation ---------------------------------------------------------------------

run_base() {
  local rev="ed65612c4a2e2929de0f86f3d0786d706f84092a"
  local base="$tmp/base"
  mkdir -p "$base" || setup_error "cannot create the base extraction directory"
  git -C "$repo_root" archive "$rev" | tar -x -C "$base" ||
    setup_error "could not extract base revision $rev into $base"
  mkdir -p "$base/tests/pinned-owner-cell" || setup_error "cannot create the base test directory"
  cp "$repo_root/tests/pinned-owner-cell/OC-base-probe.lean" \
    "$repo_root/tests/pinned-owner-cell/OC-base-module-probe.lean" \
    "$repo_root/tests/pinned-owner-cell/OC-base-control.lean" \
    "$base/tests/pinned-owner-cell/" ||
    setup_error "could not copy the base probe and control files"

  local base_fail=0
  local file_absent=0 tree_absent=0
  [ ! -e "$base/LeanIn/Runtime/OwnerLaneCell.lean" ] && file_absent=1 || base_fail=1
  local ls_tree
  ls_tree="$(git -C "$repo_root" ls-tree --name-only "$rev:LeanIn/Runtime" 2>/dev/null)" ||
    setup_error "git ls-tree could not read $rev:LeanIn/Runtime"
  printf '%s\n' "$ls_tree" | grep -qx 'OwnerLaneCell.lean' || tree_absent=1
  [ "$tree_absent" -eq 1 ] || base_fail=1

  local out rc search_export_rc search_export_lines search_name_rc search_name_lines import_rc import_lines
  out="$(cd "$base" && grep -rn 'np_owner_lane_cell_' LeanIn/ c/ LeanIn.lean 2>&1)"
  search_export_rc=$?
  search_export_lines=0
  [ -n "$out" ] && search_export_lines="$(printf '%s\n' "$out" | wc -l | tr -d ' ')"
  [ "$search_export_rc" -eq 1 ] && [ "$search_export_lines" -eq 0 ] || base_fail=1
  out="$(cd "$base" && grep -rnE 'OwnerLaneCell|owner_lane_cell' LeanIn/ c/ LeanIn.lean 2>&1)"
  search_name_rc=$?
  search_name_lines=0
  [ -n "$out" ] && search_name_lines="$(printf '%s\n' "$out" | wc -l | tr -d ' ')"
  [ "$search_name_rc" -eq 1 ] && [ "$search_name_lines" -eq 0 ] || base_fail=1
  out="$(cd "$base" && grep -n 'OwnerLaneCell' LeanIn.lean 2>&1)"
  import_rc=$?
  import_lines=0
  [ -n "$out" ] && import_lines="$(printf '%s\n' "$out" | wc -l | tr -d ' ')"
  [ "$import_rc" -eq 1 ] && [ "$import_lines" -eq 0 ] || base_fail=1

  printf 'base|rev=%s|role=absence-evidence|fileAbsent=%s|treeAbsent=%s|exportSearchRc=%s|exportSearchLines=%s|nameSearchRc=%s|nameSearchLines=%s|importSearchRc=%s|importSearchLines=%s|done=1\n' \
    "$rev" "$file_absent" "$tree_absent" "$search_export_rc" "$search_export_lines" \
    "$search_name_rc" "$search_name_lines" "$import_rc" "$import_lines"

  (cd "$base" && bounded_build lake build LeanIn) >"$tmp/base-leanin-build.log" 2>&1 ||
    setup_error "the base LeanIn library did not build" "$(tail -n 30 "$tmp/base-leanin-build.log")"
  (cd "$base" && bounded_build lake build controls) >"$tmp/base-controls-build.log" 2>&1 ||
    setup_error "the base controls executable did not build" "$(tail -n 30 "$tmp/base-controls-build.log")"
  (cd "$base" && bounded_build "${CC:-cc}" -shared -fPIC -o "$base/lp-atomic.so" \
    .lake/build/ir/LeanIn/Runtime/AtomicUInt64.c.o.export .lake/build/lib/libnetuv.a -luv) \
    >"$tmp/base-loader-build.log" 2>&1 ||
    setup_error "the base interpreter loader library did not build" "$(tail -n 20 "$tmp/base-loader-build.log")"

  local module_out module_rc
  module_out="$( (cd "$base" && bounded_build lake env lean tests/pinned-owner-cell/OC-base-module-probe.lean) 2>&1 )"
  module_rc=$?
  if printf '%s\n' "$module_out" | grep -q 'AtomicUInt64' &&
    ! printf '%s\n' "$module_out" | grep -q 'LeanIn.Runtime.OwnerLaneCell'; then
    module_out="$( (cd "$base" && bounded_build lake env lean --load-dynlib="$base/lp-atomic.so" \
      tests/pinned-owner-cell/OC-base-module-probe.lean) 2>&1 )"
    module_rc=$?
  fi
  local module_named=0
  printf '%s\n' "$module_out" | grep -q 'LeanIn.Runtime.OwnerLaneCell' && module_named=1
  [ "$module_rc" -eq 1 ] && [ "$module_named" -eq 1 ] || base_fail=1
  printf 'base|rev=%s|role=absence-evidence|moduleProbeRc=%s|moduleNamed=%s|done=1\n' \
    "$rev" "$module_rc" "$module_named"

  local identifier_out identifier_rc identifier_named=0
  identifier_out="$( (cd "$base" && bounded_build lake env lean --load-dynlib="$base/lp-atomic.so" \
    tests/pinned-owner-cell/OC-base-probe.lean) 2>&1 )"
  identifier_rc=$?
  printf '%s\n' "$identifier_out" | grep -q 'LeanIn.Runtime.OwnerLaneCell' && identifier_named=1
  [ "$identifier_rc" -eq 1 ] && [ "$identifier_named" -eq 1 ] || base_fail=1
  printf 'base|rev=%s|role=absence-evidence|identifierProbeRc=%s|identifierNamed=%s|done=1\n' \
    "$rev" "$identifier_rc" "$identifier_named"

  local control_out control_rc
  control_out="$( (cd "$base" && bounded_build lake env lean --load-dynlib="$base/lp-atomic.so" \
    tests/pinned-owner-cell/OC-base-control.lean) 2>&1 )"
  control_rc=$?
  if [ "$control_rc" -ne 0 ]; then
    (cd "$base" && bounded_build "${CC:-cc}" -shared -fPIC -o "$base/lp-control.so" \
      .lake/build/ir/LeanIn/Runtime/AtomicUInt64.c.o.export \
      -Wl,--whole-archive .lake/build/lib/libpinned_cell.a .lake/build/lib/libnetuv.a \
      -Wl,--no-whole-archive -luv) >"$tmp/base-control-loader.log" 2>&1 ||
      setup_error "the base control loader library did not build" "$(tail -n 20 "$tmp/base-control-loader.log")"
    control_out="$( (cd "$base" && bounded_build lake env lean --load-dynlib="$base/lp-control.so" \
      tests/pinned-owner-cell/OC-base-control.lean) 2>&1 )"
    control_rc=$?
  fi
  [ "$control_rc" -eq 0 ] || base_fail=1
  printf 'base|rev=%s|role=detector-validity-control|controlExit=%s|done=1\n' "$rev" "$control_rc"

  local det_pinned=0 det_new=0 det_atomic=0 det_netuv=0
  out="$(cd "$base" && grep -rn 'PinnedCell' LeanIn/ 2>&1)"; rc=$?
  [ "$rc" -eq 0 ] && [ -n "$out" ] && det_pinned=1 || base_fail=1
  out="$(cd "$base" && grep -n 'np_pinned_cell_new' LeanIn/Runtime/PinnedCell.lean 2>&1)"; rc=$?
  [ "$rc" -eq 0 ] && [ -n "$out" ] && det_new=1 || base_fail=1
  out="$(cd "$base" && grep -rn 'AtomicUInt64' LeanIn/ 2>&1)"; rc=$?
  [ "$rc" -eq 0 ] && [ -n "$out" ] && det_atomic=1 || base_fail=1
  out="$(cd "$base" && grep -n 'np_atomic_u64_new' c/netuv.c 2>&1)"; rc=$?
  [ "$rc" -eq 0 ] && [ -n "$out" ] && det_netuv=1 || base_fail=1
  printf 'base|rev=%s|role=detector-validity-control|pinnedSearch=%s|pinnedNewSearch=%s|atomicSearch=%s|atomicNewSearch=%s|done=1\n' \
    "$rev" "$det_pinned" "$det_new" "$det_atomic" "$det_netuv"

  local anchor_pinned=0 anchor_atomic=0 anchor_owner=0 anchor_mark=0
  grep -q 'opaque PinnedCell' "$base/LeanIn/Runtime/PinnedCell.lean" && anchor_pinned=1 || base_fail=1
  grep -q 'opaque AtomicUInt64' "$base/LeanIn/Runtime/AtomicUInt64.lean" && anchor_atomic=1 || base_fail=1
  grep -q 'private structure OwnerCellImpl' "$base/LeanIn/Sched/OwnerCell.lean" && anchor_owner=1 || base_fail=1
  grep -q 'lean_mark_mt(item)' "$base/c/pinned_cell.c" && anchor_mark=1 || base_fail=1
  printf 'base|rev=%s|role=equivalent-exposure|pinnedOpaque=%s|atomicOpaque=%s|schedOwnerCell=%s|pinnedPushMark=%s|ownerLaneExports=0|done=1\n' \
    "$rev" "$anchor_pinned" "$anchor_atomic" "$anchor_owner" "$anchor_mark"
  return "$base_fail"
}

# --- dispatch -------------------------------------------------------------------------------------

record_loader_selftest

case "$scenario" in
OC1 | OC2) run_caller_scenario "$scenario" ;;
OC3) run_oc3 ;;
base) run_base ;;
esac
