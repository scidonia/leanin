#!/usr/bin/env bash
#
# Behaviour contract for the asynchronous filesystem namespace surface. See
# tests/filesystem-namespace-contract.md.
#
# Usage (one selector per invocation, from the repository root):
#
#   nix develop -c bash tests/filesystem-namespace-contract.sh NS1
#   ...
#   nix develop -c bash tests/filesystem-namespace-contract.sh NS10
#   nix develop -c bash tests/filesystem-namespace-contract.sh BASE
#
# NS1-NS10 build the LeanIn static library, the core static export and the native archives (including
# libfile_core.a), compile tests/filesystem-namespace-contract.lean from stdin into a temporary directory, link
# it there with `lake env leanc`, stage a fresh scratch directory outside the repository, and run one scenario
# under a watchdog. BASE extracts the nominated base revision with `git archive` into a temporary directory
# outside the repository and observes the absence of the intended namespace surface with a source/file search,
# a detector-validity control on the same search, and an equivalent-exposure check; it does not build anything.
#
# Exit status:
#   0  every named field and relation holds for NSn, or BASE's absence, control and equivalent-exposure
#      observation holds
#   1  the scenario's own Then failed from the record's named fields, independent read-back, or a driver
#      scenario-observation failure (the driver's internal status 3 is mapped to 1), or BASE found the
#      intended surface present
#   2  setup only: unknown selector, build/compile/link/run failure, missing or malformed record/field,
#      failed parser or detector control, missing host prerequisite, setup failure, or watchdog expiry

set -uo pipefail
export LC_ALL=C
umask 022

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)" || {
  printf 'filesystem-namespace-contract: SETUP ERROR: cannot locate the repository root\n' >&2
  exit 2
}
cd "$repo_root" || {
  printf 'filesystem-namespace-contract: SETUP ERROR: cannot enter the repository root\n' >&2
  exit 2
}

readonly BASE_REVISION="d0e83a00f4f60a3cfb1825329944828f64118675"
readonly scenario="${1:-}"
readonly run_watchdog="${LEANIN_FILESYSTEM_NAMESPACE_WATCHDOG:-120}"
readonly build_watchdog="${LEANIN_FILESYSTEM_NAMESPACE_BUILD_WATCHDOG:-1800}"
readonly POOL_STOP_MESSAGE='BlockingPool.submit:_the_pool_is_shutting_down'
readonly STOP_ERR="err:runtime:${POOL_STOP_MESSAGE}"

case "$scenario" in
NS1 | NS2 | NS3 | NS4 | NS5 | NS6 | NS7 | NS8 | NS9 | NS10 | BASE) ;;
*)
  printf 'filesystem-namespace-contract: SETUP ERROR: usage: %s NS1..NS10|BASE\n' "$0" >&2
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
  printf 'filesystem-namespace-contract: SETUP ERROR: cannot create a temporary directory\n' >&2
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
  local canonical='record:filesystemnamespace|case=NS0|alpha=1|beta=yes|outcome=ok:3|done=1'
  local prefix='record:filesystemnamespace|case=NS0|'
  local body="${canonical#"$prefix"}"
  local -a keys=(alpha beta outcome done)
  record_is "$body" "${keys[@]}" ||
    setup_error "parser self-test: canonical record was rejected" "record=[$canonical]"
  validate_record_body "$body" ||
    setup_error "parser self-test: canonical record has a malformed value" "record=[$canonical]"
  reject_near_misses "$body" "${keys[@]}"
  outcome_valid ok:3 || outcome_valid err:os:22 || outcome_valid err:closed ||
    outcome_valid err:cancelled || outcome_valid err:runtime:foo_bar ||
    setup_error "parser self-test: outcome validator rejected a valid outcome"
  if outcome_valid err: || outcome_valid err:os: || outcome_valid ok: ||
    outcome_valid err:os:x || outcome_valid nonsense; then
    setup_error "parser self-test: outcome validator accepted a malformed outcome"
  fi
  if ! bool_valid yes || ! bool_valid no || bool_valid maybe; then
    setup_error "parser self-test: boolean validator failed its control"
  fi
  if ! hex_valid 6162 2 || ! hex_valid "" 0 || hex_valid 6162 3 || hex_valid 616 2 ||
    hex_valid 61A2 2 || hex_valid 61zz 2; then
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

field_eq() {
  local rec="$1" key="$2" expected="$3" got
  bound_field got "$key" "$rec"
  expect_eq "$got" "$expected" "$key" "$rec"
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

compare_with_control() {
  compare_bytes "$1" "$2" "$3"
  mutate_control "$1" "$2" "$3"
}

mode_bits_masked() {
  local mode="$1" target="$2" um expected
  um="$(umask)"
  is_nat "$mode" || return 1
  expected=$((target & ~(8#$um) & 0777))
  [ "$((mode & 0777))" -eq "$expected" ]
}

mode_low_bits_eq_shell() {
  local mode="$1" path="$2" shellmode
  is_nat "$mode" || return 1
  shellmode="$(stat -c %a "$path" | tr -d ' ')" || return 1
  [ "$((mode & 0777))" -eq "$((8#$shellmode))" ]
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
  [ -f tests/filesystem-namespace-contract.lean ] ||
    setup_error "tests/filesystem-namespace-contract.lean is absent"
  bounded_build lake env lean --stdin -c "$tmp/filesystemNamespaceContract.c" \
    <tests/filesystem-namespace-contract.lean >"$tmp/lean.log" 2>&1 ||
    setup_error "the filesystem namespace contract driver did not compile" "$(tail -n 60 "$tmp/lean.log")"
  [ -s "$tmp/filesystemNamespaceContract.c" ] ||
    setup_error "the filesystem namespace contract driver produced no C output"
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
  bounded_build lake env leanc -o "$tmp/filesystemNamespaceContract" "$tmp/filesystemNamespaceContract.c" \
    -L .lake/build/lib -L leanin-core/.lake/build/lib "${archives[@]}" -luv \
    >"$tmp/link.log" 2>&1 ||
    setup_error "the filesystem namespace contract driver did not link" "$(tail -n 60 "$tmp/link.log")"
  [ -x "$tmp/filesystemNamespaceContract" ] ||
    setup_error "the filesystem namespace contract driver executable was not produced"
  driver_built=1
}

# --- BASE: isolated base archive observation ------------------------------------------------------

run_base() {
  local cmd
  for cmd in git tar grep; do
    command -v "$cmd" >/dev/null 2>&1 || setup_error "host prerequisite command is absent: $cmd"
  done
  git cat-file -e "${BASE_REVISION}^{commit}" 2>/dev/null ||
    setup_error "nominated base revision is absent: $BASE_REVISION"
  local base_src="$tmp/base-src"
  mkdir -p "$base_src" || setup_error "cannot create the base observation directory"
  git archive "$BASE_REVISION" | tar -x -C "$base_src" ||
    setup_error "could not extract the base revision archive"

  local -a absent_files=(
    LeanIn/FS/Namespace.lean
    tests/filesystem-namespace-contract.md
    tests/filesystem-namespace-contract.sh
    tests/filesystem-namespace-contract.lean
  )
  local files_absent=yes f
  for f in "${absent_files[@]}"; do
    if [ -e "$base_src/$f" ]; then files_absent=no; fi
  done

  local -a search_paths=("$base_src/LeanIn" "$base_src/leanin-core" "$base_src/lakefile.lean")
  if [ -e "$base_src/c" ]; then search_paths+=("$base_src/c"); fi
  [ -d "$base_src/LeanIn" ] && [ -d "$base_src/leanin-core" ] ||
    setup_error "detector-validity control: base extraction lacks LeanIn/leanin-core"

  # Narrowed boundary detector: the namespace module/namespace, DirEntry, native namespace wrapper symbols,
  # and declaration shapes of the public namespace functions (not a bare stdlib `readDir` call).
  local absence_re='(LeanIn\.FS\.Namespace|namespace[[:space:]]+LeanIn\.FS\.Namespace|DirEntry|np_file_(stat|dir_open|dir_next|dir_close|mkdir|unlink|rmdir|rename|link|symlink|readlink|realpath|chmod|sync_dir)|fileDirOpen|fileDirNext|fileDirClose|fileStat|(def|structure|inductive|partial[[:space:]]+def)[[:space:]]+([A-Za-z0-9_]*\.)?(stat|lstat|readDir|createDir|createDirAll|removeFile|removeDir|removeDirAll|rename|link|symlink|readLink|canonicalize|chmod|syncDir|copy)([^A-Za-z0-9_]|$))'
  local search_hits="$tmp/base-absence-search.txt"
  { grep -rnE -- "$absence_re" "${search_paths[@]}" 2>/dev/null || true; } >"$search_hits"
  local search_absent=no
  [ -s "$search_hits" ] || search_absent=yes

  # Detector-validity control, role 2: same file-existence and grep detector over the same extraction must
  # find existing P322 files/symbols and a staged synthetic namespace declaration hit.
  local control_ok=yes
  [ -f "$base_src/LeanIn/FS/File.lean" ] || control_ok=no
  [ -f "$base_src/LeanIn/FS/Error.lean" ] || control_ok=no
  [ -f "$base_src/LeanIn/FS/Bridge.lean" ] || control_ok=no
  [ -f "$base_src/leanin-core/c/file_core.c" ] || control_ok=no
  [ -f "$base_src/leanin-core/LeanInCore/Native/FileCore.lean" ] || control_ok=no
  [ -f "$base_src/tests/filesystem-file-contract.lean" ] || control_ok=no
  if [ "$control_ok" = yes ]; then
    grep -Fq 'np_file_open' "$base_src/leanin-core/c/file_core.c" || control_ok=no
    grep -Fq 'fileOpen' "$base_src/leanin-core/LeanInCore/Native/FileCore.lean" || control_ok=no
  fi
  mkdir -p "$tmp/synth-base"
  printf 'namespace LeanIn.FS\nstructure DirEntry where\n  name : String\ndef readDir (p : String) : String := p\n' \
    >"$tmp/synth-base/Namespace.lean"
  local synth_hits="$tmp/base-synth-search.txt"
  { grep -rnE -- "$absence_re" "$tmp/synth-base" 2>/dev/null || true; } >"$synth_hits"
  [ -s "$synth_hits" ] || control_ok=no
  if [ "$control_ok" != yes ]; then
    setup_error "detector-validity control did not find the pinned base files/symbols or the staged synthetic namespace hit" \
      "control: LeanIn/FS/{File,Error,Bridge}.lean, file_core.c np_file_open, FileCore.lean fileOpen, tests/filesystem-file-contract.lean, synthetic absence_re hit"
  fi

  # Equivalent-exposure search: narrow callable namespace surface under another name. The pre-existing
  # stdlib System.FilePath.readDir call at LeanIn/Exe/SelfStdioDriver.lean:269 is inspected and recorded as
  # non-namespace evidence; the detector matches namespace declarations/native wrapper names, not that call.
  local equiv_re='(readDirEntries|listDir|mkdirAll|mkdirP|hardLink|symlinkAt|unlinkAt|removeTree|removeRecursive|deleteTree|copyFile|readlink|realpath|sync_dir|dir_open|dir_next|dir_close|np_file_(stat|dir_open|dir_next|dir_close|mkdir|unlink|rmdir|rename|link|symlink|readlink|realpath|chmod|sync_dir)|fileDirOpen|fileStat|(def|structure|inductive|partial[[:space:]]+def)[[:space:]]+([A-Za-z0-9_]*\.)?(readDirEntries|listDir|mkdirAll|mkdirP|hardLink|symlinkAt|unlinkAt|removeTree|removeRecursive|deleteTree|copyFile)([^A-Za-z0-9_]|$))'
  local equiv_hits="$tmp/base-equiv-search.txt"
  { grep -rnE -- "$equiv_re" "${search_paths[@]}" 2>/dev/null || true; } >"$equiv_hits"
  local equiv_absent=no
  [ -s "$equiv_hits" ] || equiv_absent=yes

  # Equivalent-exposure detector control: the same grep over the same extraction must find P322 tokens.
  local equiv_control_re='(OpenOptions|readAt|np_file_open)'
  local equiv_control_hits="$tmp/base-equiv-control.txt"
  { grep -rnE -- "$equiv_control_re" "${search_paths[@]}" 2>/dev/null || true; } >"$equiv_control_hits"
  if [ ! -s "$equiv_control_hits" ]; then
    setup_error "equivalent-exposure detector control did not find P322 tokens OpenOptions|readAt|np_file_open on the base extraction"
  fi

  # Recorded inspected anchor: excluded as a stdlib System.FilePath.readDir call, not a namespace surface.
  if grep -q 'System.FilePath).readDir' "$base_src/LeanIn/Exe/SelfStdioDriver.lean" 2>/dev/null; then
    printf 'BASE excluded non-namespace anchor: LeanIn/Exe/SelfStdioDriver.lean:269 (stdlib System.FilePath.readDir call, not LeanIn.FS.Namespace)\n' >&2
  fi

  if [ "$files_absent" = no ] || [ "$search_absent" = no ] || [ "$equiv_absent" = no ]; then
    if [ -s "$search_hits" ]; then
      printf 'BASE absence search hits:\n' >&2
      head -n 20 "$search_hits" >&2
    fi
    if [ -s "$equiv_hits" ]; then
      printf 'BASE equivalent-exposure hits:\n' >&2
      head -n 20 "$equiv_hits" >&2
    fi
    printf 'record:filesystemnamespacebase|case=BASE|filesAbsent=%s|searchAbsent=%s|controlFiles=present|controlSearch=present|equivAbsent=%s\n' \
      "$files_absent" "$search_absent" "$equiv_absent"
    then_failed "BASE observed the intended filesystem namespace surface present on the nominated base"
  fi
  printf 'record:filesystemnamespacebase|case=BASE|filesAbsent=yes|searchAbsent=yes|controlFiles=present|controlSearch=present|equivAbsent=yes\n'
}

if [ "$scenario" = BASE ]; then
  run_base
  exit 0
fi

require_host_prerequisites() {
  local cmd
  for cmd in git tar mktemp cmp wc cat stat readlink timeout chmod ln mkdir rm cp dd tr; do
    command -v "$cmd" >/dev/null 2>&1 ||
      setup_error "host prerequisite command is absent: $cmd"
  done
  [ -d /proc/self/fd ] && [ -r /proc/self/fd ] ||
    setup_error "host prerequisite /proc/self/fd is absent or unreadable"
}

require_host_prerequisites

# --- NS1 ------------------------------------------------------------------------------------------

stage_ns1() {
  local work="$1"
  printf 'hello' >"$work/ns1_file"
  chmod 644 "$work/ns1_file"
  mkdir -p "$work/ns1_dir"
  ln -s ns1_file "$work/ns1_link"
  ln -s ns1_no_target "$work/ns1_dangle"
}

check_ns1() {
  local rec="$1" work="$2" einval enoent
  bound_field einval einval "$rec"
  bound_field enoent enoent "$rec"
  is_nat "$einval" && is_nat "$enoent" || setup_error "NS1: errno fields are not decimal"
  field_eq "$rec" statFile ok:meta
  field_eq "$rec" statFileType file
  field_eq "$rec" lstatTarget ok:meta
  field_eq "$rec" lstatTargetType file
  field_eq "$rec" statLink ok:meta
  field_eq "$rec" statLinkType file
  field_eq "$rec" metaFile ok:meta
  field_eq "$rec" metaFileType file
  field_eq "$rec" metaDir ok:meta
  field_eq "$rec" metaDirType directory
  field_eq "$rec" metaLink ok:meta
  field_eq "$rec" metaLinkType file
  field_eq "$rec" lstatLink ok:meta
  field_eq "$rec" lstatLinkType symlink
  field_eq "$rec" statDir ok:meta
  field_eq "$rec" statDirType directory
  field_eq "$rec" statRel ok:meta
  field_eq "$rec" statRelType file
  field_eq "$rec" lstatDangle ok:meta
  field_eq "$rec" lstatDangleType symlink

  # stat on symlink == lstat of target field by field
  field_eq "$rec" statLinkSize "$(field lstatTargetSize "$rec")"
  field_eq "$rec" statLinkMode "$(field lstatTargetMode "$rec")"
  field_eq "$rec" statLinkInode "$(field lstatTargetInode "$rec")"
  field_eq "$rec" statLinkDevice "$(field lstatTargetDevice "$rec")"
  field_eq "$rec" statLinkMsec "$(field lstatTargetMsec "$rec")"
  # metadata == stat/field-by-field for file, dir, symlink
  for k in Type Size Mode Inode Device Msec; do
    field_eq "$rec" "metaFile$k" "$(field "statFile$k" "$rec")"
    field_eq "$rec" "metaDir$k" "$(field "statDir$k" "$rec")"
    field_eq "$rec" "metaLink$k" "$(field "statLink$k" "$rec")"
  done
  field_eq "$rec" statRelSize "$(field statFileSize "$rec")"
  field_eq "$rec" statRelInode "$(field statFileInode "$rec")"

  # shell independent read-back
  local target_size target_mode target_inode link_inode
  target_size="$(wc -c <"$work/ns1_file" | tr -d ' ')"
  expect_eq "$(field statFileSize "$rec")" "$target_size" "statFileSize vs shell wc -c" "$rec"
  expect_eq "$(field statLinkSize "$rec")" "$target_size" "statLinkSize vs shell wc -c target" "$rec"
  target_mode="$(stat -c %a "$work/ns1_file" | tr -d ' ')"
  [ "$(($(field statLinkMode "$rec") & 511))" -eq "$((8#$target_mode))" ] ||
    then_failed "NS1 statLinkMode does not match shell stat -c %a of target ($target_mode) (record: [$rec])"
  mode_low_bits_eq_shell "$(field statFileMode "$rec")" "$work/ns1_file" ||
    then_failed "NS1 statFileMode does not match shell mode of ns1_file (record: [$rec])"
  target_inode="$(stat -c %i "$work/ns1_file" | tr -d ' ')"
  link_inode="$(stat -c %i "$work/ns1_link" | tr -d ' ')"
  expect_eq "$(field statLinkInode "$rec")" "$target_inode" "statLinkInode vs shell target inode" "$rec"
  expect_eq "$(field lstatLinkInode "$rec")" "$link_inode" "lstatLinkInode vs shell link inode" "$rec"
  [ "$link_inode" != "$target_inode" ] || then_failed "NS1 fixture control: link and target inodes coincide"
  local inz devz
  inz="$(field statLinkInode "$rec")"
  devz="$(field statLinkDevice "$rec")"
  [ "$inz" != 0 ] && [ "$devz" != 0 ] ||
    then_failed "NS1 statLink inode [$inz] or device [$devz] is zero (record: [$rec])"

  local v
  v="$(field statDangle "$rec")"
  expect_eq "$v" "err:os:${enoent}" "statDangle" "$rec"
  field_eq "$rec" statMissing "err:os:${enoent}"
  expect_contains "$(field statMissingMsg "$rec")" "stat:" "statMissingMsg" "$rec"
  field_eq "$rec" lstatMissing "err:os:${enoent}"
  expect_contains "$(field lstatMissingMsg "$rec")" "lstat:" "lstatMissingMsg" "$rec"
  field_eq "$rec" statNul "err:os:${einval}"
  expect_contains "$(field statNulMsg "$rec")" "stat:" "statNulMsg" "$rec"
  expect_contains "$(field statNulMsg "$rec")" "path_contains_a_NUL_byte" "statNulMsg" "$rec"
  field_eq "$rec" lstatNul "err:os:${einval}"
  expect_contains "$(field lstatNulMsg "$rec")" "lstat:" "lstatNulMsg" "$rec"
  expect_contains "$(field lstatNulMsg "$rec")" "path_contains_a_NUL_byte" "lstatNulMsg" "$rec"

  [ -f "$work/ns1_file" ] || then_failed "NS1 staged file is absent"
  [ -d "$work/ns1_dir" ] || then_failed "NS1 staged directory is absent"
  [ -L "$work/ns1_link" ] || then_failed "NS1 staged symlink is absent"
  [ -L "$work/ns1_dangle" ] || then_failed "NS1 staged dangling symlink is absent"
  [ ! -e "$work/ns1_missing" ] || then_failed "NS1 missing target unexpectedly exists"
}

# --- NS2 ------------------------------------------------------------------------------------------

stage_ns2() {
  local work="$1"
  mkdir -p "$work/ns2_dir/b_sub"
  printf 'file-content' >"$work/ns2_dir/a_file"
  ln -s a_file "$work/ns2_dir/c_link"
  mkdir -p "$work/ns2_empty"
  printf 'plain' >"$work/ns2_plain"
}

check_ns2() {
  local rec="$1" work="$2" enotdir enoent einval dtype
  bound_field enotdir enotdir "$rec"
  bound_field enoent enoent "$rec"
  bound_field einval einval "$rec"
  is_nat "$enotdir" && is_nat "$enoent" && is_nat "$einval" ||
    setup_error "NS2: errno fields are not decimal"
  field_eq "$rec" dirOutcome ok:directory
  field_eq "$rec" names a_file,b_sub,c_link
  field_eq "$rec" count 3
  field_eq "$rec" lstatA file
  field_eq "$rec" lstatB directory
  field_eq "$rec" lstatC symlink
  dtype="$(field dtypeKnown "$rec")"
  expect_bool "$dtype" "dtypeKnown" "$rec"
  if [ "$dtype" = yes ]; then
    field_eq "$rec" typeA some_file
    field_eq "$rec" typeB some_directory
    field_eq "$rec" typeC some_symlink
  else
    printf 'NS2 host limit: DirEntry.fileType is none (DT_UNKNOWN) on this scratch filesystem\n' >&2
    field_eq "$rec" typeA none
    field_eq "$rec" typeB none
    field_eq "$rec" typeC none
  fi
  field_eq "$rec" emptyOutcome ok:directory
  field_eq "$rec" emptyNames -
  field_eq "$rec" emptyCount 0
  field_eq "$rec" fileOutcome "err:os:${enotdir}"
  field_eq "$rec" missingOutcome "err:os:${enoent}"
  expect_contains "$(field missingMsg "$rec")" "readDir:" "missingMsg" "$rec"
  field_eq "$rec" nulOutcome "err:os:${einval}"
  expect_contains "$(field nulMsg "$rec")" "readDir:" "nulMsg" "$rec"
  expect_contains "$(field nulMsg "$rec")" "path_contains_a_NUL_byte" "nulMsg" "$rec"
  local fd_base fd_after fd_control fd_final
  bound_field fd_base fdBase "$rec"
  bound_field fd_after fdAfter "$rec"
  bound_field fd_control fdControl "$rec"
  bound_field fd_final fdFinal "$rec"
  is_nat "$fd_base" && is_nat "$fd_after" && is_nat "$fd_control" && is_nat "$fd_final" ||
    then_failed "NS2 fd fields are not decimal (record: [$rec])"
  [ "$fd_after" -eq "$fd_base" ] ||
    then_failed "NS2 fdAfter [$fd_after] differs from fdBase [$fd_base] (record: [$rec])"
  [ "$fd_control" -eq $((fd_base + 1)) ] ||
    then_failed "NS2 fdControl [$fd_control] is not fdBase+1; the unclosed-handle control was not seen (record: [$rec])"
  [ "$fd_final" -eq "$fd_base" ] ||
    then_failed "NS2 fdFinal [$fd_final] differs from fdBase [$fd_base] (record: [$rec])"
  [ -f "$work/ns2_dir/a_file" ] && [ -d "$work/ns2_dir/b_sub" ] && [ -L "$work/ns2_dir/c_link" ] ||
    then_failed "NS2 staged directory entries are not the expected kinds"
  [ -d "$work/ns2_empty" ] || then_failed "NS2 staged empty directory is absent"
  [ -f "$work/ns2_plain" ] || then_failed "NS2 staged regular file is absent"
}

# --- NS3 ------------------------------------------------------------------------------------------

stage_ns3() {
  local work="$1"
  mkdir -p "$work/ns3_exist" "$work/ns3_parent" "$work/ns3_symdir_target" "$work/ns3_rm_empty" \
    "$work/ns3_rm_nonempty" "$work/ns3_dir_rmfile"
  printf 'keep' >"$work/ns3_exist/keep"
  printf 'reg-data' >"$work/ns3_reg"
  printf 'leaf-data' >"$work/ns3_parent/leaf"
  printf 'symdir-sentinel' >"$work/ns3_symdir_target/sentinel"
  ln -s ns3_symdir_target "$work/ns3_symdir_link"
  printf 'remove-me' >"$work/ns3_rm_file"
  printf 'sym-sentinel' >"$work/ns3_symtarget"
  ln -s ns3_symtarget "$work/ns3_symlink"
  printf 'inner-keep' >"$work/ns3_rm_nonempty/inner"
  printf 'regular-keep' >"$work/ns3_rm_regular"
  printf 'dir-keep' >"$work/ns3_dir_rmfile/inner"
}

check_ns3() {
  local rec="$1" work="$2" eexist einval enoent enotdir enotempty eisdir
  bound_field eexist eexist "$rec"
  bound_field einval einval "$rec"
  bound_field enoent enoent "$rec"
  bound_field enotdir enotdir "$rec"
  bound_field enotempty enotempty "$rec"
  bound_field eisdir eisdir "$rec"
  is_nat "$eexist" && is_nat "$einval" && is_nat "$enoent" && is_nat "$enotdir" &&
    is_nat "$enotempty" && is_nat "$eisdir" || setup_error "NS3: errno fields are not decimal"

  field_eq "$rec" mkNew ok:unit
  field_eq "$rec" mkNewType directory
  local mode
  mode="$(field mkNewMode "$rec")"
  mode_bits_masked "$mode" $((8#750)) ||
    then_failed "NS3 mkNewMode [$mode] does not match 0o750 under umask (record: [$rec])"
  mode_low_bits_eq_shell "$mode" "$work/ns3_new" ||
    then_failed "NS3 mkNewMode [$mode] does not match shell stat mode of ns3_new (record: [$rec])"
  field_eq "$rec" mkExisting "err:os:${eexist}"
  field_eq "$rec" mkBad "err:os:${einval}"
  expect_contains "$(field mkBadMsg "$rec")" "createDir:" "mkBadMsg" "$rec"
  expect_contains "$(field mkBadMsg "$rec")" "above_0o7777" "mkBadMsg" "$rec"
  [ ! -e "$work/ns3_bad" ] || then_failed "NS3 invalid-mode createDir created the path"

  field_eq "$rec" mkAll ok:unit
  for x in A B C; do
    field_eq "$rec" "m${x}Type" directory
    mode="$(field "m${x}Mode" "$rec")"
    mode_bits_masked "$mode" $((8#750)) ||
      then_failed "NS3 m${x}Mode [$mode] does not match 0o750 under umask (record: [$rec])"
  done
  mode_low_bits_eq_shell "$(field mAMode "$rec")" "$work/ns3_a" ||
    then_failed "NS3 mAMode does not match shell mode (record: [$rec])"
  mode_low_bits_eq_shell "$(field mBMode "$rec")" "$work/ns3_a/ns3_b" ||
    then_failed "NS3 mBMode does not match shell mode (record: [$rec])"
  mode_low_bits_eq_shell "$(field mCMode "$rec")" "$work/ns3_a/ns3_b/ns3_c" ||
    then_failed "NS3 mCMode does not match shell mode (record: [$rec])"

  field_eq "$rec" mkAllExisting ok:unit
  printf 'keep' >"$tmp/exp"
  compare_with_control "$tmp/exp" "$work/ns3_exist/keep" "NS3 existing-dir sentinel"
  field_eq "$rec" mkAllFile "err:os:${eexist}"
  expect_contains "$(field mkAllFileMsg "$rec")" "createDirAll:_path_exists_and_is_not_a_directory" \
    "mkAllFileMsg" "$rec"
  field_eq "$rec" mkAllLeaf "err:os:${eexist}"
  expect_contains "$(field mkAllLeafMsg "$rec")" "createDirAll:_path_exists_and_is_not_a_directory" \
    "mkAllLeafMsg" "$rec"
  field_eq "$rec" mkAllThrough "err:os:${enotdir}"
  expect_contains "$(field mkAllThroughMsg "$rec")" "createDirAll:" "mkAllThroughMsg" "$rec"
  field_eq "$rec" mkAllSym "err:os:${eexist}"
  expect_contains "$(field mkAllSymMsg "$rec")" "createDirAll:_path_exists_and_is_not_a_directory" \
    "mkAllSymMsg" "$rec"
  field_eq "$rec" mkAllSymPrefix "err:os:${enotdir}"
  expect_contains "$(field mkAllSymPrefixMsg "$rec")" "createDirAll:_path_component_is_not_a_directory" \
    "mkAllSymPrefixMsg" "$rec"
  field_eq "$rec" mkAllEmpty "err:os:${einval}"
  field_eq "$rec" mkAllEmptyMsg createDirAll:_path_is_empty
  field_eq "$rec" mkAllRoot ok:unit

  field_eq "$rec" rmFile ok:unit
  [ ! -e "$work/ns3_rm_file" ] || then_failed "NS3 removeFile did not remove the file"
  field_eq "$rec" rmSym ok:unit
  [ ! -L "$work/ns3_symlink" ] || then_failed "NS3 removeFile did not remove the symlink"
  printf 'sym-sentinel' >"$tmp/exp"
  compare_with_control "$tmp/exp" "$work/ns3_symtarget" "NS3 symlink target preserved"
  field_eq "$rec" rmDirAsFile "err:os:${eisdir}"
  expect_contains "$(field rmDirAsFileMsg "$rec")" "removeFile:" "rmDirAsFileMsg" "$rec"
  [ -d "$work/ns3_dir_rmfile" ] || then_failed "NS3 removeFile removed a directory"
  printf 'dir-keep' >"$tmp/exp"
  compare_with_control "$tmp/exp" "$work/ns3_dir_rmfile/inner" "NS3 directory intact after removeFile"
  field_eq "$rec" rmEmpty ok:unit
  [ ! -e "$work/ns3_rm_empty" ] || then_failed "NS3 removeDir did not remove empty dir"
  field_eq "$rec" rmNonempty "err:os:${enotempty}"
  expect_contains "$(field rmNonemptyMsg "$rec")" "removeDir:" "rmNonemptyMsg" "$rec"
  printf 'inner-keep' >"$tmp/exp"
  compare_with_control "$tmp/exp" "$work/ns3_rm_nonempty/inner" "NS3 nonempty dir intact"
  field_eq "$rec" rmFileAsDir "err:os:${enotdir}"
  expect_contains "$(field rmFileAsDirMsg "$rec")" "removeDir:" "rmFileAsDirMsg" "$rec"
  printf 'regular-keep' >"$tmp/exp"
  compare_with_control "$tmp/exp" "$work/ns3_rm_regular" "NS3 regular file intact after removeDir"
  field_eq "$rec" rmMissing "err:os:${enoent}"
  expect_contains "$(field rmMissingMsg "$rec")" "removeFile:" "rmMissingMsg" "$rec"

  field_eq "$rec" nulCreateDir "err:os:${einval}"
  expect_contains "$(field nulCreateDirMsg "$rec")" "createDir:" "nulCreateDirMsg" "$rec"
  expect_contains "$(field nulCreateDirMsg "$rec")" "path_contains_a_NUL_byte" "nulCreateDirMsg" "$rec"
  field_eq "$rec" nulCreateDirAll "err:os:${einval}"
  expect_contains "$(field nulCreateDirAllMsg "$rec")" "createDirAll:" "nulCreateDirAllMsg" "$rec"
  expect_contains "$(field nulCreateDirAllMsg "$rec")" "path_contains_a_NUL_byte" "nulCreateDirAllMsg" "$rec"
  field_eq "$rec" nulRemoveFile "err:os:${einval}"
  expect_contains "$(field nulRemoveFileMsg "$rec")" "removeFile:" "nulRemoveFileMsg" "$rec"
  expect_contains "$(field nulRemoveFileMsg "$rec")" "path_contains_a_NUL_byte" "nulRemoveFileMsg" "$rec"
  field_eq "$rec" nulRemoveDir "err:os:${einval}"
  expect_contains "$(field nulRemoveDirMsg "$rec")" "removeDir:" "nulRemoveDirMsg" "$rec"
  expect_contains "$(field nulRemoveDirMsg "$rec")" "path_contains_a_NUL_byte" "nulRemoveDirMsg" "$rec"
}

# --- NS4 ------------------------------------------------------------------------------------------

stage_ns4() {
  local work="$1"
  mkdir -p "$work/ns4_outside/outside_dir" "$work/ns4_tree/d1/d2" "$work/ns4_nest" \
    "$work/ns4_fe/top"
  printf 'outside-dir-sentinel' >"$work/ns4_outside/outside_dir/sentinel"
  printf 'outside-file-sentinel' >"$work/ns4_outside/outside_file"
  printf 'deep' >"$work/ns4_tree/d1/d2/deep"
  printf 'file' >"$work/ns4_tree/file"
  ln -s ns4_no_target "$work/ns4_tree/dangle"
  ln -s "$work/ns4_outside/outside_file" "$work/ns4_tree/linkfile"
  ln -s "$work/ns4_outside/outside_dir" "$work/ns4_tree/linkdir"
  ln -s "$work/ns4_outside/outside_dir" "$work/ns4_toplink"
  ln -s "$work/ns4_outside/outside_dir" "$work/ns4_topslash"
  ln -s "$work/ns4_outside/outside_dir" "$work/ns4_nest/nestedlink"
  printf 'nest-file' >"$work/ns4_nest/file"
  ln -s ns4_no_target "$work/ns4_dangle"
  printf 'remove-no' >"$work/ns4_file"
  printf 'child-data' >"$work/ns4_fe/top/child"
  printf 'sibling-data' >"$work/ns4_fe/sibling"
}

check_ns4() {
  local rec="$1" work="$2" enotdir einval enoent
  bound_field enotdir enotdir "$rec"
  bound_field einval einval "$rec"
  bound_field enoent enoent "$rec"
  is_nat "$enotdir" && is_nat "$einval" && is_nat "$enoent" ||
    setup_error "NS4: errno fields are not decimal"
  field_eq "$rec" treeOutcome ok:unit
  field_eq "$rec" topLinkOutcome ok:unit
  field_eq "$rec" topSlashOutcome ok:unit
  field_eq "$rec" nestedOutcome ok:unit
  field_eq "$rec" dangleOutcome ok:unit
  field_eq "$rec" fileOutcome "err:os:${enotdir}"
  field_eq "$rec" fileMsg removeDirAll:_path_exists_and_is_not_a_directory
  field_eq "$rec" emptyOutcome "err:os:${einval}"
  field_eq "$rec" emptyMsg removeDirAll:_path_is_empty
  field_eq "$rec" rootOutcome "err:os:${einval}"
  field_eq "$rec" rootMsg removeDirAll:_refusing_to_remove_the_root_path
  field_eq "$rec" slash3Outcome "err:os:${einval}"
  field_eq "$rec" slash3Msg removeDirAll:_refusing_to_remove_the_root_path
  field_eq "$rec" missingOutcome "err:os:${enoent}"
  expect_contains "$(field missingMsg "$rec")" "removeDirAll:" "missingMsg" "$rec"
  field_eq "$rec" nulOutcome "err:os:${einval}"
  expect_contains "$(field nulMsg "$rec")" "removeDirAll:" "nulMsg" "$rec"
  expect_contains "$(field nulMsg "$rec")" "path_contains_a_NUL_byte" "nulMsg" "$rec"
  field_eq "$rec" feOutcome "err:os:${enoent}"
  expect_contains "$(field feMsg "$rec")" "removeDirAll:" "feMsg" "$rec"
  field_eq "$rec" feQueueAfter 0

  [ ! -e "$work/ns4_tree" ] || then_failed "NS4 removeDirAll left the tree present"
  [ ! -L "$work/ns4_toplink" ] && [ ! -e "$work/ns4_toplink" ] ||
    then_failed "NS4 top-level symlink was not unlinked"
  [ ! -L "$work/ns4_topslash" ] && [ ! -e "$work/ns4_topslash" ] ||
    then_failed "NS4 top-level symlink with trailing slash was not unlinked"
  [ ! -e "$work/ns4_nest" ] || then_failed "NS4 nested tree was not removed"
  [ ! -L "$work/ns4_dangle" ] && [ ! -e "$work/ns4_dangle" ] ||
    then_failed "NS4 top-level dangling symlink was not removed"
  printf 'outside-dir-sentinel' >"$tmp/exp"
  compare_with_control "$tmp/exp" "$work/ns4_outside/outside_dir/sentinel" "NS4 outside dir sentinel"
  printf 'outside-file-sentinel' >"$tmp/exp"
  compare_with_control "$tmp/exp" "$work/ns4_outside/outside_file" "NS4 outside file sentinel"
  [ -d "$work/ns4_outside/outside_dir" ] ||
    then_failed "NS4 outside directory was removed"
  [ -d "$work/ns4_outside" ] || then_failed "NS4 outside parent was removed"
  local resolved
  resolved="$(readlink -f "$work/ns4_outside/outside_dir")" || resolved=""
  [ -n "$resolved" ] && [ -d "$resolved" ] ||
    then_failed "NS4 outside directory no longer resolves via readlink -f"
  printf 'remove-no' >"$tmp/exp"
  compare_with_control "$tmp/exp" "$work/ns4_file" "NS4 regular file unchanged"
  [ -d "$work/ns4_fe/top" ] || then_failed "NS4 first-error parent directory was removed"
  [ ! -e "$work/ns4_fe/top/child" ] || then_failed "NS4 first-error child was not fixture-deleted"
  printf 'sibling-data' >"$tmp/exp"
  compare_with_control "$tmp/exp" "$work/ns4_fe/sibling" "NS4 first-error sibling intact"
}

# --- NS5 ------------------------------------------------------------------------------------------

stage_ns5() {
  local work="$1"
  printf 'move-me' >"$work/ns5_src"
  printf 'new-content' >"$work/ns5_ren_src"
  printf 'old-content' >"$work/ns5_ren_dst"
  printf 'keep-me' >"$work/ns5_ren_keep"
  printf 'link-data' >"$work/ns5_link_existing"
  printf 'exists2' >"$work/ns5_link_exists2"
  printf 'target-data' >"$work/ns5_target"
  printf 'chmod-me' >"$work/ns5_chmodfile"
  chmod 644 "$work/ns5_chmodfile"
  printf 'chmod-target' >"$work/ns5_chmod_target"
  chmod 644 "$work/ns5_chmod_target"
  ln -s ns5_chmod_target "$work/ns5_chmod_link"
  mkdir -p "$work/ns5_sync_dir" "$work/ns5_real/sub"
  printf 'canon-data' >"$work/ns5_real/sub/file"
  ln -s ns5_real/sub "$work/ns5_canon_link"
}

check_ns5() {
  local rec="$1" work="$2" enoent eexist einval enotdir
  bound_field enoent enoent "$rec"
  bound_field eexist eexist "$rec"
  bound_field einval einval "$rec"
  bound_field enotdir enotdir "$rec"
  is_nat "$enoent" && is_nat "$eexist" && is_nat "$einval" && is_nat "$enotdir" ||
    setup_error "NS5: errno fields are not decimal"

  field_eq "$rec" renameOutcome ok:unit
  [ ! -e "$work/ns5_src" ] || then_failed "NS5 rename left source present"
  printf 'move-me' >"$tmp/exp"
  compare_with_control "$tmp/exp" "$work/ns5_dst" "NS5 rename destination bytes"
  field_eq "$rec" renameOverOutcome ok:unit
  printf 'new-content' >"$tmp/exp"
  compare_with_control "$tmp/exp" "$work/ns5_ren_dst" "NS5 rename-over bytes"
  [ ! -e "$work/ns5_ren_src" ] || then_failed "NS5 rename-over left source present"
  field_eq "$rec" renameMissingOutcome "err:os:${enoent}"
  expect_contains "$(field renameMissingMsg "$rec")" "rename:" "renameMissingMsg" "$rec"
  printf 'keep-me' >"$tmp/exp"
  compare_with_control "$tmp/exp" "$work/ns5_ren_keep" "NS5 missing rename destination unchanged"

  field_eq "$rec" linkOutcome ok:unit
  local in1 in2 nlink
  in1="$(stat -c %i "$work/ns5_link_existing" | tr -d ' ')"
  in2="$(stat -c %i "$work/ns5_link_new" | tr -d ' ')"
  [ "$in1" = "$in2" ] || then_failed "NS5 hard link inodes differ: [$in1] vs [$in2]"
  nlink="$(stat -c %h "$work/ns5_link_existing" | tr -d ' ')"
  [ "$nlink" -eq 2 ] || then_failed "NS5 hard link nlink is [$nlink], expected 2"
  printf 'link-data' >"$tmp/exp"
  compare_with_control "$tmp/exp" "$work/ns5_link_existing" "NS5 hard link original content"
  compare_with_control "$tmp/exp" "$work/ns5_link_new" "NS5 hard link new content"
  field_eq "$rec" linkExistsOutcome "err:os:${eexist}"
  expect_contains "$(field linkExistsMsg "$rec")" "link:" "linkExistsMsg" "$rec"

  field_eq "$rec" symRelOutcome ok:unit
  field_eq "$rec" symAbsOutcome ok:unit
  field_eq "$rec" symDangleOutcome ok:unit
  expect_eq "$(readlink "$work/ns5_symrel")" "ns5_target" "NS5 symrel raw target" "$rec"
  expect_eq "$(readlink "$work/ns5_symabs")" "$work/ns5_target" "NS5 symabs raw target" "$rec"
  expect_eq "$(readlink "$work/ns5_symdangle")" "ns5_dangling_target" "NS5 symdangle raw target" "$rec"
  field_eq "$rec" readRelOutcome ok:ns5_target
  field_eq "$rec" readAbsOutcome "ok:$work/ns5_target"
  field_eq "$rec" readDangleOutcome ok:ns5_dangling_target
  field_eq "$rec" readRegularOutcome "err:os:${einval}"
  expect_contains "$(field readRegularMsg "$rec")" "readLink:" "readRegularMsg" "$rec"
  field_eq "$rec" readMissingOutcome "err:os:${enoent}"
  expect_contains "$(field readMissingMsg "$rec")" "readLink:" "readMissingMsg" "$rec"

  local expected_canon
  expected_canon="$(readlink -f "$work/ns5_canon_link/../sub/file")" ||
    then_failed "NS5 fixture canonical path cannot be resolved"
  field_eq "$rec" canonPath "$expected_canon"
  field_eq "$rec" canonOutcome "ok:$expected_canon"
  field_eq "$rec" canonMissingOutcome "err:os:${enoent}"
  expect_contains "$(field canonMissingMsg "$rec")" "canonicalize:" "canonMissingMsg" "$rec"

  field_eq "$rec" chmodOutcome ok:unit
  local cmode
  cmode="$(field chmodMode "$rec")"
  [ "$((cmode & 511))" -eq $((8#600)) ] ||
    then_failed "NS5 chmodMode [$cmode] does not have low bits 0600 (record: [$rec])"
  expect_eq "$(stat -c %a "$work/ns5_chmodfile" | tr -d ' ')" 600 "NS5 shell chmod mode" "$rec"
  field_eq "$rec" chmodLinkOutcome ok:unit
  local clmode
  clmode="$(field chmodLinkTargetMode "$rec")"
  [ "$((clmode & 511))" -eq $((8#640)) ] ||
    then_failed "NS5 chmodLinkTargetMode [$clmode] does not have low bits 0640 (record: [$rec])"
  expect_eq "$(stat -c %a "$work/ns5_chmod_target" | tr -d ' ')" 640 "NS5 shell chmod link target mode" "$rec"
  [ -L "$work/ns5_chmod_link" ] || then_failed "NS5 chmod replaced the symlink"
  field_eq "$rec" chmodBadOutcome "err:os:${einval}"
  expect_contains "$(field chmodBadMsg "$rec")" "chmod:" "chmodBadMsg" "$rec"
  expect_contains "$(field chmodBadMsg "$rec")" "above_0o7777" "chmodBadMsg" "$rec"
  expect_eq "$(stat -c %a "$work/ns5_chmodfile" | tr -d ' ')" 600 "NS5 chmod bad mode unchanged" "$rec"
  field_eq "$rec" chmodMissingOutcome "err:os:${enoent}"
  expect_contains "$(field chmodMissingMsg "$rec")" "chmod:" "chmodMissingMsg" "$rec"

  field_eq "$rec" syncDirOutcome ok:unit
  field_eq "$rec" syncFileOutcome "err:os:${enotdir}"
  expect_contains "$(field syncFileMsg "$rec")" "syncDir:" "syncFileMsg" "$rec"
  field_eq "$rec" syncMissingOutcome "err:os:${enoent}"
  expect_contains "$(field syncMissingMsg "$rec")" "syncDir:" "syncMissingMsg" "$rec"

  local k
  for k in nulRenameOld nulRenameNew nulLinkExisting nulLinkNew nulSymlinkLink; do
    field_eq "$rec" "${k}Outcome" "err:os:${einval}"
    expect_contains "$(field "${k}Msg" "$rec")" "path_contains_a_NUL_byte" "${k}Msg" "$rec"
  done
  field_eq "$rec" nulSymlinkTargetOutcome "err:os:${einval}"
  expect_contains "$(field nulSymlinkTargetMsg "$rec")" "target_contains_a_NUL_byte" \
    "nulSymlinkTargetMsg" "$rec"
  expect_contains "$(field nulRenameOldMsg "$rec")" "rename:" "nulRenameOldMsg" "$rec"
  expect_contains "$(field nulRenameNewMsg "$rec")" "rename:" "nulRenameNewMsg" "$rec"
  expect_contains "$(field nulLinkExistingMsg "$rec")" "link:" "nulLinkExistingMsg" "$rec"
  expect_contains "$(field nulLinkNewMsg "$rec")" "link:" "nulLinkNewMsg" "$rec"
  expect_contains "$(field nulSymlinkTargetMsg "$rec")" "symlink:" "nulSymlinkTargetMsg" "$rec"
  expect_contains "$(field nulSymlinkLinkMsg "$rec")" "symlink:" "nulSymlinkLinkMsg" "$rec"
  printf 'keep-me' >"$tmp/exp"
  compare_with_control "$tmp/exp" "$work/ns5_ren_keep" "NS5 ren_keep unchanged after NUL arms"
}

# --- NS6 ------------------------------------------------------------------------------------------

stage_ns6() {
  local work="$1"
  printf '' >"$work/ns6_s0"
  printf '\101' >"$work/ns6_s1"
  printf '\000\001\002\003\004\005' >"$work/ns6_s6"
  printf '\000A\000B\000C\000' >"$work/ns6_s7"
  printf '\000\001A\000\002B\000\003C\000\004D\000\005' >"$work/ns6_s14"
  local f
  for f in ns6_s0 ns6_s1 ns6_s6 ns6_s7 ns6_s14; do chmod 600 "$work/$f"; done
  printf '0123456789ABCDEF' >"$work/ns6_trunc"
  mkdir -p "$work/ns6_dstdir"
  local s
  for pair in "ns6_s0:0" "ns6_s1:1" "ns6_s6:6" "ns6_s7:7" "ns6_s14:14"; do
    s="$(wc -c <"$work/${pair%%:*}" | tr -d ' ')"
    [ "$s" -eq "${pair#*:}" ] ||
      setup_error "NS6: staged source ${pair%%:*} has size $s, expected ${pair#*:}"
  done
}

check_ns6() {
  local rec="$1" work="$2" einval enoent eisdir
  bound_field einval einval "$rec"
  bound_field enoent enoent "$rec"
  bound_field eisdir eisdir "$rec"
  is_nat "$einval" && is_nat "$enoent" && is_nat "$eisdir" ||
    setup_error "NS6: errno fields are not decimal"
  local size src dst got
  for size in 0 1 6 7 14; do
    src="$work/ns6_s$size"
    for kind in c7 cd; do
      got="$(field "${kind}_${size}" "$rec")"
      expect_eq "$got" "ok:$size" "${kind}_${size}" "$rec"
      dst="$work/ns6_${kind}_$size"
      [ -f "$dst" ] || then_failed "NS6 destination $dst is absent"
      expect_eq "$(wc -c <"$dst" | tr -d ' ')" "$size" "NS6 $kind destination size" "$rec"
      compare_with_control "$src" "$dst" "NS6 $kind $size"
    done
  done
  field_eq "$rec" c1_14 ok:14
  expect_eq "$(wc -c <"$work/ns6_c1_14" | tr -d ' ')" 14 "NS6 c1_14 size" "$rec"
  compare_with_control "$work/ns6_s14" "$work/ns6_c1_14" "NS6 c1_14"
  compare_with_control "$work/ns6_c7_14" "$work/ns6_cd_14" "NS6 c7 vs cd chunk-identical"
  compare_with_control "$work/ns6_c1_14" "$work/ns6_cd_14" "NS6 c1 vs cd chunk-identical"
  [ -f "$work/ns6_c7_0" ] && [ "$(wc -c <"$work/ns6_c7_0" | tr -d ' ')" -eq 0 ] ||
    then_failed "NS6 empty source destination is not an existing empty file"
  field_eq "$rec" truncOutcome ok:7
  expect_eq "$(wc -c <"$work/ns6_trunc" | tr -d ' ')" 7 "NS6 truncate destination size" "$rec"
  compare_with_control "$work/ns6_s7" "$work/ns6_trunc" "NS6 truncated destination bytes"
  field_eq "$rec" modeOutcome ok:7
  field_eq "$rec" modeDstType file
  local mdm
  mdm="$(field modeDstMode "$rec")"
  mode_bits_masked "$mdm" $((8#644)) ||
    then_failed "NS6 modeDstMode [$mdm] does not match 0o644 under umask (record: [$rec])"
  local sm dm
  sm="$(stat -c %a "$work/ns6_s7" | tr -d ' ')"
  dm="$(stat -c %a "$work/ns6_mode_dst" | tr -d ' ')"
  expect_eq "$sm" 600 "NS6 source mode" "$rec"
  expect_eq "$dm" 644 "NS6 destination mode (bytes-only)" "$rec"
  [ "$dm" != "$sm" ] || then_failed "NS6 copied source mode instead of bytes-only default"

  field_eq "$rec" chunkZero "err:os:${einval}"
  expect_contains "$(field chunkZeroMsg "$rec")" "copy:_chunk_must_be_in_1..2^31-1" "chunkZeroMsg" "$rec"
  field_eq "$rec" chunkHuge "err:os:${einval}"
  expect_contains "$(field chunkHugeMsg "$rec")" "copy:_chunk_must_be_in_1..2^31-1" "chunkHugeMsg" "$rec"
  [ ! -e "$work/ns6_bad0" ] || then_failed "NS6 chunk=0 created a destination"
  [ ! -e "$work/ns6_badbig" ] || then_failed "NS6 huge chunk created a destination"
  field_eq "$rec" nulSrc "err:os:${einval}"
  expect_contains "$(field nulSrcMsg "$rec")" "copy:_source_path_contains_a_NUL_byte" "nulSrcMsg" "$rec"
  field_eq "$rec" nulDst "err:os:${einval}"
  expect_contains "$(field nulDstMsg "$rec")" "copy:_destination_path_contains_a_NUL_byte" "nulDstMsg" "$rec"
  [ ! -e "$work/ns6_nulsrc_dst" ] || then_failed "NS6 NUL source created a destination"
  field_eq "$rec" chunkWins "err:os:${einval}"
  expect_contains "$(field chunkWinsMsg "$rec")" "copy:_chunk_must_be_in_1..2^31-1" "chunkWinsMsg" "$rec"
  field_eq "$rec" missingSrc "err:os:${enoent}"
  [ ! -e "$work/ns6_missing_dst" ] || then_failed "NS6 missing source created destination"
  field_eq "$rec" dstDir "err:os:${eisdir}"
  [ -d "$work/ns6_dstdir" ] || then_failed "NS6 destination directory was removed"
  set -- "$work/ns6_dstdir"/*
  [ ! -e "$1" ] || then_failed "NS6 destination directory is not empty"

  local fd_base fd_after fd_control fd_final
  bound_field fd_base fdBase "$rec"
  bound_field fd_after fdAfterRefuse "$rec"
  bound_field fd_control fdControl "$rec"
  bound_field fd_final fdFinal "$rec"
  is_nat "$fd_base" && is_nat "$fd_after" && is_nat "$fd_control" && is_nat "$fd_final" ||
    then_failed "NS6 fd fields are not decimal (record: [$rec])"
  [ "$fd_after" -eq "$fd_base" ] ||
    then_failed "NS6 fdAfterRefuse [$fd_after] differs from fdBase [$fd_base] (record: [$rec])"
  [ "$fd_control" -eq $((fd_base + 1)) ] ||
    then_failed "NS6 fdControl [$fd_control] is not fdBase+1 (record: [$rec])"
  [ "$fd_final" -eq "$fd_base" ] ||
    then_failed "NS6 fdFinal [$fd_final] differs from fdBase [$fd_base] (record: [$rec])"
  field_eq "$rec" closeErrorPrecedence unforced
  field_eq "$rec" midChunkIoError unforced
  field_eq "$rec" unforced unforced
}

# --- NS7 ------------------------------------------------------------------------------------------

stage_ns7() {
  local work="$1"
  printf 'present-data' >"$work/ns7_present"
  chmod 644 "$work/ns7_present"
  mkdir -p "$work/ns7_control_dir" "$work/ns7_rmdir_target" "$work/ns7_rdall"
  printf 'remove-me' >"$work/ns7_remove_target"
  printf 'rdall-child' >"$work/ns7_rdall/child"
  printf 'rename-src' >"$work/ns7_rename_src"
  printf 'abcdefgh' >"$work/ns7_mid_src"
}

check_ns7() {
  local rec="$1" work="$2" einval
  bound_field einval einval "$rec"
  is_nat "$einval" || setup_error "NS7: einval is not decimal"
  local -a keys=(
    nulStat nulLstat nulMeta nulReadDir nulCreateDir nulCreateDirAll nulRemoveFile nulRemoveDir
    nulRemoveDirAll nulRenameOld nulRenameNew nulLinkExisting nulLinkNew nulSymlinkTarget nulSymlinkLink
    nulReadLink nulCanonicalize nulChmod nulSyncDir nulCopySrc nulCopyDst
    badModeCreateDir badModeCreateDirAll badModeChmod emptyCreateDirAll emptyRemoveDirAll
    root1RemoveDirAll root2RemoveDirAll chunk0Copy chunkHugeCopy chunkWinsCopy
  )
  local -a prefixes=(
    stat: lstat: stat: readDir: createDir: createDirAll: removeFile: removeDir:
    removeDirAll: rename: rename: link: link: symlink: symlink:
    readLink: canonicalize: chmod: syncDir: copy: copy:
    createDir: createDirAll: chmod: createDirAll: removeDirAll:
    removeDirAll: removeDirAll: copy: copy: copy:
  )
  local -a needles=(
    path_contains_a_NUL_byte path_contains_a_NUL_byte path_contains_a_NUL_byte path_contains_a_NUL_byte
    path_contains_a_NUL_byte path_contains_a_NUL_byte path_contains_a_NUL_byte path_contains_a_NUL_byte
    path_contains_a_NUL_byte old_path_contains_a_NUL_byte new_path_contains_a_NUL_byte
    existing_path_contains_a_NUL_byte new_path_contains_a_NUL_byte target_contains_a_NUL_byte
    link_path_contains_a_NUL_byte path_contains_a_NUL_byte path_contains_a_NUL_byte path_contains_a_NUL_byte
    path_contains_a_NUL_byte source_path_contains_a_NUL_byte destination_path_contains_a_NUL_byte
    above_0o7777 above_0o7777 above_0o7777 path_is_empty path_is_empty
    refusing_to_remove_the_root_path refusing_to_remove_the_root_path
    chunk_must_be_in_1..2^31-1 chunk_must_be_in_1..2^31-1 chunk_must_be_in_1..2^31-1
  )
  local i key msg
  for ((i = 0; i < ${#keys[@]}; i++)); do
    key="${keys[$i]}"
    field_eq "$rec" "$key" "err:os:${einval}"
    msg="$(field "${key}Msg" "$rec")"
    expect_contains "$msg" "${prefixes[$i]}" "${key}Msg" "$rec"
    expect_contains "$msg" "${needles[$i]}" "${key}Msg" "$rec"
  done
  field_eq "$rec" localQueueAfter 0
  nats_equal "$rec" localFdBefore localFdAfter
  field_eq "$rec" posStat ok:meta

  local s
  for s in stopStat stopLstat stopMeta stopReadDir stopCreateDir stopCreateDirAll stopRemoveFile \
    stopRemoveDir stopRemoveDirAll stopRename stopLink stopSymlink stopReadLink stopCanonicalize \
    stopChmod stopSyncDir stopCopy; do
    field_eq "$rec" "$s" "$STOP_ERR"
  done
  field_eq "$rec" stopQueueAfter 0
  nats_equal "$rec" stopFdBefore stopFdAfter

  field_eq "$rec" midStopOutcome "$STOP_ERR"
  field_eq "$rec" midStopQueueAfter 0
  local mf mb ma md
  bound_field mb midStopFdBefore "$rec"
  bound_field ma midStopFdAfter "$rec"
  bound_field md copyStopFdDelta "$rec"
  is_nat "$mb" && is_nat "$ma" && is_nat "$md" || then_failed "NS7 mid-copy fd fields are not decimal"
  [ "$ma" -eq $((mb + 2)) ] ||
    then_failed "NS7 mid-copy stopping fdAfter [$ma] is not fdBefore+2 [$((mb + 2))] (record: [$rec])"
  expect_eq "$md" 2 "copyStopFdDelta" "$rec"

  printf 'present-data' >"$tmp/exp"
  compare_with_control "$tmp/exp" "$work/ns7_present" "NS7 present control"
  [ -d "$work/ns7_control_dir" ] || then_failed "NS7 control dir was removed"
  printf 'remove-me' >"$tmp/exp"
  compare_with_control "$tmp/exp" "$work/ns7_remove_target" "NS7 remove target intact"
  [ -d "$work/ns7_rmdir_target" ] || then_failed "NS7 rmdir target was removed"
  [ -d "$work/ns7_rdall" ] && [ -f "$work/ns7_rdall/child" ] ||
    then_failed "NS7 removeDirAll target was removed on stopping pool"
  printf 'rename-src' >"$tmp/exp"
  compare_with_control "$tmp/exp" "$work/ns7_rename_src" "NS7 rename source intact"
  local a
  for a in ns7_stop_dir ns7_stop_dirall ns7_link_new ns7_sym_new ns7_rename_dst ns7_rename_target \
    ns7_stop_copy_dst ns7_badmode_dir ns7_badmode_dirall ns7_copy_dst ns7_copy_dst0 ns7_copy_dstbig; do
    [ ! -e "$work/$a" ] || then_failed "NS7 refusal arm created path $a"
  done
  [ -f "$work/ns7_mid_dst" ] || then_failed "NS7 mid-copy stopping arm created no destination"
  expect_eq "$(wc -c <"$work/ns7_mid_dst" | tr -d ' ')" 0 "NS7 mid-copy destination size" "$rec"
}

# --- NS8 ------------------------------------------------------------------------------------------

stage_ns8() {
  local work="$1"
  mkdir -p "$work/ns8_pre_tree" "$work/ns8_mid/top" "$work/ns8_rm_test"
  printf 'pre-tree-file' >"$work/ns8_pre_tree/file"
  printf 'child-data' >"$work/ns8_mid/top/child"
  printf 'other-data' >"$work/ns8_mid/top/other"
  printf 'AAAABBBB' >"$work/ns8_src"
}

check_ns8() {
  local rec="$1" work="$2"
  field_eq "$rec" preCreateOutcome \
    "err:runtime:LeanIn.FS.createDirAll:_awaiting_computation_cancelled"
  field_eq "$rec" preCreateQueue 0
  field_eq "$rec" preRemoveOutcome \
    "err:runtime:LeanIn.FS.removeDirAll:_awaiting_computation_cancelled"
  field_eq "$rec" preRemoveQueue 0
  [ ! -e "$work/ns8_pre_dir" ] || then_failed "NS8 pre-cancelled createDirAll created its path"
  [ -d "$work/ns8_pre_tree" ] || then_failed "NS8 pre-cancelled removeDirAll removed its tree"

  field_eq "$rec" remMidQBefore 1
  field_eq "$rec" remMidQAfter 0
  field_eq "$rec" remMidCell unresolved
  [ -d "$work/ns8_mid/top" ] || then_failed "NS8 mid-tree removeDirAll removed the top directory"
  local n=0
  [ -e "$work/ns8_mid/top/child" ] && n=$((n + 1))
  [ -e "$work/ns8_mid/top/other" ] && n=$((n + 1))
  [ "$n" -eq 1 ] || then_failed "NS8 mid-tree removeDirAll: expected exactly one admitted unlink (remaining count $n)"

  field_eq "$rec" copyMidQBefore 1
  field_eq "$rec" copyMidQAfter 0
  field_eq "$rec" copyMidCell unresolved
  field_eq "$rec" copyMidFdDelta 2
  local cb ca
  bound_field cb copyMidFdBase "$rec"
  bound_field ca copyMidFdAfter "$rec"
  is_nat "$cb" && is_nat "$ca" || then_failed "NS8 copy fd fields are not decimal"
  [ "$ca" -eq $((cb + 2)) ] ||
    then_failed "NS8 copyMidFdAfter [$ca] is not copyMidFdBase+2 [$((cb + 2))] (record: [$rec])"
  [ -f "$work/ns8_copy_dst" ] || then_failed "NS8 cancelled copy left no partial destination"
  expect_eq "$(wc -c <"$work/ns8_copy_dst" | tr -d ' ')" 4 "NS8 copy partial destination size" "$rec"
  local prefix="$tmp/exp8prefix"
  printf 'AAAA' >"$prefix"
  compare_with_control "$prefix" "$work/ns8_copy_dst" "NS8 copy partial first chunk"
}

# --- NS9 ------------------------------------------------------------------------------------------

stage_ns9() {
  local work="$1"
  mkdir -p "$work/ns9_tree/sub" "$work/ns9_sync_dir" "$work/ns9_rmtree0/d" "$work/ns9_rmtree1/d"
  printf 'one' >"$work/ns9_tree/f1"
  ln -s f1 "$work/ns9_tree/lnk"
  printf 'copy-data' >"$work/ns9_copy_src"
  printf '0123456789' >"$work/ns9_con_a"
  printf 'abcdefghijkl' >"$work/ns9_con_b"
  printf 'rm0' >"$work/ns9_rmtree0/d/x"
  printf 'rm1' >"$work/ns9_rmtree1/d/x"
  printf 'present-data' >"$work/ns9_present"
}

check_ns9() {
  local rec="$1" work="$2"
  local fd_base fd_after fd_control fd_final
  bound_field fd_base fdBase "$rec"
  bound_field fd_after fdAfter "$rec"
  bound_field fd_control fdControl "$rec"
  bound_field fd_final fdFinal "$rec"
  is_nat "$fd_base" && is_nat "$fd_after" && is_nat "$fd_control" && is_nat "$fd_final" ||
    then_failed "NS9 fd fields are not decimal (record: [$rec])"
  [ "$fd_after" -eq "$fd_base" ] ||
    then_failed "NS9 fdAfter [$fd_after] differs from fdBase [$fd_base] (record: [$rec])"
  [ "$fd_control" -eq $((fd_base + 1)) ] ||
    then_failed "NS9 fdControl [$fd_control] is not fdBase+1 (record: [$rec])"
  [ "$fd_final" -eq "$fd_base" ] ||
    then_failed "NS9 fdFinal [$fd_final] differs from fdBase [$fd_base] (record: [$rec])"

  field_eq "$rec" cycStat ok:meta
  field_eq "$rec" cycLstat ok:meta
  field_eq "$rec" cycReadDir ok:directory
  field_eq "$rec" cycCopy0 ok:9
  field_eq "$rec" cycRm0 ok:unit
  field_eq "$rec" cycSync0 ok:unit
  field_eq "$rec" cycCopy1 ok:9
  field_eq "$rec" cycRm1 ok:unit
  field_eq "$rec" cycSync1 ok:unit
  compare_with_control "$work/ns9_copy_src" "$work/ns9_copy0" "NS9 cycle copy0"
  compare_with_control "$work/ns9_copy_src" "$work/ns9_copy1" "NS9 cycle copy1"
  [ ! -e "$work/ns9_rmtree0" ] || then_failed "NS9 removeDirAll cycle 0 left tree"
  [ ! -e "$work/ns9_rmtree1" ] || then_failed "NS9 removeDirAll cycle 1 left tree"

  field_eq "$rec" concCopyA ok:10
  field_eq "$rec" concCopyB ok:12
  compare_with_control "$work/ns9_con_a" "$work/ns9_dst_a" "NS9 concurrent copy A"
  compare_with_control "$work/ns9_con_b" "$work/ns9_dst_b" "NS9 concurrent copy B"
  field_eq "$rec" concDirA ok:unit
  field_eq "$rec" concDirB ok:unit
  [ -d "$work/ns9_conc_dir_a" ] && [ -d "$work/ns9_conc_dir_b" ] ||
    then_failed "NS9 concurrent createDir did not create both directories"
  field_eq "$rec" concStat ok:meta
  field_eq "$rec" concStatType file
  field_eq "$rec" concStatSize 3
  expect_eq "$(stat -c %s "$work/ns9_tree/f1" | tr -d ' ')" 3 "NS9 shell stat size of f1" "$rec"
  field_eq "$rec" concReadDir ok:directory
  field_eq "$rec" concReadNames f1,lnk,sub
  field_eq "$rec" concReadCount 3

  field_eq "$rec" stopOut "$STOP_ERR"
  field_eq "$rec" runOut ok:meta
  field_eq "$rec" runType file
  [ -d "$work/ns9_sync_dir" ] || then_failed "NS9 sync directory was removed"
  [ -f "$work/ns9_present" ] || then_failed "NS9 present file was removed"
  [ -L "$work/ns9_tree/lnk" ] || then_failed "NS9 staged symlink was removed"
}

# --- NS10 -----------------------------------------------------------------------------------------

stage_ns10() {
  local work="$1"
  printf 'present-data' >"$work/ns10_present"
  printf 'reg-data' >"$work/ns10_reg"
  mkdir -p "$work/ns10_exist" "$work/ns10_nonempty" "$work/ns10_dir_target" "$work/ns10_sync_dir" \
    "$work/ns10_copy_dst_dir"
  printf 'inner-keep' >"$work/ns10_nonempty/inner"
  printf 'dir-target-keep' >"$work/ns10_dir_target/inner"
  printf 'link-exists' >"$work/ns10_link_exists"
}

check_ns10() {
  local rec="$1" work="$2" name av i j
  local -a names=(einval eisdir ebadf eio enoent eexist enotdir enotempty eloop enametoolong)
  local -a vals=()
  for ((i = 0; i < ${#names[@]}; i++)); do
    name="${names[$i]}"
    bound_field av "$name" "$rec"
    is_nat "$av" || setup_error "NS10: accessor $name is not decimal"
    [ "$av" -gt 0 ] || setup_error "NS10: accessor $name is not positive ($av)"
    for ((j = 0; j < i; j++)); do
      [ "$av" -ne "${vals[$j]}" ] ||
        setup_error "NS10: accessor $name [$av] coincides with ${names[$j]} (${vals[$j]})"
    done
    vals+=("$av")
  done
  field_eq "$rec" positive ok:meta
  field_eq "$rec" positiveType file

  # bind expected outcomes against the accessor values read in the same record
  local acc_enoent acc_eexist acc_enotdir acc_enotempty acc_eisdir acc_einval
  acc_enoent="${vals[4]}"
  acc_eexist="${vals[5]}"
  acc_enotdir="${vals[6]}"
  acc_enotempty="${vals[7]}"
  acc_eisdir="${vals[1]}"
  acc_einval="${vals[0]}"

  for spec in \
    "statMissing:$acc_enoent:stat:" \
    "lstatMissing:$acc_enoent:lstat:" \
    "metaMissing:$acc_enoent:stat:" \
    "readDirFile:$acc_enotdir:readDir:" \
    "createDirExist:$acc_eexist:createDir:" \
    "createDirAllFile:$acc_eexist:createDirAll:" \
    "removeFileDir:$acc_eisdir:removeFile:" \
    "removeDirNonempty:$acc_enotempty:removeDir:" \
    "removeDirAllFile:$acc_enotdir:removeDirAll:" \
    "renameMissing:$acc_enoent:rename:" \
    "linkMissing:$acc_enoent:link:" \
    "symlinkExists:$acc_eexist:symlink:" \
    "readLinkFile:$acc_einval:readLink:" \
    "canonicalizeMissing:$acc_enoent:canonicalize:" \
    "chmodMissing:$acc_enoent:chmod:" \
    "syncDirFile:$acc_enotdir:syncDir:" \
    "localModeCreateDir:$acc_einval:createDir:" \
    "localChunkCopy:$acc_einval:copy:" \
    "localNulStat:$acc_einval:stat:" \
    "localNulCopySrc:$acc_einval:copy:" \
    "localEmptyRemoveDirAll:$acc_einval:removeDirAll:" \
    "localRootRemoveDirAll:$acc_einval:removeDirAll:"; do
    IFS=: read -r key acc prefix <<<"$spec"
    got="$(field "$key" "$rec")"
    expect_eq "$got" "err:os:${acc}" "$key vs accessor field" "$rec"
    expect_contains "$(field "${key}Msg" "$rec")" "$prefix" "${key}Msg" "$rec"
  done
  # copy is a composition over File.open: source/destination open failures retain the underlying File
  # operation context (observed delegation), while copy's own local refusals carry `copy:`.
  expect_eq "$(field copyMissingSrc "$rec")" "err:os:${acc_enoent}" \
    "copyMissingSrc vs accessor field" "$rec"
  expect_contains "$(field copyMissingSrcMsg "$rec")" "File.open:" "copyMissingSrcMsg" "$rec"
  expect_eq "$(field copyDstDir "$rec")" "err:os:${acc_eisdir}" \
    "copyDstDir vs accessor field" "$rec"
  expect_contains "$(field copyDstDirMsg "$rec")" "opened_path_is_a_directory" "copyDstDirMsg" "$rec"
  expect_contains "$(field localModeCreateDirMsg "$rec")" "above_0o7777" "localModeCreateDirMsg" "$rec"
  expect_contains "$(field localChunkCopyMsg "$rec")" "chunk_must_be_in_1..2^31-1" "localChunkCopyMsg" "$rec"
  expect_contains "$(field localNulStatMsg "$rec")" "path_contains_a_NUL_byte" "localNulStatMsg" "$rec"
  expect_contains "$(field localNulCopySrcMsg "$rec")" "source_path_contains_a_NUL_byte" \
    "localNulCopySrcMsg" "$rec"
  field_eq "$rec" localEmptyRemoveDirAllMsg removeDirAll:_path_is_empty
  field_eq "$rec" localRootRemoveDirAllMsg removeDirAll:_refusing_to_remove_the_root_path
  field_eq "$rec" localQueue 0
  field_eq "$rec" stopOutcome "$STOP_ERR"

  [ ! -e "$work/ns10_missing" ] || then_failed "NS10 staged missing path exists"
  [ ! -e "$work/ns10_badmode" ] || then_failed "NS10 local bad-mode createDir created path"
  [ ! -e "$work/ns10_badchunk_dst" ] || then_failed "NS10 local bad-chunk copy created destination"
  [ ! -e "$work/ns10_nul_dst" ] || then_failed "NS10 local NUL copy created destination"
  [ ! -e "$work/ns10_copy_missing_dst" ] || then_failed "NS10 missing-source copy created destination"
  [ -d "$work/ns10_copy_dst_dir" ] || then_failed "NS10 destination directory was removed"
  set -- "$work/ns10_copy_dst_dir"/*
  [ ! -e "$1" ] || then_failed "NS10 destination directory is not empty"
  printf 'dir-target-keep' >"$tmp/exp"
  compare_with_control "$tmp/exp" "$work/ns10_dir_target/inner" "NS10 dir target intact"
  printf 'inner-keep' >"$tmp/exp"
  compare_with_control "$tmp/exp" "$work/ns10_nonempty/inner" "NS10 nonempty dir intact"
}

# --- dispatch -------------------------------------------------------------------------------------

run_and_check() {
  local case_id="$1" check_fn="$2" stage_fn="$3"
  shift 3
  local work="$tmp/work"
  mkdir -p "$work" || setup_error "cannot create the scratch directory"
  "$stage_fn" "$work"
  local -a keys=("$@")
  local prefix="record:filesystemnamespace|case=${case_id}|"
  build_driver
  local out="$tmp/${case_id}.out" err="$tmp/${case_id}.err" status=0
  (cd "$work" && timeout "$run_watchdog" "$tmp/filesystemNamespaceContract" "$case_id" "$work") \
    >"$out" 2>"$err" || status=$?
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
NS1)
  run_and_check NS1 check_ns1 stage_ns1 einval enoent statFile statFileType statFileSize statFileMode \
    statFileInode statFileDevice statFileMsec lstatTarget lstatTargetType lstatTargetSize lstatTargetMode \
    lstatTargetInode lstatTargetDevice lstatTargetMsec statLink statLinkType statLinkSize statLinkMode \
    statLinkInode statLinkDevice statLinkMsec lstatLink lstatLinkType lstatLinkInode metaFile metaFileType \
    metaFileSize metaFileMode metaFileInode metaFileDevice metaFileMsec metaDir metaDirType metaDirSize \
    metaDirMode metaDirInode metaDirDevice metaDirMsec metaLink metaLinkType metaLinkSize metaLinkMode \
    metaLinkInode metaLinkDevice metaLinkMsec statDir statDirType statDirSize statDirMode statDirInode \
    statDirDevice statDirMsec statRel statRelType statRelSize statRelInode statDangle lstatDangle \
    lstatDangleType statMissing statMissingMsg lstatMissing lstatMissingMsg statNul statNulMsg lstatNul \
    lstatNulMsg done
  ;;
NS2)
  run_and_check NS2 check_ns2 stage_ns2 enotdir enoent einval dirOutcome names count typeA typeB typeC \
    lstatA lstatB lstatC dtypeKnown emptyOutcome emptyNames emptyCount fileOutcome missingOutcome \
    missingMsg nulOutcome nulMsg fdBase fdAfter fdControl fdFinal done
  ;;
NS3)
  run_and_check NS3 check_ns3 stage_ns3 eexist einval enoent enotdir enotempty eisdir mkNew mkNewType \
    mkNewMode mkExisting mkBad mkBadMsg mkAll mAType mAMode mBType mBMode mCType mCMode mkAllExisting \
    mkAllFile mkAllFileMsg mkAllLeaf mkAllLeafMsg mkAllThrough mkAllThroughMsg mkAllSym mkAllSymMsg mkAllSymPrefix \
    mkAllSymPrefixMsg mkAllEmpty mkAllEmptyMsg mkAllRoot rmFile rmSym rmDirAsFile rmDirAsFileMsg rmEmpty \
    rmNonempty rmNonemptyMsg rmFileAsDir rmFileAsDirMsg rmMissing rmMissingMsg nulCreateDir \
    nulCreateDirMsg nulCreateDirAll nulCreateDirAllMsg nulRemoveFile nulRemoveFileMsg nulRemoveDir \
    nulRemoveDirMsg done
  ;;
NS4)
  run_and_check NS4 check_ns4 stage_ns4 enotdir einval enoent treeOutcome topLinkOutcome topSlashOutcome \
    nestedOutcome dangleOutcome fileOutcome fileMsg emptyOutcome emptyMsg rootOutcome rootMsg \
    slash3Outcome slash3Msg missingOutcome missingMsg nulOutcome nulMsg feOutcome feMsg feQueueAfter done
  ;;
NS5)
  run_and_check NS5 check_ns5 stage_ns5 enoent eexist einval enotdir renameOutcome renameOverOutcome \
    renameMissingOutcome renameMissingMsg linkOutcome linkExistsOutcome linkExistsMsg symRelOutcome \
    symAbsOutcome symDangleOutcome readRelOutcome readAbsOutcome readDangleOutcome readRegularOutcome \
    readRegularMsg readMissingOutcome readMissingMsg canonOutcome canonPath canonMissingOutcome \
    canonMissingMsg chmodOutcome chmodMode chmodLinkOutcome chmodLinkTargetMode chmodBadOutcome \
    chmodBadMsg chmodMissingOutcome chmodMissingMsg syncDirOutcome syncFileOutcome syncFileMsg \
    syncMissingOutcome syncMissingMsg nulRenameOldOutcome nulRenameOldMsg nulRenameNewOutcome \
    nulRenameNewMsg nulLinkExistingOutcome nulLinkExistingMsg nulLinkNewOutcome nulLinkNewMsg \
    nulSymlinkTargetOutcome nulSymlinkTargetMsg nulSymlinkLinkOutcome nulSymlinkLinkMsg done
  ;;
NS6)
  run_and_check NS6 check_ns6 stage_ns6 einval enoent eisdir c7_0 c7_1 c7_6 c7_7 c7_14 cd_0 cd_1 cd_6 \
    cd_7 cd_14 c1_14 truncOutcome modeOutcome modeDstType modeDstMode chunkZero chunkZeroMsg chunkHuge \
    chunkHugeMsg nulSrc nulSrcMsg nulDst nulDstMsg chunkWins chunkWinsMsg missingSrc missingSrcMsg \
    dstDir dstDirMsg fdBase fdAfterRefuse fdControl fdFinal closeErrorPrecedence midChunkIoError unforced \
    done
  ;;
NS7)
  run_and_check NS7 check_ns7 stage_ns7 einval \
    nulStat nulStatMsg nulLstat nulLstatMsg nulMeta nulMetaMsg nulReadDir nulReadDirMsg \
    nulCreateDir nulCreateDirMsg nulCreateDirAll nulCreateDirAllMsg nulRemoveFile nulRemoveFileMsg \
    nulRemoveDir nulRemoveDirMsg nulRemoveDirAll nulRemoveDirAllMsg nulRenameOld nulRenameOldMsg \
    nulRenameNew nulRenameNewMsg nulLinkExisting nulLinkExistingMsg nulLinkNew nulLinkNewMsg \
    nulSymlinkTarget nulSymlinkTargetMsg nulSymlinkLink nulSymlinkLinkMsg nulReadLink nulReadLinkMsg \
    nulCanonicalize nulCanonicalizeMsg nulChmod nulChmodMsg nulSyncDir nulSyncDirMsg nulCopySrc \
    nulCopySrcMsg nulCopyDst nulCopyDstMsg badModeCreateDir badModeCreateDirMsg badModeCreateDirAll \
    badModeCreateDirAllMsg badModeChmod badModeChmodMsg emptyCreateDirAll emptyCreateDirAllMsg \
    emptyRemoveDirAll emptyRemoveDirAllMsg root1RemoveDirAll root1RemoveDirAllMsg root2RemoveDirAll \
    root2RemoveDirAllMsg chunk0Copy chunk0CopyMsg chunkHugeCopy chunkHugeCopyMsg chunkWinsCopy \
    chunkWinsCopyMsg localQueueAfter localFdBefore localFdAfter posStat stopStat stopLstat stopMeta \
    stopReadDir stopCreateDir stopCreateDirAll stopRemoveFile stopRemoveDir stopRemoveDirAll stopRename \
    stopLink stopSymlink stopReadLink stopCanonicalize stopChmod stopSyncDir stopCopy stopQueueAfter \
    stopFdBefore stopFdAfter midStopOutcome midStopQueueAfter midStopFdBefore midStopFdAfter \
    copyStopFdDelta done
  ;;
NS8)
  run_and_check NS8 check_ns8 stage_ns8 preCreateOutcome preCreateQueue preRemoveOutcome preRemoveQueue \
    remMidQBefore remMidQAfter remMidCell copyMidQBefore copyMidQAfter copyMidCell copyMidFdBase \
    copyMidFdAfter copyMidFdDelta done
  ;;
NS9)
  run_and_check NS9 check_ns9 stage_ns9 fdBase fdAfter fdControl fdFinal cycStat cycLstat cycReadDir \
    cycCopy0 cycRm0 cycSync0 cycCopy1 cycRm1 cycSync1 concCopyA concCopyB concDirA concDirB concStat \
    concStatType concStatSize concReadDir concReadNames concReadCount stopOut runOut runType done
  ;;
NS10)
  run_and_check NS10 check_ns10 stage_ns10 einval eisdir ebadf eio enoent eexist enotdir enotempty eloop \
    enametoolong positive positiveType statMissing statMissingMsg lstatMissing lstatMissingMsg metaMissing \
    metaMissingMsg readDirFile readDirFileMsg createDirExist createDirExistMsg createDirAllFile \
    createDirAllFileMsg removeFileDir removeFileDirMsg removeDirNonempty removeDirNonemptyMsg \
    removeDirAllFile removeDirAllFileMsg renameMissing renameMissingMsg linkMissing linkMissingMsg \
    symlinkExists symlinkExistsMsg readLinkFile readLinkFileMsg canonicalizeMissing \
    canonicalizeMissingMsg chmodMissing chmodMissingMsg syncDirFile syncDirFileMsg copyMissingSrc \
    copyMissingSrcMsg copyDstDir copyDstDirMsg localModeCreateDir localModeCreateDirMsg localChunkCopy \
    localChunkCopyMsg localNulStat localNulStatMsg localNulCopySrc localNulCopySrcMsg \
    localEmptyRemoveDirAll localEmptyRemoveDirAllMsg localRootRemoveDirAll localRootRemoveDirAllMsg \
    localQueue stopOutcome done
  ;;
esac
