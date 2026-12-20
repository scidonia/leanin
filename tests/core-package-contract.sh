#!/usr/bin/env bash
#
# Core and proof package contract checks. See tests/core-package-contract.md.
#
# Select one scenario, from the repository root:
#
#   nix develop -c bash tests/core-package-contract.sh CP1
#   nix develop -c bash tests/core-package-contract.sh CP2
#   nix develop -c bash tests/core-package-contract.sh CP3
#   nix develop -c bash tests/core-package-contract.sh CP4
#   nix develop -c bash tests/core-package-contract.sh CP5
#   nix develop -c bash tests/core-package-contract.sh base
#   nix develop -c bash tests/core-package-contract.sh base --base-root /absolute/path/to/isolated/base/archive
#
# CP1 checks the root require/manifest graph and clean-copy root builds. CP2 checks the standalone
# dependency-light leanin-core package and its build. CP3 checks the separate leanin-core-proofs
# package, its core-only dependency and concrete sync_core payload. CP4 checks the RuntimeContract
# split migration paths/namespaces and absence of shims. CP5 checks the trace-driver path migration.
# `base` reports the absence observation on an isolated archive of
# 9c87618209d35921148e57cb36ec710165b488b9.
#
# Every scratch file lives under `mktemp -d` outside the repository and is removed on exit. No
# tracked file is written; no network service, language model, live clock or entropy is reached.
# Exit 0: every relation of the selected scenario holds; exit 1: the selected scenario's own
# relation failed on real files/artifacts; exit 2: setup, build, malformed/missing/repeated record,
# watchdog or same-invocation control failure; exit 3: base absence observation complete with the
# three named role records.

set -uo pipefail

setup_error() {
  printf 'core-package-contract: SETUP ERROR: %s\n' "$1" >&2
  shift
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 2
}

assertion_failed() {
  printf 'core-package-contract: %s assertion failed: %s\n' "$scenario" "$1" >&2
  shift
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 1
}

script_abs="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)/$(basename "${BASH_SOURCE[0]}")" ||
  setup_error "cannot resolve the script path"
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)" ||
  setup_error "cannot locate the repository root"
cd "$repo_root" || setup_error "cannot enter $repo_root"

readonly base_commit="9c87618209d35921148e57cb36ec710165b488b9"
readonly watchdog="${LEANIN_CORE_PACKAGE_WATCHDOG:-300}"
readonly build_watchdog="${LEANIN_CORE_PACKAGE_BUILD_WATCHDOG:-1800}"

readonly core_lakefile_rel="leanin-core/lakefile.lean"
readonly core_manifest_rel="leanin-core/lake-manifest.json"
readonly core_toolchain_rel="leanin-core/lean-toolchain"
readonly core_root_rel="leanin-core/LeanInCore.lean"
readonly core_model_rel="leanin-core/LeanInCore/Model/RuntimeContract.lean"
readonly proofs_lakefile_rel="leanin-core-proofs/lakefile.lean"
readonly proofs_manifest_rel="leanin-core-proofs/lake-manifest.json"
readonly proofs_toolchain_rel="leanin-core-proofs/lean-toolchain"
readonly proofs_root_rel="leanin-core-proofs/LeanInCoreProofs.lean"
readonly proofs_model_rel="leanin-core-proofs/LeanInCoreProofs/Model/SyncCoreConcrete.lean"
readonly old_model_rel="LeanIn/Model/RuntimeContract.lean"
readonly event_loop_rel="LeanIn/Model/EventLoopSeam.lean"
readonly channel_driver_rel="leanin-core-proofs/C/sync-core-channel-trace-driver.c"
readonly semaphore_driver_rel="leanin-core-proofs/C/sync-core-semaphore-waiter-trace-driver.c"

scenario="${1:-}"
shift || true
base_root=""
while [ "$#" -gt 0 ]; do
  case "$1" in
  --base-root)
    shift
    [ "$#" -gt 0 ] || setup_error "--base-root requires an absolute archive path"
    base_root="$1"
    ;;
  *)
    setup_error "unexpected argument: $1"
    ;;
  esac
  shift
done

case "$scenario" in
CP1 | CP2 | CP3 | CP4 | CP5 | base) ;;
*) setup_error "usage: nix develop -c bash tests/core-package-contract.sh CP1|CP2|CP3|CP4|CP5|base [--base-root <absolute path>]" ;;
esac

if [ "$scenario" != "base" ] && [ -n "$base_root" ]; then
  setup_error "--base-root is accepted only with the base selector"
fi

# CP4, CP5 and base run their whole scenario path under the watchdog; CP1-CP3 bound each build
# individually under the larger build watchdog.
if [ "${LEANIN_CORE_PACKAGE_WATCHDOG_INNER:-0}" != "1" ]; then
  watchdog_path=0
  case "$scenario" in
  CP4 | CP5 | base) watchdog_path=1 ;;
  esac
  if [ "$watchdog_path" -eq 1 ]; then
    if [ "$scenario" = "base" ] && [ -n "$base_root" ]; then
      LEANIN_CORE_PACKAGE_WATCHDOG_INNER=1 timeout "$watchdog" bash "$script_abs" \
        "$scenario" --base-root "$base_root"
    else
      LEANIN_CORE_PACKAGE_WATCHDOG_INNER=1 timeout "$watchdog" bash "$script_abs" "$scenario"
    fi
    wd_rc=$?
    if [ "$wd_rc" -eq 124 ]; then
      setup_error "$scenario exceeded its watchdog ($watchdog s)"
    fi
    exit "$wd_rc"
  fi
fi

command -v python3 >/dev/null 2>&1 || setup_error "python3 is not on PATH"

tmp="$(mktemp -d)" || setup_error "cannot create a temporary directory"
tmp_real="$(cd "$tmp" && pwd -P)" || setup_error "cannot resolve the temporary directory"
repo_real="$(cd "$repo_root" && pwd -P)" || setup_error "cannot resolve the repository root"
case "$tmp_real" in
"$repo_real" | "$repo_real"/*) setup_error "temporary directory lies inside the repository: $tmp" ;;
esac
trap 'rm -rf "$tmp"' EXIT

# =====================================================================================================
# Record parsing, field binding and shared helpers
# =====================================================================================================

field() {
  # field <record> <key> — the single nonempty `key=value` member of a `|`-separated record.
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

validate_record_line() {
  # validate_record_line <line> <tag> <outlog> — 0 well formed; 1 malformed.
  local line="$1" tag="$2" log="$3"
  local -a parts=()
  local tok key val last
  local -A seen=()
  IFS='|' read -r -a parts <<<"$line"
  [ "${#parts[@]}" -ge 2 ] || {
    printf 'record has fewer than two members: [%s]\n' "$line" >>"$log"
    return 1
  }
  [ "${parts[0]}" = "$tag" ] || {
    printf 'record tag %s expected %s\n' "${parts[0]}" "$tag" >>"$log"
    return 1
  }
  last="${parts[${#parts[@]}-1]}"
  [ "$last" = "done=1" ] || {
    printf 'record does not end |done=1: [%s]\n' "$line" >>"$log"
    return 1
  }
  local i=1
  while [ "$i" -lt "${#parts[@]}" ]; do
    tok="${parts[$i]}"
    case "$tok" in
    *=*) ;;
    *)
      printf 'record member lacks key=value: %s\n' "$tok" >>"$log"
      return 1
      ;;
    esac
    key="${tok%%=*}"
    val="${tok#*=}"
    case "$key" in
    "" | *[!A-Za-z0-9_]*)
      printf 'record key is malformed: %s\n' "$key" >>"$log"
      return 1
      ;;
    esac
    if [ -n "${seen[$key]+x}" ]; then
      printf 'record key is repeated: %s\n' "$key" >>"$log"
      return 1
    fi
    seen["$key"]=1
    [ -n "$val" ] || {
      printf 'record value is empty for key: %s\n' "$key" >>"$log"
      return 1
    }
    i=$((i + 1))
  done
  [ "${seen[done]+x}" = "x" ] || {
    printf 'record lacks done=1\n' >>"$log"
    return 1
  }
  return 0
}

emit_record_from_facts() {
  # emit_record_from_facts <tag> <facts-file> [extra-key=value ...]
  local tag="$1" facts="$2"
  shift 2
  local log="$tmp/emit-$tag.log"
  : >"$log"
  local rec="$tag" line key kv
  local -A seen=()
  [ -f "$facts" ] || setup_error "$tag facts file is missing: $facts"
  for kv in "$@"; do
    case "$kv" in
    *=*) ;;
    *) setup_error "$tag extra record member lacks key=value: $kv" ;;
    esac
    key="${kv%%=*}"
    if [ -n "${seen[$key]+x}" ]; then
      setup_error "$tag record field is repeated: $key"
    fi
    seen["$key"]=1
    rec="$rec|$kv"
  done
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    case "$line" in
    *=*) ;;
    *) setup_error "$tag detector emitted a malformed fact line: $line" ;;
    esac
    key="${line%%=*}"
    if [ -n "${seen[$key]+x}" ]; then
      setup_error "$tag detector emitted a repeated field: $key"
    fi
    seen["$key"]=1
    rec="$rec|$line"
  done <"$facts"
  rec="$rec|done=1"
  validate_record_line "$rec" "$tag" "$log" ||
    setup_error "$tag record is malformed" "$(cat "$log")"
  printf '%s\n' "$rec"
}

fact_of_file() {
  # fact_of_file <facts-file> <key> — print value or return 1.
  local file="$1" key="$2" line
  line="$(grep "^${key}=" "$file" 2>/dev/null | head -n 1)" || return 1
  [ -n "$line" ] || return 1
  printf '%s' "${line#*=}"
}

expect_fact() {
  # expect_fact <label> <facts-file> <key> <want>
  local label="$1" file="$2" key="$3" want="$4" got
  got="$(fact_of_file "$file" "$key")" ||
    setup_error "$label facts lack field $key"
  if [ "$got" != "$want" ]; then
    setup_error "$label field $key=$got expected $want"
  fi
}

copy_tree_no_lake() {
  # copy_tree_no_lake <source-dir> <dest-dir> — copy source tree excluding its top-level .lake.
  local src="$1" dst="$2"
  mkdir -p "$dst" || setup_error "cannot create copy destination: $dst"
  if ! ( cd "$src" && tar --exclude='./.lake' --exclude='./.lake/*' -cf - . ) | tar -xf - -C "$dst"; then
    setup_error "cannot copy source tree without .lake: $src"
  fi
  [ ! -e "$dst/.lake" ] || setup_error "copy unexpectedly contains .lake: $dst/.lake"
}

tree_manifest() {
  # tree_manifest <dir> — hash every regular file under dir with relative paths, sorted.
  ( cd "$1" && find . -type f -print0 | LC_ALL=C sort -z | xargs -0 -r sha256sum )
}

tree_unchanged() {
  # tree_unchanged <before-manifest> <after-manifest> — 0 when the two tree manifests match.
  cmp -s "$1" "$2"
}

proofs_lake_artifact() {
  # proofs_lake_artifact <root> — print the proof-package .lake path when it exists.
  local root="$1"
  if [ -e "$root/leanin-core-proofs/.lake" ]; then
    printf '%s' "$root/leanin-core-proofs/.lake"
  fi
}

proof_olean_artifact() {
  # proof_olean_artifact <root> — print the first LeanInCoreProofs .olean path under root, if any.
  local root="$1"
  find "$root" -name '*.olean' 2>/dev/null | grep -E 'LeanInCoreProofs' | head -n 1 || true
}

sealean_artifact() {
  # sealean_artifact <root> — print the first Sealean-named path under root, if any.
  local root="$1"
  find "$root" -iname '*sealean*' 2>/dev/null | head -n 1 || true
}

bounded_build() {
  # bounded_build <log> <cwd> <lake-args...>
  local log="$1" cwd="$2"
  shift 2
  local rc=0
  ( cd "$cwd" && timeout "$build_watchdog" lake "$@" ) >"$log" 2>&1 || rc=$?
  if [ "$rc" -eq 124 ]; then
    setup_error "lake $* in $cwd exceeded its watchdog ($build_watchdog s)" "$(tail -n 20 "$log")"
  fi
  if [ "$rc" -ne 0 ]; then
    setup_error "lake $* in $cwd failed (exit $rc)" "$(tail -n 40 "$log")"
  fi
}

control_cp1_artifacts() {
  # control_cp1_artifacts <workdir> — positive/near-miss controls for the CP1 artifact and tree detectors.
  local work="$1"
  mkdir -p "$work" || setup_error "cannot create CP1 artifact control directory"
  local positive="$work/positive"
  mkdir -p "$positive/.lake/build/lib/lean/LeanInCore" "$positive/leanin-core-proofs" ||
    setup_error "cannot create CP1 artifact positive control image"
  printf 'olean\n' >"$positive/.lake/build/lib/lean/LeanInCore/LeanIn.olean" ||
    setup_error "cannot write CP1 artifact control olean"
  printf 'import Lake\n' >"$positive/leanin-core-proofs/lakefile.lean" ||
    setup_error "cannot write CP1 artifact control proof lakefile"
  local hit=""
  hit="$(proofs_lake_artifact "$positive")"
  [ -z "$hit" ] || setup_error "proofs-.lake detector rejected a clean CP1 artifact control image" "$hit"
  hit="$(proof_olean_artifact "$positive")"
  [ -z "$hit" ] || setup_error "proof-.olean detector rejected a clean CP1 artifact control image" "$hit"
  hit="$(sealean_artifact "$positive")"
  [ -z "$hit" ] || setup_error "sealean-artifact detector rejected a clean CP1 artifact control image" "$hit"

  local neg_lake="$work/neg-proofs-lake"
  cp -a "$positive" "$neg_lake" || setup_error "cannot copy CP1 proofs-.lake control image"
  mkdir -p "$neg_lake/leanin-core-proofs/.lake/build" ||
    setup_error "cannot create CP1 proofs-.lake control directory"
  hit="$(proofs_lake_artifact "$neg_lake")"
  [ -n "$hit" ] ||
    setup_error "proofs-.lake detector accepted a control image containing leanin-core-proofs/.lake"

  local neg_olean="$work/neg-proof-olean"
  cp -a "$positive" "$neg_olean" || setup_error "cannot copy CP1 proof-.olean control image"
  mkdir -p "$neg_olean/leanin-core-proofs/.lake/build/lib/lean/LeanInCoreProofs/Model" ||
    setup_error "cannot create CP1 proof-.olean control directory"
  printf 'olean\n' >"$neg_olean/leanin-core-proofs/.lake/build/lib/lean/LeanInCoreProofs/Model/SyncCoreConcrete.olean" ||
    setup_error "cannot write CP1 proof-.olean control artifact"
  hit="$(proof_olean_artifact "$neg_olean")"
  [ -n "$hit" ] ||
    setup_error "proof-.olean detector accepted a control image containing a LeanInCoreProofs .olean"

  local neg_sealean="$work/neg-sealean"
  cp -a "$positive" "$neg_sealean" || setup_error "cannot copy CP1 sealean control image"
  mkdir -p "$neg_sealean/Sealean" || setup_error "cannot create CP1 sealean control directory"
  printf 'x\n' >"$neg_sealean/Sealean/Artifact.olean" || setup_error "cannot write CP1 sealean control artifact"
  hit="$(sealean_artifact "$neg_sealean")"
  [ -n "$hit" ] ||
    setup_error "sealean-artifact detector accepted a control image containing a sealean-named artifact"

  local tree_a="$work/tree-a" tree_b="$work/tree-b"
  mkdir -p "$tree_a/LeanInCoreProofs/Model" || setup_error "cannot create CP1 proof-tree control directory"
  printf 'one\n' >"$tree_a/LeanInCoreProofs.lean" || setup_error "cannot write CP1 proof-tree control file"
  printf 'two\n' >"$tree_a/LeanInCoreProofs/Model/SyncCoreConcrete.lean" ||
    setup_error "cannot write CP1 proof-tree control model file"
  cp -a "$tree_a" "$tree_b" || setup_error "cannot copy CP1 proof-tree control directory"
  local before="$work/tree-a.manifest" same="$work/tree-b.manifest" changed="$work/tree-b-changed.manifest"
  tree_manifest "$tree_a" >"$before" || setup_error "cannot record CP1 proof-tree positive control manifest"
  tree_manifest "$tree_b" >"$same" || setup_error "cannot record CP1 proof-tree same-copy control manifest"
  tree_unchanged "$before" "$same" ||
    setup_error "proof-tree detector rejected an identical control tree copy"
  printf 'mutated\n' >>"$tree_b/LeanInCoreProofs.lean" ||
    setup_error "cannot mutate CP1 proof-tree control copy"
  tree_manifest "$tree_b" >"$changed" || setup_error "cannot record CP1 proof-tree mutated control manifest"
  if tree_unchanged "$before" "$changed"; then
    setup_error "proof-tree detector accepted a mutated control tree copy"
  fi
}

control_sealean_artifacts() {
  # control_sealean_artifacts <workdir> — positive/near-miss controls for the Sealean artifact detector.
  local work="$1"
  mkdir -p "$work/positive/.lake/build/lib/lean" "$work/negative/sealean-package" ||
    setup_error "cannot create Sealean artifact control directory"
  printf 'olean\n' >"$work/positive/.lake/build/lib/lean/LeanInCore.olean" ||
    setup_error "cannot write Sealean artifact positive control olean"
  printf 'x\n' >"$work/negative/sealean-package/artifact.olean" ||
    setup_error "cannot write Sealean artifact negative control file"
  local hit=""
  hit="$(sealean_artifact "$work/positive")"
  [ -z "$hit" ] || setup_error "sealean-artifact detector rejected a clean control image" "$hit"
  hit="$(sealean_artifact "$work/negative")"
  [ -n "$hit" ] ||
    setup_error "sealean-artifact detector accepted a control image containing a sealean-named artifact"
}

# =====================================================================================================
# Embedded package/source detectors
# =====================================================================================================

detector_py="$tmp/core_package_detectors.py"
cat >"$detector_py" <<'PY'
import hashlib
import json
import os
import re
import shutil
import sys
from pathlib import Path

BASE_COMMIT = "9c87618209d35921148e57cb36ec710165b488b9"
TOOLCHAIN_VALUE = "leanprover/lean4:v4.35.0"

CORE_DIR = "leanin-core"
PROOFS_DIR = "leanin-core-proofs"
CORE_LAKEFILE = "leanin-core/lakefile.lean"
CORE_MANIFEST = "leanin-core/lake-manifest.json"
CORE_TOOLCHAIN = "leanin-core/lean-toolchain"
CORE_ROOT = "leanin-core/LeanInCore.lean"
CORE_MODEL = "leanin-core/LeanInCore/Model/RuntimeContract.lean"
PROOFS_LAKEFILE = "leanin-core-proofs/lakefile.lean"
PROOFS_MANIFEST = "leanin-core-proofs/lake-manifest.json"
PROOFS_TOOLCHAIN = "leanin-core-proofs/lean-toolchain"
PROOFS_ROOT = "leanin-core-proofs/LeanInCoreProofs.lean"
PROOFS_MODEL = "leanin-core-proofs/LeanInCoreProofs/Model/SyncCoreConcrete.lean"
OLD_MODEL = "LeanIn/Model/RuntimeContract.lean"
EVENT_LOOP = "LeanIn/Model/EventLoopSeam.lean"
CHANNEL_DRIVER_NAME = "sync-core-channel-trace-driver.c"
SEMAPHORE_DRIVER_NAME = "sync-core-semaphore-waiter-trace-driver.c"
CHANNEL_DRIVER_NEW = "leanin-core-proofs/C/sync-core-channel-trace-driver.c"
SEMAPHORE_DRIVER_NEW = "leanin-core-proofs/C/sync-core-semaphore-waiter-trace-driver.c"
PRUNE_DIRS = {".git", ".lake", ".direnv", "node_modules", "target", "result"}

ABSENCE_PATHS = [
    CORE_LAKEFILE,
    CORE_MANIFEST,
    CORE_TOOLCHAIN,
    CORE_ROOT,
    CORE_MODEL,
    PROOFS_LAKEFILE,
    PROOFS_MANIFEST,
    PROOFS_TOOLCHAIN,
    PROOFS_ROOT,
    PROOFS_MODEL,
    CHANNEL_DRIVER_NEW,
    SEMAPHORE_DRIVER_NEW,
]

SURFACE_DIRS = ["docs", "LeanIn", "c", "tests"]
SURFACE_FILES = ["LeanIn.lean", "lakefile.lean", "lake-manifest.json"]


class SetupError(Exception):
    pass


def fail_setup(msg):
    raise SetupError(msg)


def emit(facts):
    for key, value in facts:
        s = str(value)
        if not s or "|" in s or "\n" in s:
            fail_setup(f"bad fact value for {key}: {s!r}")
        print(f"{key}={s}")


def read_text(path):
    p = Path(path)
    if not p.is_file():
        fail_setup(f"required file is absent: {path}")
    try:
        return p.read_text(encoding="utf-8")
    except OSError as exc:
        fail_setup(f"cannot read {path}: {exc}")


def read_bytes(path):
    p = Path(path)
    if not p.is_file():
        fail_setup(f"required file is absent: {path}")
    try:
        return p.read_bytes()
    except OSError as exc:
        fail_setup(f"cannot read {path}: {exc}")


def read_json(path):
    text = read_text(path)
    try:
        obj = json.loads(text)
    except json.JSONDecodeError as exc:
        fail_setup(f"malformed JSON in {path}: {exc}")
    if not isinstance(obj, dict):
        fail_setup(f"manifest root is not an object: {path}")
    return obj


def strip_lean(text):
    out = []
    i = 0
    n = len(text)
    depth = 0
    while i < n:
        c = text[i]
        c2 = text[i:i + 2]
        if depth > 0:
            if c2 == "/-":
                depth += 1
                i += 2
                continue
            if c2 == "-/":
                depth -= 1
                i += 2
                continue
            if c == "\n":
                out.append("\n")
            i += 1
            continue
        if c2 == "--":
            while i < n and text[i] != "\n":
                i += 1
            continue
        if c2 == "/-":
            depth += 1
            out.append(" ")
            i += 2
            continue
        if c == '"':
            out.append('"')
            i += 1
            while i < n:
                ch = text[i]
                i += 1
                if ch == "\\":
                    if i < n:
                        esc = text[i]
                        i += 1
                        if esc == "\n":
                            out.append("\n")
                    continue
                if ch == '"':
                    out.append('"')
                    break
                if ch == "\n":
                    out.append("\n")
            continue
        out.append(c)
        i += 1
    return "".join(out)


def strip_lean_comments_only(text):
    out = []
    i = 0
    n = len(text)
    depth = 0
    while i < n:
        c = text[i]
        c2 = text[i:i + 2]
        if depth > 0:
            if c2 == "/-":
                depth += 1
                i += 2
                continue
            if c2 == "-/":
                depth -= 1
                i += 2
                continue
            if c == "\n":
                out.append("\n")
            i += 1
            continue
        if c2 == "--":
            while i < n and text[i] != "\n":
                i += 1
            continue
        if c2 == "/-":
            depth += 1
            out.append(" ")
            i += 2
            continue
        if c == '"':
            out.append('"')
            i += 1
            while i < n:
                ch = text[i]
                i += 1
                out.append(ch)
                if ch == "\\":
                    if i < n:
                        out.append(text[i])
                        i += 1
                    continue
                if ch == '"':
                    break
            continue
        out.append(c)
        i += 1
    return "".join(out)


def line_of(text, offset):
    return text.count("\n", 0, offset) + 1


PKG_RE = re.compile(r"(?m)^[ \t]*package[ \t]+(«[^»\n]+»|[A-Za-z_][A-Za-z0-9_]*)[ \t]+where\b")
REQ_RE = re.compile(
    r'(?m)^[ \t]*require[ \t]+(«[^»\n]+»|[A-Za-z_][A-Za-z0-9_]*)(?:[ \t]+from[ \t]+"([^"\n]*)")?[ \t]*$'
)
DEFAULT_RE = re.compile(
    r"(?m)^[ \t]*@\[[^\]]*\bdefault_target\b[^\]]*\][ \t]*(?:\n[ \t]*)?lean_lib[ \t]+([A-Za-z_][A-Za-z0-9_]*)[ \t]+where\b"
)
GLOB_RE = re.compile(r"\.(one|submodules)[ \t]+`([A-Za-z0-9_.]+)")
IMPORT_RE = re.compile(
    r"(?m)^[ \t]*(?:(public|private|meta)[ \t]+)?import(?:[ \t]+all)?[ \t]+([A-Za-z_][A-Za-z0-9_'.]*)"
)
NS_RE = re.compile(r"(?m)^[ \t]*namespace[ \t]+([A-Za-z_][A-Za-z0-9_.]*)")
OPEN_RE = re.compile(r"(?m)^[ \t]*open[ \t]+([^\n]+)")
DECL_RE = re.compile(
    r"(?m)^[ \t]*(?:@\[[^\]\n]*\][ \t]*)*"
    r"(?:(?:private|protected|noncomputable|partial|unsafe|nonrec)[ \t]+)*"
    r"(inductive|structure|class|def|abbrev|opaque|lemma|theorem|instance)[ \t]+"
    r"([A-Za-z_][A-Za-z0-9_'.]*)"
)


def parse_lakefile_text(text):
    stripped = strip_lean_comments_only(text)
    packages = []
    for m in PKG_RE.finditer(stripped):
        packages.append({"name": m.group(1), "line": line_of(stripped, m.start())})
    requires = []
    for m in REQ_RE.finditer(stripped):
        requires.append({
            "name": m.group(1),
            "path": m.group(2) if m.group(2) is not None else "",
            "line": line_of(stripped, m.start()),
        })
    default_libs = []
    for m in DEFAULT_RE.finditer(stripped):
        tail = stripped[m.end():]
        stop = re.search(r"(?m)^[ \t]*(?:@\[|lean_lib\b|lean_exe\b|extern_lib\b|package\b)", tail)
        block = tail[:stop.start()] if stop else tail
        one = []
        submodules = []
        for gm in GLOB_RE.finditer(block):
            if gm.group(1) == "one":
                one.append(gm.group(2))
            else:
                submodules.append(gm.group(2))
        default_libs.append({
            "name": m.group(1),
            "line": line_of(stripped, m.start()),
            "one": one,
            "submodules": submodules,
        })
    return {
        "stripped": stripped,
        "packages": packages,
        "requires": requires,
        "default_libs": default_libs,
    }


def parse_lakefile(path):
    return parse_lakefile_text(read_text(path))


def parse_manifest(path):
    return read_json(path)


def manifest_packages(manifest, path):
    pkgs = manifest.get("packages")
    if not isinstance(pkgs, list):
        fail_setup(f"manifest packages is not a list: {path}")
    return pkgs


def manifest_name(manifest, path):
    name = manifest.get("name")
    if not isinstance(name, str):
        fail_setup(f"manifest name is not a string: {path}")
    return name


def imports_in_text(stripped):
    result = []
    for m in IMPORT_RE.finditer(stripped):
        result.append({
            "qualifier": m.group(1) or "",
            "token": m.group(2),
            "public": m.group(1) == "public",
            "line": line_of(stripped, m.start()),
        })
    return result


def namespaces_in_text(stripped):
    return [{"name": m.group(1), "line": line_of(stripped, m.start())} for m in NS_RE.finditer(stripped)]


def opens_in_text(stripped):
    result = []
    for m in OPEN_RE.finditer(stripped):
        tokens = re.findall(r"[A-Za-z_][A-Za-z0-9_.]*", m.group(1))
        result.append({"tokens": tokens, "line": line_of(stripped, m.start())})
    return result


def decls_in_text(stripped):
    return [
        {"kind": m.group(1), "name": m.group(2), "line": line_of(stripped, m.start())}
        for m in DECL_RE.finditer(stripped)
    ]


def package_lean_files(root, package_dir, module_name):
    pkg = Path(root) / package_dir
    if not pkg.is_dir():
        fail_setup(f"required package directory is absent: {pkg}")
    root_file = pkg / f"{module_name}.lean"
    if not root_file.is_file():
        fail_setup(f"required module file is absent: {root_file}")
    subdir = pkg / module_name
    if not subdir.is_dir():
        fail_setup(f"required module directory is absent: {subdir}")
    lakefile = pkg / "lakefile.lean"
    return [
        p for p in walk_files(pkg, pruned=True)
        if p.is_file() and p.suffix == ".lean" and p != lakefile
    ]


def rel_posix(path, root):
    return Path(os.path.relpath(path, root)).as_posix()


def walk_files(root, pruned=True):
    root_path = Path(root)
    for dirpath, dirnames, filenames in os.walk(root_path):
        if pruned:
            dirnames[:] = sorted(d for d in dirnames if d not in PRUNE_DIRS)
        else:
            dirnames[:] = sorted(dirnames)
        for name in sorted(filenames):
            yield Path(dirpath) / name


def scoped_literal_line_counts(root, tokens):
    counts = {t: 0 for t in tokens}
    paths = []
    for d in SURFACE_DIRS:
        base = Path(root) / d
        if not base.exists():
            fail_setup(f"required base surface directory is absent: {base}")
        if base.is_dir():
            for p in walk_files(base, pruned=True):
                if p.is_file():
                    paths.append(p)
        elif base.is_file():
            paths.append(base)
    for f in SURFACE_FILES:
        p = Path(root) / f
        if not p.is_file():
            fail_setup(f"required base surface file is absent: {p}")
        paths.append(p)
    for p in paths:
        try:
            text = p.read_text(encoding="utf-8", errors="ignore")
        except OSError:
            continue
        for line in text.splitlines():
            for t in tokens:
                if t in line:
                    counts[t] += 1
    return counts


def roadmap_counts(root):
    text = read_text(Path(root) / "ROADMAP.md")
    core = 0
    proofs = 0
    for line in text.splitlines():
        if re.search(r"leanin-core|LeanInCore", line):
            core += 1
        if re.search(r"leanin-core-proofs|LeanInCoreProofs", line):
            proofs += 1
    return core, proofs


def file_present(root, rel):
    return 1 if os.path.exists(Path(root) / rel) else 0


# ---------------------------------------------------------------------------------------------------
# CP1 root graph detector
# ---------------------------------------------------------------------------------------------------

def check_cp1_root(root):
    lakefile = parse_lakefile(Path(root) / "lakefile.lean")
    manifest_path = Path(root) / "lake-manifest.json"
    manifest = parse_manifest(manifest_path)
    pkgs = manifest_packages(manifest, manifest_path)

    reqs = lakefile["requires"]
    require_count = len(reqs)
    require_core_binding = 1 if (
        require_count == 1
        and reqs[0]["name"] == "«leanin-core»"
        and reqs[0]["path"] == "leanin-core"
    ) else 0
    lakefile_proof_token = 1 if "leanin-core-proofs" in lakefile["stripped"] else 0
    lakefile_sealean_token = 1 if re.search(r"sealean", lakefile["stripped"], re.I) else 0

    manifest_root_name = manifest_name(manifest, manifest_path)
    manifest_root_leanin = 1 if manifest_root_name == "leanin" else 0
    manifest_package_count = len(pkgs)
    manifest_core_exact = 0
    if manifest_package_count == 1 and isinstance(pkgs[0], dict):
        p = pkgs[0]
        manifest_core_exact = 1 if (
            p.get("name") == "«leanin-core»"
            and p.get("dir") == "leanin-core"
            and p.get("type") == "path"
            and p.get("configFile") == "lakefile.lean"
        ) else 0
    manifest_proof_entry = 1 if any(
        isinstance(p, dict) and "leanin-core-proofs" in str(p.get("name", "")) for p in pkgs
    ) else 0
    manifest_sealean_entry = 1 if any(
        isinstance(p, dict) and "sealean" in str(p.get("name", "")).lower() for p in pkgs
    ) else 0

    facts = [
        ("requireCount", require_count),
        ("requireCoreBindingExact", require_core_binding),
        ("lakefileProofTokenPresent", lakefile_proof_token),
        ("lakefileSealeanTokenPresent", lakefile_sealean_token),
        ("manifestRootNameLeanin", manifest_root_leanin),
        ("manifestPackageCount", manifest_package_count),
        ("manifestCoreEntryExact", manifest_core_exact),
        ("manifestProofEntryPresent", manifest_proof_entry),
        ("manifestSealeanEntryPresent", manifest_sealean_entry),
    ]
    status = 0 if (
        require_count == 1
        and require_core_binding == 1
        and lakefile_proof_token == 0
        and lakefile_sealean_token == 0
        and manifest_root_leanin == 1
        and manifest_package_count == 1
        and manifest_core_exact == 1
        and manifest_proof_entry == 0
        and manifest_sealean_entry == 0
    ) else 1
    return status, facts


# ---------------------------------------------------------------------------------------------------
# CP2 core package detector
# ---------------------------------------------------------------------------------------------------

def check_cp2_package(root):
    rootp = Path(root)
    lake = parse_lakefile(rootp / CORE_LAKEFILE)
    manifest_path = rootp / CORE_MANIFEST
    manifest = parse_manifest(manifest_path)
    pkgs = manifest_packages(manifest, manifest_path)

    package_name_exact = 1 if (
        len(lake["packages"]) == 1 and lake["packages"][0]["name"] == "«leanin-core»"
    ) else 0
    require_count = len(lake["requires"])
    default_libs = lake["default_libs"]
    default_lib_exact = 1 if (
        len(default_libs) == 1
        and default_libs[0]["name"] == "LeanInCore"
        and "LeanInCore" in default_libs[0]["one"]
        and "LeanInCore" in default_libs[0]["submodules"]
    ) else 0
    manifest_name_exact = 1 if manifest_name(manifest, manifest_path) == "«leanin-core»" else 0
    manifest_package_count = len(pkgs)
    manifest_sealean_entry = 1 if any(
        isinstance(p, dict) and "sealean" in str(p.get("name", "")).lower() for p in pkgs
    ) else 0

    root_toolchain = read_bytes(rootp / "lean-toolchain")
    core_toolchain = read_bytes(rootp / CORE_TOOLCHAIN)
    toolchain_equal_root = 1 if core_toolchain == root_toolchain else 0
    toolchain_exact_value = 1 if root_toolchain.decode("utf-8", errors="replace").strip() == TOOLCHAIN_VALUE else 0

    files = package_lean_files(root, CORE_DIR, "LeanInCore")
    imports = []
    for path in files:
        stripped = strip_lean(read_text(path))
        for imp in imports_in_text(stripped):
            imp["file"] = rel_posix(path, rootp)
            imports.append(imp)

    def core_import_allowed(tok):
        return tok in ("Std", "Init") or tok == "LeanInCore" or tok.startswith("LeanInCore.")

    def import_forbidden(tok):
        return tok.startswith("LeanIn.") or tok.startswith("LeanInCoreProofs") or "sealean" in tok.lower()

    import_count = len(imports)
    imports_allowed = 1 if all(core_import_allowed(i["token"]) for i in imports) else 0
    forbidden_count = sum(1 for i in imports if import_forbidden(i["token"]))

    core_root_stripped = strip_lean(read_text(rootp / CORE_ROOT))
    core_root_public_core_model = 1 if any(
        i["public"] and i["token"] == "LeanInCore.Model.RuntimeContract"
        for i in imports_in_text(core_root_stripped)
    ) else 0

    core_model_path = rootp / CORE_MODEL
    core_model_namespace_exact = 0
    if core_model_path.is_file():
        model_stripped = strip_lean(read_text(core_model_path))
        if any(ns["name"] == "LeanInCore.Model.RuntimeContract" for ns in namespaces_in_text(model_stripped)):
            core_model_namespace_exact = 1

    facts = [
        ("corePackageNameExact", package_name_exact),
        ("coreRequireCount", require_count),
        ("coreDefaultLibExact", default_lib_exact),
        ("coreManifestNameExact", manifest_name_exact),
        ("coreManifestPackageCount", manifest_package_count),
        ("coreManifestSealeanEntryPresent", manifest_sealean_entry),
        ("coreToolchainEqualRoot", toolchain_equal_root),
        ("coreToolchainExactValue", toolchain_exact_value),
        ("coreLeanFileCount", len(files)),
        ("coreImportCount", import_count),
        ("coreImportsAllowed", imports_allowed),
        ("coreForbiddenImportCount", forbidden_count),
        ("coreRootPublicImportsCoreModel", core_root_public_core_model),
        ("coreModelNamespaceExact", core_model_namespace_exact),
    ]
    status = 0 if (
        package_name_exact == 1
        and require_count == 0
        and default_lib_exact == 1
        and manifest_name_exact == 1
        and manifest_package_count == 0
        and manifest_sealean_entry == 0
        and toolchain_equal_root == 1
        and toolchain_exact_value == 1
        and imports_allowed == 1
        and forbidden_count == 0
        and core_root_public_core_model == 1
        and core_model_namespace_exact == 1
    ) else 1
    return status, facts


def check_core_manifest_after_build(path):
    manifest = parse_manifest(path)
    pkgs = manifest_packages(manifest, path)
    name_exact = 1 if manifest_name(manifest, path) == "«leanin-core»" else 0
    empty = 1 if len(pkgs) == 0 else 0
    sealean = 1 if any(
        isinstance(p, dict) and "sealean" in json.dumps(p).lower() for p in pkgs
    ) else 0
    facts = [
        ("coreManifestNameExact", name_exact),
        ("coreManifestPackageCount", len(pkgs)),
        ("coreManifestEmptyPackages", empty),
        ("coreManifestSealeanEntryPresent", sealean),
    ]
    status = 0 if name_exact == 1 and empty == 1 and sealean == 0 else 1
    return status, facts


# ---------------------------------------------------------------------------------------------------
# CP3 proof package detector
# ---------------------------------------------------------------------------------------------------

def check_cp3_package(root):
    rootp = Path(root)
    lake = parse_lakefile(rootp / PROOFS_LAKEFILE)
    manifest_path = rootp / PROOFS_MANIFEST
    manifest = parse_manifest(manifest_path)
    pkgs = manifest_packages(manifest, manifest_path)

    package_name_exact = 1 if (
        len(lake["packages"]) == 1 and lake["packages"][0]["name"] == "«leanin-core-proofs»"
    ) else 0
    reqs = lake["requires"]
    require_count = len(reqs)
    require_core_binding = 1 if (
        require_count == 1
        and reqs[0]["name"] == "«leanin-core»"
        and reqs[0]["path"] == "../leanin-core"
    ) else 0
    require_other_or_sealean = 1 if any(
        (r["name"] != "«leanin-core»" or r["path"] != "../leanin-core" or "sealean" in r["name"].lower())
        for r in reqs
    ) else 0
    default_libs = lake["default_libs"]
    default_lib_exact = 1 if (
        len(default_libs) == 1 and default_libs[0]["name"] == "LeanInCoreProofs"
    ) else 0

    manifest_name_exact = 1 if manifest_name(manifest, manifest_path) == "«leanin-core-proofs»" else 0
    manifest_package_count = len(pkgs)
    manifest_core_exact = 1 if (
        manifest_package_count == 1
        and isinstance(pkgs[0], dict)
        and pkgs[0].get("name") == "«leanin-core»"
        and pkgs[0].get("dir") == "../leanin-core"
        and pkgs[0].get("type") == "path"
        and pkgs[0].get("configFile") == "lakefile.lean"
    ) else 0
    manifest_sealean_entry = 1 if any(
        isinstance(p, dict) and "sealean" in str(p.get("name", "")).lower() for p in pkgs
    ) else 0

    root_toolchain = read_bytes(rootp / "lean-toolchain")
    proof_toolchain = read_bytes(rootp / PROOFS_TOOLCHAIN)
    toolchain_equal_root = 1 if proof_toolchain == root_toolchain else 0
    toolchain_exact_value = 1 if root_toolchain.decode("utf-8", errors="replace").strip() == TOOLCHAIN_VALUE else 0

    files = package_lean_files(root, PROOFS_DIR, "LeanInCoreProofs")
    imports = []
    for path in files:
        stripped = strip_lean(read_text(path))
        for imp in imports_in_text(stripped):
            imp["file"] = rel_posix(path, rootp)
            imports.append(imp)

    def proof_import_allowed(tok):
        return tok == "Std" or tok.startswith("LeanInCore.") or tok.startswith("LeanInCoreProofs")

    def import_forbidden(tok):
        return tok.startswith("LeanIn.") or "sealean" in tok.lower()

    import_count = len(imports)
    imports_allowed = 1 if all(proof_import_allowed(i["token"]) for i in imports) else 0
    forbidden_count = sum(1 for i in imports if import_forbidden(i["token"]))

    proof_root_stripped = strip_lean(read_text(rootp / PROOFS_ROOT))
    proof_root_public_concrete = 1 if any(
        i["public"] and i["token"] == "LeanInCoreProofs.Model.SyncCoreConcrete"
        for i in imports_in_text(proof_root_stripped)
    ) else 0

    model_path = rootp / PROOFS_MODEL
    model_present = 1 if model_path.is_file() else 0
    model_namespace_exact = 0
    model_imports_core = 0
    model_opens_core = 0
    concrete_present = 0
    if model_present:
        model_stripped = strip_lean(read_text(model_path))
        model_namespace_exact = 1 if any(
            ns["name"] == "LeanInCoreProofs.Model.SyncCoreConcrete"
            for ns in namespaces_in_text(model_stripped)
        ) else 0
        model_imports_core = 1 if any(
            i["token"] == "LeanInCore.Model.RuntimeContract" for i in imports_in_text(model_stripped)
        ) else 0
        model_opens_core = 1 if any(
            "LeanInCore.Model.RuntimeContract" in o["tokens"] for o in opens_in_text(model_stripped)
        ) else 0
        names = {d["name"] for d in decls_in_text(model_stripped)}
        required = {"CNodeState", "CChanState", "CChanInv", "CSemState", "cSemNew"}
        concrete_present = len(required & names)

    channel_path = rootp / CHANNEL_DRIVER_NEW
    semaphore_path = rootp / SEMAPHORE_DRIVER_NEW
    channel_present = 1 if channel_path.is_file() else 0
    channel_nonempty = 1 if channel_present and channel_path.stat().st_size > 0 else 0
    semaphore_present = 1 if semaphore_path.is_file() else 0
    semaphore_nonempty = 1 if semaphore_present and semaphore_path.stat().st_size > 0 else 0

    facts = [
        ("proofsPackageNameExact", package_name_exact),
        ("proofsRequireCount", require_count),
        ("proofsRequireCoreBindingExact", require_core_binding),
        ("proofsRequireOtherOrSealean", require_other_or_sealean),
        ("proofsDefaultLibExact", default_lib_exact),
        ("proofsManifestNameExact", manifest_name_exact),
        ("proofsManifestPackageCount", manifest_package_count),
        ("proofsManifestCoreEntryExact", manifest_core_exact),
        ("proofsManifestSealeanEntryPresent", manifest_sealean_entry),
        ("proofsToolchainEqualRoot", toolchain_equal_root),
        ("proofsToolchainExactValue", toolchain_exact_value),
        ("proofsLeanFileCount", len(files)),
        ("proofsImportCount", import_count),
        ("proofsImportsAllowed", imports_allowed),
        ("proofsForbiddenImportCount", forbidden_count),
        ("proofsRootPublicImportsConcrete", proof_root_public_concrete),
        ("proofsModelPresent", model_present),
        ("proofsModelNamespaceExact", model_namespace_exact),
        ("proofsModelImportsCore", model_imports_core),
        ("proofsModelOpensCore", model_opens_core),
        ("proofsConcreteDeclarationsPresent", concrete_present),
        ("proofsChannelDriverPresent", channel_present),
        ("proofsChannelDriverNonempty", channel_nonempty),
        ("proofsSemaphoreDriverPresent", semaphore_present),
        ("proofsSemaphoreDriverNonempty", semaphore_nonempty),
    ]
    status = 0 if (
        package_name_exact == 1
        and require_count == 1
        and require_core_binding == 1
        and require_other_or_sealean == 0
        and default_lib_exact == 1
        and manifest_name_exact == 1
        and manifest_package_count == 1
        and manifest_core_exact == 1
        and manifest_sealean_entry == 0
        and toolchain_equal_root == 1
        and toolchain_exact_value == 1
        and imports_allowed == 1
        and forbidden_count == 0
        and proof_root_public_concrete == 1
        and model_present == 1
        and model_namespace_exact == 1
        and model_imports_core == 1
        and model_opens_core == 1
        and concrete_present == 5
        and channel_present == 1
        and channel_nonempty == 1
        and semaphore_present == 1
        and semaphore_nonempty == 1
    ) else 1
    return status, facts


def check_proof_manifest_after_build(path):
    manifest = parse_manifest(path)
    pkgs = manifest_packages(manifest, path)
    name_exact = 1 if manifest_name(manifest, path) == "«leanin-core-proofs»" else 0
    core_exact = 1 if (
        len(pkgs) == 1
        and isinstance(pkgs[0], dict)
        and pkgs[0].get("name") == "«leanin-core»"
        and pkgs[0].get("dir") == "../leanin-core"
        and pkgs[0].get("type") == "path"
        and pkgs[0].get("configFile") == "lakefile.lean"
    ) else 0
    sealean = 1 if any(
        isinstance(p, dict) and "sealean" in json.dumps(p).lower() for p in pkgs
    ) else 0
    facts = [
        ("proofsManifestNameExact", name_exact),
        ("proofsManifestPackageCount", len(pkgs)),
        ("proofsManifestCoreEntryExact", core_exact),
        ("proofsManifestSealeanEntryPresent", sealean),
    ]
    status = 0 if name_exact == 1 and core_exact == 1 and sealean == 0 else 1
    return status, facts


# ---------------------------------------------------------------------------------------------------
# CP4 RuntimeContract split migration detector
# ---------------------------------------------------------------------------------------------------

OLD_TOKEN_RE = re.compile(r"(?<![A-Za-z0-9_])LeanIn\.Model\.RuntimeContract(?![A-Za-z0-9_])")


def all_lean_files(root):
    result = []
    for p in walk_files(root, pruned=True):
        if p.suffix == ".lean" and p.is_file():
            result.append(p)
    return result


def check_cp4(root):
    rootp = Path(root)
    old_present = 1 if (rootp / OLD_MODEL).exists() else 0
    old_family = sorted(
        rel_posix(p, rootp)
        for p in (rootp / "LeanIn" / "Model").glob("RuntimeContract*.lean")
    ) if (rootp / "LeanIn" / "Model").is_dir() else []
    old_family_count = len(old_family)
    core_model_present = 1 if (rootp / CORE_MODEL).is_file() else 0
    proof_model_present = 1 if (rootp / PROOFS_MODEL).is_file() else 0

    lean_files = all_lean_files(rootp)
    runtime_paths = sorted(rel_posix(p, rootp) for p in lean_files if p.name == "RuntimeContract.lean")
    sync_paths = sorted(rel_posix(p, rootp) for p in lean_files if p.name == "SyncCoreConcrete.lean")
    runtime_exact = 1 if runtime_paths == [CORE_MODEL] else 0
    sync_exact = 1 if sync_paths == [PROOFS_MODEL] else 0

    core_namespace_exact = 0
    core_root_public = 0
    proof_namespace_exact = 0
    proof_public_core = 0
    proof_open_core = 0
    proof_concrete_markers = 0
    core_concrete_markers = 0
    proofs_root_public = 0
    event_loop_imports_core = 0
    event_loop_old_token_count = 0

    if core_model_present:
        core_stripped = strip_lean(read_text(rootp / CORE_MODEL))
        core_namespace_exact = 1 if any(
            ns["name"] == "LeanInCore.Model.RuntimeContract" for ns in namespaces_in_text(core_stripped)
        ) else 0
        core_decls = {(d["kind"], d["name"]) for d in decls_in_text(core_stripped)}
        core_concrete_markers = int(("inductive", "CNodeState") in core_decls) + int(
            ("structure", "CChanState") in core_decls
        )
    if (rootp / CORE_ROOT).is_file():
        core_root_stripped = strip_lean(read_text(rootp / CORE_ROOT))
        core_root_public = 1 if any(
            i["public"] and i["token"] == "LeanInCore.Model.RuntimeContract"
            for i in imports_in_text(core_root_stripped)
        ) else 0
    if proof_model_present:
        proof_stripped = strip_lean(read_text(rootp / PROOFS_MODEL))
        proof_namespace_exact = 1 if any(
            ns["name"] == "LeanInCoreProofs.Model.SyncCoreConcrete"
            for ns in namespaces_in_text(proof_stripped)
        ) else 0
        proof_imports = imports_in_text(proof_stripped)
        proof_public_core = 1 if any(
            i["public"] and i["token"] == "LeanInCore.Model.RuntimeContract" for i in proof_imports
        ) else 0
        proof_open_core = 1 if any(
            "LeanInCore.Model.RuntimeContract" in o["tokens"] for o in opens_in_text(proof_stripped)
        ) else 0
        proof_decls = {(d["kind"], d["name"]) for d in decls_in_text(proof_stripped)}
        proof_concrete_markers = int(("inductive", "CNodeState") in proof_decls) + int(
            ("structure", "CChanState") in proof_decls
        )
    if (rootp / PROOFS_ROOT).is_file():
        proofs_root_stripped = strip_lean(read_text(rootp / PROOFS_ROOT))
        proofs_root_public = 1 if any(
            i["public"] and i["token"] == "LeanInCoreProofs.Model.SyncCoreConcrete"
            for i in imports_in_text(proofs_root_stripped)
        ) else 0
    if (rootp / EVENT_LOOP).is_file():
        event_stripped = strip_lean(read_text(rootp / EVENT_LOOP))
        event_loop_imports_core = 1 if any(
            i["token"] == "LeanInCore.Model.RuntimeContract"
            for i in imports_in_text(event_stripped)
        ) else 0
        event_loop_old_token_count = len(OLD_TOKEN_RE.findall(event_stripped))

    old_namespace_files = 0
    old_token_files = 0
    for p in lean_files:
        try:
            stripped = strip_lean(read_text(p))
        except SetupError:
            raise
        if any(
            ns["name"] == "LeanIn.Model.RuntimeContract"
            or ns["name"].startswith("LeanIn.Model.RuntimeContract.")
            for ns in namespaces_in_text(stripped)
        ):
            old_namespace_files += 1
        if OLD_TOKEN_RE.search(stripped):
            old_token_files += 1

    facts = [
        ("oldModelPresent", old_present),
        ("oldModelFamilyCount", old_family_count),
        ("coreModelPresent", core_model_present),
        ("proofModelPresent", proof_model_present),
        ("runtimeContractPathCount", len(runtime_paths)),
        ("runtimeContractPathsExact", runtime_exact),
        ("syncCoreConcretePathCount", len(sync_paths)),
        ("syncCoreConcretePathsExact", sync_exact),
        ("coreNamespaceExact", core_namespace_exact),
        ("coreRootPublicImportsCoreModel", core_root_public),
        ("proofNamespaceExact", proof_namespace_exact),
        ("proofPublicImportsCoreModel", proof_public_core),
        ("proofOpensCoreModel", proof_open_core),
        ("proofConcreteMarkers", proof_concrete_markers),
        ("coreConcreteSplitMarkers", core_concrete_markers),
        ("proofsRootPublicImportsConcrete", proofs_root_public),
        ("eventLoopImportsCore", event_loop_imports_core),
        ("eventLoopOldTokenCount", event_loop_old_token_count),
        ("oldNamespaceDeclFiles", old_namespace_files),
        ("oldTokenFiles", old_token_files),
        ("oldModelFamilyPaths", ",".join(old_family) if old_family else "none"),
        ("runtimeContractPaths", ",".join(runtime_paths) if runtime_paths else "none"),
        ("syncCoreConcretePaths", ",".join(sync_paths) if sync_paths else "none"),
    ]
    status = 0 if (
        old_present == 0
        and old_family_count == 0
        and core_model_present == 1
        and proof_model_present == 1
        and runtime_exact == 1
        and sync_exact == 1
        and core_namespace_exact == 1
        and core_root_public == 1
        and proof_namespace_exact == 1
        and proof_public_core == 1
        and proof_open_core == 1
        and proof_concrete_markers == 2
        and core_concrete_markers == 0
        and proofs_root_public == 1
        and event_loop_imports_core == 1
        and event_loop_old_token_count == 0
        and old_namespace_files == 0
        and old_token_files == 0
    ) else 1
    return status, facts


# ---------------------------------------------------------------------------------------------------
# CP5 trace driver path detector
# ---------------------------------------------------------------------------------------------------

def check_cp5(root):
    rootp = Path(root)
    channel_paths = []
    semaphore_paths = []
    for p in walk_files(rootp, pruned=True):
        if not p.is_file():
            continue
        if p.name == CHANNEL_DRIVER_NAME:
            channel_paths.append(rel_posix(p, rootp))
        elif p.name == SEMAPHORE_DRIVER_NAME:
            semaphore_paths.append(rel_posix(p, rootp))
    channel_paths.sort()
    semaphore_paths.sort()

    channel_old = 1 if "tests/sync-core-channel-trace-driver.c" in channel_paths else 0
    channel_new = 1 if CHANNEL_DRIVER_NEW in channel_paths else 0
    channel_nonempty = 1 if (
        channel_new and (rootp / CHANNEL_DRIVER_NEW).stat().st_size > 0
    ) else 0
    channel_unique = 1 if channel_paths == [CHANNEL_DRIVER_NEW] else 0
    channel_forbidden = sum(
        1 for p in channel_paths
        if p != CHANNEL_DRIVER_NEW and (
            p.startswith("tests/") or p.startswith("leanin-core/") or p != CHANNEL_DRIVER_NEW
        )
    )

    semaphore_old = 1 if "tests/sync-core-semaphore-waiter-trace-driver.c" in semaphore_paths else 0
    semaphore_new = 1 if SEMAPHORE_DRIVER_NEW in semaphore_paths else 0
    semaphore_nonempty = 1 if (
        semaphore_new and (rootp / SEMAPHORE_DRIVER_NEW).stat().st_size > 0
    ) else 0
    semaphore_unique = 1 if semaphore_paths == [SEMAPHORE_DRIVER_NEW] else 0
    semaphore_forbidden = sum(
        1 for p in semaphore_paths
        if p != SEMAPHORE_DRIVER_NEW and (
            p.startswith("tests/") or p.startswith("leanin-core/") or p != SEMAPHORE_DRIVER_NEW
        )
    )

    facts = [
        ("channelDriverCount", len(channel_paths)),
        ("channelDriverPaths", ",".join(channel_paths) if channel_paths else "none"),
        ("channelOldPathPresent", channel_old),
        ("channelNewPathPresent", channel_new),
        ("channelNewPathNonempty", channel_nonempty),
        ("channelUnique", channel_unique),
        ("channelOtherLocationCount", channel_forbidden),
        ("semaphoreDriverCount", len(semaphore_paths)),
        ("semaphoreDriverPaths", ",".join(semaphore_paths) if semaphore_paths else "none"),
        ("semaphoreOldPathPresent", semaphore_old),
        ("semaphoreNewPathPresent", semaphore_new),
        ("semaphoreNewPathNonempty", semaphore_nonempty),
        ("semaphoreUnique", semaphore_unique),
        ("semaphoreOtherLocationCount", semaphore_forbidden),
    ]
    status = 0 if (
        channel_unique == 1
        and channel_nonempty == 1
        and channel_old == 0
        and channel_forbidden == 0
        and semaphore_unique == 1
        and semaphore_nonempty == 1
        and semaphore_old == 0
        and semaphore_forbidden == 0
    ) else 1
    return status, facts


# ---------------------------------------------------------------------------------------------------
# Base role detectors
# ---------------------------------------------------------------------------------------------------

def check_base_absence(root):
    rootp = Path(root)
    for d in ["docs", "LeanIn", "c", "tests"]:
        if not (rootp / d).is_dir():
            fail_setup(f"base archive lacks required directory {d}: {root}")
    for f in ["LeanIn.lean", "lakefile.lean", "lake-manifest.json", "ROADMAP.md", OLD_MODEL]:
        if not (rootp / f).is_file():
            fail_setup(f"base archive lacks required file {f}: {root}")

    lakefile = parse_lakefile(rootp / "lakefile.lean")
    manifest_path = rootp / "lake-manifest.json"
    manifest = parse_manifest(manifest_path)
    pkgs = manifest_packages(manifest, manifest_path)

    path_values = [
        (rel.replace("/", "_").replace("-", "_").replace(".", "_") + "Present", file_present(rootp, rel))
        for rel in ABSENCE_PATHS
    ]
    core_dir_present = 1 if (rootp / CORE_DIR).exists() else 0
    proofs_dir_present = 1 if (rootp / PROOFS_DIR).exists() else 0
    require_count = len(lakefile["requires"])
    root_pkg_name = lakefile["packages"][0]["name"] if len(lakefile["packages"]) == 1 else "none"
    root_pkg_line = lakefile["packages"][0]["line"] if len(lakefile["packages"]) == 1 else 0
    root_manifest_name = manifest_name(manifest, manifest_path)
    manifest_package_count = len(pkgs)
    manifest_core_names = sum(
        1 for p in pkgs if isinstance(p, dict) and p.get("name") == "«leanin-core»"
    )
    manifest_proof_names = sum(
        1 for p in pkgs if isinstance(p, dict) and p.get("name") == "«leanin-core-proofs»"
    )

    tokens = [
        "leanin-core",
        "leanin-core-proofs",
        "LeanInCore",
        "LeanInCoreProofs",
        "LeanInCore.Model.RuntimeContract",
        "LeanInCoreProofs.Model.SyncCoreConcrete",
    ]
    counts = scoped_literal_line_counts(rootp, tokens)
    roadmap_core, roadmap_proofs = roadmap_counts(rootp)
    old_model_lines = len(read_text(rootp / OLD_MODEL).splitlines())
    old_model_present = 1 if (rootp / OLD_MODEL).is_file() else 0
    base_channel_present = file_present(rootp, "tests/sync-core-channel-trace-driver.c")
    base_semaphore_present = file_present(rootp, "tests/sync-core-semaphore-waiter-trace-driver.c")
    tokens_fact_names = {
        "leanin-core": "literalLeaninCoreLines",
        "leanin-core-proofs": "literalLeaninCoreProofsLines",
        "LeanInCore": "literalLeanInCoreLines",
        "LeanInCoreProofs": "literalLeanInCoreProofsLines",
        "LeanInCore.Model.RuntimeContract": "literalLeanInCoreModelLines",
        "LeanInCoreProofs.Model.SyncCoreConcrete": "literalLeanInCoreProofsModelLines",
    }

    facts = [
        ("coreDirPresent", core_dir_present),
        ("proofsDirPresent", proofs_dir_present),
    ]
    for k, v in path_values:
        facts.append((k, v))
    facts.extend([
        ("rootRequireCount", require_count),
        ("rootPackageName", root_pkg_name),
        ("rootPackageLine", root_pkg_line),
        ("rootManifestName", root_manifest_name),
        ("rootManifestPackageCount", manifest_package_count),
        ("rootManifestCoreNames", manifest_core_names),
        ("rootManifestProofNames", manifest_proof_names),
        ("roadmapCoreLines", roadmap_core),
        ("roadmapProofsLines", roadmap_proofs),
        ("baseOldModelPresent", old_model_present),
        ("baseModelLines", old_model_lines),
        ("baseChannelDriverPresent", base_channel_present),
        ("baseSemaphoreDriverPresent", base_semaphore_present),
    ])
    for tok, field_name in tokens_fact_names.items():
        facts.append((field_name, counts[tok]))

    status = 0 if (
        core_dir_present == 0
        and proofs_dir_present == 0
        and all(v == 0 for _, v in path_values)
        and require_count == 0
        and root_pkg_name == "leanin"
        and root_pkg_line == 4
        and root_manifest_name == "leanin"
        and manifest_package_count == 0
        and manifest_core_names == 0
        and manifest_proof_names == 0
        and all(v == 0 for v in counts.values())
        and roadmap_core == 14
        and roadmap_proofs == 9
        and old_model_present == 1
        and old_model_lines == 57140
        and base_channel_present == 1
        and base_semaphore_present == 1
    ) else 1
    return status, facts


def check_base_detector_validity(root):
    rootp = Path(root)
    required = [
        "lakefile.lean",
        "lake-manifest.json",
        OLD_MODEL,
        "tests/sync-core-channel-trace-driver.c",
        "tests/sync-core-semaphore-waiter-trace-driver.c",
        "examples/handler-package/lakefile.lean",
        "examples/handler-package/lake-manifest.json",
        "examples/handler-package/lean-toolchain",
    ]
    present = {rel: file_present(rootp, rel) for rel in required}
    for rel, val in present.items():
        if val != 1:
            fail_setup(f"base detector-validity control lacks {rel}: {root}")

    root_lake = parse_lakefile(rootp / "lakefile.lean")
    example_lake = parse_lakefile(rootp / "examples/handler-package/lakefile.lean")
    root_manifest_path = rootp / "lake-manifest.json"
    example_manifest_path = rootp / "examples/handler-package/lake-manifest.json"
    root_manifest = parse_manifest(root_manifest_path)
    example_manifest = parse_manifest(example_manifest_path)
    example_pkgs = manifest_packages(example_manifest, example_manifest_path)

    root_require_count = len(root_lake["requires"])
    example_reqs = example_lake["requires"]
    example_require_count = len(example_reqs)
    example_req = example_reqs[0] if example_require_count == 1 else {"name": "", "path": "", "line": 0}
    example_require_name_leanin = 1 if example_req["name"] == "leanin" else 0
    example_require_path_parent = 1 if example_req["path"] == "../.." else 0
    example_require_line = example_req["line"]

    root_pkg_name = root_lake["packages"][0]["name"] if len(root_lake["packages"]) == 1 else "none"
    root_pkg_line = root_lake["packages"][0]["line"] if len(root_lake["packages"]) == 1 else 0
    example_pkg_name = example_lake["packages"][0]["name"] if len(example_lake["packages"]) == 1 else "none"
    example_pkg_line = example_lake["packages"][0]["line"] if len(example_lake["packages"]) == 1 else 0

    root_manifest_name_v = manifest_name(root_manifest, root_manifest_path)
    example_manifest_name_v = manifest_name(example_manifest, example_manifest_path)
    example_manifest_pkg_count = len(example_pkgs)
    example_manifest_dep_name_leanin = 1 if (
        example_manifest_pkg_count == 1
        and isinstance(example_pkgs[0], dict)
        and example_pkgs[0].get("name") == "leanin"
        and example_pkgs[0].get("type") == "path"
    ) else 0

    old_model_stripped = strip_lean(read_text(rootp / OLD_MODEL))
    old_namespaces = namespaces_in_text(old_model_stripped)
    old_ns_line = next(
        (ns["line"] for ns in old_namespaces if ns["name"] == "LeanIn.Model.RuntimeContract"),
        0,
    )
    old_decls = decls_in_text(old_model_stripped)
    cnode_line = next(
        (d["line"] for d in old_decls if d["kind"] == "inductive" and d["name"] == "CNodeState"),
        0,
    )
    counts = scoped_literal_line_counts(rootp, ["LeanInCore", "LeanInCoreProofs", "SyncCoreConcrete"])

    facts = [
        ("rootLakefilePresent", present["lakefile.lean"]),
        ("rootManifestPresent", present["lake-manifest.json"]),
        ("baseModelPresent", present[OLD_MODEL]),
        ("baseChannelDriverPresent", present["tests/sync-core-channel-trace-driver.c"]),
        ("baseSemaphoreDriverPresent", present["tests/sync-core-semaphore-waiter-trace-driver.c"]),
        ("exampleLakefilePresent", present["examples/handler-package/lakefile.lean"]),
        ("exampleManifestPresent", present["examples/handler-package/lake-manifest.json"]),
        ("exampleToolchainPresent", present["examples/handler-package/lean-toolchain"]),
        ("rootRequireCount", root_require_count),
        ("exampleRequireCount", example_require_count),
        ("exampleRequireLine", example_require_line),
        ("exampleRequireNameLeanin", example_require_name_leanin),
        ("exampleRequirePathParent", example_require_path_parent),
        ("exampleRequirePath", example_req["path"] if example_req["path"] else "none"),
        ("rootPackageName", root_pkg_name),
        ("rootPackageLine", root_pkg_line),
        ("examplePackageName", example_pkg_name),
        ("examplePackageLine", example_pkg_line),
        ("rootManifestName", root_manifest_name_v),
        ("exampleManifestName", example_manifest_name_v),
        ("exampleManifestPackageCount", example_manifest_pkg_count),
        ("exampleManifestDepNameLeanin", example_manifest_dep_name_leanin),
        ("baseModelNamespaceLine", old_ns_line),
        ("baseModelCNodeStateLine", cnode_line),
        ("scopedLeanInCoreMatches", counts["LeanInCore"]),
        ("scopedLeanInCoreProofsMatches", counts["LeanInCoreProofs"]),
        ("scopedSyncCoreConcreteMatches", counts["SyncCoreConcrete"]),
    ]
    status = 0 if (
        root_require_count == 0
        and example_require_count == 1
        and example_require_line == 8
        and example_require_name_leanin == 1
        and example_require_path_parent == 1
        and root_pkg_name == "leanin"
        and root_pkg_line == 4
        and example_pkg_name == "handlerPackage"
        and example_pkg_line == 4
        and root_manifest_name_v == "leanin"
        and example_manifest_name_v == "handlerPackage"
        and example_manifest_pkg_count == 1
        and example_manifest_dep_name_leanin == 1
        and old_ns_line == 43
        and cnode_line == 42507
        and all(v == 0 for v in counts.values())
    ) else 1
    return status, facts


def scan_packages(root):
    rootp = Path(root)
    nodes = {}
    for p in walk_files(rootp, pruned=True):
        if p.name != "lakefile.lean" or not p.is_file():
            continue
        rel_dir = rel_posix(p.parent, rootp)
        if rel_dir == "":
            rel_dir = "."
        lake = parse_lakefile(p)
        pkg_name = lake["packages"][0]["name"] if len(lake["packages"]) == 1 else "none"
        pkg_line = lake["packages"][0]["line"] if len(lake["packages"]) == 1 else 0
        reqs = []
        for r in lake["requires"]:
            path = r["path"]
            if path.startswith("/"):
                resolved = path
            else:
                joined = os.path.normpath(os.path.join("" if rel_dir == "." else rel_dir, path))
                resolved = "." if joined == "." else joined.replace(os.sep, "/")
            reqs.append({"name": r["name"], "path": path, "resolved": resolved, "line": r["line"]})
        nodes[rel_dir] = {
            "name": pkg_name,
            "line": pkg_line,
            "requires": reqs,
            "default_libs": lake["default_libs"],
            "lakefile": rel_posix(p, rootp),
        }
    return nodes


def check_base_equivalent_status(root):
    rootp = Path(root)
    six = [
        "lakefile.lean",
        "lake-manifest.json",
        "lean-toolchain",
        "examples/handler-package/lakefile.lean",
        "examples/handler-package/lake-manifest.json",
        "examples/handler-package/lean-toolchain",
    ]
    present_count = 0
    for rel in six:
        if (rootp / rel).is_file():
            present_count += 1
        else:
            fail_setup(f"base equivalent-exposure check lacks tracked Lake/toolchain path {rel}: {root}")

    nodes = scan_packages(rootp)
    if "." not in nodes:
        fail_setup(f"base root lakefile.lean did not parse as a package: {root}")
    root_node = nodes["."]
    root_manifest_path = rootp / "lake-manifest.json"
    root_manifest = parse_manifest(root_manifest_path)
    root_pkgs = manifest_packages(root_manifest, root_manifest_path)

    example_dir = "examples/handler-package"
    example_node = nodes.get(example_dir)
    if example_node is None:
        fail_setup(f"base example package lakefile is missing from package scan: {root}")
    example_manifest_path = rootp / example_dir / "lake-manifest.json"
    example_manifest = parse_manifest(example_manifest_path)
    example_pkgs = manifest_packages(example_manifest, example_manifest_path)

    root_default_libs = root_node["default_libs"]
    root_default_lib_name = root_default_libs[0]["name"] if len(root_default_libs) == 1 else "none"
    globs = set()
    if len(root_default_libs) == 1:
        globs = set(root_default_libs[0]["one"] + root_default_libs[0]["submodules"])
    root_glob_model = 1 if "LeanIn.Model" in globs else 0
    root_glob_runtime = 1 if "LeanIn.Runtime" in globs else 0
    root_glob_theory = 1 if "LeanIn.Theory" in globs else 0

    example_reqs = example_node["requires"]
    example_req = example_reqs[0] if len(example_reqs) == 1 else {"name": "", "path": "", "resolved": ""}
    example_req_name_leanin = 1 if example_req["name"] == "leanin" else 0
    example_req_resolves_root = 1 if example_req["resolved"] == "." else 0
    example_req_path_parent = 1 if example_req["path"] == "../.." else 0
    example_manifest_pkg = example_pkgs[0] if len(example_pkgs) == 1 and isinstance(example_pkgs[0], dict) else {}
    example_manifest_dep_leanin = 1 if (
        example_manifest_pkg.get("name") == "leanin" and example_manifest_pkg.get("type") == "path"
    ) else 0
    example_classification = "downstream-example" if (
        example_node["name"] == "handlerPackage"
        and len(example_reqs) == 1
        and example_req_name_leanin == 1
        and example_req_path_parent == 1
        and example_req_resolves_root == 1
    ) else "other"

    non_root_dirs = sorted(d for d in nodes if d != ".")
    sealean_matches = 0
    for p in walk_files(rootp, pruned=True):
        if p.is_file() and (p.name == "lakefile.lean" or p.name == "lake-manifest.json"):
            try:
                text = p.read_text(encoding="utf-8", errors="ignore")
            except OSError:
                continue
            for line in text.splitlines():
                if re.search(r"sealean", line, re.I):
                    sealean_matches += 1

    model_bodies_one = 0
    if (rootp / OLD_MODEL).is_file():
        stripped = strip_lean(read_text(rootp / OLD_MODEL))
        has_abs = any(ns["name"] == "LeanIn.Model.RuntimeContract" for ns in namespaces_in_text(stripped))
        has_concrete = any(
            d["kind"] == "inductive" and d["name"] == "CNodeState" for d in decls_in_text(stripped)
        )
        new_core = (rootp / CORE_MODEL).exists()
        new_proof = (rootp / PROOFS_MODEL).exists()
        model_bodies_one = 1 if has_abs and has_concrete and not new_core and not new_proof else 0
    base_drivers = 1 if (
        (rootp / "tests/sync-core-channel-trace-driver.c").is_file()
        and (rootp / "tests/sync-core-semaphore-waiter-trace-driver.c").is_file()
    ) else 0

    root_requires_non_root = sorted(
        r["resolved"] for r in root_node["requires"]
        if r["resolved"] != "." and r["resolved"] in nodes
    )
    proof_pair = []
    for dir_name, node in nodes.items():
        if dir_name == ".":
            continue
        for r in node["requires"]:
            target = r["resolved"]
            if target in (".", dir_name) or target not in nodes:
                continue
            core_node = nodes[target]
            if len(core_node["requires"]) == 0:
                if target in root_requires_non_root:
                    proof_pair.append((dir_name, target))
    proof_pair_detected = 1 if proof_pair else 0
    equivalent_boundary = 1 if (root_requires_non_root and proof_pair_detected == 1) else 0

    facts = [
        ("trackedLakeToolchainPathsPresent", present_count),
        ("rootPackageName", root_node["name"]),
        ("rootPackageLine", root_node["line"]),
        ("rootDefaultLibCount", len(root_default_libs)),
        ("rootDefaultLib", root_default_lib_name),
        ("rootGlobModel", root_glob_model),
        ("rootGlobRuntime", root_glob_runtime),
        ("rootGlobTheory", root_glob_theory),
        ("rootRequireCount", len(root_node["requires"])),
        ("rootManifestName", manifest_name(root_manifest, root_manifest_path)),
        ("rootManifestPackageCount", len(root_pkgs)),
        ("examplePackageName", example_node["name"]),
        ("examplePackageLine", example_node["line"]),
        ("exampleRequireCount", len(example_reqs)),
        ("exampleRequireNameLeanin", example_req_name_leanin),
        ("exampleRequirePathParent", example_req_path_parent),
        ("exampleRequirePath", example_req["path"] if example_req["path"] else "none"),
        ("exampleManifestName", manifest_name(example_manifest, example_manifest_path)),
        ("exampleManifestPackageCount", len(example_pkgs)),
        ("exampleManifestDepNameLeanin", example_manifest_dep_leanin),
        ("nonRootPackageCount", len(non_root_dirs)),
        ("nonRootPackageDirs", ",".join(non_root_dirs) if non_root_dirs else "none"),
        ("sealeanDependencyMatches", sealean_matches),
        ("modelBodiesInOneModule", model_bodies_one),
        ("baseDriversUnderTests", base_drivers),
        ("rootRequiresNonRootCount", len(root_requires_non_root)),
        ("rootRequiresNonRootDirs", ",".join(root_requires_non_root) if root_requires_non_root else "none"),
        ("proofPairDetected", proof_pair_detected),
        ("equivalentBoundary", equivalent_boundary),
        ("detected", equivalent_boundary),
        ("equivalentExposure", "core-proof-package-split-present-under-another-name" if equivalent_boundary else "core-proof-package-split-absent"),
        ("equivalentSurfaceUnderAnotherName", "sibling-core-proofs-package-pair" if equivalent_boundary else "none"),
        ("examplePackageClassification", example_classification),
    ]
    return 0, facts


# ---------------------------------------------------------------------------------------------------
# Synthetic detector controls
# ---------------------------------------------------------------------------------------------------

def write_file(path, content):
    p = Path(path)
    p.parent.mkdir(parents=True, exist_ok=True)
    p.write_text(content, encoding="utf-8")


def clone_tree(src, dst):
    if Path(dst).exists():
        shutil.rmtree(dst)
    shutil.copytree(src, dst)


def control_assert(cond, msg):
    if not cond:
        fail_setup(f"detector control behaved opposite its required result: {msg}")


def cp1_valid_tree(base):
    write_file(Path(base) / "lakefile.lean", """import Lake
open System Lake DSL

package leanin where
  version := v!"0.0.0"

require «leanin-core» from "leanin-core"
""")
    write_file(Path(base) / "lake-manifest.json", json.dumps({
        "version": "1.3.0",
        "packagesDir": ".lake/packages",
        "packages": [{
            "type": "path",
            "scope": "",
            "name": "«leanin-core»",
            "manifestFile": "lake-manifest.json",
            "inherited": False,
            "dir": "leanin-core",
            "copy": False,
            "configFile": "lakefile.lean",
        }],
        "name": "leanin",
        "lakeDir": ".lake",
        "fixedToolchain": True,
    }, indent=1))


def controls_cp1(workdir):
    work = Path(workdir)
    if work.exists():
        shutil.rmtree(work)
    positive = work / "positive"
    cp1_valid_tree(positive)
    status, _ = check_cp1_root(positive)
    control_assert(status == 0, "CP1 positive root image was rejected")

    def negative(label, mutate):
        copy = work / label
        clone_tree(positive, copy)
        mutate(copy)
        st, _ = check_cp1_root(copy)
        control_assert(st == 1, f"CP1 negative control {label} was accepted")

    def add_extra_require(copy, line):
        p = copy / "lakefile.lean"
        p.write_text(p.read_text() + line + "\n")

    negative("extra-proof-require", lambda c: add_extra_require(c, 'require «leanin-core-proofs» from "../leanin-core-proofs"'))
    negative("extra-sealean-require", lambda c: add_extra_require(c, 'require Sealean from "sealean"'))

    def replace_core_path(copy, new_path):
        p = copy / "lakefile.lean"
        text = p.read_text()
        old = 'require «leanin-core» from "leanin-core"'
        if old not in text:
            fail_setup("CP1 positive control lacks the sole core require line")
        p.write_text(text.replace(old, f'require «leanin-core» from "{new_path}"', 1))

    wrong_path = work / "wrong-core-path"
    clone_tree(positive, wrong_path)
    replace_core_path(wrong_path, "../leanin-core")
    st, facts = check_cp1_root(wrong_path)
    control_assert(st == 1, "CP1 negative control wrong-core-path was accepted")
    fact_map = dict(facts)
    control_assert(
        fact_map.get("requireCount") == 1,
        "CP1 wrong-core-path control changed the require count instead of the path binding",
    )
    control_assert(
        fact_map.get("requireCoreBindingExact") == 0,
        "CP1 wrong-core-path control did not exercise the core path binding",
    )

    def manifest_mutate(copy, fn):
        p = copy / "lake-manifest.json"
        data = json.loads(p.read_text())
        fn(data)
        p.write_text(json.dumps(data, indent=1))

    negative("manifest-wrong-dir", lambda c: manifest_mutate(c, lambda d: d["packages"][0].__setitem__("dir", "elsewhere")))
    negative("manifest-proof-entry", lambda c: manifest_mutate(c, lambda d: d["packages"].append({"name": "«leanin-core-proofs»", "dir": "leanin-core-proofs", "type": "path", "configFile": "lakefile.lean"})))
    negative("manifest-sealean-entry", lambda c: manifest_mutate(c, lambda d: d["packages"].append({"name": "Sealean", "dir": "sealean", "type": "git", "configFile": "lakefile.lean"})))
    negative("manifest-wrong-root-name", lambda c: manifest_mutate(c, lambda d: d.__setitem__("name", "other")))
    return 0


def cp2_valid_tree(base):
    write_file(Path(base) / "lean-toolchain", TOOLCHAIN_VALUE + "\n")
    write_file(Path(base) / CORE_LAKEFILE, """import Lake
open System Lake DSL

package «leanin-core» where
  version := v!"0.0.0"
  fixedToolchain := true

@[default_target] lean_lib LeanInCore where
  globs := #[.one `LeanInCore, .submodules `LeanInCore]
""")
    write_file(Path(base) / CORE_MANIFEST, json.dumps({
        "version": "1.3.0",
        "packagesDir": ".lake/packages",
        "packages": [],
        "name": "«leanin-core»",
        "lakeDir": ".lake",
        "fixedToolchain": True,
    }, indent=1))
    write_file(Path(base) / CORE_TOOLCHAIN, TOOLCHAIN_VALUE + "\n")
    write_file(Path(base) / CORE_ROOT, "module\npublic import LeanInCore.Model.RuntimeContract\n")
    write_file(Path(base) / CORE_MODEL, "module\npublic import Std\n\nnamespace LeanInCore.Model.RuntimeContract\n")


def controls_cp2(workdir):
    work = Path(workdir)
    if work.exists():
        shutil.rmtree(work)
    positive = work / "positive"
    cp2_valid_tree(positive)
    status, _ = check_cp2_package(positive)
    control_assert(status == 0, "CP2 positive core image was rejected")

    def positive_control(label, mutate):
        copy = work / label
        clone_tree(positive, copy)
        mutate(copy)
        st, _ = check_cp2_package(copy)
        control_assert(st == 0, f"CP2 positive control {label} was rejected")

    def negative(label, mutate):
        copy = work / label
        clone_tree(positive, copy)
        mutate(copy)
        st, _ = check_cp2_package(copy)
        control_assert(st == 1, f"CP2 negative control {label} was accepted")

    def append(path, text):
        write_file(path, read_text(path) + text)

    negative("extra-require", lambda c: append(c / CORE_LAKEFILE, '\nrequire Sealean from "sealean"\n'))
    negative("manifest-nonempty", lambda c: write_file(c / CORE_MANIFEST, json.dumps({"version": "1.3.0", "packages": [{"type": "path", "name": "«leanin-core-proofs»", "dir": "../leanin-core-proofs", "configFile": "lakefile.lean"}], "name": "«leanin-core»"})))
    negative("import-root-leanin", lambda c: append(c / CORE_ROOT, "public import LeanIn.Runtime.Io\n"))
    negative("import-proof-prefix", lambda c: append(c / CORE_MODEL, "public import LeanInCoreProofs.Model.SyncCoreConcrete\n"))
    negative("import-sealean", lambda c: append(c / CORE_MODEL, "public import Sealean.Foo\n"))
    negative("import-init-allowed-not-here", lambda c: append(c / CORE_MODEL, "public import LeanInCoreExtra.Foo\n"))
    negative("toolchain-mismatch", lambda c: write_file(c / CORE_TOOLCHAIN, "leanprover/lean4:v4.34.0\n"))
    negative("wrong-namespace", lambda c: write_file(c / CORE_MODEL, "module\npublic import Std\nnamespace Other.Model\n"))
    negative("missing-submodules", lambda c: write_file(c / CORE_LAKEFILE, """import Lake
open System Lake DSL
package «leanin-core» where
@[default_target] lean_lib LeanInCore where
  globs := #[.one `LeanInCore]
"""))
    positive_control("pruned-lake-forbidden-import", lambda c: write_file(c / "leanin-core/.lake/build/Extra.lean", "public import LeanIn.Runtime.Io\n"))
    negative("outside-module-tree-root-leanin-import", lambda c: write_file(c / "leanin-core/Extra.lean", "public import LeanIn.Runtime.Io\n"))
    negative("outside-module-tree-sealean-import", lambda c: write_file(c / "leanin-core/Nested/Extra.lean", "public import Sealean.Foo\n"))

    manifest_positive = work / "post-build-manifest-positive.json"
    write_file(manifest_positive, json.dumps({"version": "1.3.0", "packages": [], "name": "«leanin-core»"}, indent=1))
    st, _ = check_core_manifest_after_build(manifest_positive)
    control_assert(st == 0, "CP2 post-build manifest detector rejected a valid zero-package manifest")

    def post_manifest_negative(label, data):
        p = work / f"post-build-manifest-{label}.json"
        write_file(p, json.dumps(data, indent=1))
        st, _ = check_core_manifest_after_build(p)
        control_assert(st == 1, f"CP2 post-build manifest detector accepted changed manifest {label}")

    base_manifest = {"version": "1.3.0", "packages": [], "name": "«leanin-core»"}
    post_manifest_negative("extra-package", {**base_manifest, "packages": [{"type": "path", "name": "«leanin-core-proofs»", "dir": "../leanin-core-proofs", "configFile": "lakefile.lean"}]})
    post_manifest_negative("sealean-package", {**base_manifest, "packages": [{"type": "path", "name": "Sealean", "dir": "../sealean", "configFile": "lakefile.lean"}]})
    post_manifest_negative("wrong-name", {**base_manifest, "name": "«leanin-core-proofs»"})
    return 0


def cp3_valid_tree(base):
    write_file(Path(base) / "lean-toolchain", TOOLCHAIN_VALUE + "\n")
    write_file(Path(base) / PROOFS_LAKEFILE, """import Lake
open System Lake DSL

package «leanin-core-proofs» where
  version := v!"0.0.0"
  fixedToolchain := true

require «leanin-core» from "../leanin-core"

@[default_target] lean_lib LeanInCoreProofs where
  globs := #[.one `LeanInCoreProofs, .submodules `LeanInCoreProofs]
""")
    write_file(Path(base) / PROOFS_MANIFEST, json.dumps({
        "version": "1.3.0",
        "packagesDir": ".lake/packages",
        "packages": [{
            "type": "path",
            "scope": "",
            "name": "«leanin-core»",
            "manifestFile": "lake-manifest.json",
            "inherited": False,
            "dir": "../leanin-core",
            "copy": False,
            "configFile": "lakefile.lean",
        }],
        "name": "«leanin-core-proofs»",
        "lakeDir": ".lake",
        "fixedToolchain": True,
    }, indent=1))
    write_file(Path(base) / PROOFS_TOOLCHAIN, TOOLCHAIN_VALUE + "\n")
    write_file(Path(base) / PROOFS_ROOT, "module\npublic import LeanInCoreProofs.Model.SyncCoreConcrete\n")
    write_file(Path(base) / PROOFS_MODEL, """module
public import Std
public import LeanInCore.Model.RuntimeContract

namespace LeanInCoreProofs.Model.SyncCoreConcrete

open LeanInCore.Model.RuntimeContract

inductive CNodeState where
  | x
structure CChanState where
  x : Nat
structure CChanInv (c : CChanState) : Prop where
  x : True
structure CSemState where
  x : Nat
def cSemNew (permits : Nat) : CSemState := { x := permits }
""")
    write_file(Path(base) / CHANNEL_DRIVER_NEW, "/* channel driver */\n")
    write_file(Path(base) / SEMAPHORE_DRIVER_NEW, "/* semaphore driver */\n")


def controls_cp3(workdir):
    work = Path(workdir)
    if work.exists():
        shutil.rmtree(work)
    positive = work / "positive"
    cp3_valid_tree(positive)
    status, _ = check_cp3_package(positive)
    control_assert(status == 0, "CP3 positive proof-package image was rejected")

    def positive_control(label, mutate):
        copy = work / label
        clone_tree(positive, copy)
        mutate(copy)
        st, _ = check_cp3_package(copy)
        control_assert(st == 0, f"CP3 positive control {label} was rejected")

    def negative(label, mutate):
        copy = work / label
        clone_tree(positive, copy)
        mutate(copy)
        st, _ = check_cp3_package(copy)
        control_assert(st == 1, f"CP3 negative control {label} was accepted")

    def append(path, text):
        write_file(path, read_text(path) + text)

    negative("extra-require-root", lambda c: append(c / PROOFS_LAKEFILE, '\nrequire leanin from "../.."\n'))
    negative("manifest-wrong-dir", lambda c: write_file(c / PROOFS_MANIFEST, json.dumps({"version": "1.3.0", "packages": [{"type": "path", "name": "«leanin-core»", "dir": "../elsewhere", "configFile": "lakefile.lean"}], "name": "«leanin-core-proofs»"})))
    negative("manifest-sealean", lambda c: write_file(c / PROOFS_MANIFEST, json.dumps((lambda d: (d["packages"].append({"type": "path", "name": "Sealean", "dir": "../sealean", "configFile": "lakefile.lean"}), d)[1])(json.loads(read_text(c / PROOFS_MANIFEST))), indent=1)))
    negative("import-root", lambda c: append(c / PROOFS_MODEL, "import LeanIn.Runtime.Io\n"))
    negative("import-sealean", lambda c: append(c / PROOFS_MODEL, "import Sealean.Foo\n"))
    negative("missing-open", lambda c: write_file(c / PROOFS_MODEL, read_text(c / PROOFS_MODEL).replace("open LeanInCore.Model.RuntimeContract\n", "")))
    negative("missing-decl", lambda c: write_file(c / PROOFS_MODEL, read_text(c / PROOFS_MODEL).replace("def cSemNew (permits : Nat) : CSemState := { x := permits }\n", "")))
    negative("wrong-namespace", lambda c: write_file(c / PROOFS_MODEL, read_text(c / PROOFS_MODEL).replace("namespace LeanInCoreProofs.Model.SyncCoreConcrete", "namespace Other.SyncCore")))
    negative("toolchain-mismatch", lambda c: write_file(c / PROOFS_TOOLCHAIN, "leanprover/lean4:v4.34.0\n"))
    negative("missing-channel-driver", lambda c: (c / CHANNEL_DRIVER_NEW).unlink())
    negative("empty-channel-driver", lambda c: write_file(c / CHANNEL_DRIVER_NEW, ""))
    negative("missing-semaphore-driver", lambda c: (c / SEMAPHORE_DRIVER_NEW).unlink())
    positive_control("pruned-lake-forbidden-import", lambda c: write_file(c / "leanin-core-proofs/.lake/build/Extra.lean", "import LeanIn.Runtime.Io\n"))
    negative("outside-module-tree-root-leanin-import", lambda c: write_file(c / "leanin-core-proofs/Extra.lean", "import LeanIn.Runtime.Io\n"))
    negative("outside-module-tree-sealean-import", lambda c: write_file(c / "leanin-core-proofs/Nested/Extra.lean", "import Sealean.Foo\n"))

    manifest_positive = work / "post-build-manifest-positive.json"
    write_file(manifest_positive, json.dumps(json.loads(read_text(positive / PROOFS_MANIFEST)), indent=1))
    st, _ = check_proof_manifest_after_build(manifest_positive)
    control_assert(st == 0, "CP3 post-build manifest detector rejected a valid one-core-package manifest")

    def post_manifest_negative(label, fn):
        data = json.loads(read_text(positive / PROOFS_MANIFEST))
        fn(data)
        p = work / f"post-build-manifest-{label}.json"
        write_file(p, json.dumps(data, indent=1))
        st, _ = check_proof_manifest_after_build(p)
        control_assert(st == 1, f"CP3 post-build manifest detector accepted changed manifest {label}")

    post_manifest_negative("extra-package", lambda d: d["packages"].append({"type": "path", "name": "«leanin-core-proofs»", "dir": "..", "configFile": "lakefile.lean"}))
    post_manifest_negative("sealean-package", lambda d: d["packages"].append({"type": "git", "name": "Sealean", "dir": "../sealean", "configFile": "lakefile.lean"}))
    post_manifest_negative("wrong-dir", lambda d: d["packages"][0].__setitem__("dir", "../elsewhere"))
    post_manifest_negative("wrong-name", lambda d: d.__setitem__("name", "«leanin-core»"))
    return 0


def cp4_valid_tree(base):
    write_file(Path(base) / CORE_MODEL, "module\npublic import Std\n\nnamespace LeanInCore.Model.RuntimeContract\n")
    write_file(Path(base) / CORE_ROOT, "module\npublic import LeanInCore.Model.RuntimeContract\n")
    write_file(Path(base) / PROOFS_MODEL, """module
public import Std
public import LeanInCore.Model.RuntimeContract

namespace LeanInCoreProofs.Model.SyncCoreConcrete

open LeanInCore.Model.RuntimeContract

inductive CNodeState where
  | x
structure CChanState where
  x : Nat
""")
    write_file(Path(base) / PROOFS_ROOT, "module\npublic import LeanInCoreProofs.Model.SyncCoreConcrete\n")
    write_file(Path(base) / EVENT_LOOP, "module\npublic import LeanInCore.Model.RuntimeContract\n\nnamespace LeanIn.EventLoopSeam\n")


def controls_cp4(workdir):
    work = Path(workdir)
    if work.exists():
        shutil.rmtree(work)
    positive = work / "positive"
    cp4_valid_tree(positive)
    status, _ = check_cp4(positive)
    control_assert(status == 0, "CP4 positive migrated layout was rejected")

    def negative(label, mutate):
        copy = work / label
        clone_tree(positive, copy)
        mutate(copy)
        st, _ = check_cp4(copy)
        control_assert(st == 1, f"CP4 negative control {label} was accepted")

    negative("restored-old-path", lambda c: write_file(c / OLD_MODEL, "namespace LeanIn.Model.RuntimeContract\n"))
    negative("duplicate-runtime-contract-path", lambda c: write_file(c / "leanin-core/LeanInCore/Model/Extra/RuntimeContract.lean", "module\n"))
    negative("old-namespace-facade", lambda c: write_file(c / "LeanIn/Model/OldFacade.lean", "namespace LeanIn.Model.RuntimeContract\n"))
    negative("alias-shim", lambda c: write_file(c / "LeanIn/Model/Shim.lean", "abbrev OldCap := LeanIn.Model.RuntimeContract.CapabilityKind\n"))
    negative("core-concrete-marker", lambda c: write_file(c / CORE_MODEL, read_text(c / CORE_MODEL) + "inductive CNodeState where\n  | x\n"))
    negative("event-loop-old-token", lambda c: write_file(c / EVENT_LOOP, read_text(c / EVENT_LOOP) + "def oldRef := LeanIn.Model.RuntimeContract.x\n"))
    return 0


def cp5_valid_tree(base):
    write_file(Path(base) / CHANNEL_DRIVER_NEW, "/* channel driver */\n")
    write_file(Path(base) / SEMAPHORE_DRIVER_NEW, "/* semaphore driver */\n")


def controls_cp5(workdir):
    work = Path(workdir)
    if work.exists():
        shutil.rmtree(work)
    positive = work / "positive"
    cp5_valid_tree(positive)
    status, _ = check_cp5(positive)
    control_assert(status == 0, "CP5 positive migrated driver layout was rejected")

    def negative(label, mutate):
        copy = work / label
        clone_tree(positive, copy)
        mutate(copy)
        st, _ = check_cp5(copy)
        control_assert(st == 1, f"CP5 negative control {label} was accepted")

    negative("old-channel-path", lambda c: write_file(c / "tests/sync-core-channel-trace-driver.c", "/* old */\n"))
    negative("duplicate-under-core", lambda c: write_file(c / "leanin-core/C/sync-core-channel-trace-driver.c", "/* dup */\n"))
    negative("missing-semaphore-driver", lambda c: (c / SEMAPHORE_DRIVER_NEW).unlink())
    negative("empty-channel-driver", lambda c: write_file(c / CHANNEL_DRIVER_NEW, ""))
    negative("old-semaphore-path", lambda c: write_file(c / "tests/sync-core-semaphore-waiter-trace-driver.c", "/* old */\n"))
    return 0


# ---------------------------------------------------------------------------------------------------
# CLI entry
# ---------------------------------------------------------------------------------------------------

def main():
    if len(sys.argv) < 2:
        fail_setup("detector usage: <command> [args]")
    cmd = sys.argv[1]
    args = sys.argv[2:]
    try:
        if cmd == "check-cp1-root":
            status, facts = check_cp1_root(args[0])
            emit(facts)
            sys.exit(status)
        if cmd == "check-cp2-package":
            status, facts = check_cp2_package(args[0])
            emit(facts)
            sys.exit(status)
        if cmd == "check-cp3-package":
            status, facts = check_cp3_package(args[0])
            emit(facts)
            sys.exit(status)
        if cmd == "check-cp4":
            status, facts = check_cp4(args[0])
            emit(facts)
            sys.exit(status)
        if cmd == "check-cp5":
            status, facts = check_cp5(args[0])
            emit(facts)
            sys.exit(status)
        if cmd == "check-core-manifest":
            status, facts = check_core_manifest_after_build(args[0])
            emit(facts)
            sys.exit(status)
        if cmd == "check-proof-manifest":
            status, facts = check_proof_manifest_after_build(args[0])
            emit(facts)
            sys.exit(status)
        if cmd == "base-absence":
            status, facts = check_base_absence(args[0])
            emit(facts)
            sys.exit(status)
        if cmd == "base-detector-validity":
            status, facts = check_base_detector_validity(args[0])
            emit(facts)
            sys.exit(status)
        if cmd == "base-equivalent-status":
            status, facts = check_base_equivalent_status(args[0])
            emit(facts)
            sys.exit(status)
        if cmd == "controls-cp1":
            controls_cp1(args[0])
            sys.exit(0)
        if cmd == "controls-cp2":
            controls_cp2(args[0])
            sys.exit(0)
        if cmd == "controls-cp3":
            controls_cp3(args[0])
            sys.exit(0)
        if cmd == "controls-cp4":
            controls_cp4(args[0])
            sys.exit(0)
        if cmd == "controls-cp5":
            controls_cp5(args[0])
            sys.exit(0)
        fail_setup(f"unknown detector command: {cmd}")
    except SetupError as exc:
        print(f"detector setup error: {exc}", file=sys.stderr)
        sys.exit(2)


if __name__ == "__main__":
    main()
PY

# =====================================================================================================
# CP1 — root/default/LeanIn build resolves and builds «leanin-core» only
# =====================================================================================================

run_cp1() {
  local work="$tmp/cp1"
  mkdir -p "$work" || setup_error "cannot create CP1 scratch directory"
  local log="$work/detector.err" rc=0

  python3 "$detector_py" controls-cp1 "$work/controls" >/dev/null 2>"$work/controls.err" ||
    setup_error "CP1 parser detector controls did not hold" "$(cat "$work/controls.err" 2>/dev/null || true)"
  control_cp1_artifacts "$work/controls-artifacts"

  local facts="$work/root.facts"
  rc=0
  python3 "$detector_py" check-cp1-root "$repo_root" >"$facts" 2>"$log" || rc=$?
  if [ "$rc" -eq 1 ]; then
    assertion_failed "root require/manifest graph relation failed" "$(cat "$log")" "$(cat "$facts")"
  elif [ "$rc" -ne 0 ]; then
    setup_error "CP1 root graph detector failed" "$(cat "$log")"
  fi

  local scratch="$work/scratch"
  mkdir -p "$scratch" || setup_error "cannot create CP1 build scratch directory"
  cp -a "$repo_root/LeanIn" "$scratch/" || setup_error "cannot copy root LeanIn/"
  cp -a "$repo_root/LeanIn.lean" "$scratch/" || setup_error "cannot copy root LeanIn.lean"
  cp -a "$repo_root/c" "$scratch/" || setup_error "cannot copy root c/"
  cp -a "$repo_root/lakefile.lean" "$scratch/" || setup_error "cannot copy root lakefile.lean"
  cp -a "$repo_root/lake-manifest.json" "$scratch/" || setup_error "cannot copy root lake-manifest.json"
  cp -a "$repo_root/lean-toolchain" "$scratch/" || setup_error "cannot copy root lean-toolchain"
  [ -f "$repo_root/LICENSE" ] && { cp -a "$repo_root/LICENSE" "$scratch/" || setup_error "cannot copy LICENSE"; }
  [ -f "$repo_root/NOTICE" ] && { cp -a "$repo_root/NOTICE" "$scratch/" || setup_error "cannot copy NOTICE"; }
  copy_tree_no_lake "$repo_root/leanin-core" "$scratch/leanin-core"
  copy_tree_no_lake "$repo_root/leanin-core-proofs" "$scratch/leanin-core-proofs"
  if [ ! -f "$scratch/leanin-core/lakefile.lean" ] || [ ! -f "$scratch/leanin-core-proofs/lakefile.lean" ]; then
    setup_error "CP1 affirmative input control: both package lakefiles must exist in the scratch copy before build"
  fi
  local proof_tree_before="$work/proof-tree.before"
  tree_manifest "$scratch/leanin-core-proofs" >"$proof_tree_before" ||
    setup_error "cannot record proof-package tree before CP1 build"

  bounded_build "$work/build-default.log" "$scratch" build
  bounded_build "$work/build-leanin.log" "$scratch" build LeanIn
  bounded_build "$work/build-runtime-contract.log" "$scratch" build LeanInCore.Model.RuntimeContract

  local leanin_olean
  leanin_olean="$(find "$scratch/.lake/build/lib/lean" -type f \( -name 'LeanIn.olean' -o -path '*/LeanIn/*.olean' \) 2>/dev/null | head -n 1 || true)"
  [ -n "$leanin_olean" ] ||
    assertion_failed "root LeanIn build artifacts are absent after lake build and lake build LeanIn"
  [ -f "$scratch/leanin-core/.lake/build/lib/lean/LeanInCore/Model/RuntimeContract.olean" ] ||
    assertion_failed "core RuntimeContract.olean is absent after root build" \
      "$scratch/leanin-core/.lake/build/lib/lean/LeanInCore/Model/RuntimeContract.olean"
  local artifact_hit
  artifact_hit="$(proofs_lake_artifact "$scratch")"
  [ -z "$artifact_hit" ] ||
    assertion_failed "proof package .lake directory was created by the root build" "$artifact_hit"
  artifact_hit="$(proof_olean_artifact "$scratch")"
  [ -z "$artifact_hit" ] ||
    assertion_failed "a LeanInCoreProofs .olean appeared in the root build scratch copy" "$artifact_hit"
  if [ ! -d "$scratch/leanin-core-proofs" ] || [ -L "$scratch/leanin-core-proofs" ] ||
    [ ! -f "$scratch/leanin-core-proofs/lakefile.lean" ] ||
    [ ! -f "$scratch/leanin-core-proofs/LeanInCoreProofs.lean" ]; then
    assertion_failed "proof package source tree was removed or replaced during root build" \
      "$scratch/leanin-core-proofs"
  fi
  local proof_tree_after="$work/proof-tree.after"
  if ! tree_manifest "$scratch/leanin-core-proofs" >"$proof_tree_after"; then
    if [ ! -d "$scratch/leanin-core-proofs" ]; then
      assertion_failed "proof package source tree was removed during root build" \
        "$scratch/leanin-core-proofs"
    fi
    setup_error "cannot record proof-package tree after CP1 build"
  fi
  tree_unchanged "$proof_tree_before" "$proof_tree_after" ||
    assertion_failed "proof package source tree changed during root build" \
      "$(diff -u "$proof_tree_before" "$proof_tree_after" | head -n 20)"

  local post_facts="$work/post-build.facts" post_rc=0
  python3 "$detector_py" check-cp1-root "$scratch" >"$post_facts" 2>"$work/post-build.err" || post_rc=$?
  if [ "$post_rc" -eq 1 ]; then
    assertion_failed "root manifest/require graph changed during root build" "$(cat "$work/post-build.err")" "$(cat "$post_facts")"
  elif [ "$post_rc" -ne 0 ]; then
    setup_error "CP1 post-build root graph detector failed" "$(cat "$work/post-build.err")"
  fi
  artifact_hit="$(sealean_artifact "$scratch")"
  [ -z "$artifact_hit" ] ||
    assertion_failed "a Sealean package directory or artifact appeared in the root build scratch copy" "$artifact_hit"

  emit_record_from_facts "cp1" "$facts" \
    "defaultBuildExit=0" "leanInBuildExit=0" "rootModelBuildExit=0" "leanInOleanPresent=1" \
    "coreModelOleanPresent=1" "proofsLakeAbsent=1" "proofOleanMatches=0" \
    "proofSourcePresent=1" "proofSourceUnchanged=1" "rootManifestPostBuildCoreOnly=1" \
    "sealeanArtifactMatches=0" "controls=ok"
  printf 'core-package-contract: CP1 relations hold\n' >&2
}

# =====================================================================================================
# CP2 — «leanin-core» builds standalone and dependency-light
# =====================================================================================================

run_cp2() {
  local work="$tmp/cp2"
  mkdir -p "$work" || setup_error "cannot create CP2 scratch directory"

  python3 "$detector_py" controls-cp2 "$work/controls" >/dev/null 2>"$work/controls.err" ||
    setup_error "CP2 parser/import detector controls did not hold" "$(cat "$work/controls.err" 2>/dev/null || true)"
  control_sealean_artifacts "$work/controls-artifacts"

  local facts="$work/package.facts" log="$work/package.err" rc=0
  python3 "$detector_py" check-cp2-package "$repo_root" >"$facts" 2>"$log" || rc=$?
  if [ "$rc" -eq 1 ]; then
    assertion_failed "leanin-core package graph/import relation failed" "$(cat "$log")" "$(cat "$facts")"
  elif [ "$rc" -ne 0 ]; then
    setup_error "CP2 package detector failed" "$(cat "$log")"
  fi

  local scratch="$work/scratch"
  mkdir -p "$scratch" || setup_error "cannot create CP2 build scratch parent"
  copy_tree_no_lake "$repo_root/leanin-core" "$scratch/leanin-core"
  [ -f "$repo_root/LICENSE" ] && { cp -a "$repo_root/LICENSE" "$scratch/" || setup_error "cannot copy LICENSE"; }
  [ -f "$repo_root/NOTICE" ] && { cp -a "$repo_root/NOTICE" "$scratch/" || setup_error "cannot copy NOTICE"; }

  bounded_build "$work/build.log" "$scratch/leanin-core" build

  [ -f "$scratch/leanin-core/.lake/build/lib/lean/LeanInCore.olean" ] ||
    assertion_failed "standalone core build did not create LeanInCore.olean"
  [ -f "$scratch/leanin-core/.lake/build/lib/lean/LeanInCore/Model/RuntimeContract.olean" ] ||
    assertion_failed "standalone core build did not create LeanInCore/Model/RuntimeContract.olean"

  local post_facts="$work/post-build.facts" post_rc=0
  python3 "$detector_py" check-core-manifest "$scratch/leanin-core/lake-manifest.json" \
    >"$post_facts" 2>"$work/post-build.err" || post_rc=$?
  if [ "$post_rc" -eq 1 ]; then
    assertion_failed "standalone core build changed the zero-package manifest" "$(cat "$work/post-build.err")" "$(cat "$post_facts")"
  elif [ "$post_rc" -ne 0 ]; then
    setup_error "CP2 post-build manifest detector failed" "$(cat "$work/post-build.err")"
  fi
  local artifact_hit
  artifact_hit="$(sealean_artifact "$scratch")"
  [ -z "$artifact_hit" ] ||
    assertion_failed "a Sealean package artifact appeared in the standalone core build" "$artifact_hit"

  emit_record_from_facts "cp2" "$facts" \
    "defaultBuildExit=0" "coreOleanPresent=1" "coreModelOleanPresent=1" \
    "postBuildManifestEmpty=1" "sealeanArtifactMatches=0" "controls=ok"
  printf 'core-package-contract: CP2 relations hold\n' >&2
}

# =====================================================================================================
# CP3 — «leanin-core-proofs» builds separately, depends only on core, holds concrete model/drivers
# =====================================================================================================

run_cp3() {
  local work="$tmp/cp3"
  mkdir -p "$work" || setup_error "cannot create CP3 scratch directory"

  python3 "$detector_py" controls-cp3 "$work/controls" >/dev/null 2>"$work/controls.err" ||
    setup_error "CP3 parser/import/concrete-model detector controls did not hold" "$(cat "$work/controls.err" 2>/dev/null || true)"
  control_sealean_artifacts "$work/controls-artifacts"

  local facts="$work/package.facts" log="$work/package.err" rc=0
  python3 "$detector_py" check-cp3-package "$repo_root" >"$facts" 2>"$log" || rc=$?
  if [ "$rc" -eq 1 ]; then
    assertion_failed "leanin-core-proofs package graph/import/concrete-model relation failed" "$(cat "$log")" "$(cat "$facts")"
  elif [ "$rc" -ne 0 ]; then
    setup_error "CP3 package detector failed" "$(cat "$log")"
  fi

  local scratch="$work/scratch"
  mkdir -p "$scratch" || setup_error "cannot create CP3 build scratch parent"
  copy_tree_no_lake "$repo_root/leanin-core" "$scratch/leanin-core"
  copy_tree_no_lake "$repo_root/leanin-core-proofs" "$scratch/leanin-core-proofs"
  [ -f "$repo_root/LICENSE" ] && { cp -a "$repo_root/LICENSE" "$scratch/" || setup_error "cannot copy LICENSE"; }
  [ -f "$repo_root/NOTICE" ] && { cp -a "$repo_root/NOTICE" "$scratch/" || setup_error "cannot copy NOTICE"; }
  [ ! -e "$scratch/lakefile.lean" ] ||
    setup_error "CP3 scratch parent unexpectedly contains a root package lakefile"

  bounded_build "$work/build.log" "$scratch/leanin-core-proofs" build

  [ -f "$scratch/leanin-core-proofs/.lake/build/lib/lean/LeanInCoreProofs/Model/SyncCoreConcrete.olean" ] ||
    assertion_failed "separate proof build did not create LeanInCoreProofs/Model/SyncCoreConcrete.olean"
  [ -f "$scratch/leanin-core/.lake/build/lib/lean/LeanInCore/Model/RuntimeContract.olean" ] ||
    assertion_failed "separate proof build did not resolve/build sibling core RuntimeContract.olean"

  local post_facts="$work/post-build.facts" post_rc=0
  python3 "$detector_py" check-proof-manifest "$scratch/leanin-core-proofs/lake-manifest.json" \
    >"$post_facts" 2>"$work/post-build.err" || post_rc=$?
  if [ "$post_rc" -eq 1 ]; then
    assertion_failed "separate proof build changed the one-core-package manifest" "$(cat "$work/post-build.err")" "$(cat "$post_facts")"
  elif [ "$post_rc" -ne 0 ]; then
    setup_error "CP3 post-build manifest detector failed" "$(cat "$work/post-build.err")"
  fi
  local artifact_hit
  artifact_hit="$(sealean_artifact "$scratch")"
  [ -z "$artifact_hit" ] ||
    assertion_failed "a Sealean artifact appeared in the separate proof build" "$artifact_hit"

  emit_record_from_facts "cp3" "$facts" \
    "defaultBuildExit=0" "proofModelOleanPresent=1" \
    "coreModelOleanPresent=1" "postBuildManifestCoreOnly=1" \
    "sealeanArtifactMatches=0" "controls=ok"
  printf 'core-package-contract: CP3 relations hold\n' >&2
}

# =====================================================================================================
# CP4 — RuntimeContract split migration
# =====================================================================================================

run_cp4() {
  local work="$tmp/cp4"
  mkdir -p "$work" || setup_error "cannot create CP4 scratch directory"

  python3 "$detector_py" controls-cp4 "$work/controls" >/dev/null 2>"$work/controls.err" ||
    setup_error "CP4 migration detector controls did not hold" "$(cat "$work/controls.err" 2>/dev/null || true)"

  local facts="$work/root.facts" log="$work/root.err" rc=0
  python3 "$detector_py" check-cp4 "$repo_root" >"$facts" 2>"$log" || rc=$?
  if [ "$rc" -eq 1 ]; then
    assertion_failed "RuntimeContract split migration paths/namespaces relation failed" "$(cat "$log")" "$(cat "$facts")"
  elif [ "$rc" -ne 0 ]; then
    setup_error "CP4 detector failed" "$(cat "$log")"
  fi

  emit_record_from_facts "cp4" "$facts" "controls=ok"
  printf 'core-package-contract: CP4 relations hold\n' >&2
}

# =====================================================================================================
# CP5 — trace harness driver path migration
# =====================================================================================================

run_cp5() {
  local work="$tmp/cp5"
  mkdir -p "$work" || setup_error "cannot create CP5 scratch directory"

  python3 "$detector_py" controls-cp5 "$work/controls" >/dev/null 2>"$work/controls.err" ||
    setup_error "CP5 trace-driver path detector controls did not hold" "$(cat "$work/controls.err" 2>/dev/null || true)"

  local facts="$work/root.facts" log="$work/root.err" rc=0
  python3 "$detector_py" check-cp5 "$repo_root" >"$facts" 2>"$log" || rc=$?
  if [ "$rc" -eq 1 ]; then
    assertion_failed "trace-driver path migration relation failed" "$(cat "$log")" "$(cat "$facts")"
  elif [ "$rc" -ne 0 ]; then
    setup_error "CP5 detector failed" "$(cat "$log")"
  fi

  emit_record_from_facts "cp5" "$facts" "controls=ok"
  printf 'core-package-contract: CP5 relations hold\n' >&2
}

# =====================================================================================================
# base — absence observation on an isolated base archive with three named roles
# =====================================================================================================

path_type_listing() {
  # path_type_listing <dir> <out> — sorted `type<TAB>relative-path` entries below the directory.
  local dir="$1" out="$2"
  ( cd "$dir" && find . -mindepth 1 -printf '%y\t%P\n' | LC_ALL=C sort ) >"$out" || return 1
}

verify_base_root() {
  # verify_base_root <candidate> <reference> <workdir> — 0 identical; 1 with differing path on stdout.
  local cand="$1" ref="$2" work="$3"
  mkdir -p "$work" || return 1
  local cand_list="$work/candidate.types" ref_list="$work/reference.types"
  path_type_listing "$cand" "$cand_list" || {
    printf 'cannot list candidate paths\n'
    return 1
  }
  path_type_listing "$ref" "$ref_list" || {
    printf 'cannot list reference paths\n'
    return 1
  }
  if ! cmp -s "$cand_list" "$ref_list"; then
    local bad
    bad="$({ comm -23 "$cand_list" "$ref_list"; comm -13 "$cand_list" "$ref_list"; } |
      head -n 1 | cut -f2-)"
    printf 'path/type set differs at: %s\n' "${bad:-<unlisted>}"
    return 1
  fi
  local typ rel tgt_c tgt_r
  while IFS=$'\t' read -r typ rel; do
    case "$typ" in
    f)
      if ! cmp -s "$cand/$rel" "$ref/$rel"; then
        printf 'regular file bytes differ at: %s\n' "$rel"
        return 1
      fi
      ;;
    l)
      tgt_c="$(readlink -- "$cand/$rel")"
      tgt_r="$(readlink -- "$ref/$rel")"
      if [ "$tgt_c" != "$tgt_r" ]; then
        printf 'symlink target differs at: %s\n' "$rel"
        return 1
      fi
      ;;
    d) ;;
    *)
      printf 'unsupported path type %s at: %s\n' "$typ" "$rel"
      return 1
      ;;
    esac
  done <"$ref_list"
  return 0
}

run_base() {
  command -v git >/dev/null 2>&1 ||
    setup_error "git is unavailable; base mode requires git and tar for the pinned reference extraction"
  command -v tar >/dev/null 2>&1 ||
    setup_error "tar is unavailable; base mode requires git and tar for the pinned reference extraction"

  local root
  if [ -z "$base_root" ]; then
    root="$tmp/base-archive"
    mkdir -p "$root" || setup_error "cannot create the isolated base archive directory"
    if ! git archive "$base_commit" 2>"$tmp/base-archive.err" | tar -x -C "$root"; then
      setup_error "could not extract the isolated base archive for $base_commit" "$(cat "$tmp/base-archive.err")"
    fi
  else
    root="$base_root"
    case "$root" in
    /*) ;;
    *) setup_error "--base-root must be an absolute path: $root" ;;
    esac
    [ -d "$root" ] || setup_error "base archive directory is missing: $root"
  fi
  root="$(cd "$root" && pwd -P)" || setup_error "cannot resolve the base archive directory"
  case "$root" in
  "$repo_real" | "$repo_real"/*) setup_error "base archive directory lies inside the repository: $root" ;;
  esac

  local reference="$tmp/base-reference"
  mkdir -p "$reference" || setup_error "cannot create the isolated reference archive directory"
  if ! git archive "$base_commit" 2>"$tmp/base-reference.err" | tar -x -C "$reference"; then
    setup_error "could not extract the pinned reference archive for $base_commit" "$(cat "$tmp/base-reference.err")"
  fi
  reference="$(cd "$reference" && pwd -P)" || setup_error "cannot resolve the reference archive directory"

  local root_diff
  if ! root_diff="$(verify_base_root "$root" "$reference" "$tmp/verify-root")"; then
    setup_error "base root differs from the pinned archive of $base_commit: $root" "$root_diff"
  fi

  # Same-invocation root-verification controls.
  local clean="$tmp/root-control-clean"
  cp -a "$reference" "$clean" || setup_error "cannot copy reference archive for base-root clean control"
  if ! verify_base_root "$clean" "$reference" "$tmp/verify-clean" >"$tmp/verify-clean.log" 2>&1; then
    setup_error "base-root verification control rejected a clean archive copy" "$(cat "$tmp/verify-clean.log")"
  fi
  local mutated="$tmp/root-control-mutated-readme"
  cp -a "$reference" "$mutated" || setup_error "cannot copy reference archive for base-root mutated control"
  [ -f "$mutated/README.md" ] || setup_error "base reference archive lacks README.md for the mutated control"
  printf 'x' >>"$mutated/README.md" || setup_error "cannot mutate README.md control copy"
  if verify_base_root "$mutated" "$reference" "$tmp/verify-mutated" >"$tmp/verify-mutated.log" 2>&1; then
    setup_error "base-root verification control accepted a copy with mutated README.md"
  fi
  local added="$tmp/root-control-added"
  cp -a "$reference" "$added" || setup_error "cannot copy reference archive for base-root added-file control"
  printf 'x\n' >"$added/added-control-file.txt" || setup_error "cannot create added-file control copy"
  if verify_base_root "$added" "$reference" "$tmp/verify-added" >"$tmp/verify-added.log" 2>&1; then
    setup_error "base-root verification control accepted a copy with an added file"
  fi

  # Controls for the absence detector on copies of the verified reference archive.
  local ctrl_clean="$tmp/ctrl-absence-clean"
  cp -a "$reference" "$ctrl_clean" || setup_error "cannot copy reference for absence clean control"
  local abs_rc=0
  python3 "$detector_py" base-absence "$ctrl_clean" >"$tmp/ctrl-absence-clean.facts" 2>"$tmp/ctrl-absence-clean.err" || abs_rc=$?
  if [ "$abs_rc" -ne 0 ]; then
    setup_error "base absence detector rejected a clean base copy" "$(cat "$tmp/ctrl-absence-clean.err")" "$(cat "$tmp/ctrl-absence-clean.facts")"
  fi
  local ctrl_req="$tmp/ctrl-absence-require"
  cp -a "$reference" "$ctrl_req" || setup_error "cannot copy reference for absence require control"
  printf '\nrequire «leanin-core» from "leanin-core"\n' >>"$ctrl_req/lakefile.lean" ||
    setup_error "cannot append synthetic require to control lakefile"
  abs_rc=0
  python3 "$detector_py" base-absence "$ctrl_req" >"$tmp/ctrl-absence-require.facts" 2>"$tmp/ctrl-absence-require.err" || abs_rc=$?
  if [ "$abs_rc" -ne 1 ]; then
    setup_error "base absence detector behaved opposite on synthetic require control (exit $abs_rc)"
  fi
  local ctrl_core="$tmp/ctrl-absence-core-lakefile"
  cp -a "$reference" "$ctrl_core" || setup_error "cannot copy reference for absence core-lakefile control"
  mkdir -p "$ctrl_core/leanin-core" || setup_error "cannot create synthetic leanin-core directory"
  printf 'import Lake\npackage «leanin-core» where\n' >"$ctrl_core/leanin-core/lakefile.lean" ||
    setup_error "cannot write synthetic core lakefile marker"
  abs_rc=0
  python3 "$detector_py" base-absence "$ctrl_core" >"$tmp/ctrl-absence-core.facts" 2>"$tmp/ctrl-absence-core.err" || abs_rc=$?
  if [ "$abs_rc" -ne 1 ]; then
    setup_error "base absence detector behaved opposite on synthetic core package marker (exit $abs_rc)"
  fi
  local ctrl_proofs="$tmp/ctrl-absence-proofs-lakefile"
  cp -a "$reference" "$ctrl_proofs" || setup_error "cannot copy reference for absence proofs-lakefile control"
  mkdir -p "$ctrl_proofs/leanin-core-proofs" || setup_error "cannot create synthetic leanin-core-proofs directory"
  printf 'import Lake\npackage «leanin-core-proofs» where\n' >"$ctrl_proofs/leanin-core-proofs/lakefile.lean" ||
    setup_error "cannot write synthetic proofs lakefile marker"
  abs_rc=0
  python3 "$detector_py" base-absence "$ctrl_proofs" >"$tmp/ctrl-absence-proofs.facts" 2>"$tmp/ctrl-absence-proofs.err" || abs_rc=$?
  if [ "$abs_rc" -ne 1 ]; then
    setup_error "base absence detector behaved opposite on synthetic proofs package marker (exit $abs_rc)"
  fi

  # Controls for the equivalent-exposure detector.
  local equiv_rc=0
  python3 "$detector_py" base-equivalent-status "$ctrl_clean" >"$tmp/ctrl-equiv-clean.facts" 2>"$tmp/ctrl-equiv-clean.err" || equiv_rc=$?
  [ "$equiv_rc" -eq 0 ] || setup_error "equivalent-exposure detector failed on clean base copy" "$(cat "$tmp/ctrl-equiv-clean.err")"
  expect_fact "equiv clean control" "$tmp/ctrl-equiv-clean.facts" "equivalentBoundary" "0"

  local ctrl_pair="$tmp/ctrl-equiv-pair"
  cp -a "$reference" "$ctrl_pair" || setup_error "cannot copy reference for near-equivalent pair control"
  printf '\nrequire altCore from "alt-core"\n' >>"$ctrl_pair/lakefile.lean" ||
    setup_error "cannot append synthetic root require for pair control"
  mkdir -p "$ctrl_pair/alt-core" "$ctrl_pair/alt-proofs" ||
    setup_error "cannot create synthetic sibling package dirs"
  printf 'import Lake\nopen System Lake DSL\n\npackage altCore where\n  version := v!"0.0.0"\n' >"$ctrl_pair/alt-core/lakefile.lean" ||
    setup_error "cannot write synthetic alt-core lakefile"
  printf 'import Lake\nopen System Lake DSL\n\npackage altProofs where\n  version := v!"0.0.0"\n\nrequire altCore from "../alt-core"\n' >"$ctrl_pair/alt-proofs/lakefile.lean" ||
    setup_error "cannot write synthetic alt-proofs lakefile"
  equiv_rc=0
  python3 "$detector_py" base-equivalent-status "$ctrl_pair" >"$tmp/ctrl-equiv-pair.facts" 2>"$tmp/ctrl-equiv-pair.err" || equiv_rc=$?
  [ "$equiv_rc" -eq 0 ] || setup_error "equivalent-exposure detector failed on synthetic pair control" "$(cat "$tmp/ctrl-equiv-pair.err")"
  expect_fact "equiv pair control" "$tmp/ctrl-equiv-pair.facts" "equivalentBoundary" "1"
  expect_fact "equiv pair control" "$tmp/ctrl-equiv-pair.facts" "detected" "1"

  local ctrl_partial="$tmp/ctrl-equiv-partial"
  cp -a "$reference" "$ctrl_partial" || setup_error "cannot copy reference for near-equivalent partial control"
  printf '\nrequire altCore from "alt-core"\n' >>"$ctrl_partial/lakefile.lean" ||
    setup_error "cannot append synthetic root require for partial control"
  mkdir -p "$ctrl_partial/alt-core" || setup_error "cannot create synthetic partial sibling dir"
  printf 'import Lake\nopen System Lake DSL\n\npackage altCore where\n  version := v!"0.0.0"\n' >"$ctrl_partial/alt-core/lakefile.lean" ||
    setup_error "cannot write synthetic partial alt-core lakefile"
  equiv_rc=0
  python3 "$detector_py" base-equivalent-status "$ctrl_partial" >"$tmp/ctrl-equiv-partial.facts" 2>"$tmp/ctrl-equiv-partial.err" || equiv_rc=$?
  [ "$equiv_rc" -eq 0 ] || setup_error "equivalent-exposure detector failed on synthetic partial control" "$(cat "$tmp/ctrl-equiv-partial.err")"
  expect_fact "equiv partial control" "$tmp/ctrl-equiv-partial.facts" "equivalentBoundary" "0"

  # Role 1: absence-evidence on the verified base root.
  local absence_facts="$tmp/base-absence.facts" absence_rc=0
  python3 "$detector_py" base-absence "$root" >"$absence_facts" 2>"$tmp/base-absence.err" || absence_rc=$?
  if [ "$absence_rc" -eq 1 ]; then
    setup_error "base archive exposes the intended package boundary or differs from the recorded absence observation" \
      "$(cat "$tmp/base-absence.err")" "$(cat "$absence_facts")"
  elif [ "$absence_rc" -ne 0 ]; then
    setup_error "base absence detector failed" "$(cat "$tmp/base-absence.err")"
  fi

  # Role 2: detector-validity-control on the same archive.
  local validity_facts="$tmp/base-validity.facts" validity_rc=0
  python3 "$detector_py" base-detector-validity "$root" >"$validity_facts" 2>"$tmp/base-validity.err" || validity_rc=$?
  if [ "$validity_rc" -eq 1 ]; then
    setup_error "base detector-validity control did not resolve its pinned base facts" \
      "$(cat "$tmp/base-validity.err")" "$(cat "$validity_facts")"
  elif [ "$validity_rc" -ne 0 ]; then
    setup_error "base detector-validity control failed" "$(cat "$tmp/base-validity.err")"
  fi

  # Role 3: equivalent-exposure on the same archive.
  local equiv_facts="$tmp/base-equivalent.facts" base_equiv_rc=0
  python3 "$detector_py" base-equivalent-status "$root" >"$equiv_facts" 2>"$tmp/base-equivalent.err" || base_equiv_rc=$?
  if [ "$base_equiv_rc" -eq 2 ]; then
    setup_error "base equivalent-exposure detector failed" "$(cat "$tmp/base-equivalent.err")"
  elif [ "$base_equiv_rc" -ne 0 ]; then
    setup_error "base equivalent-exposure detector failed (exit $base_equiv_rc)" "$(cat "$tmp/base-equivalent.err")"
  fi
  local ex
  for ex in \
    "rootPackageName:leanin" "rootPackageLine:4" "rootDefaultLibCount:1" "rootDefaultLib:LeanIn" \
    "rootGlobModel:1" "rootGlobRuntime:1" "rootGlobTheory:1" "rootRequireCount:0" \
    "rootManifestName:leanin" "rootManifestPackageCount:0" \
    "examplePackageName:handlerPackage" "examplePackageLine:4" "exampleRequireCount:1" \
    "exampleRequireNameLeanin:1" "exampleRequirePathParent:1" "exampleManifestName:handlerPackage" \
    "exampleManifestPackageCount:1" "exampleManifestDepNameLeanin:1" \
    "nonRootPackageCount:1" "sealeanDependencyMatches:0" "modelBodiesInOneModule:1" \
    "baseDriversUnderTests:1" "equivalentBoundary:0" "detected:0" \
    "equivalentExposure:core-proof-package-split-absent" \
    "equivalentSurfaceUnderAnotherName:none" \
    "examplePackageClassification:downstream-example"; do
    expect_fact "base equivalent-exposure" "$equiv_facts" "${ex%%:*}" "${ex#*:}"
  done

  emit_record_from_facts "core-package-contract" "$absence_facts" \
    "role=absence-evidence" "baseRoot=$root" "baseRootVerified=1" "baseCommit=$base_commit"
  emit_record_from_facts "core-package-contract" "$validity_facts" \
    "role=detector-validity-control" "baseRoot=$root" "baseRootVerified=1" "baseCommit=$base_commit"
  emit_record_from_facts "core-package-contract" "$equiv_facts" \
    "role=equivalent-exposure" "baseRoot=$root" "baseRootVerified=1" "baseCommit=$base_commit"
  printf 'core-package-contract: base absence observation complete (not a scenario red)\n'
  exit 3
}

case "$scenario" in
CP1) run_cp1 ;;
CP2) run_cp2 ;;
CP3) run_cp3 ;;
CP4) run_cp4 ;;
CP5) run_cp5 ;;
base) run_base ;;
esac
