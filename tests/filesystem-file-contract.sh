#!/usr/bin/env bash
#
# Behaviour contract for the asynchronous regular-file surface. See tests/filesystem-file-contract.md.
#
# Usage (one selector per invocation, from the repository root):
#
#   nix develop -c bash tests/filesystem-file-contract.sh FS1
#   ...
#   nix develop -c bash tests/filesystem-file-contract.sh FS8
#   nix develop -c bash tests/filesystem-file-contract.sh BASE
#
# FS1-FS8 build the LeanIn static library, the core static export and the native archives (including
# libfile_core.a), compile tests/filesystem-file-contract.lean from stdin into a temporary directory, link it
# there with `lake env leanc`, stage a fresh scratch directory outside the repository, and run one scenario
# under a watchdog. BASE extracts the nominated base revision with `git archive` into a temporary directory
# outside the repository and observes the absence of the intended surface with a source/file search, a
# detector-validity control on the same search, and an equivalent-exposure check; it does not build anything.
#
# Exit status:
#   0  every named field and relation holds for FSn, or BASE's absence, control and equivalent-exposure
#      observation holds
#   1  the scenario's own Then failed from the record's named fields, independent read-back, or a driver
#      scenario-observation failure (the driver's internal status 3 is mapped to 1), or BASE found the
#      intended surface present
#   2  setup only: unknown selector, build/compile/link/run failure, missing or malformed record/field,
#      failed parser or detector control, missing host prerequisite, setup failure, or watchdog expiry

set -uo pipefail
export LC_ALL=C

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)" || {
  printf 'filesystem-file-contract: SETUP ERROR: cannot locate the repository root\n' >&2
  exit 2
}
cd "$repo_root" || {
  printf 'filesystem-file-contract: SETUP ERROR: cannot enter the repository root\n' >&2
  exit 2
}

readonly BASE_REVISION="dcc0bdc8929fe5c50b96f3cb1c8180df8b153d22"
readonly scenario="${1:-}"
readonly run_watchdog="${LEANIN_FILESYSTEM_FILE_WATCHDOG:-120}"
readonly build_watchdog="${LEANIN_FILESYSTEM_FILE_BUILD_WATCHDOG:-1800}"
readonly POOL_STOP_MESSAGE='BlockingPool.submit:_the_pool_is_shutting_down'
readonly STOP_ERR="err:runtime:${POOL_STOP_MESSAGE}"

case "$scenario" in
FS1 | FS2 | FS3 | FS4 | FS5 | FS6 | FS7 | FS8 | BASE) ;;
*)
  printf 'filesystem-file-contract: SETUP ERROR: usage: %s FS1..FS8|BASE\n' "$0" >&2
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

tmp="$(mktemp -d)" || {
  printf 'filesystem-file-contract: SETUP ERROR: cannot create a temporary directory\n' >&2
  exit 2
}
trap 'rm -rf "$tmp"' EXIT

# --- record grammar, parsers and self-controls ----------------------------------------------------

tokens() { printf '%s\n' "$1" | tr '|' '\n'; }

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

is_nat() {
  case "$1" in
  '' | *[!0-9]*) return 1 ;;
  *) return 0 ;;
  esac
}

outcome_valid() {
  case "$1" in
  ok:?*) return 0 ;;
  err:closed | err:cancelled) return 0 ;;
  err:os:*)
    is_nat "${1#err:os:}"
    return $?
    ;;
  err:runtime:?*) return 0 ;;
  *) return 1 ;;
  esac
}

bool_valid() {
  case "$1" in yes | no) return 0 ;; *) return 1 ;; esac
}

hex_valid() {
  local hex="$1" len="$2"
  case "$hex" in *[!0-9a-f]*) return 1 ;; esac
  [ $((${#hex} % 2)) -eq 0 ] || return 1
  [ $((${#hex} / 2)) -eq "$len" ] || return 1
  return 0
}

validate_value() {
  local key="$1" val="$2"
  case "$val" in
  '' | *[[:space:]]* | *'|'*) return 1 ;;
  esac
  case "$key" in
  done) is_nat "$val" && [ "$val" -eq 1 ] ;;
  *) return 0 ;;
  esac
}

validate_record_body() {
  local rec="$1" tok key val
  while IFS= read -r tok; do
    key="${tok%%=*}"
    val="${tok#*=}"
    validate_value "$key" "$val" || return 1
  done < <(tokens "$rec")
}

reject_near_misses() {
  local rec="$1"
  shift
  local -a keys=("$@")
  local -a toks=()
  mapfile -t toks < <(tokens "$rec")
  local n="${#toks[@]}" i bad
  [ "$n" -ge 2 ] || setup_error "parser control: record has fewer than two fields" "record=[$rec]"
  bad="${toks[1]}|${toks[0]}"
  for ((i = 2; i < n; i++)); do bad="${bad}|${toks[$i]}"; done
  if record_is "$bad" "${keys[@]}"; then
    setup_error "parser control: accepted a reordered record" "record=[$bad]"
  fi
  bad="$rec|${toks[0]}"
  if record_is "$bad" "${keys[@]}"; then
    setup_error "parser control: accepted a repeated field" "record=[$bad]"
  fi
  bad="${toks[0]}"
  for ((i = 1; i < n - 1; i++)); do bad="${bad}|${toks[$i]}"; done
  if record_is "$bad" "${keys[@]}"; then
    setup_error "parser control: accepted a missing field" "record=[$bad]"
  fi
  local first_key="${toks[0]%%=*}"
  bad="${first_key}="
  for ((i = 1; i < n; i++)); do bad="${bad}|${toks[$i]}"; done
  if record_is "$bad" "${keys[@]}"; then
    setup_error "parser control: accepted an empty field value" "record=[$bad]"
  fi
  bad="$rec|extra=1"
  if record_is "$bad" "${keys[@]}"; then
    setup_error "parser control: accepted an extra field" "record=[$bad]"
  fi
  bad="$rec|"
  if record_is "$bad" "${keys[@]}"; then
    setup_error "parser control: accepted a trailing pipe" "record=[$bad]"
  fi
  if field alpha "alpha=1|alpha=2" >/dev/null 2>&1; then
    setup_error "parser control: field accepted a repeated key"
  fi
  if field alpha "alpha=" >/dev/null 2>&1; then
    setup_error "parser control: field accepted an empty value"
  fi
  if field beta "alpha=1" >/dev/null 2>&1; then
    setup_error "parser control: field accepted an absent key"
  fi
}

self_test_parser() {
  local canonical='record:filesystemfile|case=FS0|alpha=1|beta=yes|outcome=ok:3|done=1'
  local prefix='record:filesystemfile|case=FS0|'
  local body="${canonical#"$prefix"}"
  local -a keys=(alpha beta outcome done)
  record_is "$body" "${keys[@]}" ||
    setup_error "parser self-test: canonical record was rejected" "record=[$canonical]"
  validate_record_body "$body" ||
    setup_error "parser self-test: canonical record has a malformed value" "record=[$canonical]"
  reject_near_misses "$body" "${keys[@]}"
  outcome_valid ok:3 || outcome_valid err:os:22 || outcome_valid err:closed ||
    outcome_valid err:runtime:foo_bar ||
    setup_error "parser self-test: outcome validator rejected a valid outcome"
  if outcome_valid err: || outcome_valid err:os: || outcome_valid ok: ||
    outcome_valid err:os:x || outcome_valid nonsense; then
    setup_error "parser self-test: outcome validator accepted a malformed outcome"
  fi
  if ! bool_valid yes || ! bool_valid no || bool_valid maybe; then
    setup_error "parser self-test: boolean validator failed its control"
  fi
  if ! hex_valid 6162 2 || hex_valid 6162 3 || hex_valid 616 2 || hex_valid 61A2 2 ||
    hex_valid 61zz 2; then
    setup_error "parser self-test: hex validator failed its control"
  fi
  printf 'AB' >"$tmp/self-a"
  printf 'AB' >"$tmp/self-b"
  cmp -s "$tmp/self-a" "$tmp/self-b" || setup_error "parser self-test: byte comparator rejected equal bytes"
  printf 'AC' >"$tmp/self-c"
  if cmp -s "$tmp/self-a" "$tmp/self-c"; then
    setup_error "parser self-test: byte comparator accepted a mutated byte"
  fi
}

self_test_parser

bound_field() {
  local var="$1" key="$2" rec="$3" val
  val="$(field "$key" "$rec")" ||
    setup_error "${scenario}: field ${key} is missing or repeated after shape validation" "record=[$rec]"
  printf -v "$var" '%s' "$val"
}

expect_eq() {
  local actual="$1" expected="$2" what="$3" rec="$4"
  [ "$actual" = "$expected" ] ||
    then_failed "$what is [$actual], expected [$expected] (record: [$rec])"
}

expect_contains() {
  local actual="$1" needle="$2" what="$3" rec="$4"
  case "$actual" in
  *"$needle"*) : ;;
  *) then_failed "$what [$actual] does not contain [$needle] (record: [$rec])" ;;
  esac
}

expect_outcome() {
  local value="$1" what="$2" rec="$3"
  outcome_valid "$value" ||
    then_failed "$what [$value] is not a valid outcome word (record: [$rec])"
}

expect_bool() {
  local value="$1" what="$2" rec="$3"
  bool_valid "$value" ||
    then_failed "$what [$value] is not yes/no (record: [$rec])"
}

require_hex() {
  local value="$1" len="$2" what="$3" rec="$4"
  hex_valid "$value" "$len" ||
    then_failed "$what [$value] is not lower-case even-length hex of length $len (record: [$rec])"
}

field_eq() {
  local rec="$1" key="$2" expected="$3" got
  bound_field got "$key" "$rec"
  expect_eq "$got" "$expected" "$key" "$rec"
}

field_is_outcome() {
  local rec="$1" key="$2" got
  bound_field got "$key" "$rec"
  expect_outcome "$got" "$key" "$rec"
}

field_is_bool() {
  local rec="$1" key="$2" got
  bound_field got "$key" "$rec"
  expect_bool "$got" "$key" "$rec"
}

nats_equal() {
  local rec="$1" a="$2" b="$3" av bv
  bound_field av "$a" "$rec"
  bound_field bv "$b" "$rec"
  is_nat "$av" || then_failed "$a [$av] is not decimal (record: [$rec])"
  is_nat "$bv" || then_failed "$b [$bv] is not decimal (record: [$rec])"
  expect_eq "$av" "$bv" "$a vs $b" "$rec"
}

# compare_bytes <expected-path> <actual-path> <label>
compare_bytes() {
  local expected="$1" actual="$2" label="$3"
  [ -f "$actual" ] || then_failed "$label: actual file is absent: $actual"
  cmp -s "$expected" "$actual" ||
    then_failed "$label: actual bytes differ from expected bytes" \
      "expected size: $(wc -c <"$expected" | tr -d ' '), actual size: $(wc -c <"$actual" | tr -d ' ')"
}

# mutate_control <expected-path> <actual-path> <label> — the same comparator must reject one mutated byte.
mutate_control() {
  local expected="$1" actual="$2" label="$3"
  local mutated="$tmp/mutated-$label"
  cp "$expected" "$mutated" || setup_error "$label: cannot copy expected for the comparator control"
  printf 'X' | dd of="$mutated" bs=1 seek=1 conv=notrunc status=none 2>/dev/null ||
    setup_error "$label: cannot mutate the expected copy"
  if cmp -s "$mutated" "$actual"; then
    setup_error "$label: byte comparator self-control accepted a mutated expected byte"
  fi
}

repeat_string() {
  local n="$1" s="$2" out="$3" i
  : >"$out"
  for ((i = 0; i < n; i++)); do printf '%s' "$s" >>"$out"; done
}

repeat_char() {
  local n="$1" c="$2" out="$3" i
  : >"$out"
  for ((i = 0; i < n; i++)); do printf '%s' "$c" >>"$out"; done
}

mode_bits_masked() {
  local mode="$1" target="$2" um expected
  um="$(umask)"
  is_nat "$mode" || return 1
  expected=$((target & ~(8#$um) & 0777))
  [ "$((mode & 0777))" -eq "$expected" ]
}

# --- build and link the standalone driver ---------------------------------------------------------

driver_built=""
build_driver() {
  [ -n "$driver_built" ] && return 0
  local -a targets=(LeanIn:static netuv pinned_cell lane_handoff_common lane_handoff_mpsc lane_handoff_spsc
    stream_job sync_core file_core)
  if [ -f leanin-core/lakefile.lean ]; then
    targets+=(@leanin-core/LeanInCore:static.export)
  fi
  bounded_build lake build "${targets[@]}" >"$tmp/build.log" 2>&1 ||
    setup_error "the LeanIn library, native archives or core export did not build" "$(tail -n 40 "$tmp/build.log")"
  [ -f tests/filesystem-file-contract.lean ] ||
    setup_error "tests/filesystem-file-contract.lean is absent"
  bounded_build lake env lean --stdin -c "$tmp/filesystemFileContract.c" \
    <tests/filesystem-file-contract.lean >"$tmp/lean.log" 2>&1 ||
    setup_error "the filesystem contract driver did not compile" "$(tail -n 60 "$tmp/lean.log")"
  [ -s "$tmp/filesystemFileContract.c" ] ||
    setup_error "the filesystem contract driver produced no C output"
  local -a archives=(
    .lake/build/lib/libleanin_LeanIn.a
    leanin-core/.lake/build/lib/libleanin_x2dcore_LeanInCore.a.export
    .lake/build/lib/liblane_handoff_mpsc.a
    .lake/build/lib/liblane_handoff_spsc.a
    leanin-core/.lake/build/lib/libsync_core.a
    leanin-core/.lake/build/lib/libfile_core.a
    .lake/build/lib/liblane_handoff_common.a
    .lake/build/lib/libpinned_cell.a
    .lake/build/lib/libstream_job.a
    .lake/build/lib/libnetuv.a
  )
  local archive
  for archive in "${archives[@]}"; do
    [ -f "$archive" ] ||
      setup_error "missing link archive: $archive" "run: lake build ${targets[*]}"
  done
  bounded_build lake env leanc -o "$tmp/filesystemFileContract" "$tmp/filesystemFileContract.c" \
    -L .lake/build/lib -L leanin-core/.lake/build/lib "${archives[@]}" -luv \
    >"$tmp/link.log" 2>&1 ||
    setup_error "the filesystem contract driver did not link" "$(tail -n 60 "$tmp/link.log")"
  [ -x "$tmp/filesystemFileContract" ] ||
    setup_error "the filesystem contract driver executable was not produced"
  driver_built=1
}

# --- BASE: isolated base archive observation ------------------------------------------------------

run_base() {
  command -v git >/dev/null 2>&1 || setup_error "git is absent"
  command -v tar >/dev/null 2>&1 || setup_error "tar is absent"
  git cat-file -e "${BASE_REVISION}^{commit}" 2>/dev/null ||
    setup_error "nominated base revision is absent: $BASE_REVISION"
  local base_src="$tmp/base-src"
  mkdir -p "$base_src" || setup_error "cannot create the base observation directory"
  git archive "$BASE_REVISION" | tar -x -C "$base_src" ||
    setup_error "could not extract the base revision archive"

  local -a absent_files=(
    LeanIn/FS/File.lean
    LeanIn/FS/Error.lean
    LeanIn/FS/Bridge.lean
    leanin-core/c/file_core.c
    leanin-core/LeanInCore/Native/FileCore.lean
    tests/filesystem-file-contract.md
    tests/filesystem-file-contract.sh
    tests/filesystem-file-contract.lean
  )
  local files_absent=yes f
  for f in "${absent_files[@]}"; do
    if [ -e "$base_src/$f" ]; then files_absent=no; fi
  done
  if [ -e "$base_src/LeanIn/FS" ]; then files_absent=no; fi

  local absence_re='(^|[^A-Za-z0-9_])(LeanIn\.FS|FsError|OpenOptions|writeAllAt|readAt|writeAt|np_file_[A-Za-z0-9_]*|file_core)([^A-Za-z0-9_]|$)'
  local search_hits="$tmp/base-absence-search.txt"
  { grep -rnE -- "$absence_re" "$base_src/LeanIn" "$base_src/leanin-core" \
    "$base_src/lakefile.lean" 2>/dev/null || true; } >"$search_hits"
  if [ -e "$base_src/c" ]; then
    grep -rnE -- "$absence_re" "$base_src/c" >>"$search_hits" 2>/dev/null || true
  fi
  local search_absent=no
  [ -s "$search_hits" ] || search_absent=yes

  local control_ok=yes
  [ -f "$base_src/leanin-core/c/sync_core.c" ] || control_ok=no
  [ -f "$base_src/LeanIn/Runtime/Blocking.lean" ] || control_ok=no
  if [ "$control_ok" = yes ]; then
    grep -Fq 'np_sync_chan_new' "$base_src/leanin-core/c/sync_core.c" || control_ok=no
    grep -Fq 'BlockingPool.submit' "$base_src/LeanIn/Runtime/Blocking.lean" ||
      grep -Fq 'def submit' "$base_src/LeanIn/Runtime/Blocking.lean" || control_ok=no
  fi
  if [ "$control_ok" != yes ]; then
    setup_error "detector-validity control did not find the pinned base symbol/file" \
      "control: leanin-core/c/sync_core.c np_sync_chan_new and LeanIn/Runtime/Blocking.lean submit"
  fi

  local equiv_re='(^|[^A-Za-z0-9_])(np_file_[A-Za-z0-9_]*|file_core|FsError|OpenOptions|readAt|writeAt|writeAllAt|FileHandle|namespace[[:space:]]+LeanIn\.FS)([^A-Za-z0-9_]|$)'
  local wrapper_re='(struct|abbrev|def|inductive|namespace)[[:space:]]+File([^A-Za-z0-9_]|$)'
  local equiv_hits="$tmp/base-equiv-search.txt"
  { grep -rnE -- "$equiv_re" "$base_src/LeanIn" "$base_src/leanin-core" 2>/dev/null || true; } >"$equiv_hits"
  { grep -rnE -- "$wrapper_re" "$base_src/LeanIn" "$base_src/leanin-core" 2>/dev/null || true; } >>"$equiv_hits"
  if [ -e "$base_src/c" ]; then
    grep -rnE -- "$equiv_re" "$base_src/c" >>"$equiv_hits" 2>/dev/null || true
  fi
  local equiv_absent=no
  [ -s "$equiv_hits" ] || equiv_absent=yes
  if [ "$files_absent" = no ] || [ "$search_absent" = no ] || [ "$equiv_absent" = no ]; then
    printf 'record:filesystemfilebase|case=BASE|filesAbsent=%s|searchAbsent=%s|controlFiles=present|controlSearch=present|equivAbsent=%s\n' \
      "$files_absent" "$search_absent" "$equiv_absent"
    then_failed "BASE observed the intended filesystem surface present on the nominated base"
  fi
  printf 'record:filesystemfilebase|case=BASE|filesAbsent=yes|searchAbsent=yes|controlFiles=present|controlSearch=present|equivAbsent=yes\n'
}

if [ "$scenario" = BASE ]; then
  run_base
  exit 0
fi

require_host_prerequisites() {
  local cmd
  for cmd in mkfifo dd cmp head cat wc cp tr timeout mktemp; do
    command -v "$cmd" >/dev/null 2>&1 ||
      setup_error "host prerequisite command is absent: $cmd"
  done
  [ -d /proc/self/fd ] && [ -r /proc/self/fd ] ||
    setup_error "host prerequisite /proc/self/fd is absent or unreadable"
}

require_host_prerequisites

# --- scenario dispatch helpers --------------------------------------------------------------------

# --- FS1 -------------------------------------------------------------------------------------------

check_fs1() {
  local rec="$1" work="$2" v einval eisdir
  bound_field einval einval "$rec"
  bound_field eisdir eisdir "$rec"
  is_nat "$einval" || setup_error "FS1: einval field is not decimal"
  is_nat "$eisdir" || setup_error "FS1: eisdir field is not decimal"

  for v in noAccess createNoWrite truncNoWrite modeTooBig createNewNoWrite; do
    expect_eq "$(field "$v" "$rec")" "err:os:${einval}" "$v local refusal" "$rec"
  done
  for v in dirOutcome fifoOutcome nulOutcome; do
    expect_outcome "$(field "$v" "$rec")" "$v" "$rec"
  done
  field_eq "$rec" dirOutcome "err:os:${eisdir}"
  field_eq "$rec" fifoOutcome "err:os:${einval}"
  field_eq "$rec" nulOutcome "err:os:${einval}"
  expect_contains "$(field nulMsg "$rec")" "path_contains_a_NUL_byte" "nulMsg" "$rec"
  nats_equal "$rec" fdRefuseBase fdRefuseAfter

  field_eq "$rec" roOpen "ok:file"
  field_eq "$rec" roHex "68656c6c6f"
  field_eq "$rec" roLen 5
  field_eq "$rec" createOpen "ok:file"
  field_eq "$rec" createWritten 3
  field_eq "$rec" truncOpen "ok:file"
  field_eq "$rec" truncSizeBefore 0
  field_eq "$rec" truncWritten 2
  field_eq "$rec" cnFresh "ok:file"
  field_eq "$rec" cnFreshWritten 5

  local cn_existing cn_bug cn_msg
  cn_existing="$(field cnExisting "$rec")"
  case "$cn_existing" in
  err:os:*) [ "$cn_existing" != "err:os:${einval}" ] ||
    then_failed "FS1 cnExisting refused EINVAL instead of an exclusive-create errno (record: [$rec])" ;;
  *) then_failed "FS1 cnExisting outcome [$cn_existing] is not an OS error (record: [$rec])" ;;
  esac
  cn_msg="$(field cnExistingMsg "$rec")"
  expect_contains "$cn_msg" "File.open" "cnExistingMsg" "$rec"
  cn_bug="$(field cnBug "$rec")"
  case "$cn_bug" in
  err:os:*) [ "$cn_bug" != "err:os:${einval}" ] ||
    then_failed "FS1 cnBug refused EINVAL instead of an exclusive-create errno (record: [$rec])" ;;
  *) then_failed "FS1 cnBug outcome [$cn_bug] is not an OS error (record: [$rec])" ;;
  esac

  field_eq "$rec" modeOpen "ok:file"
  field_eq "$rec" modeMetaType file
  local mode
  mode="$(field modeMetaMode "$rec")"
  mode_bits_masked "$mode" $((8#600)) ||
    then_failed "FS1 modeMetaMode [$mode] does not match 0o600 under the process umask (record: [$rec])"
  field_eq "$rec" reopenOpen "ok:file"
  field_eq "$rec" reopenHex 616263
  field_eq "$rec" reopenLen 3

  local fd_base fd_after fd_control fd_final
  bound_field fd_base fdBase "$rec"
  bound_field fd_after fdAfter "$rec"
  bound_field fd_control fdControl "$rec"
  bound_field fd_final fdFinal "$rec"
  is_nat "$fd_base" && is_nat "$fd_after" && is_nat "$fd_control" && is_nat "$fd_final" ||
    then_failed "FS1 fd fields are not decimal (record: [$rec])"
  [ "$fd_after" -eq "$fd_base" ] ||
    then_failed "FS1 fdAfter [$fd_after] differs from fdBase [$fd_base] (record: [$rec])"
  [ "$fd_control" -eq $((fd_base + 1)) ] ||
    then_failed "FS1 fdControl [$fd_control] is not fdBase+1 [$((fd_base + 1))]; the fd detector did not see the unclosed control (record: [$rec])"
  [ "$fd_final" -eq "$fd_base" ] ||
    then_failed "FS1 fdFinal [$fd_final] differs from fdBase [$fd_base] after closing the control (record: [$rec])"

  [ -d "$work/fs1_dir" ] || then_failed "FS1 staged directory is absent"
  [ -p "$work/fs1_fifo" ] || then_failed "FS1 staged FIFO is absent"
  printf 'abc' >"$tmp/exp"
  compare_bytes "$tmp/exp" "$work/fs1_create" "FS1 create content"
  printf 'xy' >"$tmp/exp"
  compare_bytes "$tmp/exp" "$work/fs1_trunc" "FS1 truncate content"
  printf 'fresh' >"$tmp/exp"
  compare_bytes "$tmp/exp" "$work/fs1_cn_fresh" "FS1 createNew fresh content"
  printf 'exist' >"$tmp/exp"
  compare_bytes "$tmp/exp" "$work/fs1_cn_exist" "FS1 createNew existing content"
  printf 'keep' >"$tmp/exp"
  compare_bytes "$tmp/exp" "$work/fs1_cn_bug" "FS1 createNew ignores create/truncate content"
}

stage_fs1() {
  local work="$1"
  mkdir -p "$work/fs1_dir" || setup_error "FS1: cannot stage directory"
  command -v mkfifo >/dev/null 2>&1 || setup_error "FS1: mkfifo is absent"
  mkfifo "$work/fs1_fifo" || setup_error "FS1: cannot stage FIFO"
  printf 'hello' >"$work/fs1_ro"
  printf 'abcdef' >"$work/fs1_trunc"
  printf 'exist' >"$work/fs1_cn_exist"
  printf 'keep' >"$work/fs1_cn_bug"
}

# --- FS2 -------------------------------------------------------------------------------------------

check_fs2() {
  local rec="$1" work="$2" einval ebadf
  bound_field einval einval "$rec"
  bound_field ebadf ebadf "$rec"
  is_nat "$einval" && is_nat "$ebadf" || setup_error "FS2: errno fields are not decimal"
  field_eq "$rec" w1Count 3
  field_eq "$rec" size1 6
  field_eq "$rec" read1Outcome ok:some
  field_eq "$rec" read1Hex 00000058595a
  field_eq "$rec" read1Len 6
  require_hex "$(field read1Hex "$rec")" 6 "read1Hex" "$rec"
  field_eq "$rec" w2Count 1
  field_eq "$rec" size2 21
  field_eq "$rec" gapHex 00000000
  field_eq "$rec" gapLen 4
  field_eq "$rec" eofOutcome ok:none
  field_eq "$rec" eofHex none
  field_eq "$rec" eofLen 0
  field_eq "$rec" shortCount 5
  field_eq "$rec" shortHex 414243
  field_eq "$rec" shortLen 3
  field_eq "$rec" truncSize 2
  field_eq "$rec" truncHex 4142
  field_eq "$rec" truncLen 2
  field_eq "$rec" extSize 10
  field_eq "$rec" extGapHex 000000
  field_eq "$rec" extGapLen 3
  field_eq "$rec" sizeFinal 10
  nats_equal "$rec" metaSize sizeFinal
  field_eq "$rec" metaType file
  field_eq "$rec" metaSize 10
  field_eq "$rec" metaInodeNz yes
  field_eq "$rec" metaDeviceNz yes
  local mode
  mode="$(field metaMode "$rec")"
  mode_bits_masked "$mode" $((8#644)) ||
    then_failed "FS2 metaMode [$mode] does not match 0o644 under the process umask (record: [$rec])"
  field_eq "$rec" writeRo "err:os:${ebadf}"
  field_eq "$rec" setLenRo "err:os:${ebadf}"
  field_eq "$rec" appendRo "err:os:${ebadf}"
  field_eq "$rec" readWo "err:os:${ebadf}"
  field_eq "$rec" badOffRead "err:os:${einval}"
  field_eq "$rec" badMaxZero "err:os:${einval}"
  field_eq "$rec" badMaxHuge "err:os:${einval}"
  field_eq "$rec" badWriteOverflow "err:os:${einval}"
  field_eq "$rec" badSetLen "err:os:${einval}"
  field_eq "$rec" postClose "err:closed"
  field_eq "$rec" postIsClosed yes

  printf 'AB' >"$tmp/exp"
  head -c 8 /dev/zero >>"$tmp/exp"
  compare_bytes "$tmp/exp" "$work/fs2_main" "FS2 final content"
  local size
  size="$(wc -c <"$work/fs2_main" | tr -d ' ')"
  expect_eq "$size" 10 "FS2 file size on disk vs sizeFinal" "$rec"
}

stage_fs2() {
  printf 'seed' >"$1/fs2_ro"
}

# --- FS3 -------------------------------------------------------------------------------------------

check_fs3() {
  local rec="$1" work="$2" einval ebadf
  bound_field einval einval "$rec"
  bound_field ebadf ebadf "$rec"
  field_is_outcome "$rec" appendOpen
  field_eq "$rec" appendOpen "ok:file"
  field_eq "$rec" a1 5
  field_eq "$rec" a2 1
  field_eq "$rec" a3 5
  field_eq "$rec" appendHex 68656c6c6f2d776f726c64
  field_eq "$rec" appendLen 11
  field_eq "$rec" appendSize 11
  field_eq "$rec" writeAtOut "err:os:${einval}"
  expect_contains "$(field writeAtMsg "$rec")" "refused_on_an_append_handle" "writeAtMsg" "$rec"
  field_eq "$rec" writeAllOut "err:os:${einval}"
  field_eq "$rec" nonAppendOut "err:os:${einval}"
  expect_contains "$(field nonAppendMsg "$rec")" "File.append_requires_a_handle_opened_with_append" \
    "nonAppendMsg" "$rec"
  field_eq "$rec" roAppendOut "err:os:${ebadf}"
  field_eq "$rec" emptyCount 0
  field_eq "$rec" emptySize 11
  field_eq "$rec" loopTotal 1024
  printf 'hello-world' >"$tmp/exp"
  repeat_string 64 '0123456789abcdef' "$tmp/exp3"
  cat "$tmp/exp3" >>"$tmp/exp"
  compare_bytes "$tmp/exp" "$work/fs3_file" "FS3 file content"
  mutate_control "$tmp/exp" "$work/fs3_file" "FS3"
  local size
  size="$(wc -c <"$work/fs3_file" | tr -d ' ')"
  expect_eq "$size" 1035 "FS3 file size on disk" "$rec"
}

stage_fs3() { :; }

# --- FS4 -------------------------------------------------------------------------------------------

check_fs4() {
  local rec="$1" work="$2" v
  field_eq "$rec" syncAllOut ok:unit
  field_eq "$rec" syncDataOut ok:unit
  field_eq "$rec" isClosedBefore no
  field_eq "$rec" writeCount 9
  field_eq "$rec" close1 ok:unit
  field_eq "$rec" close2 ok:unit
  field_eq "$rec" isClosedAfter yes
  for v in postRead postWrite postAppend postSetLen postSize postMeta postSyncAll postSyncData; do
    field_eq "$rec" "$v" err:closed
  done
  field_eq "$rec" reopenHex 73796e632d64617461
  field_eq "$rec" reopenLen 9
  field_eq "$rec" concWrite 4
  field_eq "$rec" concClose1 ok:unit
  field_eq "$rec" concClose2 ok:unit
  field_eq "$rec" concReopenHex 636f6e63
  local fd_base fd_after fd_control fd_final
  bound_field fd_base fdBase "$rec"
  bound_field fd_after fdAfter "$rec"
  bound_field fd_control fdControl "$rec"
  bound_field fd_final fdFinal "$rec"
  [ "$fd_after" -eq "$fd_base" ] ||
    then_failed "FS4 fdAfter [$fd_after] differs from fdBase [$fd_base] (record: [$rec])"
  [ "$fd_control" -eq $((fd_base + 1)) ] ||
    then_failed "FS4 fdControl [$fd_control] is not fdBase+1; the fd detector did not see the unclosed control (record: [$rec])"
  [ "$fd_final" -eq "$fd_base" ] ||
    then_failed "FS4 fdFinal [$fd_final] differs from fdBase [$fd_base] (record: [$rec])"
  printf 'sync-data' >"$tmp/exp"
  compare_bytes "$tmp/exp" "$work/fs4_file" "FS4 file content"
  printf 'conc' >"$tmp/exp"
  compare_bytes "$tmp/exp" "$work/fs4_conc" "FS4 concurrent close content"
}

stage_fs4() { :; }

# --- FS5 -------------------------------------------------------------------------------------------

check_fs5() {
  local rec="$1" work="$2" einval eisdir ebadf v
  bound_field einval einval "$rec"
  bound_field eisdir eisdir "$rec"
  bound_field ebadf ebadf "$rec"
  is_nat "$einval" && is_nat "$ebadf" || setup_error "FS5: errno fields are not decimal"
  field_eq "$rec" openNoAccess "err:os:${einval}"
  field_eq "$rec" nulOpen "err:os:${einval}"
  for v in readBadZero readBadHuge readBadOff writeOverflow appendNon writeAllChunk; do
    field_eq "$rec" "$v" "err:os:${einval}"
  done
  need_os_eq() {
    local key="$1" want="$2"
    local got
    got="$(field "$key" "$rec")"
    case "$got" in
    "err:os:${want}") : ;;
    *) then_failed "FS5 ${key} is [$got], expected err:os:${want} (record: [$rec])" ;;
    esac
  }
  for v in roWrite roSetLen roAppend woRead; do
    need_os_eq "$v" "$ebadf"
  done
  need_os_eq appendHandleWrite "$einval"
  nats_equal "$rec" fdBeforeLocal fdAfterLocal
  field_eq "$rec" localQueueAfter 0
  field_eq "$rec" appQueueAfter 0
  local fd_stop_base fd_stop_control fd_stop_after
  bound_field fd_stop_base fdStopBase "$rec"
  bound_field fd_stop_control fdStopControl "$rec"
  bound_field fd_stop_after fdStopAfter "$rec"
  is_nat "$fd_stop_base" && is_nat "$fd_stop_control" && is_nat "$fd_stop_after" ||
    then_failed "FS5 stopping-window fd fields are not decimal (record: [$rec])"
  [ "$fd_stop_control" -eq $((fd_stop_base + 1)) ] ||
    then_failed "FS5 fdStopControl [$fd_stop_control] is not fdStopBase+1 [$((fd_stop_base + 1))]; the fd detector did not see the control handle (record: [$rec])"
  [ "$fd_stop_after" -eq "$fd_stop_base" ] ||
    then_failed "FS5 fdStopAfter [$fd_stop_after] differs from fdStopBase [$fd_stop_base]; a stopping-pool call closed or created a descriptor (record: [$rec])"
  [ -e "$work/fs5_control" ] ||
    then_failed "FS5 affirmative file-existence control is absent: $work/fs5_control"
  [ ! -e "$work/fs5_stop_open" ] ||
    then_failed "FS5 stopping-pool open created its path on disk: $work/fs5_stop_open"
  for v in openStop readStop writeStop setLenStop sizeStop metaStop syncAllStop syncDataStop appendStop \
    closeStop closeStopAgain; do
    field_eq "$rec" "$v" "$STOP_ERR"
  done
  field_eq "$rec" closeStopIsClosed yes
  field_eq "$rec" openAfterStopQueue 0
  field_eq "$rec" appStopQueue 0
}

stage_fs5() {
  printf 'ro' >"$1/fs5_ro"
}

# --- FS6 -------------------------------------------------------------------------------------------

check_fs6() {
  local rec="$1" work="$2" v
  field_eq "$rec" openOutcome ok:file
  field_eq "$rec" writeOutcome ok:5
  field_eq "$rec" queueWhilePending 1
  field_eq "$rec" isClosedBefore no
  field_eq "$rec" queueWhileClosing 1
  field_eq "$rec" isClosedAfter yes
  field_eq "$rec" refusedWhilePending err:closed
  field_eq "$rec" closeResult ok:unit
  field_eq "$rec" closeAgain ok:unit
  field_eq "$rec" queueAfterClose 0
  local fd_base fd_open fd_close
  bound_field fd_base fdBase "$rec"
  bound_field fd_open fdAfterOpen "$rec"
  bound_field fd_close fdAfterClose "$rec"
  [ "$fd_open" -eq $((fd_base + 1)) ] ||
    then_failed "FS6 fdAfterOpen [$fd_open] is not fdBase+1 [$((fd_base + 1))] (record: [$rec])"
  [ "$fd_close" -eq "$fd_base" ] ||
    then_failed "FS6 fdAfterClose [$fd_close] is not fdBase [$fd_base] (record: [$rec])"
  field_eq "$rec" concQueueBeforeRun 1
  field_eq "$rec" concClose1 ok:unit
  field_eq "$rec" concClose2 ok:unit
  field_eq "$rec" concRepeated ok:unit
  field_eq "$rec" concQueueAfter 0
  field_eq "$rec" cancelWriteAwait unresolved
  field_eq "$rec" cancelCloseResult ok:unit
  field_eq "$rec" cancelIsClosed yes
  field_eq "$rec" cancelQueueAfter 0
  nats_equal "$rec" cancelFdAfter fdBase
  field_eq "$rec" openCancelQueueBefore 1
  field_eq "$rec" openCancelFdUnchanged yes
  field_eq "$rec" openCancelQueue 0
  field_eq "$rec" openCancelAwait unresolved
  printf 'hello' >"$tmp/exp"
  compare_bytes "$tmp/exp" "$work/fs6_life" "FS6 lifecycle file content"
  printf 'canc' >"$tmp/exp"
  compare_bytes "$tmp/exp" "$work/fs6_cancel" "FS6 cancelled-await file content"
}

stage_fs6() {
  printf 'x' >"$1/fs6_open"
}

# --- FS7 -------------------------------------------------------------------------------------------

check_fs7() {
  local rec="$1" work="$2" einval ebadf
  bound_field einval einval "$rec"
  bound_field ebadf ebadf "$rec"
  field_eq "$rec" multiWritten ok:1600:none
  field_eq "$rec" multiSize 1600
  field_eq "$rec" emptyWritten ok:0:none
  field_eq "$rec" chunkZero "err:os:${einval}"
  field_eq "$rec" chunkHuge "err:os:${einval}"
  field_eq "$rec" offsetOverflow "err:os:${einval}"
  field_eq "$rec" closedOutcome err:closed
  field_eq "$rec" roOutcome "err:os:${ebadf}"
  field_eq "$rec" appendOutcome "err:os:${einval}"
  field_eq "$rec" midQueueChunk2 1
  field_eq "$rec" midIsClosed yes
  field_eq "$rec" midQueueBeforeSecond 1
  field_eq "$rec" midWritten ok:8:some_closed
  field_eq "$rec" midQueueAfter 0
  field_eq "$rec" midClosedAfter yes
  field_eq "$rec" zeroProgressEio unforced

  repeat_string 100 '0123456789abcdef' "$tmp/exp7"
  compare_bytes "$tmp/exp7" "$work/fs7_multi" "FS7 multi-chunk content"
  mutate_control "$tmp/exp7" "$work/fs7_multi" "FS7"
  local size
  size="$(wc -c <"$work/fs7_multi" | tr -d ' ')"
  expect_eq "$size" 1600 "FS7 multi file size on disk" "$rec"
  printf 'AAAABBBB' >"$tmp/exp7mid"
  compare_bytes "$tmp/exp7mid" "$work/fs7_mid" "FS7 mid-loop closed content"
  size="$(wc -c <"$work/fs7_mid" | tr -d ' ')"
  expect_eq "$size" 8 "FS7 mid-loop closed size on disk" "$rec"
}

stage_fs7() {
  printf 'x' >"$1/fs7_ro"
}

# --- FS8 -------------------------------------------------------------------------------------------

check_fs8() {
  local rec="$1" work="$2" einval v
  bound_field einval einval "$rec"
  is_nat "$einval" || setup_error "FS8: einval is not decimal"
  field_eq "$rec" sliceSize 1000
  field_eq "$rec" chunkSize 250
  field_eq "$rec" fullWriteOk yes
  field_eq "$rec" fullWorkersOk 10
  field_eq "$rec" fullSize 10000
  field_eq "$rec" fullSync ok:unit
  field_eq "$rec" fullClose ok:unit
  field_eq "$rec" partialWorkersOk 9
  field_eq "$rec" partialAccepted 250
  field_eq "$rec" partialFail "err:os:${einval}"
  field_eq "$rec" partialSize 10000
  field_eq "$rec" partialSync ok:unit
  field_eq "$rec" partialClose ok:unit

  local i c
  : >"$tmp/exp8full"
  for ((i = 0; i < 10; i++)); do
    printf -v c "\\$(printf '%03o' $((65 + i)))"
    repeat_char 1000 "$c" "$tmp/exp8slice$i"
    cat "$tmp/exp8slice$i" >>"$tmp/exp8full"
  done
  compare_bytes "$tmp/exp8full" "$work/fs8_full" "FS8 full 10-slice content"
  for ((i = 0; i < 10; i++)); do
    dd if="$work/fs8_full" bs=1000 skip="$i" count=1 status=none >"$tmp/got8slice$i" 2>/dev/null ||
      then_failed "FS8 slice $i could not be extracted"
    compare_bytes "$tmp/exp8slice$i" "$tmp/got8slice$i" "FS8 slice $i exact pattern"
  done
  local fsize
  fsize="$(wc -c <"$work/fs8_full" | tr -d ' ')"
  expect_eq "$fsize" 10000 "FS8 full file size on disk" "$rec"
  mutate_control "$tmp/exp8full" "$work/fs8_full" "FS8"

  : >"$tmp/exp8partial"
  for ((i = 0; i < 10; i++)); do
    if [ "$i" -eq 4 ]; then
      repeat_char 250 'Z' "$tmp/exp8partial-slice"
      head -c 750 /dev/zero >>"$tmp/exp8partial-slice"
    else
      printf -v c "\\$(printf '%03o' $((65 + i)))"
      repeat_char 1000 "$c" "$tmp/exp8partial-slice"
    fi
    cat "$tmp/exp8partial-slice" >>"$tmp/exp8partial"
  done
  compare_bytes "$tmp/exp8partial" "$work/fs8_partial" "FS8 partial-writer content"
  mutate_control "$tmp/exp8partial" "$work/fs8_partial" "FS8partial"
  fsize="$(wc -c <"$work/fs8_partial" | tr -d ' ')"
  expect_eq "$fsize" 10000 "FS8 partial file size on disk" "$rec"
}

stage_fs8() { :; }

# --- dispatch -------------------------------------------------------------------------------------

run_and_check() {
  local case_id="$1" check_fn="$2" stage_fn="$3"
  shift 3
  local work="$tmp/work"
  mkdir -p "$work" || setup_error "cannot create the scratch directory"
  "$stage_fn" "$work"
  local -a keys=("$@")
  local prefix="record:filesystemfile|case=${case_id}|"
  build_driver
  local out="$tmp/${case_id}.out" err="$tmp/${case_id}.err" status=0
  timeout "$run_watchdog" "$tmp/filesystemFileContract" "$case_id" "$work" >"$out" 2>"$err" || status=$?
  if [ "$status" -eq 124 ]; then
    setup_error "${case_id}: the driver did not finish within ${run_watchdog}s; a watchdog expiry is a setup failure" \
      "stderr: $(tail -n 5 "$err" | tr '\n' ' ')"
  fi
  if [ "$status" -eq 3 ]; then
    then_failed "${case_id}: the driver observed a scenario operation failure" \
      "stderr: $(tail -n 5 "$err" | tr '\n' ' ')"
  fi
  if [ "$status" -ne 0 ]; then
    setup_error "${case_id}: the driver exited $status before its record" \
      "stderr: $(tail -n 10 "$err" | tr '\n' ' ')" "stdout: $(tail -n 5 "$out" | tr '\n' ' ')"
  fi
  local -a lines=()
  mapfile -t lines <"$out"
  [ "${#lines[@]}" -eq 1 ] ||
    setup_error "${case_id}: expected exactly one record line on stdout, saw ${#lines[@]}" \
      "stdout: $(tr '\n' ' ' <"$out")"
  local line="${lines[0]}"
  case "$line" in
  "$prefix"?*) ;;
  *) setup_error "${case_id}: record line does not carry exact prefix ${prefix}" "line=[$line]" ;;
  esac
  local body="${line#"$prefix"}"
  record_is "$body" "${keys[@]}" ||
    setup_error "${case_id}: record fields are absent, repeated, extra, reordered, or empty" "record=[$body]"
  validate_record_body "$body" ||
    setup_error "${case_id}: a record field value is malformed" "record=[$body]"
  reject_near_misses "$body" "${keys[@]}"
  field_eq "$body" done 1
  printf '%s\n' "$line"
  "$check_fn" "$body" "$work"
  printf '%s: fields and controls hold\n' "$case_id" >&2
}

case "$scenario" in
FS1)
  run_and_check FS1 check_fs1 stage_fs1 einval eisdir noAccess createNoWrite truncNoWrite modeTooBig \
    createNewNoWrite roOpen roHex roLen createOpen createWritten truncOpen truncSizeBefore truncWritten \
    cnExisting cnExistingMsg cnFresh cnFreshWritten cnBug modeOpen modeMetaMode modeMetaType reopenOpen \
    reopenHex     reopenLen dirOutcome fifoOutcome nulOutcome nulMsg fdRefuseBase fdRefuseAfter fdBase fdAfter \
    fdControl fdFinal done
  ;;
FS2)
  run_and_check FS2 check_fs2 stage_fs2 einval ebadf w1Count size1 read1Outcome read1Hex read1Len \
    w2Count size2 gapHex gapLen eofOutcome eofHex eofLen shortCount shortHex shortLen truncSize truncHex \
    truncLen extSize extGapHex extGapLen sizeFinal metaType metaSize metaMode metaInodeNz metaDeviceNz \
    writeRo setLenRo appendRo readWo badOffRead badMaxZero badMaxHuge badWriteOverflow badSetLen \
    postClose postIsClosed done
  ;;
FS3)
  run_and_check FS3 check_fs3 stage_fs3 einval ebadf appendOpen a1 a2 a3 appendHex appendLen appendSize \
    writeAtOut writeAtMsg writeAllOut nonAppendOut nonAppendMsg roAppendOut emptyCount emptySize loopTotal done
  ;;
FS4)
  run_and_check FS4 check_fs4 stage_fs4 syncAllOut syncDataOut isClosedBefore writeCount close1 close2 \
    isClosedAfter postRead postWrite postAppend postSetLen postSize postMeta postSyncAll postSyncData \
    reopenHex reopenLen concWrite concClose1 concClose2 concReopenHex fdBase fdAfter fdControl fdFinal done
  ;;
FS5)
  run_and_check FS5 check_fs5 stage_fs5 einval eisdir ebadf openNoAccess nulOpen readBadZero readBadHuge \
    readBadOff writeOverflow appendNon writeAllChunk roWrite roSetLen roAppend woRead appendHandleWrite \
    fdBeforeLocal fdAfterLocal localQueueAfter appQueueAfter fdStopBase fdStopControl fdStopAfter openStop \
    readStop writeStop setLenStop sizeStop \
    metaStop syncAllStop syncDataStop appendStop closeStop closeStopAgain closeStopIsClosed \
    openAfterStopQueue appStopQueue done
  ;;
FS6)
  run_and_check FS6 check_fs6 stage_fs6 openOutcome writeOutcome queueWhilePending isClosedBefore \
    queueWhileClosing isClosedAfter refusedWhilePending closeResult closeAgain queueAfterClose fdBase \
    fdAfterOpen fdAfterClose concQueueBeforeRun concClose1 concClose2 concRepeated concQueueAfter \
    cancelWriteAwait cancelCloseResult cancelIsClosed cancelQueueAfter cancelFdAfter openCancelQueueBefore \
    openCancelFdUnchanged openCancelQueue openCancelAwait done
  ;;
FS7)
  run_and_check FS7 check_fs7 stage_fs7 einval ebadf multiWritten multiSize emptyWritten chunkZero chunkHuge \
    offsetOverflow closedOutcome roOutcome appendOutcome midQueueChunk2 midIsClosed midQueueBeforeSecond \
    midWritten midQueueAfter midClosedAfter zeroProgressEio done
  ;;
FS8)
  run_and_check FS8 check_fs8 stage_fs8 einval ebadf sliceSize chunkSize fullWriteOk fullWorkersOk \
    fullSize fullSync fullClose partialWorkersOk partialAccepted partialFail partialSize partialSync \
    partialClose done
  ;;
esac
