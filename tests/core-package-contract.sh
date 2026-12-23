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
#   nix develop -c bash tests/core-package-contract.sh CP6
#   nix develop -c bash tests/core-package-contract.sh CP7
#   nix develop -c bash tests/core-package-contract.sh CP8
#   nix develop -c bash tests/core-package-contract.sh CP9
#   nix develop -c bash tests/core-package-contract.sh CP10
#   nix develop -c bash tests/core-package-contract.sh base
#   nix develop -c bash tests/core-package-contract.sh base --base-root /absolute/path/to/isolated/base/archive
#   nix develop -c bash tests/core-package-contract.sh base-native-seam
#   nix develop -c bash tests/core-package-contract.sh base-native-seam --base-root /absolute/path/to/isolated/base/archive
#
# CP1 checks the root require/manifest graph and clean-copy root builds. CP2 checks the standalone
# dependency-light leanin-core package and its build. CP3 checks the separate leanin-core-proofs
# package, its core-only dependency and concrete sync_core payload. CP4 checks the RuntimeContract
# split migration paths/namespaces and absence of shims. CP5 checks the trace-driver path migration.
# CP6 checks the core native seam, generic extern bindings, operation/callback contract and
# dependency boundary. CP7 checks the sync_core.c/native-extern path and ownership migration. CP8
# checks the single loader, flat static archive and copied closure over the dependency package.
# CP9 checks the reader-facing package boundary, build separation, sync_core module/path bindings,
# Task.Sync policy, migration/no-shim, limits/no-claims, single-loader closure, formal route target
# and historical-pointer documentation. CP10 checks current-tree documentation references for stale
# deleted paths/namespaces, unresolved relative links and missing current source paths.
# `base` reports the absence observation on an isolated archive of
# 9c87618209d35921148e57cb36ec710165b488b9. `base-native-seam` reports the native-seam base absence
# observation on an isolated archive of 5b3506461a787b28b23e7356db11b8e7c6e02bc6.
#
# Every scratch file lives under `mktemp -d` outside the repository and is removed on exit. No
# tracked file is written; no network service, language model, live clock or entropy is reached.
# Exit 0: every relation of the selected scenario holds; exit 1: the selected scenario's own
# relation failed on real files/artifacts; exit 2: setup, build, malformed/missing/repeated record,
# watchdog or same-invocation control failure; exit 3: base or base-native-seam absence observation
# complete with the three named role records.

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
readonly native_seam_base_commit="5b3506461a787b28b23e7356db11b8e7c6e02bc6"
readonly docs_base_commit="19c39dd9089e9d74cb10cbdac3d39bc7fe1ef6eb"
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
readonly core_native_rel="leanin-core/LeanInCore/Native/SyncCore.lean"
readonly core_ops_rel="leanin-core/LeanInCore/Sync/Ops.lean"
readonly core_sync_c_rel="leanin-core/c/sync_core.c"
readonly old_sync_c_rel="c/sync_core.c"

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
CP1 | CP2 | CP3 | CP4 | CP5 | CP6 | CP7 | CP8 | CP9 | CP10 | base | base-native-seam) ;;
*) setup_error "usage: nix develop -c bash tests/core-package-contract.sh CP1|CP2|CP3|CP4|CP5|CP6|CP7|CP8|CP9|CP10|base|base-native-seam [--base-root <absolute path>]" ;;
esac

case "$scenario" in
base | base-native-seam) ;;
*)
  if [ -n "$base_root" ]; then
    setup_error "--base-root is accepted only with the base and base-native-seam selectors"
  fi
  ;;
esac

# CP4, CP5, CP7, CP9, CP10 and the base selectors run their whole scenario path under the watchdog;
# CP1-CP3, CP6 and CP8 bound each build individually under the larger build watchdog.
if [ "${LEANIN_CORE_PACKAGE_WATCHDOG_INNER:-0}" != "1" ]; then
  watchdog_path=0
  case "$scenario" in
  CP4 | CP5 | CP7 | CP9 | CP10 | base | base-native-seam) watchdog_path=1 ;;
  esac
  if [ "$watchdog_path" -eq 1 ]; then
    case "$scenario" in
    base | base-native-seam)
      if [ -n "$base_root" ]; then
        LEANIN_CORE_PACKAGE_WATCHDOG_INNER=1 timeout "$watchdog" bash "$script_abs" \
          "$scenario" --base-root "$base_root"
      else
        LEANIN_CORE_PACKAGE_WATCHDOG_INNER=1 timeout "$watchdog" bash "$script_abs" "$scenario"
      fi
      ;;
    *)
      LEANIN_CORE_PACKAGE_WATCHDOG_INNER=1 timeout "$watchdog" bash "$script_abs" "$scenario"
      ;;
    esac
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

core_forbidden_artifact() {
  # core_forbidden_artifact <root> — first LeanInCoreProofs/leanin-core-proofs/Sealean path under root, if any.
  local root="$1"
  find "$root" \( -iname '*leanin-core-proofs*' -o -iname '*LeanInCoreProofs*' -o -iname '*sealean*' \) \
    -print 2>/dev/null | head -n 1 || true
}

control_core_forbidden_artifacts() {
  # control_core_forbidden_artifacts <workdir> — positive/near-miss controls for the core absence detectors.
  local work="$1"
  mkdir -p "$work/clean/.lake/build/lib/lean/LeanInCore" ||
    setup_error "cannot create CP6 core artifact clean control image"
  printf 'olean\n' >"$work/clean/.lake/build/lib/lean/LeanInCore/LeanInCore.olean" ||
    setup_error "cannot write CP6 core artifact clean control olean"
  local hit=""
  hit="$(core_forbidden_artifact "$work/clean")"
  [ -z "$hit" ] ||
    setup_error "core-forbidden-artifact detector rejected a clean synthetic core build image" "$hit"

  local label rel body
  for spec in \
    "proof-module|LeanInCoreProofs/Model/SyncCoreConcrete.olean" \
    "proof-package|leanin-core-proofs/.lake/build/lib/lean/Artifact.olean" \
    "sealean|Sealean/Artifact.olean"; do
    label="${spec%%|*}"
    rel="${spec#*|}"
    local hitimg="$work/hit-$label"
    mkdir -p "$hitimg/$(dirname "$rel")" ||
      setup_error "cannot create CP6 core artifact hit control directory for $label"
    printf 'artifact\n' >"$hitimg/$rel" ||
      setup_error "cannot write CP6 core artifact hit control file for $label"
    hit="$(core_forbidden_artifact "$hitimg")"
    [ -n "$hit" ] ||
      setup_error "core-forbidden-artifact detector accepted a synthetic image with $rel"
  done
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

native_seam_base_detect() {
  # native_seam_base_detect <detector-command> <root> <tag> — run one native-seam base detector; print its exit status.
  local cmd="$1" root="$2" tag="$3" rc=0
  python3 "$detector_py" "$cmd" "$root" >"$tmp/native-seam-base-$tag.facts" 2>"$tmp/native-seam-base-$tag.err" || rc=$?
  printf '%s' "$rc"
}

watched_cmd() {
  # watched_cmd <label> <cmd...> — run a non-build command under the scenario watchdog; expiry is setup exit 2.
  local label="$1" rc=0
  shift
  timeout "$watchdog" "$@" || rc=$?
  if [ "$rc" -eq 124 ]; then
    setup_error "$scenario exceeded its watchdog ($watchdog s) during $label"
  fi
  return "$rc"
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
from collections import Counter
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

NATIVE_SEAM_BASE_COMMIT = "5b3506461a787b28b23e7356db11b8e7c6e02bc6"
CORE_NATIVE = "leanin-core/LeanInCore/Native/SyncCore.lean"
CORE_OPS = "leanin-core/LeanInCore/Sync/Ops.lean"
CORE_SYNC_C = "leanin-core/c/sync_core.c"
OLD_SYNC_C = "c/sync_core.c"
SYNC_C_SHA256 = "1a41f7e415047c57e2257c0917dc1f13cf2d7a4bd83c7181cc99f8cce8d7036a"
SYNC_C_LINES = 1148
PINNED_NP_SYNC_EXTERNS = sorted([
    "np_sync_chan_attach_node",
    "np_sync_chan_cancel_node",
    "np_sync_chan_close",
    "np_sync_chan_destroy",
    "np_sync_chan_lock",
    "np_sync_chan_new",
    "np_sync_chan_park_recv_locked",
    "np_sync_chan_park_send_locked",
    "np_sync_chan_recv_ready_locked",
    "np_sync_chan_send_ready_locked",
    "np_sync_chan_try_recv",
    "np_sync_chan_try_send",
    "np_sync_chan_unlock",
    "np_sync_node_destroy",
    "np_sync_node_new",
    "np_sync_sem_attach_node",
    "np_sync_sem_cancel_node",
    "np_sync_sem_destroy",
    "np_sync_sem_lock",
    "np_sync_sem_new",
    "np_sync_sem_park_locked",
    "np_sync_sem_release",
    "np_sync_sem_try_acquire",
    "np_sync_sem_try_acquire_locked",
    "np_sync_sem_unlock",
])
ROOT_EXTERN_LIBS_NATIVE_SEAM = sorted([
    "netuv", "pinned_cell", "lane_handoff_common", "lane_handoff_mpsc",
    "lane_handoff_spsc", "stream_job", "pinned_cell_bench",
])
CORE_EXTERN_LIBS_NATIVE_SEAM = ["sync_core", "file_core"]
CORE_PUBLIC_IMPORTS_NATIVE_SEAM = [
    "LeanInCore.Model.RuntimeContract",
    "LeanInCore.Native.SyncCore",
    "LeanInCore.Sync.Ops",
]
NATIVE_GENERIC_BINDINGS = {
    "chanTrySend": ("np_sync_chan_try_send", r"ChanSendFast\s+w\b"),
    "chanTryRecv": ("np_sync_chan_try_recv", r"ChanRecvFast\s+α\s+w\b"),
    "chanClose": ("np_sync_chan_close", r"List\s+w\b"),
    "chanAttachNode": ("np_sync_chan_attach_node", r"waiter\s*:\s*w\b"),
    "chanCancelNode": ("np_sync_chan_cancel_node", r"Option\s+w\b"),
    "semRelease": ("np_sync_sem_release", r"List\s+w\b"),
    "semAttachNode": ("np_sync_sem_attach_node", r"waiter\s*:\s*w\b"),
    "semCancelNode": ("np_sync_sem_cancel_node", r"Option\s+w\b"),
}
NATIVE_FORBIDDEN_EXACT = [
    "ChanWaiter", "SemWaiter", "Item", "Join", "Cancel", "Ctx",
    "OwnerStop", "PinnedAdmission",
]
CORE_POLICY_SUBSTRING_TOKENS = [
    "LeanIn.Task", "LeanIn.Sched", "LeanIn.Runtime", "LeanIn.Model",
    "Task.Join", "Sched.Executor", "Runtime.Io", "PinnedConn", "OwnerStop",
    "PinnedAdmission", "ChanWaiter", "SemWaiter",
]
CORE_POLICY_EXACT_TOKENS = ["Item", "Join", "Cancel", "Ctx"]
CP8_PRODUCTION_ARCHIVES = [
    ("netuv", ".lake/build/lib/libnetuv.a"),
    ("pinned_cell", ".lake/build/lib/libpinned_cell.a"),
    ("lane_handoff_common", ".lake/build/lib/liblane_handoff_common.a"),
    ("lane_handoff_mpsc", ".lake/build/lib/liblane_handoff_mpsc.a"),
    ("lane_handoff_spsc", ".lake/build/lib/liblane_handoff_spsc.a"),
    ("sync_core", "leanin-core/.lake/build/lib/libsync_core.a"),
    ("file_core", "leanin-core/.lake/build/lib/libfile_core.a"),
]
CP8_CLOSURE_LOADER = "lib/libleanin_LeanIn.so"
CP8_CLOSURE_OLEANS = [
    "lib/lean/LeanInCore/Model/RuntimeContract.olean",
    "lib/lean/LeanInCore/Native/SyncCore.olean",
    "lib/lean/LeanInCore/Native/FileCore.olean",
    "lib/lean/LeanInCore/Sync/Ops.olean",
    "lib/lean/LeanIn/Task/Sync.olean",
]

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


TOP_DECL_ENTRY_RE = re.compile(
    r"(?m)^(?:@\[[^\n\]]*\][ \t]*)*"
    r"(?P<mods>(?:(?:private|protected|noncomputable|partial|unsafe|nonrec)[ \t]+)*)"
    r"(?P<kind>opaque|inductive|structure|class|def|abbrev|lemma|theorem|instance)[ \t]+"
    r"(?P<name>[A-Za-z_][A-Za-z0-9_'.]*)"
)
EXTERN_ATTR_RE = re.compile(r'@\[\s*extern\s+"([^"]+)"\s*\]')


def sha256_bytes(data):
    return hashlib.sha256(data).hexdigest()


def exact_token_count(text, tok):
    return len(re.findall(
        r"(?<![A-Za-z0-9_'])" + re.escape(tok) + r"(?![A-Za-z0-9_'])", text
    ))


def top_level_decl_entries(stripped):
    matches = list(TOP_DECL_ENTRY_RE.finditer(stripped))
    entries = []
    for idx, m in enumerate(matches):
        end = matches[idx + 1].start() if idx + 1 < len(matches) else len(stripped)
        entries.append({
            "kind": m.group("kind"),
            "mods": m.group("mods").strip(),
            "name": m.group("name"),
            "block": stripped[m.start():end],
            "line": line_of(stripped, m.start()),
        })
    return entries


def has_private_mod(entry):
    return "private" in entry["mods"].split()


def lakefile_extern_lib_blocks(stripped):
    counts = {}
    blocks = {}
    lines = stripped.splitlines()
    i = 0
    while i < len(lines):
        m = re.match(r"^[ \t]*extern_lib[ \t]+([A-Za-z_][A-Za-z0-9_]*)\b", lines[i])
        if not m:
            i += 1
            continue
        name = m.group(1)
        counts[name] = counts.get(name, 0) + 1
        block_lines = [lines[i]]
        j = i + 1
        while j < len(lines):
            nxt = lines[j]
            if nxt.strip() == "":
                break
            if nxt[0] in " \t":
                block_lines.append(nxt)
                j += 1
            else:
                break
        blocks.setdefault(name, "\n".join(block_lines))
        i = j
    return counts, blocks


def parse_production_native_libs(stripped):
    m = re.search(
        r"productionNativeLibs\s*:\s*Array\s+String\s*:=\s*#\[([^\]]*)\]",
        stripped,
        re.S,
    )
    if not m:
        return None
    return re.findall(r'"([^"]*)"', m.group(1))


def parse_core_native_libs(stripped):
    m = re.search(
        r"coreNativeLibs\s*:\s*Array\s+String\s*:=\s*#\[([^\]]*)\]",
        stripped,
        re.S,
    )
    if not m:
        return None
    return re.findall(r'"([^"]*)"', m.group(1))


def parse_root_sync_core_link(stripped):
    core_lib_dir_decl = bool(re.search(
        r'coreLibDir\s*:=\s*__dir__\s*/\s*"leanin-core"\s*/', stripped
    ))
    routes_to_core = bool(re.search(
        r'if\s+(?:name\s*==\s*"sync_core"|coreNativeLibs\.contains\s+name)\s+then\s+coreLibDir\s+else\s+libDir',
        stripped,
    ))
    base_root_map = bool(re.search(
        r'productionNativeLibs\.map\s*\(fun\s+name\s*=>\s*\(libDir\s*/\s*s!"lib\{name\}\.a"\)',
        stripped,
    ))
    uses_root_lib_dir = base_root_map or bool(re.search(r"else\s+libDir\b", stripped))
    if core_lib_dir_decl and routes_to_core and uses_root_lib_dir:
        source = "core-package-build-dir"
    elif (not core_lib_dir_decl) and base_root_map:
        source = "root-build-dir"
    else:
        source = "unknown"
    return {
        "source": source,
        "coreLibDirDeclared": 1 if core_lib_dir_decl else 0,
        "syncCoreRoutedToCoreLib": 1 if routes_to_core else 0,
        "productionLibsUseRootLibDir": 1 if uses_root_lib_dir else 0,
    }


def sync_core_block_facts(block):
    return {
        "present": 1 if block else 0,
        "sourceExact": 1 if re.search(r'pkg\.dir\s*/\s*"c"\s*/\s*"sync_core\.c"', block) else 0,
        "archiveExact": 1 if re.search(
            r'pkg\.buildDir\s*/\s*"lib"\s*/\s*nameToStaticLib\s+"sync_core"', block
        ) else 0,
        "fPIC": 1 if re.search(r'"?-fPIC"?', block) else 0,
        "pthread": 1 if re.search(r'"?-pthread"?', block) else 0,
        "leanInclude": 1 if re.search(r'-I\{←\s*getLeanIncludeDir\}', block) else 0,
        "O2": 1 if re.search(r'"?-O2"?', block) else 0,
    }


def extern_attr_names(stripped):
    return EXTERN_ATTR_RE.findall(stripped)


def np_sync_extern_names(stripped):
    return [n for n in extern_attr_names(stripped) if n.startswith("np_sync_")]


def policy_token_hits(text):
    hits = []
    for tok in CORE_POLICY_SUBSTRING_TOKENS:
        n = text.count(tok)
        if n:
            hits.append((tok, n))
    for tok in CORE_POLICY_EXACT_TOKENS:
        n = exact_token_count(text, tok)
        if n:
            hits.append((tok, n))
    return hits


def production_policy_text_ok(text):
    return len(policy_token_hits(text)) == 0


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
# CP6 core native seam / operation callback contract / dependency boundary detector
# ---------------------------------------------------------------------------------------------------

HANDLE_NAMES = ("ChanCore", "SemCore", "WaitNode")


def handle_ctor_names(block):
    names = []
    for m in re.finditer(r"\|\s*([A-Za-z_][A-Za-z0-9_']*)", block):
        names.append(m.group(1))
    lines = block.splitlines()
    for idx, line in enumerate(lines):
        if idx == 0 or not line[:1].isspace():
            continue
        s = line.strip()
        if not s or s.startswith("|") or s.startswith("deriving") or s.startswith("@["):
            continue
        m = re.match(r"^([A-Za-z_][A-Za-z0-9_']*)\s*(?:$|[({:\[])", s)
        if m:
            names.append(m.group(1))
    return names


def handle_field_names(block):
    names = []
    lines = block.splitlines()
    if lines:
        m = re.search(r"\bwhere\b(.*)$", lines[0])
        if m and m.group(1).strip():
            fm = re.match(r"^([A-Za-z_][A-Za-z0-9_']*)\s*:", m.group(1).strip())
            if fm:
                names.append(fm.group(1))
    for idx, line in enumerate(lines):
        if idx == 0 or not line[:1].isspace():
            continue
        s = line.strip()
        if not s or s.startswith("deriving") or s.startswith("|"):
            continue
        prev = ""
        for back in range(idx - 1, -1, -1):
            if lines[back].strip():
                prev = lines[back].strip()
                break
        if prev.endswith((":", "→", "->", "(", "{", "|", ",", ":=")):
            continue
        m = re.match(
            r"^(?:@\[[^\]]*\]\s*)*(?:(?:private|protected|noncomputable|partial|unsafe)(?:\s+|$))*"
            r"([A-Za-z_][A-Za-z0-9_']*)\s*(?::|\{|\(|$)",
            s,
        )
        if m:
            names.append(m.group(1))
    return names


def check_cp6_source(root):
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
    manifest_sealean = 1 if any(
        isinstance(p, dict) and "sealean" in json.dumps(p).lower() for p in pkgs
    ) else 0

    files = package_lean_files(root, CORE_DIR, "LeanInCore")
    imports = []
    core_policy_hits = []
    for path in files:
        raw = read_text(path)
        stripped = strip_lean_comments_only(raw)
        policy_text = strip_lean(raw)
        rel = rel_posix(path, rootp)
        for imp in imports_in_text(stripped):
            imp["file"] = rel
            imports.append(imp)
        for tok, n in policy_token_hits(policy_text):
            core_policy_hits.append((rel, tok, n))

    def core_import_allowed(tok):
        return tok in ("Std", "Init", "LeanInCore") or tok.startswith("LeanInCore.")

    def import_forbidden(tok):
        return tok.startswith("LeanIn.") or tok.startswith("LeanInCoreProofs") or "sealean" in tok.lower()

    import_count = len(imports)
    imports_allowed = 1 if all(core_import_allowed(i["token"]) for i in imports) else 0
    forbidden_count = sum(1 for i in imports if import_forbidden(i["token"]))

    core_root_stripped = strip_lean_comments_only(read_text(rootp / CORE_ROOT))
    public_imports = [
        i["token"] for i in imports_in_text(core_root_stripped) if i["public"]
    ]
    core_root_public_exact = 1 if (
        len(public_imports) == len(CORE_PUBLIC_IMPORTS_NATIVE_SEAM)
        and sorted(public_imports) == sorted(CORE_PUBLIC_IMPORTS_NATIVE_SEAM)
        and all(public_imports.count(t) == 1 for t in CORE_PUBLIC_IMPORTS_NATIVE_SEAM)
    ) else 0

    native_present = 1 if (rootp / CORE_NATIVE).is_file() else 0
    ops_present = 1 if (rootp / CORE_OPS).is_file() else 0
    native_raw = read_text(rootp / CORE_NATIVE) if native_present else ""
    ops_raw = read_text(rootp / CORE_OPS) if ops_present else ""
    native_stripped = strip_lean_comments_only(native_raw) if native_present else ""
    ops_stripped = strip_lean_comments_only(ops_raw) if ops_present else ""

    native_entries = top_level_decl_entries(native_stripped) if native_present else []
    opaque_exact = 1
    for nm in ("ChanCore", "SemCore", "WaitNode"):
        ents = [e for e in native_entries if e["kind"] == "opaque" and e["name"] == nm]
        if not (
            len(ents) == 1
            and not has_private_mod(ents[0])
            and re.search(r"(?m)^\s*opaque\s+" + nm + r"\s*:\s*Type\b", ents[0]["block"])
        ):
            opaque_exact = 0
    wrong_handle_decls = sum(
        1 for e in native_entries
        if e["kind"] in ("structure", "inductive", "class", "def", "abbrev")
        and (
            e["name"] in HANDLE_NAMES
            or e["name"].split(".")[0] in HANDLE_NAMES
            or e["name"].split(".")[-1] in HANDLE_NAMES
        )
    )
    ctor_field_handles = 0
    for e in native_entries:
        if e["kind"] == "inductive":
            ctor_field_handles += sum(
                1 for c in handle_ctor_names(e["block"]) if c in HANDLE_NAMES
            )
        elif e["kind"] in ("structure", "class"):
            ctor_field_handles += sum(
                1 for f in handle_field_names(e["block"]) if f in HANDLE_NAMES
            )
    opaque_handles_exact = 1 if (opaque_exact == 1 and wrong_handle_decls == 0 and ctor_field_handles == 0) else 0

    send_entries = [e for e in native_entries if e["kind"] == "inductive" and e["name"] == "ChanSendFast"]
    recv_entries = [e for e in native_entries if e["kind"] == "inductive" and e["name"] == "ChanRecvFast"]
    send_fast_exact = 1 if (
        len(send_entries) == 1
        and not has_private_mod(send_entries[0])
        and re.search(r"(?m)^\s*inductive\s+ChanSendFast\s*\(\s*w\s*:\s*Type\s*\)", send_entries[0]["block"])
    ) else 0
    recv_fast_exact = 1 if (
        len(recv_entries) == 1
        and not has_private_mod(recv_entries[0])
        and re.search(r"(?m)^\s*inductive\s+ChanRecvFast\s*\(\s*α\s+w\s*:\s*Type\s*\)", recv_entries[0]["block"])
    ) else 0

    native_externs = np_sync_extern_names(native_stripped) if native_present else []
    native_extern_counts = Counter(native_externs)
    extern_set_exact = 1 if (
        len(native_externs) == len(PINNED_NP_SYNC_EXTERNS)
        and sorted(native_externs) == PINNED_NP_SYNC_EXTERNS
        and all(native_extern_counts[n] == 1 for n in PINNED_NP_SYNC_EXTERNS)
    ) else 0

    generic_ok = 0
    for name, (ext, use_pat) in NATIVE_GENERIC_BINDINGS.items():
        ents = [e for e in native_entries if e["kind"] == "opaque" and e["name"] == name]
        if len(ents) != 1 or has_private_mod(ents[0]):
            continue
        block = ents[0]["block"]
        has_w_param = bool(re.search(
            r"[({]\s*(?:[^\s:(){}]+[ \t]+)*w\s*:\s*Type\b", block
        ))
        uses_w = bool(re.search(use_pat, block))
        has_ext = bool(re.search(r'@\[\s*extern\s+"' + re.escape(ext) + r'"\s*\]', block))
        if has_w_param and uses_w and has_ext:
            generic_ok += 1
    generic_bindings_exact = 1 if generic_ok == len(NATIVE_GENERIC_BINDINGS) else 0

    native_code = strip_lean(native_raw) if native_present else ""
    native_forbidden_count = sum(
        exact_token_count(native_code, tok) for tok in NATIVE_FORBIDDEN_EXACT
    ) if native_present else 0

    ops_imports = imports_in_text(ops_stripped) if ops_present else []
    ops_imports_only_std = 1 if (
        len(ops_imports) == 1 and ops_imports[0]["token"] == "Std"
    ) else 0
    ops_entries = top_level_decl_entries(ops_stripped) if ops_present else []
    cp_entries = [
        e for e in ops_entries
        if e["kind"] == "structure" and e["name"] == "CancelPort" and not has_private_mod(e)
    ]
    cancelport_fields_exact = 0
    if len(cp_entries) == 1:
        fields = []
        malformed = 0
        for line in cp_entries[0]["block"].splitlines()[1:]:
            if not line.strip():
                continue
            if not line[0].isspace():
                break
            m = re.match(r"^\s+([A-Za-z_][A-Za-z0-9_]*)\s*:\s*(.+?)\s*$", line)
            if not m:
                malformed = 1
                break
            fields.append((m.group(1), re.sub(r"\s+", " ", m.group(2).strip())))
        expected_fields = {
            "isSet": "BaseIO Bool",
            "watch": "IO Unit → IO (Option Nat)",
            "unwatch": "Nat → IO Unit",
        }
        if malformed == 0 and len(fields) == 3 and dict(fields) == expected_fields:
            cancelport_fields_exact = 1

    po_entries = [
        e for e in ops_entries
        if e["kind"] == "inductive" and e["name"] == "ParkOutcome" and not has_private_mod(e)
    ]
    park_constructors_exact = 0
    if len(po_entries) == 1:
        ctors = []
        for line in po_entries[0]["block"].splitlines()[1:]:
            if not line.strip():
                continue
            if not line[0].isspace():
                break
            m = re.match(r"^\s*\|\s*([A-Za-z_][A-Za-z0-9_]*)", line)
            if m:
                ctors.append(m.group(1))
        if len(ctors) == 3 and sorted(ctors) == ["cancelled", "parked", "served"]:
            park_constructors_exact = 1

    wo_entries = [
        e for e in ops_entries
        if e["kind"] == "def" and e["name"] == "CancelPort.watchOr" and not has_private_mod(e)
    ]
    watchor_exact = 0
    if len(wo_entries) == 1:
        sig_part = wo_entries[0]["block"].split(":=", 1)[0]
        sig_norm = re.sub(r"\s+", " ", sig_part.strip())
        if sig_norm == "def CancelPort.watchOr (p : CancelPort) (onCancel onCancelled : IO Unit) : IO (Option Nat)":
            watchor_exact = 1

    policy_hits_total = sum(n for _, _, n in core_policy_hits)
    policy_names = sorted({tok for _, tok, _ in core_policy_hits})
    facts = [
        ("cp6CorePackageNameExact", package_name_exact),
        ("cp6CoreRequireCount", require_count),
        ("cp6CoreDefaultLibExact", default_lib_exact),
        ("cp6CoreManifestNameExact", manifest_name_exact),
        ("cp6CoreManifestPackageCount", manifest_package_count),
        ("cp6CoreManifestSealeanEntry", manifest_sealean),
        ("cp6CoreLeanFileCount", len(files)),
        ("cp6CoreImportCount", import_count),
        ("cp6CoreImportsAllowed", imports_allowed),
        ("cp6CoreForbiddenImportCount", forbidden_count),
        ("cp6CoreRootPublicImportCount", len(public_imports)),
        ("cp6CoreRootPublicImportsExact", core_root_public_exact),
        ("cp6NativePresent", native_present),
        ("cp6OpsPresent", ops_present),
        ("cp6OpaqueHandlesExact", opaque_handles_exact),
        ("cp6OpaqueWrongShapeCount", wrong_handle_decls + ctor_field_handles),
        ("cp6ChanSendFastExact", send_fast_exact),
        ("cp6ChanRecvFastExact", recv_fast_exact),
        ("cp6ExternNameCount", len(native_externs)),
        ("cp6ExternSetExact", extern_set_exact),
        ("cp6GenericBindingsExact", generic_bindings_exact),
        ("cp6NativeForbiddenTokenCount", native_forbidden_count),
        ("cp6OpsImportsOnlyStd", ops_imports_only_std),
        ("cp6CancelPortFieldsExact", cancelport_fields_exact),
        ("cp6ParkOutcomeConstructorsExact", park_constructors_exact),
        ("cp6WatchOrSignatureExact", watchor_exact),
        ("cp6CorePolicyTokenCount", policy_hits_total),
        ("cp6CorePolicyTokens", ",".join(policy_names) if policy_names else "none"),
    ]
    status = 0 if (
        package_name_exact == 1
        and require_count == 0
        and default_lib_exact == 1
        and manifest_name_exact == 1
        and manifest_package_count == 0
        and manifest_sealean == 0
        and imports_allowed == 1
        and forbidden_count == 0
        and core_root_public_exact == 1
        and native_present == 1
        and ops_present == 1
        and opaque_handles_exact == 1
        and send_fast_exact == 1
        and recv_fast_exact == 1
        and extern_set_exact == 1
        and generic_bindings_exact == 1
        and native_forbidden_count == 0
        and ops_imports_only_std == 1
        and cancelport_fields_exact == 1
        and park_constructors_exact == 1
        and watchor_exact == 1
        and policy_hits_total == 0
    ) else 1
    return status, facts


# ---------------------------------------------------------------------------------------------------
# CP7 sync_core.c and native-extern path/ownership migration detector
# ---------------------------------------------------------------------------------------------------

def waiter_instantiation_paths(stripped):
    sites = []
    pattern = re.compile(r"\(\s*w\s*:=\s*([A-Za-z_][A-Za-z0-9_.]*)\s*\)")
    for m in pattern.finditer(stripped):
        i = m.start()
        while True:
            j = i
            while j > 0 and stripped[j - 1] in " \t\r\n":
                j -= 1
            if j > 0 and stripped[j - 1] == ")":
                depth = 0
                k = j - 1
                while k >= 0:
                    if stripped[k] == ")":
                        depth += 1
                    elif stripped[k] == "(":
                        depth -= 1
                        if depth == 0:
                            break
                    k -= 1
                if k < 0:
                    break
                i = k
                continue
            break
        j = i
        while j > 0 and stripped[j - 1] in " \t\r\n":
            j -= 1
        k = j
        while k > 0 and (stripped[k - 1].isalnum() or stripped[k - 1] in "_'"):
            k -= 1
        while k > 0 and stripped[k - 1] == ".":
            k2 = k - 1
            while k2 > 0 and (stripped[k2 - 1].isalnum() or stripped[k2 - 1] in "_'"):
                k2 -= 1
            if k2 == k - 1:
                break
            k = k2
        sites.append({
            "callee": stripped[k:j],
            "waiter": m.group(1),
            "line": stripped.count("\n", 0, m.start()) + 1,
        })
    return sites


def check_cp7(root, expected_sha=SYNC_C_SHA256, expected_lines=SYNC_C_LINES):
    rootp = Path(root)
    sync_paths = sorted(
        rel_posix(p, rootp)
        for p in walk_files(rootp, pruned=True)
        if p.is_file() and p.name == "sync_core.c"
    )
    old_present = 1 if (rootp / OLD_SYNC_C).exists() else 0
    new_present = 1 if (rootp / CORE_SYNC_C).is_file() else 0
    new_nonempty = 0
    new_lines = 0
    new_sha = "none"
    if new_present:
        data = read_bytes(rootp / CORE_SYNC_C)
        new_nonempty = 1 if len(data) > 0 else 0
        new_lines = len(data.splitlines())
        new_sha = sha256_bytes(data)
    path_exact = 1 if sync_paths == [CORE_SYNC_C] else 0
    sha_exact = 1 if new_sha == expected_sha else 0
    lines_exact = 1 if new_lines == expected_lines else 0
    forbidden_prefixes = ("LeanIn/", "tests/", "bench/", "leanin-core-proofs/", "c/")
    forbidden_copies = sum(
        1 for p in sync_paths
        if p != CORE_SYNC_C and any(p.startswith(pref) for pref in forbidden_prefixes)
    )
    path_facts = [
        ("syncCorePathCount", len(sync_paths)),
        ("syncCorePaths", ",".join(sync_paths) if sync_paths else "none"),
        ("syncCorePathExact", path_exact),
        ("oldSyncCorePresent", old_present),
        ("newSyncCorePresent", new_present),
        ("newSyncCoreNonempty", new_nonempty),
        ("newSyncCoreLineCount", new_lines),
        ("newSyncCoreSha256Exact", sha_exact),
        ("forbiddenSyncCoreCopyCount", forbidden_copies),
    ]
    if not (
        path_exact == 1
        and old_present == 0
        and new_present == 1
        and new_nonempty == 1
        and lines_exact == 1
        and sha_exact == 1
        and forbidden_copies == 0
    ):
        return 1, path_facts

    core_lake = parse_lakefile(rootp / CORE_LAKEFILE)
    root_lake = parse_lakefile(rootp / "lakefile.lean")
    core_counts, core_blocks = lakefile_extern_lib_blocks(core_lake["stripped"])
    root_counts, _root_blocks = lakefile_extern_lib_blocks(root_lake["stripped"])
    core_extern_exact = 1 if core_counts == {"sync_core": 1, "file_core": 1} else 0
    expected_root_counts = {name: 1 for name in ROOT_EXTERN_LIBS_NATIVE_SEAM}
    root_extern_exact = 1 if root_counts == expected_root_counts else 0
    block_facts = sync_core_block_facts(core_blocks.get("sync_core", ""))
    core_block_ok = 1 if all(block_facts[k] == 1 for k in (
        "present", "sourceExact", "archiveExact", "fPIC", "pthread", "leanInclude", "O2"
    )) else 0
    file_block = core_blocks.get("file_core", "")
    file_block_facts = {
        "present": 1 if file_block else 0,
        "sourceExact": 1 if re.search(r'pkg\.dir\s*/\s*"c"\s*/\s*"file_core\.c"', file_block) else 0,
        "archiveExact": 1 if re.search(
            r'pkg\.buildDir\s*/\s*"lib"\s*/\s*nameToStaticLib\s+"file_core"', file_block
        ) else 0,
        "fPIC": 1 if re.search(r'"?-fPIC"?', file_block) else 0,
        "noPthread": 1 if not re.search(r'"?-pthread"?', file_block) else 0,
        "leanInclude": 1 if re.search(r'-I\{←\s*getLeanIncludeDir\}', file_block) else 0,
        "O2": 1 if re.search(r'"?-O2"?', file_block) else 0,
    }
    core_file_block_ok = 1 if all(file_block_facts[k] == 1 for k in (
        "present", "sourceExact", "archiveExact", "fPIC", "noPthread", "leanInclude", "O2"
    )) else 0

    task_stripped = strip_lean_comments_only(read_text(rootp / "LeanIn/Task/Sync.lean"))
    task_entries = top_level_decl_entries(task_stripped)
    task_extern_attr_count = len(re.findall(r"@\[\s*extern\b", task_stripped))
    task_native_ns_count = sum(
        1 for ns in namespaces_in_text(task_stripped) if "Native" in ns["name"].split(".")
    )
    task_imports = imports_in_text(task_stripped)
    task_public_imports = {i["token"] for i in task_imports if i["public"]}
    task_public_imports_core = 1 if (
        "LeanInCore.Native.SyncCore" in task_public_imports
        and "LeanInCore.Sync.Ops" in task_public_imports
    ) else 0
    task_private_opaque_handles = sum(
        1 for e in task_entries
        if has_private_mod(e) and e["kind"] == "opaque"
        and e["name"] in ("ChanCore", "SemCore", "WaitNode")
    )
    task_private_fast = sum(
        1 for e in task_entries
        if has_private_mod(e) and e["kind"] in ("opaque", "inductive", "structure", "def", "abbrev", "class")
        and e["name"] in ("ChanSendFast", "ChanRecvFast")
    )

    native_present = 1 if (rootp / CORE_NATIVE).is_file() else 0
    native_stripped = strip_lean_comments_only(read_text(rootp / CORE_NATIVE)) if native_present else ""
    native_externs = np_sync_extern_names(native_stripped) if native_present else []
    native_extern_counts = Counter(native_externs)
    native_extern_exact = 1 if (
        len(native_externs) == len(PINNED_NP_SYNC_EXTERNS)
        and sorted(native_externs) == PINNED_NP_SYNC_EXTERNS
        and all(native_extern_counts[n] == 1 for n in PINNED_NP_SYNC_EXTERNS)
    ) else 0
    native_matches_base = 1 if sorted(set(native_externs)) == PINNED_NP_SYNC_EXTERNS else 0
    native_concrete_waiter_count = (
        exact_token_count(native_stripped, "ChanWaiter")
        + exact_token_count(native_stripped, "SemWaiter")
    ) if native_present else 0

    cancel_entries = [e for e in task_entries if e["kind"] == "def" and e["name"] == "cancelPort"]
    cancel_exact = 0
    if len(cancel_entries) == 1:
        parts = cancel_entries[0]["block"].split(":=", 1)
        sig = re.sub(r"\s+", " ", parts[0]).strip()
        body = parts[1] if len(parts) > 1 else ""
        sig_ok = bool(re.match(
            r"^(?:@\[[^\]]*\] )?(?:(?:private|protected|noncomputable|partial|unsafe|nonrec) )*"
            r"def cancelPort \(c : Cancel\) : CancelPort$",
            sig,
        ))
        field_names = re.findall(r"\b([A-Za-z_][A-Za-z0-9_]*)\s*:=", body)
        fields_ok = len(field_names) == 3 and set(field_names) == {"isSet", "watch", "unwatch"}
        is_set_ok = bool(re.search(r"\bisSet\s*:=\s*(?:c\.isSet|Cancel\.isSet\s+c\b)", body))
        watch_ok = bool(re.search(
            r"\bwatch\s*:=\s*fun\s+[A-Za-z_][A-Za-z0-9_]*\s*=>\s*Cancel\.watch\s+c\b", body
        ))
        unwatch_ok = bool(re.search(
            r"\bunwatch\s*:=\s*fun\s+[A-Za-z_][A-Za-z0-9_]*\s*=>\s*Cancel\.unwatch\s+c\b", body
        ))
        if sig_ok and fields_ok and is_set_ok and watch_ok and unwatch_ok:
            cancel_exact = 1

    inst_sites = waiter_instantiation_paths(task_stripped)
    inst_types = [s["waiter"] for s in inst_sites]
    inst_callees = [s["callee"] for s in inst_sites]
    inst_counts = Counter(inst_types)
    inst_callee_counts = Counter(inst_callees)
    inst_callee_exact = 1 if (
        set(inst_callees) == set(NATIVE_GENERIC_BINDINGS)
        and all(c in NATIVE_GENERIC_BINDINGS for c in inst_callees)
    ) else 0
    inst_exact = 1 if (
        dict(inst_counts) == {"ChanWaiter": 12, "SemWaiter": 3}
        and len(inst_sites) == 15
        and inst_callee_exact == 1
    ) else 0
    task_w_assign_total = len(re.findall(r"\bw\s*:=", task_stripped))

    prod_dirs = ["LeanIn", "leanin-core", "leanin-core-proofs"]
    extern_files = {}
    leanin_sync_count = 0
    proofs_sync_count = 0
    for d in prod_dirs:
        base = rootp / d
        if not base.is_dir():
            continue
        for p in walk_files(base, pruned=True):
            if p.suffix != ".lean" or not p.is_file():
                continue
            rel = rel_posix(p, rootp)
            if "tests" in Path(rel).parts:
                continue
            stripped = strip_lean_comments_only(read_text(p))
            names = np_sync_extern_names(stripped)
            if names:
                extern_files[rel] = names
                if d == "LeanIn":
                    leanin_sync_count += len(names)
                elif d == "leanin-core-proofs":
                    proofs_sync_count += len(names)
    total_prod_externs = sum(len(v) for v in extern_files.values())
    native_file_externs = extern_files.get(CORE_NATIVE, [])
    native_externs_prod_only = 1 if (
        sorted(extern_files) == [CORE_NATIVE]
        and len(native_file_externs) == len(PINNED_NP_SYNC_EXTERNS)
        and sorted(native_file_externs) == PINNED_NP_SYNC_EXTERNS
        and all(Counter(native_file_externs)[n] == 1 for n in PINNED_NP_SYNC_EXTERNS)
    ) else 0

    sync_ns_files = []
    for p in walk_files(rootp, pruned=True):
        if p.suffix != ".lean" or not p.is_file():
            continue
        stripped = strip_lean(read_text(p))
        if any(ns["name"] == "LeanInCore.Native.SyncCore" for ns in namespaces_in_text(stripped)):
            sync_ns_files.append(rel_posix(p, rootp))
    sync_ns_files.sort()
    sync_ns_exact = 1 if sync_ns_files == [CORE_NATIVE] else 0

    facts = path_facts + [
        ("coreExternLibSetExact", core_extern_exact),
        ("coreExternLibNames", ",".join(sorted(core_counts)) if core_counts else "none"),
        ("coreFileBlockSourceExact", file_block_facts["sourceExact"]),
        ("coreFileBlockArchiveExact", file_block_facts["archiveExact"]),
        ("coreFileBlockFlagsExact", core_file_block_ok),
        ("rootExternLibSetExact", root_extern_exact),
        ("rootExternLibNames", ",".join(sorted(root_counts)) if root_counts else "none"),
        ("coreSyncBlockSourceExact", block_facts["sourceExact"]),
        ("coreSyncBlockArchiveExact", block_facts["archiveExact"]),
        ("coreSyncBlockFlagsExact", core_block_ok),
        ("taskSyncExternAttrCount", task_extern_attr_count),
        ("taskSyncNativeNamespaceCount", task_native_ns_count),
        ("taskSyncPublicImportsCore", task_public_imports_core),
        ("taskSyncPrivateOpaqueHandleCount", task_private_opaque_handles),
        ("taskSyncPrivateFastTypeCount", task_private_fast),
        ("coreNativePresent", native_present),
        ("coreNativeExternCount", len(native_externs)),
        ("coreNativeExternSetExact", native_extern_exact),
        ("coreNativeExternMatchesBasePinned", native_matches_base),
        ("coreNativeConcreteWaiterCount", native_concrete_waiter_count),
        ("taskSyncCancelPortMappingExact", cancel_exact),
        ("taskSyncWaiterInstantiationTotal", sum(inst_counts.values())),
        ("taskSyncChanWaiterInstantiations", inst_counts.get("ChanWaiter", 0)),
        ("taskSyncSemWaiterInstantiations", inst_counts.get("SemWaiter", 0)),
        ("taskSyncOtherWaiterInstantiations", sum(v for k, v in inst_counts.items() if k not in ("ChanWaiter", "SemWaiter"))),
        ("taskSyncWaiterAssignTotal", task_w_assign_total),
        ("taskSyncGenericInstantiationsCalleeExact", inst_callee_exact),
        ("taskSyncGenericInstantiationCallees", ",".join(
            f"{k}:{v}" for k, v in sorted(inst_callee_counts.items())
        ) if inst_callee_counts else "none"),
        ("taskSyncGenericInstantiationsExact", inst_exact),
        ("productionSyncExternTotal", total_prod_externs),
        ("productionSyncExternFiles", ",".join(sorted(extern_files)) if extern_files else "none"),
        ("productionSyncExternNativeOnly", native_externs_prod_only),
        ("productionSyncExternLeanInCount", leanin_sync_count),
        ("productionSyncExternProofsCount", proofs_sync_count),
        ("coreNativeNamespaceFilesExact", sync_ns_exact),
        ("coreNativeNamespaceFiles", ",".join(sync_ns_files) if sync_ns_files else "none"),
    ]
    status = 0 if (
        core_extern_exact == 1
        and root_extern_exact == 1
        and core_block_ok == 1
        and core_file_block_ok == 1
        and task_extern_attr_count == 0
        and task_native_ns_count == 0
        and task_public_imports_core == 1
        and task_private_opaque_handles == 0
        and task_private_fast == 0
        and native_present == 1
        and native_extern_exact == 1
        and native_matches_base == 1
        and native_concrete_waiter_count == 0
        and cancel_exact == 1
        and inst_exact == 1
        and inst_callee_exact == 1
        and task_w_assign_total == 15
        and total_prod_externs == 25
        and native_externs_prod_only == 1
        and leanin_sync_count == 0
        and proofs_sync_count == 0
        and sync_ns_exact == 1
    ) else 1
    return status, facts


# ---------------------------------------------------------------------------------------------------
# CP8 single loader / flat static archive / copied closure detectors
# ---------------------------------------------------------------------------------------------------

def cp8_root_sync_archive_absent(root):
    archive = Path(root) / ".lake/build/lib/libsync_core.a"
    present = 1 if archive.exists() else 0
    facts = [
        ("rootSyncArchiveAbsent", 1 if present == 0 else 0),
        ("rootSyncArchivePresent", present),
    ]
    return (0 if present == 0 else 1), facts


def check_cp8_source(root):
    rootp = Path(root)
    core_lake = parse_lakefile(rootp / CORE_LAKEFILE)
    root_lake = parse_lakefile(rootp / "lakefile.lean")
    core_counts, core_blocks = lakefile_extern_lib_blocks(core_lake["stripped"])
    root_counts, _root_blocks = lakefile_extern_lib_blocks(root_lake["stripped"])
    core_sync_count = core_counts.get("sync_core", 0)
    core_block = sync_core_block_facts(core_blocks.get("sync_core", ""))
    core_file_count = core_counts.get("file_core", 0)
    core_file_block = core_blocks.get("file_core", "")
    core_file_ok = 1 if (
        core_file_count == 1
        and re.search(r'pkg\.dir\s*/\s*"c"\s*/\s*"file_core\.c"', core_file_block)
        and re.search(r'pkg\.buildDir\s*/\s*"lib"\s*/\s*nameToStaticLib\s+"file_core"', core_file_block)
        and not re.search(r'"?-pthread"?', core_file_block)
    ) else 0
    root_sync_count = root_counts.get("sync_core", 0)
    prod_libs = parse_production_native_libs(root_lake["stripped"])
    prod_includes = 1 if (
        prod_libs is not None and "sync_core" in prod_libs and "file_core" in prod_libs
    ) else 0
    core_native_libs = parse_core_native_libs(root_lake["stripped"])
    core_native_libs_exact = 1 if (
        core_native_libs is not None
        and len(core_native_libs) == 2
        and set(core_native_libs) == {"sync_core", "file_core"}
    ) else 0
    link = parse_root_sync_core_link(root_lake["stripped"])
    facts = [
        ("cp8CoreSyncExternCount", core_sync_count),
        ("cp8CoreSyncSourceExact", core_block["sourceExact"] if core_sync_count == 1 else 0),
        ("cp8CoreSyncArchiveExact", core_block["archiveExact"] if core_sync_count == 1 else 0),
        ("cp8CoreFileExternCount", core_file_count),
        ("cp8CoreFileBlockExact", core_file_ok),
        ("cp8RootSyncExternCount", root_sync_count),
        ("cp8RootProductionNativeLibs", ",".join(prod_libs) if prod_libs else "none"),
        ("cp8RootProductionNativeIncludesSync", prod_includes),
        ("cp8RootCoreNativeLibs", ",".join(core_native_libs) if core_native_libs else "none"),
        ("cp8RootCoreNativeLibsExact", core_native_libs_exact),
        ("cp8RootSyncLinkSource", link["source"]),
        ("cp8RootCoreLibDirDeclared", link["coreLibDirDeclared"]),
        ("cp8RootSyncCoreRoutedToCoreLib", link["syncCoreRoutedToCoreLib"]),
        ("cp8RootProductionLibsUseRootLibDir", link["productionLibsUseRootLibDir"]),
    ]
    status = 0 if (
        core_sync_count == 1
        and core_block["sourceExact"] == 1
        and core_block["archiveExact"] == 1
        and core_file_ok == 1
        and root_sync_count == 0
        and prod_includes == 1
        and core_native_libs_exact == 1
        and link["source"] == "core-package-build-dir"
        and link["coreLibDirDeclared"] == 1
        and link["syncCoreRoutedToCoreLib"] == 1
        and link["productionLibsUseRootLibDir"] == 1
    ) else 1
    return status, facts


def cp8_filter_undefined_file(path):
    text = read_text(path)
    forbidden_re = re.compile(r"^(np_|uv_|lp_leanin_x2dcore_)")
    hits = []
    for line in text.splitlines():
        toks = line.split()
        if not toks:
            continue
        sym = toks[-1]
        if forbidden_re.match(sym):
            hits.append(sym)
    facts = [
        ("undefinedForbiddenCount", len(hits)),
        ("undefinedForbiddenSymbols", ",".join(hits[:20]) if hits else "none"),
    ]
    return (0 if not hits else 1), facts


def cp8_filter_needed_file(path):
    text = read_text(path)
    entries = re.findall(r"\(NEEDED\)[^\n]*\[([^\]]+)\]", text)
    forbidden_re = re.compile(r"^lib(netuv|pinned_cell|lane_handoff_|sync_core|.*LeanInCore)")
    hits = [e for e in entries if forbidden_re.match(e)]
    facts = [
        ("neededCount", len(entries)),
        ("neededEntries", ",".join(entries) if entries else "none"),
        ("forbiddenNeededCount", len(hits)),
        ("forbiddenNeededEntries", ",".join(hits) if hits else "none"),
    ]
    return (0 if not hits else 1), facts


def cp8_filter_bench_file(path):
    text = read_text(path)
    hits = []
    for line in text.splitlines():
        toks = line.split()
        if not toks:
            continue
        sym = toks[-1]
        if re.match(r"^(np_pinned_bench_cell_|np_pinned_probe_)", sym):
            hits.append(sym)
    facts = [
        ("benchSymbolCount", len(hits)),
        ("benchSymbols", ",".join(hits[:20]) if hits else "none"),
    ]
    return (0 if not hits else 1), facts


def cp8_member_name_valid(name):
    n = name.strip()
    if not n:
        return False
    if "/" in n:
        return False
    if n.endswith(".a") or n.endswith(".a.export") or n.endswith(".so"):
        return False
    if ".a(" in n or ".so(" in n:
        return False
    return n.endswith(".o") or n.endswith(".o.export")


def cp8_member_list_file(path):
    text = read_text(path)
    members = [line.strip() for line in text.splitlines() if line.strip()]
    invalid = [m for m in members if not cp8_member_name_valid(m)]
    facts = [
        ("archiveMemberCount", len(members)),
        ("archiveInvalidMemberCount", len(invalid)),
        ("archiveInvalidMembers", ",".join(invalid[:20]) if invalid else "none"),
    ]
    status = 0 if members and not invalid else 1
    return status, facts


def check_cp8_closure(root):
    rootp = Path(root)
    if not rootp.is_dir():
        fail_setup(f"closure directory is absent: {root}")
    files = [p for p in walk_files(rootp, pruned=False) if p.is_file()]
    so_files = sorted(rel_posix(p, rootp) for p in files if p.name.endswith(".so"))
    a_files = sorted(rel_posix(p, rootp) for p in files if p.name.endswith(".a"))
    so_exact = 1 if so_files == [CP8_CLOSURE_LOADER] else 0
    missing_oleans = [rel for rel in CP8_CLOSURE_OLEANS if not (rootp / rel).is_file()]
    present_oleans = len(CP8_CLOSURE_OLEANS) - len(missing_oleans)
    facts = [
        ("closureSoCount", len(so_files)),
        ("closureSoPaths", ",".join(so_files) if so_files else "none"),
        ("closureSoExact", so_exact),
        ("closureACount", len(a_files)),
        ("closureAPaths", ",".join(a_files) if a_files else "none"),
        ("closureRequiredOleanCount", len(CP8_CLOSURE_OLEANS)),
        ("closureRequiredOleansPresent", present_oleans),
        ("closureMissingOleans", ",".join(missing_oleans) if missing_oleans else "none"),
    ]
    status = 0 if so_exact == 1 and len(a_files) == 0 and not missing_oleans else 1
    return status, facts


# ---------------------------------------------------------------------------------------------------
# Native-seam base role detectors
# ---------------------------------------------------------------------------------------------------

NATIVE_SEAM_ABSENCE_PATHS = [CORE_NATIVE, CORE_OPS, CORE_SYNC_C, "leanin-core/c"]
NATIVE_SEAM_NAMES = {
    "ChanCore", "SemCore", "WaitNode", "ChanSendFast", "ChanRecvFast",
    "CancelPort", "ParkOutcome", "watchOr",
}


def cancel_port_watchor_count(root):
    rootp = Path(root)
    total = 0
    for d in ["LeanIn", "leanin-core"]:
        base = rootp / d
        if not base.is_dir():
            continue
        for p in walk_files(base, pruned=True):
            if p.suffix != ".lean" or not p.is_file():
                continue
            raw = read_text(p)
            if "CancelPort" not in raw and "watchOr" not in raw:
                continue
            stripped = strip_lean(raw)
            total += exact_token_count(stripped, "CancelPort")
            total += exact_token_count(stripped, "watchOr")
    return total


def old_model_namespace_count(root):
    rootp = Path(root)
    count = 0
    for d in ["LeanIn", "leanin-core"]:
        base = rootp / d
        if not base.is_dir():
            continue
        for p in walk_files(base, pruned=True):
            if p.suffix != ".lean" or not p.is_file():
                continue
            raw = read_text(p)
            if "LeanIn.Model.RuntimeContract" not in raw:
                continue
            stripped = strip_lean(raw)
            for ns in namespaces_in_text(stripped):
                if ns["name"] == "LeanIn.Model.RuntimeContract" or ns["name"].startswith("LeanIn.Model.RuntimeContract."):
                    count += 1
    return count


def check_native_seam_base_absence(root):
    rootp = Path(root)
    required = ["lakefile.lean", "LeanIn/Task/Sync.lean", OLD_SYNC_C, CORE_LAKEFILE, CORE_ROOT, CORE_MODEL]
    for rel in required:
        if not (rootp / rel).is_file():
            fail_setup(f"native-seam base archive lacks required file {rel}: {root}")
    if not (rootp / CORE_DIR).is_dir():
        fail_setup(f"native-seam base archive lacks required directory {CORE_DIR}: {root}")

    path_fact_names = [
        (CORE_NATIVE, "coreNativeSyncCorePresent"),
        (CORE_OPS, "coreSyncOpsPresent"),
        (CORE_SYNC_C, "coreSyncCPresent"),
        ("leanin-core/c", "coreCDirPresent"),
    ]
    path_facts = [(key, file_present(rootp, rel)) for rel, key in path_fact_names]
    all_absent = all(file_present(rootp, rel) == 0 for rel in NATIVE_SEAM_ABSENCE_PATHS)

    core_lean_paths = sorted(
        rel_posix(p, rootp)
        for p in walk_files(rootp / CORE_DIR, pruned=True)
        if p.suffix == ".lean" and p.is_file()
        and rel_posix(p, rootp) != CORE_LAKEFILE
    )
    expected_core_lean = sorted([CORE_ROOT, CORE_MODEL])
    core_modules_exact = 1 if core_lean_paths == expected_core_lean else 0

    core_root_stripped = strip_lean_comments_only(read_text(rootp / CORE_ROOT))
    core_root_public = [
        i["token"] for i in imports_in_text(core_root_stripped) if i["public"]
    ]
    core_root_public_exact = 1 if (
        len(core_root_public) == 1 and core_root_public[0] == "LeanInCore.Model.RuntimeContract"
    ) else 0

    core_lake = parse_lakefile(rootp / CORE_LAKEFILE)
    core_counts, _core_blocks = lakefile_extern_lib_blocks(core_lake["stripped"])
    core_extern_lib_count = sum(core_counts.values())

    core_seam_decls = 0
    for p in walk_files(rootp / CORE_DIR, pruned=True):
        if p.suffix != ".lean" or not p.is_file() or rel_posix(p, rootp) == CORE_LAKEFILE:
            continue
        stripped = strip_lean_comments_only(read_text(p))
        for e in top_level_decl_entries(stripped):
            parts = e["name"].split(".")
            if parts[0] in NATIVE_SEAM_NAMES or parts[-1] in NATIVE_SEAM_NAMES:
                core_seam_decls += 1

    root_lake = parse_lakefile(rootp / "lakefile.lean")
    root_counts, root_blocks = lakefile_extern_lib_blocks(root_lake["stripped"])
    expected_root = {name: 1 for name in sorted(ROOT_EXTERN_LIBS_NATIVE_SEAM + ["sync_core"])}
    root_extern_set_exact = 1 if root_counts == expected_root else 0
    root_sync_block = sync_core_block_facts(root_blocks.get("sync_core", ""))
    prod_libs = parse_production_native_libs(root_lake["stripped"])
    prod_includes_sync = 1 if prod_libs is not None and "sync_core" in prod_libs else 0
    link = parse_root_sync_core_link(root_lake["stripped"])

    task_stripped = strip_lean_comments_only(read_text(rootp / "LeanIn/Task/Sync.lean"))
    task_entries = top_level_decl_entries(task_stripped)
    task_native_ns = sum(1 for ns in namespaces_in_text(task_stripped) if ns["name"] == "Native")
    private_handles = sum(
        1 for e in task_entries
        if has_private_mod(e) and e["kind"] == "opaque"
        and e["name"] in ("ChanCore", "SemCore", "WaitNode")
        and re.search(r"(?m)^\s*private\s+opaque\s+" + e["name"] + r"\s*:\s*Type\b", e["block"])
    )
    fast_entries = [
        e for e in task_entries
        if has_private_mod(e) and e["kind"] == "inductive"
        and e["name"] in ("ChanSendFast", "ChanRecvFast")
    ]
    fast_carries_chanwaiter = 1 if (
        len(fast_entries) == 2
        and all(re.search(r"List\s+ChanWaiter", e["block"]) for e in fast_entries)
    ) else 0
    task_extern_names = np_sync_extern_names(task_stripped)
    task_extern_exact = 1 if (
        len(task_extern_names) == len(PINNED_NP_SYNC_EXTERNS)
        and sorted(task_extern_names) == PINNED_NP_SYNC_EXTERNS
        and all(Counter(task_extern_names)[n] == 1 for n in PINNED_NP_SYNC_EXTERNS)
    ) else 0
    private_extern_count = 0
    for e in task_entries:
        names = np_sync_extern_names(e["block"])
        if names and len(names) == 1 and has_private_mod(e) and e["kind"] == "opaque":
            private_extern_count += 1
    cancel_watchor = cancel_port_watchor_count(rootp)

    facts = path_facts + [
        ("coreLeanPaths", ",".join(core_lean_paths) if core_lean_paths else "none"),
        ("coreModulesExact", core_modules_exact),
        ("coreRootPublicImportCount", len(core_root_public)),
        ("coreRootPublicImportExact", core_root_public_exact),
        ("coreExternLibCount", core_extern_lib_count),
        ("coreSeamDeclarationCount", core_seam_decls),
        ("rootExternLibSetExact", root_extern_set_exact),
        ("rootExternLibCount", sum(root_counts.values())),
        ("rootSyncCoreBlockSourceExact", root_sync_block["sourceExact"]),
        ("rootProductionNativeLibsIncludesSync", prod_includes_sync),
        ("rootSyncCoreLinkSource", link["source"]),
        ("taskSyncNativeNamespaceCount", task_native_ns),
        ("taskSyncPrivateOpaqueHandleCount", private_handles),
        ("taskSyncPrivateFastTypeCount", len(fast_entries)),
        ("taskSyncPrivateFastCarriesChanWaiter", fast_carries_chanwaiter),
        ("taskSyncExternCount", len(task_extern_names)),
        ("taskSyncExternSetExact", task_extern_exact),
        ("taskSyncPrivateExternCount", private_extern_count),
        ("cancelPortWatchOrCount", cancel_watchor),
    ]
    status = 0 if (
        all_absent
        and core_modules_exact == 1
        and core_root_public_exact == 1
        and core_extern_lib_count == 0
        and core_seam_decls == 0
        and root_extern_set_exact == 1
        and root_sync_block["sourceExact"] == 1
        and prod_includes_sync == 1
        and link["source"] == "root-build-dir"
        and task_native_ns == 1
        and private_handles == 3
        and len(fast_entries) == 2
        and fast_carries_chanwaiter == 1
        and task_extern_exact == 1
        and private_extern_count == 25
        and cancel_watchor == 0
    ) else 1
    return status, facts


def check_native_seam_base_validity(root):
    rootp = Path(root)
    required = [CORE_LAKEFILE, CORE_ROOT, CORE_MODEL, "LeanIn/Task/Sync.lean", OLD_SYNC_C, "lakefile.lean"]
    for rel in required:
        if not (rootp / rel).is_file():
            fail_setup(f"native-seam base detector-validity control lacks {rel}: {root}")

    model_stripped = strip_lean_comments_only(read_text(rootp / CORE_MODEL))
    model_ns_lines = [
        ns["line"] for ns in namespaces_in_text(model_stripped)
        if ns["name"] == "LeanInCore.Model.RuntimeContract"
    ]
    model_ns_line = model_ns_lines[0] if len(model_ns_lines) == 1 else 0
    old_ns_count = old_model_namespace_count(rootp)

    task_stripped = strip_lean_comments_only(read_text(rootp / "LeanIn/Task/Sync.lean"))
    task_extern_names = np_sync_extern_names(task_stripped)
    task_extern_exact = 1 if (
        len(task_extern_names) == len(PINNED_NP_SYNC_EXTERNS)
        and sorted(task_extern_names) == PINNED_NP_SYNC_EXTERNS
        and all(Counter(task_extern_names)[n] == 1 for n in PINNED_NP_SYNC_EXTERNS)
    ) else 0

    root_lake = parse_lakefile(rootp / "lakefile.lean")
    root_counts, root_blocks = lakefile_extern_lib_blocks(root_lake["stripped"])
    root_sync_count = root_counts.get("sync_core", 0)
    root_sync_block = sync_core_block_facts(root_blocks.get("sync_core", ""))
    core_lake = parse_lakefile(rootp / CORE_LAKEFILE)
    core_counts, _core_blocks = lakefile_extern_lib_blocks(core_lake["stripped"])
    base_core_extern_count = sum(core_counts.values())

    task_imports = [i["token"] for i in imports_in_text(task_stripped)]
    expected_imports = sorted(["Std", "LeanIn.Task.Basic", "Std.Sync.Mutex"])
    task_imports_exact = 1 if sorted(task_imports) == expected_imports else 0
    cancel_watchor = cancel_port_watchor_count(rootp)

    facts = [
        ("baseModelNamespaceLine", model_ns_line),
        ("baseOldModelNamespaceCount", old_ns_count),
        ("baseTaskSyncExternCount", len(task_extern_names)),
        ("baseTaskSyncExternSetExact", task_extern_exact),
        ("baseRootSyncCoreExternCount", root_sync_count),
        ("baseRootSyncCoreSourceExact", root_sync_block["sourceExact"]),
        ("baseCoreExternLibCount", base_core_extern_count),
        ("baseTaskSyncImportCount", len(task_imports)),
        ("baseTaskSyncImportsExact", task_imports_exact),
        ("baseTaskSyncImports", ",".join(sorted(task_imports)) if task_imports else "none"),
        ("baseCancelPortWatchOrCount", cancel_watchor),
    ]
    status = 0 if (
        model_ns_line == 43
        and old_ns_count == 0
        and task_extern_exact == 1
        and root_sync_count >= 1
        and root_sync_block["sourceExact"] == 1
        and base_core_extern_count == 0
        and task_imports_exact == 1
        and cancel_watchor == 0
    ) else 1
    return status, facts


def check_native_seam_base_equivalent(root):
    rootp = Path(root)
    required = [CORE_LAKEFILE, CORE_ROOT, CORE_MODEL, "LeanIn/Task/Sync.lean", OLD_SYNC_C, "lakefile.lean"]
    for rel in required:
        if not (rootp / rel).is_file():
            fail_setup(f"native-seam base equivalent-exposure check lacks {rel}: {root}")

    core_lean_paths = sorted(
        rel_posix(p, rootp)
        for p in walk_files(rootp / CORE_DIR, pruned=True)
        if p.suffix == ".lean" and p.is_file()
        and rel_posix(p, rootp) != CORE_LAKEFILE
    )
    core_submodules = [rel for rel in core_lean_paths if rel != CORE_ROOT]
    base_core_package_modules = len(core_submodules)
    core_lake = parse_lakefile(rootp / CORE_LAKEFILE)
    core_counts, _core_blocks = lakefile_extern_lib_blocks(core_lake["stripped"])
    base_core_extern_libs = sum(core_counts.values())
    core_native_file = 1 if (rootp / CORE_NATIVE).is_file() else 0
    core_ops_file = 1 if (rootp / CORE_OPS).is_file() else 0
    core_native_dir = 1 if (rootp / "leanin-core/LeanInCore/Native").is_dir() else 0
    core_sync_dir = 1 if (rootp / "leanin-core/LeanInCore/Sync").is_dir() else 0
    core_c_dir = 1 if (rootp / "leanin-core/c").exists() else 0

    core_seam_decls = 0
    for rel in core_lean_paths:
        stripped = strip_lean_comments_only(read_text(rootp / rel))
        for e in top_level_decl_entries(stripped):
            parts = e["name"].split(".")
            if parts[0] in NATIVE_SEAM_NAMES or parts[-1] in NATIVE_SEAM_NAMES:
                core_seam_decls += 1

    exposure_reasons = []
    if core_native_file:
        exposure_reasons.append("native-sync-core-module")
    if core_ops_file:
        exposure_reasons.append("sync-ops-module")
    if base_core_extern_libs > 0:
        exposure_reasons.append("core-extern-lib")
    if core_seam_decls > 0:
        exposure_reasons.append("core-seam-declaration")
    exposure = 1 if exposure_reasons else 0

    task_stripped = strip_lean_comments_only(read_text(rootp / "LeanIn/Task/Sync.lean"))
    task_entries = top_level_decl_entries(task_stripped)
    task_native_ns = sum(1 for ns in namespaces_in_text(task_stripped) if ns["name"] == "Native")
    private_handles = sum(
        1 for e in task_entries
        if has_private_mod(e) and e["kind"] == "opaque"
        and e["name"] in ("ChanCore", "SemCore", "WaitNode")
    )
    private_fast = sum(
        1 for e in task_entries
        if has_private_mod(e) and e["kind"] == "inductive"
        and e["name"] in ("ChanSendFast", "ChanRecvFast")
    )
    private_park = sum(
        1 for e in task_entries
        if has_private_mod(e) and e["kind"] == "inductive"
        and e["name"] == "ParkOutcome"
    )
    chan_waiter_private = any(
        has_private_mod(e) and e["kind"] == "structure" and e["name"] == "ChanWaiter"
        for e in task_entries
    )
    sem_waiter_private = any(
        has_private_mod(e) and e["kind"] == "structure" and e["name"] == "SemWaiter"
        for e in task_entries
    )
    typed_over = 1 if (
        task_native_ns > 0
        and "ChanWaiter" in task_stripped
        and "SemWaiter" in task_stripped
        and chan_waiter_private
        and sem_waiter_private
    ) else 0
    if task_native_ns > 0 and typed_over == 1 and private_handles >= 3 and private_park >= 1:
        role = "root-private-typed-over-LeanIn"
    else:
        role = "absent-or-other"
    cancel_watchor = cancel_port_watchor_count(rootp)
    facts = [
        ("baseCorePackageModules", base_core_package_modules),
        ("baseCoreExternLibs", base_core_extern_libs),
        ("baseCoreNativeDirPresent", core_native_dir),
        ("baseCoreSyncDirPresent", core_sync_dir),
        ("baseCoreCDirPresent", core_c_dir),
        ("baseCoreNativeSyncCoreFilePresent", core_native_file),
        ("baseCoreSyncOpsFilePresent", core_ops_file),
        ("baseCoreSeamDeclarationCount", core_seam_decls),
        ("baseTaskNativeNamespaceCount", task_native_ns),
        ("baseTaskPrivateHandleCount", private_handles),
        ("baseTaskPrivateFastTypeCount", private_fast),
        ("baseTaskPrivateParkOutcomeCount", private_park),
        ("baseTaskTypedOverLeanInWaiters", typed_over),
        ("baseTaskCancelPortWatchOrCount", cancel_watchor),
        ("baseCancelPortContractPresent", 1 if cancel_watchor > 0 else 0),
        ("baseNativeBindingsRole", role),
        ("baseExposureReasons", ",".join(exposure_reasons) if exposure_reasons else "none"),
        ("equivalentBoundary", exposure),
        ("detected", exposure),
        ("equivalentExposure", "core-native-seam-or-callback-contract-exposed" if exposure else "core-native-seam-and-callback-contract-absent"),
        ("equivalentSurfaceUnderAnotherName", "core-package-native-seam-or-callback-contract" if exposure else "none"),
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


def synthetic_native_sync_core_lean():
    decls = [
        ("np_sync_chan_new", "chanNew (capacity : Nat) : IO ChanCore"),
        ("np_sync_chan_destroy", "chanDestroy (c : @& ChanCore) : BaseIO Unit"),
        ("np_sync_chan_try_send", "chanTrySend {α w : Type} (c : @& ChanCore) (v : @& α) : BaseIO (ChanSendFast w)"),
        ("np_sync_chan_try_recv", "chanTryRecv {α w : Type} (c : @& ChanCore) : BaseIO (ChanRecvFast α w)"),
        ("np_sync_chan_close", "chanClose {w : Type} (c : @& ChanCore) : BaseIO (List w)"),
        ("np_sync_chan_lock", "chanLock (c : @& ChanCore) : BaseIO Unit"),
        ("np_sync_chan_unlock", "chanUnlock (c : @& ChanCore) : BaseIO Unit"),
        ("np_sync_chan_send_ready_locked", "chanSendReadyLocked (c : @& ChanCore) : BaseIO UInt8"),
        ("np_sync_chan_recv_ready_locked", "chanRecvReadyLocked (c : @& ChanCore) : BaseIO UInt8"),
        ("np_sync_chan_park_send_locked", "chanParkSendLocked (c : @& ChanCore) (node : @& WaitNode) : BaseIO UInt8"),
        ("np_sync_chan_park_recv_locked", "chanParkRecvLocked (c : @& ChanCore) (node : @& WaitNode) : BaseIO UInt8"),
        ("np_sync_chan_attach_node", "chanAttachNode {w : Type} (c : @& ChanCore) (node : @& WaitNode) (waiter : w) : BaseIO UInt8"),
        ("np_sync_chan_cancel_node", "chanCancelNode {w : Type} (c : @& ChanCore) (node : @& WaitNode) : BaseIO (Option w)"),
        ("np_sync_sem_new", "semNew (permits : Nat) : IO SemCore"),
        ("np_sync_sem_destroy", "semDestroy (s : @& SemCore) : BaseIO Unit"),
        ("np_sync_sem_try_acquire", "semTryAcquire (s : @& SemCore) : BaseIO UInt8"),
        ("np_sync_sem_release", "semRelease {w : Type} (s : @& SemCore) : BaseIO (List w)"),
        ("np_sync_sem_lock", "semLock (s : @& SemCore) : BaseIO Unit"),
        ("np_sync_sem_unlock", "semUnlock (s : @& SemCore) : BaseIO Unit"),
        ("np_sync_sem_try_acquire_locked", "semTryAcquireLocked (s : @& SemCore) : BaseIO UInt8"),
        ("np_sync_sem_park_locked", "semParkLocked (s : @& SemCore) (node : @& WaitNode) : BaseIO UInt8"),
        ("np_sync_sem_attach_node", "semAttachNode {w : Type} (s : @& SemCore) (node : @& WaitNode) (waiter : w) : BaseIO UInt8"),
        ("np_sync_sem_cancel_node", "semCancelNode {w : Type} (s : @& SemCore) (node : @& WaitNode) : BaseIO (Option w)"),
        ("np_sync_node_new", "nodeNew : IO WaitNode"),
        ("np_sync_node_destroy", "nodeDestroy (node : @& WaitNode) : BaseIO Unit"),
    ]
    lines = [
        "module",
        "public import Std",
        "namespace LeanInCore.Native.SyncCore",
        "opaque ChanCore : Type",
        "opaque SemCore : Type",
        "opaque WaitNode : Type",
        "inductive ChanSendFast (w : Type) where",
        "  | closed",
        "inductive ChanRecvFast (α w : Type) where",
        "  | empty",
    ]
    for ext, decl in decls:
        lines.append(f'@[extern "{ext}"] opaque {decl}')
    lines.append("end LeanInCore.Native.SyncCore")
    lines.append("end")
    return "\n".join(lines) + "\n"


def synthetic_sync_ops_lean():
    return """module

public import Std

namespace LeanInCore.Sync

structure CancelPort where
  isSet : BaseIO Bool
  watch : IO Unit → IO (Option Nat)
  unwatch : Nat → IO Unit

inductive ParkOutcome where
  | served
  | cancelled
  | parked

deriving BEq, Repr

def CancelPort.watchOr (p : CancelPort) (onCancel onCancelled : IO Unit) : IO (Option Nat) := do
  pure none

end LeanInCore.Sync
end
"""


def cp6_valid_tree(base):
    write_file(Path(base) / CORE_TOOLCHAIN, TOOLCHAIN_VALUE + "\n")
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
    write_file(Path(base) / CORE_ROOT, """module

public import LeanInCore.Model.RuntimeContract
public import LeanInCore.Native.SyncCore
public import LeanInCore.Sync.Ops
""")
    write_file(Path(base) / CORE_MODEL, """module

public import Std

namespace LeanInCore.Model.RuntimeContract
""")
    write_file(Path(base) / CORE_NATIVE, synthetic_native_sync_core_lean())
    write_file(Path(base) / CORE_OPS, synthetic_sync_ops_lean())


def controls_cp6(workdir):
    work = Path(workdir)
    if work.exists():
        shutil.rmtree(work)
    positive = work / "positive"
    cp6_valid_tree(positive)
    status, facts = check_cp6_source(positive)
    control_assert(status == 0, "CP6 positive core image was rejected: " + str(dict(facts)))

    def positive_control(label, mutate):
        copy = work / label
        clone_tree(positive, copy)
        mutate(copy)
        st, fs = check_cp6_source(copy)
        control_assert(st == 0, f"CP6 positive control {label} was rejected: {dict(fs)}")

    def negative(label, mutate):
        copy = work / label
        clone_tree(positive, copy)
        mutate(copy)
        st, fs = check_cp6_source(copy)
        control_assert(st == 1, f"CP6 negative control {label} was accepted: {dict(fs)}")

    def append(path, text):
        write_file(path, read_text(path) + text)

    def replace(path, old, new, count=1):
        text = read_text(path)
        if old not in text:
            fail_setup(f"CP6 control fixture lacks expected text in {path}: {old!r}")
        write_file(path, text.replace(old, new, count))

    positive_control(
        "comment-only-cancelport-policy-mention",
        lambda c: append(c / CORE_MODEL, "\n-- CancelPort LeanIn.Task Item Join Cancel Ctx\n/- CancelPort -/\n"),
    )
    negative("missing-extern-name", lambda c: replace(
        c / CORE_NATIVE,
        '@[extern "np_sync_sem_unlock"] opaque semUnlock (s : @& SemCore) : BaseIO Unit\n',
        "",
    ))
    negative("extra-extern-name", lambda c: append(
        c / CORE_NATIVE,
        '@[extern "np_sync_extra"] opaque extraFn : IO Unit\n',
    ))
    negative("concrete-waiter-generic", lambda c: replace(
        c / CORE_NATIVE,
        "chanTrySend {α w : Type}",
        "chanTrySend {α : Type} (x : ChanWaiter)",
    ))
    negative("structure-chan-core-instead-of-opaque", lambda c: replace(
        c / CORE_NATIVE,
        "opaque ChanCore : Type",
        "structure ChanCore where\n  x : Nat",
    ))
    negative("cancelport-missing-unwatch", lambda c: replace(
        c / CORE_OPS,
        "  unwatch : Nat → IO Unit\n",
        "",
    ))
    negative("cancelport-wrong-field-type", lambda c: replace(
        c / CORE_OPS,
        "  isSet : BaseIO Bool",
        "  isSet : IO Bool",
    ))
    negative("parkoutcome-wrong-constructor", lambda c: replace(
        c / CORE_OPS,
        "  | parked",
        "  | waiting",
    ))
    negative("forbidden-import-root", lambda c: write_file(
        c / "leanin-core/LeanInCore/Extra.lean",
        "module\nimport LeanIn.Runtime.Io\n",
    ))
    negative("forbidden-import-proof-prefix", lambda c: write_file(
        c / "leanin-core/LeanInCore/ExtraProof.lean",
        "module\nimport LeanInCoreProofs.Model.SyncCoreConcrete\n",
    ))
    negative("forbidden-import-sealean", lambda c: write_file(
        c / "leanin-core/LeanInCore/ExtraSealean.lean",
        "module\nimport Sealean.Foo\n",
    ))
    positive_control("bare-core-module-import", lambda c: write_file(
        c / "leanin-core/LeanInCore/ExtraBare.lean",
        "module\nimport LeanInCore\n",
    ))
    negative("forbidden-import-prefix-near-miss", lambda c: write_file(
        c / "leanin-core/LeanInCore/ExtraNear.lean",
        "module\nimport LeanInCoreExtra.Foo\n",
    ))
    positive_control("non-handle-constructor-and-field", lambda c: append(
        c / CORE_NATIVE,
        "structure ExtraLegitField where\n  value : Nat\n\n"
        "inductive ExtraLegitCtor where\n  | ready\n",
    ))
    negative("handle-zero-arg-constructor", lambda c: append(
        c / CORE_NATIVE,
        "inductive ExtraHandleCtor where\n  | ChanCore\n",
    ))
    negative("handle-brace-binder-constructor", lambda c: append(
        c / CORE_NATIVE,
        "inductive ExtraBraceCtor where\n  | ChanCore {x : Nat}\n",
    ))
    negative("handle-waitnode-zero-arg-constructor", lambda c: append(
        c / CORE_NATIVE,
        "inductive ExtraWaitCtor where\n  | ready\n  | WaitNode\n",
    ))
    negative("handle-generated-field-chan-core", lambda c: append(
        c / CORE_NATIVE,
        "structure ExtraFieldChan where\n  ChanCore : Nat\n",
    ))
    negative("handle-generated-field-sem-core", lambda c: append(
        c / CORE_NATIVE,
        "structure ExtraFieldSem where\n  SemCore : Nat\n",
    ))
    negative("handle-generated-field-wait-node", lambda c: append(
        c / CORE_NATIVE,
        "structure ExtraFieldWait where\n  WaitNode : Nat\n",
    ))
    negative("handle-explicit-accessor-name", lambda c: append(
        c / CORE_NATIVE,
        "def ExtraAccessor.SemCore : Nat := 0\n",
    ))
    negative("outside-module-tree-forbidden-import", lambda c: write_file(
        c / "leanin-core/Extra.lean",
        "module\nimport LeanIn.Runtime.Io\n",
    ))
    negative("policy-token-in-code", lambda c: append(
        c / CORE_MODEL,
        "\ndef badPolicy := LeanIn.Task.x\n",
    ))
    negative("policy-exact-word-cancel-in-code", lambda c: append(
        c / CORE_MODEL,
        "\ndef badCancel := Cancel.x\n",
    ))
    negative("native-module-missing", lambda c: (c / CORE_NATIVE).unlink())
    negative("ops-module-missing", lambda c: (c / CORE_OPS).unlink())
    negative("core-root-extra-public-import", lambda c: append(
        c / CORE_ROOT,
        "public import Std\n",
    ))

    manifest_positive = work / "post-build-manifest-positive.json"
    write_file(manifest_positive, json.dumps({
        "version": "1.3.0", "packages": [], "name": "«leanin-core»"
    }, indent=1))
    st, _ = check_core_manifest_after_build(manifest_positive)
    control_assert(st == 0, "CP6 post-build manifest detector rejected a valid zero-package manifest")
    for label, pkgs, name in [
        ("proof-package", [{"type": "path", "name": "«leanin-core-proofs»", "dir": "../leanin-core-proofs", "configFile": "lakefile.lean"}], "«leanin-core»"),
        ("sealean-package", [{"type": "path", "name": "Sealean", "dir": "../sealean", "configFile": "lakefile.lean"}], "«leanin-core»"),
        ("wrong-name", [], "«leanin-core-proofs»"),
    ]:
        p = work / f"post-build-manifest-{label}.json"
        write_file(p, json.dumps({"version": "1.3.0", "packages": pkgs, "name": name}, indent=1))
        st, _ = check_core_manifest_after_build(p)
        control_assert(st == 1, f"CP6 post-build manifest detector accepted changed manifest {label}")
    return 0


def cp7_valid_tree(base, c_text):
    write_file(Path(base) / CORE_SYNC_C, c_text)
    write_file(Path(base) / "lakefile.lean", """import Lake
open System Lake DSL

package leanin where
  version := v!"0.0.0"

extern_lib netuv pkg := do
  pure ()

extern_lib pinned_cell pkg := do
  pure ()

extern_lib lane_handoff_common pkg := do
  pure ()

extern_lib lane_handoff_mpsc pkg := do
  pure ()

extern_lib lane_handoff_spsc pkg := do
  pure ()

extern_lib stream_job pkg := do
  pure ()

extern_lib pinned_cell_bench pkg := do
  pure ()
""")
    write_file(Path(base) / CORE_LAKEFILE, """import Lake
open System Lake DSL

package «leanin-core» where
  version := v!"0.0.0"
  fixedToolchain := true

@[default_target] lean_lib LeanInCore where
  globs := #[.one `LeanInCore, .submodules `LeanInCore]

extern_lib sync_core pkg := do
  let srcJob ← inputFile (pkg.dir / "c" / "sync_core.c") true
  let oJob ← buildO (pkg.buildDir / "c" / "sync_core.o") srcJob
    #["-fPIC", "-pthread", s!"-I{← getLeanIncludeDir}"] #["-O2"]
  buildStaticLib (pkg.buildDir / "lib" / nameToStaticLib "sync_core") #[oJob]

extern_lib file_core pkg := do
  let srcJob ← inputFile (pkg.dir / "c" / "file_core.c") true
  let oJob ← buildO (pkg.buildDir / "c" / "file_core.o") srcJob
    #["-fPIC", s!"-I{← getLeanIncludeDir}"] #["-O2"]
  buildStaticLib (pkg.buildDir / "lib" / nameToStaticLib "file_core") #[oJob]
""")
    write_file(Path(base) / CORE_NATIVE, synthetic_native_sync_core_lean())
    task_lines = [
        "module",
        "public import Std",
        "public import LeanIn.Task.Basic",
        "public import LeanInCore.Native.SyncCore",
        "public import LeanInCore.Sync.Ops",
        "public import Std.Sync.Mutex",
        "",
        "namespace LeanIn.Task.Sync",
        "",
        "private def cancelPort (c : Cancel) : CancelPort :=",
        "  { isSet := c.isSet",
        "    watch := fun act => Cancel.watch c act",
        "    unwatch := fun id => Cancel.unwatch c id }",
        "",
    ]
    waiter_channels = (
        ["chanTrySend"] * 2
        + ["chanTryRecv"] * 2
        + ["chanClose"] * 1
        + ["chanAttachNode"] * 4
        + ["chanCancelNode"] * 3
    )
    waiter_semaphores = ["semRelease", "semAttachNode", "semCancelNode"]
    for i, callee in enumerate(waiter_channels, 1):
        task_lines.append(f"private def chanInst{i} := {callee} (w := ChanWaiter)")
    for i, callee in enumerate(waiter_semaphores, 1):
        task_lines.append(f"private def semInst{i} := {callee} (w := SemWaiter)")
    task_lines.extend(["", "end LeanIn.Task.Sync", ""])
    write_file(Path(base) / "LeanIn/Task/Sync.lean", "\n".join(task_lines))
    write_file(Path(base) / "leanin-core-proofs/LeanInCoreProofs.lean", "module\n")


def controls_cp7(workdir):
    work = Path(workdir)
    if work.exists():
        shutil.rmtree(work)
    positive = work / "positive"
    c_text = "/* synthetic sync core */\nint np_sync_synthetic(void) { return 0; }\n// line 3\n"
    c_sha = hashlib.sha256(c_text.encode("utf-8")).hexdigest()
    c_lines = len(c_text.splitlines())
    cp7_valid_tree(positive, c_text)
    status, facts = check_cp7(positive, expected_sha=c_sha, expected_lines=c_lines)
    control_assert(status == 0, "CP7 positive migrated layout was rejected: " + str(dict(facts)))

    def negative(label, mutate, sha=c_sha, lines=c_lines):
        copy = work / label
        clone_tree(positive, copy)
        mutate(copy)
        st, fs = check_cp7(copy, expected_sha=sha, expected_lines=lines)
        control_assert(st == 1, f"CP7 negative control {label} was accepted: {dict(fs)}")

    def append(path, text):
        write_file(path, read_text(path) + text)

    def replace(path, old, new, count=1):
        text = read_text(path)
        if old not in text:
            fail_setup(f"CP7 control fixture lacks expected text in {path}: {old!r}")
        write_file(path, text.replace(old, new, count))

    negative("old-path-restored", lambda c: write_file(c / OLD_SYNC_C, c_text))
    negative("duplicate-under-tests", lambda c: write_file(c / "tests/sync_core.c", c_text))
    negative("duplicate-under-leanin", lambda c: write_file(c / "LeanIn/sync_core.c", c_text))
    negative("wrong-sha256", lambda c: write_file(c / CORE_SYNC_C, c_text.replace("synthetic", "SynthetiC")))
    negative("wrong-line-count", lambda c: None, lines=c_lines + 1)
    negative("root-extern-sync-core-present", lambda c: append(
        c / "lakefile.lean",
        "\nextern_lib sync_core pkg := do\n  pure ()\n",
    ))
    negative("root-extern-file-core-present", lambda c: append(
        c / "lakefile.lean",
        "\nextern_lib file_core pkg := do\n  pure ()\n",
    ))
    negative("core-extern-sync-core-missing", lambda c: write_file(c / CORE_LAKEFILE, """import Lake
open System Lake DSL

package «leanin-core» where
  version := v!"0.0.0"
  fixedToolchain := true

@[default_target] lean_lib LeanInCore where
  globs := #[.one `LeanInCore, .submodules `LeanInCore]
"""))
    negative("wrong-extern-name", lambda c: replace(
        c / CORE_NATIVE,
        '@[extern "np_sync_sem_unlock"]',
        '@[extern "np_sync_sem_unlockx"]',
    ))
    negative("missing-extern-name", lambda c: replace(
        c / CORE_NATIVE,
        '@[extern "np_sync_sem_unlock"] opaque semUnlock (s : @& SemCore) : BaseIO Unit\n',
        "",
    ))
    negative("extra-extern-name", lambda c: append(
        c / CORE_NATIVE,
        '@[extern "np_sync_extra"] opaque extraFn : IO Unit\n',
    ))
    negative("task-private-native-namespace", lambda c: append(
        c / "LeanIn/Task/Sync.lean",
        "\nnamespace Native\nend Native\n",
    ))
    negative("task-extern-attr", lambda c: append(
        c / "LeanIn/Task/Sync.lean",
        '@[extern "np_sync_extra"] opaque extraFn : IO Unit\n',
    ))
    negative("core-native-concrete-waiter", lambda c: append(
        c / CORE_NATIVE,
        "\nopaque concreteWaiter : ChanWaiter\n",
    ))
    negative("missing-cancelport-watch-mapping", lambda c: replace(
        c / "LeanIn/Task/Sync.lean",
        "    watch := fun act => Cancel.watch c act\n",
        "",
    ))
    negative("wrong-waiter-instantiation-type", lambda c: replace(
        c / "LeanIn/Task/Sync.lean",
        "(w := ChanWaiter)",
        "(w := OtherWaiter)",
    ))
    negative("missing-sem-waiter-instantiation", lambda c: replace(
        c / "LeanIn/Task/Sync.lean",
        "private def semInst1 := semRelease (w := SemWaiter)\n",
        "",
    ))
    negative("unrelated-callee-with-waiter-type", lambda c: replace(
        c / "LeanIn/Task/Sync.lean",
        "private def semInst1 := semRelease (w := SemWaiter)",
        "private def semInst1 := unrelatedCall (w := SemWaiter)",
    ))
    negative("cancelport-extra-parameter", lambda c: replace(
        c / "LeanIn/Task/Sync.lean",
        "private def cancelPort (c : Cancel) : CancelPort :=",
        "private def cancelPort (extra : Nat) (c : Cancel) : CancelPort :=",
    ))
    negative("restored-private-opaque-handle", lambda c: append(
        c / "LeanIn/Task/Sync.lean",
        "\nprivate opaque ChanCore : Type\n",
    ))
    negative("restored-private-fast-send", lambda c: append(
        c / "LeanIn/Task/Sync.lean",
        "\nprivate inductive ChanSendFast (w : Type) where\n  | closed\n",
    ))
    negative("restored-private-fast-recv", lambda c: append(
        c / "LeanIn/Task/Sync.lean",
        "\nprivate inductive ChanRecvFast (α w : Type) where\n  | empty\n",
    ))
    negative("second-core-native-namespace-file", lambda c: write_file(
        c / "LeanIn/SyncCoreAlias.lean",
        "module\nnamespace LeanInCore.Native.SyncCore\nend LeanInCore.Native.SyncCore\n",
    ))
    negative("core-native-file-missing", lambda c: (c / CORE_NATIVE).unlink())
    return 0


def cp8_valid_tree(base):
    write_file(Path(base) / "lakefile.lean", """import Lake
open System Lake DSL

package leanin where
  version := v!"0.0.0"

private def productionNativeLibs : Array String :=
  #["netuv", "pinned_cell", "lane_handoff_common", "lane_handoff_mpsc", "lane_handoff_spsc", "sync_core", "file_core"]

private def coreNativeLibs : Array String :=
  #["sync_core", "file_core"]

private def interpreterLinkArgs : Array String :=
  let cfg := _package.config
  let libDir := __dir__ / cfg.buildDir.normalize / cfg.nativeLibDir.normalize
  let coreLibDir := __dir__ / "leanin-core" / cfg.buildDir.normalize / cfg.nativeLibDir.normalize
  productionNativeLibs.map (fun name =>
    let dir := if coreNativeLibs.contains name then coreLibDir else libDir
    (dir / s!"lib{name}.a").toString)
""")
    write_file(Path(base) / CORE_LAKEFILE, """import Lake
open System Lake DSL

package «leanin-core» where
  version := v!"0.0.0"
  fixedToolchain := true

extern_lib sync_core pkg := do
  let srcJob ← inputFile (pkg.dir / "c" / "sync_core.c") true
  let oJob ← buildO (pkg.buildDir / "c" / "sync_core.o") srcJob
    #["-fPIC", "-pthread", s!"-I{← getLeanIncludeDir}"] #["-O2"]
  buildStaticLib (pkg.buildDir / "lib" / nameToStaticLib "sync_core") #[oJob]

extern_lib file_core pkg := do
  let srcJob ← inputFile (pkg.dir / "c" / "file_core.c") true
  let oJob ← buildO (pkg.buildDir / "c" / "file_core.o") srcJob
    #["-fPIC", s!"-I{← getLeanIncludeDir}"] #["-O2"]
  buildStaticLib (pkg.buildDir / "lib" / nameToStaticLib "file_core") #[oJob]
""")


def controls_cp8(workdir):
    work = Path(workdir)
    if work.exists():
        shutil.rmtree(work)
    positive = work / "positive"
    cp8_valid_tree(positive)
    status, facts = check_cp8_source(positive)
    control_assert(status == 0, "CP8 positive source image was rejected: " + str(dict(facts)))

    def negative(label, mutate):
        copy = work / label
        clone_tree(positive, copy)
        mutate(copy)
        st, fs = check_cp8_source(copy)
        control_assert(st == 1, f"CP8 negative source control {label} was accepted: {dict(fs)}")

    def replace(path, old, new, count=1):
        text = read_text(path)
        if old not in text:
            fail_setup(f"CP8 control fixture lacks expected text in {path}: {old!r}")
        write_file(path, text.replace(old, new, count))

    negative("core-extern-missing", lambda c: write_file(c / CORE_LAKEFILE, """import Lake
open System Lake DSL
package «leanin-core» where
  version := v!"0.0.0"
"""))
    negative("root-extern-sync-present", lambda c: write_file(
        c / "lakefile.lean",
        read_text(c / "lakefile.lean") + '\nextern_lib sync_core pkg := do\n  pure ()\n',
    ))
    negative("production-libs-lacks-sync", lambda c: replace(
        c / "lakefile.lean",
        '"sync_core"',
        '"other"',
    ))
    negative("core-native-libs-lacks-file-core", lambda c: replace(
        c / "lakefile.lean",
        '#["sync_core", "file_core"]',
        '#["sync_core"]',
    ))
    negative("core-native-libs-lacks-sync-core", lambda c: replace(
        c / "lakefile.lean",
        '#["sync_core", "file_core"]',
        '#["file_core"]',
    ))
    negative("core-native-libs-absent", lambda c: replace(
        c / "lakefile.lean",
        'private def coreNativeLibs : Array String :=\n  #["sync_core", "file_core"]\n\n',
        '',
    ))
    negative("link-resolves-root-build-dir", lambda c: replace(
        c / "lakefile.lean",
        """  let coreLibDir := __dir__ / "leanin-core" / cfg.buildDir.normalize / cfg.nativeLibDir.normalize
  productionNativeLibs.map (fun name =>
    let dir := if coreNativeLibs.contains name then coreLibDir else libDir
    (dir / s!"lib{name}.a").toString)""",
        """  productionNativeLibs.map (fun name => (libDir / s!"lib{name}.a").toString)""",
    ))
    negative("core-source-path-wrong", lambda c: replace(
        c / CORE_LAKEFILE,
        '"c" / "sync_core.c"',
        '"c" / "other.c"',
    ))
    negative("core-archive-name-wrong", lambda c: replace(
        c / CORE_LAKEFILE,
        'nameToStaticLib "sync_core"',
        'nameToStaticLib "sync_core_other"',
    ))

    def filter_file(name, content):
        p = work / name
        write_file(p, content)
        return p

    p = filter_file("undef-valid.txt", "                 U malloc\n                 U memcpy\n")
    st, _ = cp8_filter_undefined_file(p)
    control_assert(st == 0, "CP8 undefined-symbol filter rejected a clean nm image")
    for label, content in [
        ("undef-np", "                 U np_sync_chan_new\n"),
        ("undef-uv", "                 U uv_loop_init\n"),
        ("undef-core-lean", "                 U lp_leanin_x2dcore_ChanCore\n"),
    ]:
        p = filter_file(f"undef-{label}.txt", content)
        st, _ = cp8_filter_undefined_file(p)
        control_assert(st == 1, f"CP8 undefined-symbol filter accepted {label}")

    p = filter_file("needed-valid.txt", " 0x01 (NEEDED) Shared library: [libc.so.6]\n")
    st, _ = cp8_filter_needed_file(p)
    control_assert(st == 0, "CP8 NEEDED filter rejected a clean readelf image")
    for label, lib in [
        ("netuv", "libnetuv.so"),
        ("sync", "libsync_core.so"),
        ("core", "libfooLeanInCore.so"),
        ("lane", "liblane_handoff_mpsc.so"),
    ]:
        p = filter_file(f"needed-{label}.txt", f" 0x01 (NEEDED) Shared library: [{lib}]\n")
        st, _ = cp8_filter_needed_file(p)
        control_assert(st == 1, f"CP8 NEEDED filter accepted {lib}")

    p = filter_file("bench-valid.txt", "0000000000000010 T np_sync_chan_new\n")
    st, _ = cp8_filter_bench_file(p)
    control_assert(st == 0, "CP8 benchmark-symbol filter rejected a clean nm image")
    for label, sym in [
        ("bench-cell", "np_pinned_bench_cell_get"),
        ("bench-probe", "np_pinned_probe_sample"),
    ]:
        p = filter_file(f"bench-{label}.txt", f"0000000000000010 T {sym}\n")
        st, _ = cp8_filter_bench_file(p)
        control_assert(st == 1, f"CP8 benchmark-symbol filter accepted {sym}")

    p = filter_file("members-valid.txt", "LeanIn.c.o\nLeanIn.Task.Sync.c.o\n")
    st, _ = cp8_member_list_file(p)
    control_assert(st == 0, "CP8 archive member detector rejected an all-object member list")
    for label, content in [
        ("nested-a", "LeanIn.c.o\nlibsync_core.a\n"),
        ("nested-a-export", "LeanIn.c.o\nLeanInCore.c.o.a.export\n"),
        ("shared-so", "LeanIn.c.o\nlibnetuv.so\n"),
        ("slash-path", "LeanIn.c.o\ndir/LeanIn.o\n"),
        ("empty", ""),
    ]:
        p = filter_file(f"members-{label}.txt", content)
        st, _ = cp8_member_list_file(p)
        control_assert(st == 1, f"CP8 archive member detector accepted {label}")

    closure_positive = work / "closure-positive"
    write_file(closure_positive / CP8_CLOSURE_LOADER, "synthetic loader\n")
    for rel in CP8_CLOSURE_OLEANS:
        write_file(closure_positive / rel, "synthetic olean\n")
    st, _ = check_cp8_closure(closure_positive)
    control_assert(st == 0, "CP8 closure detector rejected a valid synthetic closure image")

    def closure_negative(label, mutate):
        copy = work / f"closure-{label}"
        clone_tree(closure_positive, copy)
        mutate(copy)
        st, _ = check_cp8_closure(copy)
        control_assert(st == 1, f"CP8 closure detector accepted negative image {label}")

    closure_negative("sibling-so", lambda c: write_file(c / "lib/other.so", "x\n"))
    closure_negative("sibling-a", lambda c: write_file(c / "lib/libnetuv.a", "x\n"))
    closure_negative("missing-core-olean", lambda c: (c / "lib/lean/LeanInCore/Sync/Ops.olean").unlink())
    closure_negative("missing-task-olean", lambda c: (c / "lib/lean/LeanIn/Task/Sync.olean").unlink())
    closure_negative("wrong-loader-path", lambda c: (c / CP8_CLOSURE_LOADER).rename(c / "lib/other_loader.so"))

    root_archive_clean = work / "root-archive-clean"
    root_archive_clean.mkdir(parents=True, exist_ok=True)
    st, _ = cp8_root_sync_archive_absent(root_archive_clean)
    control_assert(st == 0, "CP8 root duplicate-archive detector rejected a clean synthetic root image")
    root_archive_hit = work / "root-archive-hit"
    write_file(root_archive_hit / ".lake/build/lib/libsync_core.a", "synthetic archive\n")
    st, _ = cp8_root_sync_archive_absent(root_archive_hit)
    control_assert(st == 1, "CP8 root duplicate-archive detector accepted a synthetic root .lake/build/lib/libsync_core.a")
    return 0


# ---------------------------------------------------------------------------------------------------
# Reader-facing documentation detectors (CP9/CP10)
# ---------------------------------------------------------------------------------------------------

DOCS_BASE_COMMIT = "19c39dd9089e9d74cb10cbdac3d39bc7fe1ef6eb"
CP9_REQUIRED_DOCS = [
    "README.md",
    "AGENTS.md",
    "docs/decisions.md",
    "docs/proof-strategy.md",
    "docs/primitive-theory.md",
    "docs/interface.md",
    "docs/channels.md",
    "docs/design/00-glossary.md",
    "docs/design/03-synchronization.md",
    "docs/design/10-using.md",
    "docs/design/13-runtime-contract.md",
    "docs/design/14-direct-machine-fast-path.md",
    "docs/design/15-native-verification-spike.md",
    "docs/design/16-machine-entry-spike.md",
    "docs/design/17-spsc-refinement.md",
    "docs/design/19-runtime-boundary.md",
    "docs/design/20-event-loop-seam.md",
]
CP10_EXCLUDED_PAGES = {
    "docs/PERFORMANCE.md",
    "docs/PLAN.md",
    "docs/design/15-native-verification-spike.md",
    "docs/design/16-machine-entry-spike.md",
}
CP10_FIXED_CURRENT_PATHS = [
    "leanin-core/c/sync_core.c",
    "leanin-core/lakefile.lean",
    "leanin-core/LeanInCore/Native/SyncCore.lean",
    "leanin-core/LeanInCore/Sync/Ops.lean",
    "leanin-core/LeanInCore/Model/RuntimeContract.lean",
    "leanin-core-proofs/LeanInCoreProofs/Model/SyncCoreConcrete.lean",
    "leanin-core-proofs/C/",
    "leanin-core-proofs/C/sync-core-channel-trace-driver.c",
    "leanin-core-proofs/C/sync-core-semaphore-waiter-trace-driver.c",
    "LeanIn/Task/Sync.lean",
    "LeanIn/Model/EventLoopSeam.lean",
]
CP9_MODULE_PAIRS = [
    ("LeanInCore.Model.RuntimeContract", CORE_MODEL, ["LeanInCore.Model.RuntimeContract"]),
    ("LeanInCore.Native.SyncCore", CORE_NATIVE, ["LeanInCore.Native.SyncCore"]),
    ("LeanInCore.Sync.Ops", CORE_OPS, ["LeanInCore.Sync"]),
    ("LeanInCoreProofs.Model.SyncCoreConcrete", PROOFS_MODEL, ["LeanInCoreProofs.Model.SyncCoreConcrete"]),
]
CP9_OLD_PATHS = [
    OLD_MODEL,
    OLD_SYNC_C,
    "tests/sync-core-channel-trace-driver.c",
    "tests/sync-core-semaphore-waiter-trace-driver.c",
]
CP9_NEW_PATHS = [
    CORE_SYNC_C,
    CORE_LAKEFILE,
    CORE_NATIVE,
    CORE_OPS,
    CORE_MODEL,
    PROOFS_MODEL,
    CHANNEL_DRIVER_NEW,
    SEMAPHORE_DRIVER_NEW,
    "leanin-core-proofs/C",
    "LeanIn/Task/Sync.lean",
    EVENT_LOOP,
    "leanin-core/LeanInCore.lean",
    "leanin-core-proofs/LeanInCoreProofs.lean",
    "leanin-core/lake-manifest.json",
    "leanin-core-proofs/lakefile.lean",
]
CP9_COMMAND_PAGES = [
    "README.md",
    "AGENTS.md",
    "docs/decisions.md",
    "docs/proof-strategy.md",
    "docs/design/00-glossary.md",
    "docs/design/10-using.md",
    "docs/design/13-runtime-contract.md",
    "docs/design/19-runtime-boundary.md",
    "docs/design/20-event-loop-seam.md",
    "docs/interface.md",
]

MD_HEADING_RE = re.compile(r"^(#{1,6})\s+(.*?)\s*$")
MD_FENCE_RE = re.compile(r"^\s*(```|~~~)")
MD_BULLET_RE = re.compile(r"^\s*(?:[-*+]|\d+[.)])\s+")
MD_INLINE_LINK_RE = re.compile(r"!?\[[^\]]*\]\(\s*(<[^>]*>|[^)\s]+)(?:\s+(?:\"[^\"]*\"|'[^']*'))?\s*\)")
MD_REF_LINK_RE = re.compile(r"^\s*\[[^\]]+\]:\s*(\S+)")
CP10_OLD_TOKEN_RE = re.compile(
    r"(?<![A-Za-z0-9_./-])c/sync_core\.c(?![A-Za-z0-9_/-])"
    r"|(?<![A-Za-z0-9_./-])LeanIn/Model/RuntimeContract\.lean(?![A-Za-z0-9_/-])"
    r"|(?<![A-Za-z0-9_./-])tests/sync-core-channel-trace-driver\.c(?![A-Za-z0-9_/-])"
    r"|(?<![A-Za-z0-9_./-])tests/sync-core-semaphore-waiter-trace-driver\.c(?![A-Za-z0-9_/-])"
    r"|(?<![A-Za-z0-9_])LeanIn\.Model\.RuntimeContract(?![A-Za-z0-9_.])"
)


def normalize_text(text):
    return re.sub(r"\s+", " ", text).strip()


def md_parse_entries(entries):
    blocks = []
    i = 0
    n = len(entries)
    while i < n:
        lineno, line = entries[i]
        if line.strip() == "":
            i += 1
            continue
        hm = MD_HEADING_RE.match(line)
        if hm:
            blocks.append({
                "kind": "heading",
                "level": len(hm.group(1)),
                "title": hm.group(2).strip(),
                "line": lineno,
                "end_line": lineno,
                "text": normalize_text(hm.group(2)),
                "raw": line,
                "raw_lines": [(lineno, line)],
            })
            i += 1
            continue
        fm = MD_FENCE_RE.match(line)
        if fm:
            fence_mark = line.strip()[:3]
            body = []
            raw_lines = [(lineno, line)]
            j = i + 1
            while j < n:
                ln, l = entries[j]
                raw_lines.append((ln, l))
                if re.match(r"^\s*" + re.escape(fence_mark) + r"{1,}\s*$", l):
                    break
                body.append((ln, l))
                j += 1
            blocks.append({
                "kind": "fence",
                "lang": line.strip()[3:].strip(),
                "line": lineno,
                "end_line": raw_lines[-1][0],
                "text": "\n".join(l for _, l in body),
                "raw": "\n".join(l for _, l in raw_lines),
                "raw_lines": raw_lines,
            })
            i = j + 1 if j < n else n
            continue
        if line.lstrip().startswith("|"):
            ls = []
            j = i
            while j < n and entries[j][1].strip() and entries[j][1].lstrip().startswith("|"):
                ls.append(entries[j])
                j += 1
            blocks.append({
                "kind": "table",
                "line": lineno,
                "end_line": ls[-1][0],
                "text": normalize_text(" ".join(l for _, l in ls)),
                "raw": "\n".join(l for _, l in ls),
                "raw_lines": ls,
            })
            i = j
            continue
        if MD_BULLET_RE.match(line):
            ls = [entries[i]]
            j = i + 1
            while (
                j < n
                and entries[j][1].strip()
                and not MD_HEADING_RE.match(entries[j][1])
                and not MD_FENCE_RE.match(entries[j][1])
                and not entries[j][1].lstrip().startswith("|")
                and not MD_BULLET_RE.match(entries[j][1])
            ):
                ls.append(entries[j])
                j += 1
            blocks.append({
                "kind": "list",
                "line": lineno,
                "end_line": ls[-1][0],
                "text": normalize_text(" ".join(l for _, l in ls)),
                "raw": "\n".join(l for _, l in ls),
                "raw_lines": ls,
            })
            i = j
            continue
        ls = []
        j = i
        while (
            j < n
            and entries[j][1].strip()
            and not MD_HEADING_RE.match(entries[j][1])
            and not MD_FENCE_RE.match(entries[j][1])
            and not entries[j][1].lstrip().startswith("|")
            and not MD_BULLET_RE.match(entries[j][1])
        ):
            ls.append(entries[j])
            j += 1
        if not ls:
            ls = [entries[i]]
            j = i + 1
        blocks.append({
            "kind": "paragraph",
            "line": lineno,
            "end_line": ls[-1][0],
            "text": normalize_text(" ".join(l for _, l in ls)),
            "raw": "\n".join(l for _, l in ls),
            "raw_lines": ls,
        })
        i = j
    return blocks


def md_parse_markdown(text):
    return md_parse_entries([(i + 1, line) for i, line in enumerate(text.splitlines())])


def md_sections(blocks):
    sections = []
    for idx, b in enumerate(blocks):
        if b["kind"] != "heading":
            continue
        end = len(blocks)
        for j in range(idx + 1, len(blocks)):
            if blocks[j]["kind"] == "heading" and blocks[j]["level"] <= b["level"]:
                end = j
                break
        body = blocks[idx + 1:end]
        sections.append({
            "level": b["level"],
            "title": b["title"],
            "line": b["line"],
            "blocks": body,
            "text": normalize_text(" ".join(x["text"] for x in body)),
        })
    return sections


def md_find_section(blocks, title_contains):
    for sec in md_sections(blocks):
        if title_contains in sec["title"]:
            return sec
    return None


def md_blocks_text(blocks, anchor):
    for b in blocks or []:
        if anchor in b["text"]:
            return b["text"]
    return ""


def md_page_blocks(root, rel):
    p = Path(root) / rel
    if not p.is_file():
        return None, ""
    text = p.read_text(encoding="utf-8")
    return md_parse_markdown(text), normalize_text(text)


def md_terms_missing(text, terms):
    return [t for t in terms if t not in text]


def md_patterns_missing(text, specs):
    return [desc for desc, pat in specs if not re.search(pat, text)]


def cp10_page_entries_for_text(rel, text):
    entries = [(i + 1, line) for i, line in enumerate(text.splitlines())]
    if rel == "docs/design/17-spsc-refinement.md":
        skip = False
        out = []
        for ln, line in entries:
            if line.startswith("### Base-revision absence check"):
                skip = True
            elif skip and line.startswith("## "):
                skip = False
            out.append((ln, "" if skip else line))
        entries = out
    return entries


def cp10_scoped_page_names(root):
    rootp = Path(root)
    names = []
    for rel in ["README.md", "AGENTS.md"]:
        if (rootp / rel).is_file():
            names.append(rel)
    docs = rootp / "docs"
    if docs.is_dir():
        for p in sorted(docs.rglob("*.md")):
            rel = p.relative_to(rootp).as_posix()
            if rel in CP10_EXCLUDED_PAGES or rel.startswith("docs/releases/"):
                continue
            names.append(rel)
    return names


def cp10_collect_scoped_pages(root):
    rootp = Path(root)
    result = []
    for rel in cp10_scoped_page_names(rootp):
        text = (rootp / rel).read_text(encoding="utf-8")
        result.append((rel, cp10_page_entries_for_text(rel, text)))
    return result


def split_sentence_spans(text):
    spans = []
    start = 0
    for m in re.finditer(r"(?<=[.!?])\s+", text):
        spans.append((start, m.start()))
        start = m.end()
    if start < len(text):
        spans.append((start, len(text)))
    return spans


def split_sentences_text(text):
    return [text[a:b].strip() for a, b in split_sentence_spans(text)]


# ---------------------------------------------------------------------------------------------------
# CP9 reader-facing documentation detectors
# ---------------------------------------------------------------------------------------------------

CP9_PACKAGE_DIRECTION_NEGATIVES = [
    (r"`«leanin-core»`\s+requires\s+`«leanin-core-proofs»`", "core package requires proof package"),
    (r"root[^.;]*`leanin`[^.;]*(?:also\s+)?requires[^.;]*`«leanin-core-proofs»`",
     "root package requires proof package"),
    (r"`«leanin-core-proofs»`[^.;]*requires[^.;]*`leanin-core/`",
     "proof package requires the core directory path as a package"),
]


def cp9_package_direction_contradictions(text):
    t = normalize_text(text)
    return [label for pat, label in CP9_PACKAGE_DIRECTION_NEGATIVES if re.search(pat, t)]


def cp9_package_direction_ok(text):
    t = normalize_text(text)
    if cp9_package_direction_contradictions(t):
        return False
    required = [
        r"Lake workspace of three packages",
        r"root (?:package )?`leanin` requires only [^.]*`«leanin-core»` \(`leanin-core/`\)",
        r"`«leanin-core»` has no Lake dependencies beyond Lean \(`Std`/`Init`\)",
        r"`«leanin-core-proofs»`(?: package)? \(`leanin-core-proofs/`\) requires `«leanin-core»`",
    ]
    return all(re.search(p, t) for p in required)


def cp9_migration_ok(text, require_named=False):
    t = normalize_text(text)
    if re.search(r"not\s+(?:removed|deleted)|old paths? (?:are )?kept|kept as alias|compatibility alias|re-export shim exists", t, re.I):
        return False
    named = re.search(
        r"old(?: paths)? `LeanIn/Model/RuntimeContract\.lean`, root `c/sync_core\.c` and (?:the )?old trace(?:-driver)? paths are (?:removed|deleted) with no alias modules or re-export shims",
        t,
    ) is not None
    summary = re.search(
        r"old paths are (?:removed|deleted) with no alias modules or re-exports?(?: shims)?",
        t,
    ) is not None
    return named if require_named else (named or summary)


def cp9_limit_ok(text, require_all_eight=False):
    t = normalize_text(text)
    noniso = re.search(r"does not isolate Lean(?:'s)? ABI", t) is not None and re.search(
        r"lean_mark_mt|mark-MT", t
    ) is not None
    no_claim = (
        re.search(r"(?:no|not a) C-source", t, re.I) is not None
        and re.search(r"weak-memory", t, re.I) is not None
        and re.search(r"concurrency|linearizability", t, re.I) is not None
        and re.search(r"proof|claim", t, re.I) is not None
    )
    if not (noniso and no_claim):
        return False
    if require_all_eight and re.search(
        r"all eight(?: runtime-contract)?(?: D38)? obligations (?:remain )?undischarged", t
    ) is None:
        return False
    for start, end in split_sentence_spans(t):
        if cp9_sentence_claim_flags(t[start:end]):
            return False
    return True


def cp9_loader_closure_ok(text):
    t = normalize_text(text)
    if re.search(r"(?:a|with|include[sd]?) per-library `?--load-dynlib`? list", t, re.I):
        return False
    required = [
        r"libleanin_LeanIn\.so",
        r"fold(?:s|ed)?[^.]*root[^.]*core[^.]*Lean`? objects|fold(?:s|ed)?[^.]*(?:compiled )?`LeanInCore` Lean objects",
        r"libsync_core\.a",
        r"`?NEEDED`? entries",
        r"static archive[^.]*flat|flat[^.]*static archive",
        r"manual static consumer adds",
        r"only (?:one |the one )?`?libleanin_LeanIn\.so`?",
        r"`LeanInCore`[^.]*`?\.olean",
        r"no per-library (?:`?--load-dynlib`? )?list",
        r"missing[^.]*unreadable[^.]*(?:loader path )?fails",
        r"fails?[^.]*loudly|loud[^.]*missing-loader failure",
        r"--load-dynlib",
    ]
    return all(re.search(p, t, re.I) for p in required)


def cp9_route_target_ok(text, require_runtime_seam=False, require_279=False):
    t = normalize_text(text)
    ok = False
    for s in split_sentences_text(t):
        if "#263" not in s or "#278" not in s:
            continue
        if "leanin-core-proofs" not in s:
            continue
        if not re.search(r"\b(?:target|targets|route|routes)\b", s):
            continue
        if re.search(r"#263[^;.]*targets? `leanin-core`(?![-A-Za-z0-9_])", s):
            continue
        if require_runtime_seam and not ("leanin-core" in s and "runtime seam" in s):
            continue
        ok = True
        break
    if not ok:
        return False
    if require_279:
        if not any(
            "#279" in s and "stable single-loader" in s and "preserved" in s
            for s in split_sentences_text(t)
        ):
            return False
    return True


def cp9_historical_note_check_text(text):
    blocks = md_parse_markdown(text)
    note = None
    for b in blocks:
        if b["kind"] in ("paragraph", "list") and "**Package note (2026-12-20).**" in b["text"]:
            note = b
            break
    if note is None:
        return False, "missing dated package note", 0
    nt = note["text"]
    required = [
        "The `c/sync_core.c` studied below now lives at `leanin-core/c/sync_core.c`",
        "runtime seam and abstract contract are in `leanin-core/`",
        "concrete models and C trace harnesses are in `leanin-core-proofs/`",
        "#263/#278 formal route targets `leanin-core-proofs`",
        "The historical observations and pins below are unchanged.",
    ]
    missing = [t for t in required if t not in nt]
    body_count = 0
    for lineno, line in enumerate(text.splitlines(), 1):
        if lineno <= note["end_line"]:
            continue
        body_count += len(CP10_OLD_TOKEN_RE.findall(line))
    if missing:
        return False, "missing note terms: " + ", ".join(missing), body_count
    if body_count < 1:
        return False, "historical body no longer retains old c/sync_core.c observation", body_count
    return True, "", body_count


def cp9_command_binding_errors(root, dirs):
    expected = {"leanin-core": "«leanin-core»", "leanin-core-proofs": "«leanin-core-proofs»"}
    errs = []
    for d in dirs:
        if d not in expected:
            errs.append(f"unexpected documented command directory: {d}")
            continue
        lf = Path(root) / d / "lakefile.lean"
        if not lf.is_file():
            errs.append(f"documented command directory has no lakefile.lean: {d}")
            continue
        try:
            lake = parse_lakefile(lf)
        except SetupError as exc:
            errs.append(f"cannot parse {lf}: {exc}")
            continue
        names = [p["name"] for p in lake["packages"]]
        if names != [expected[d]]:
            errs.append(f"{d}: package declarations {names} expected [{expected[d]}]")
        if d == "leanin-core-proofs":
            if not any(
                r["name"] == "«leanin-core»" and r["path"] == "../leanin-core"
                for r in lake["requires"]
            ):
                errs.append(f"{d}: missing require «leanin-core» from ../leanin-core")
    return errs


def cp9_extract_cd_commands(text):
    t = normalize_text(text)
    return [m.group(1) for m in re.finditer(r"cd\s+([A-Za-z0-9._/-]+)\s*&&\s*lake\s+build\b", t)]


def cp9_module_pair_errors(root, pairs):
    errs = []
    for module, rel, expected_namespaces in pairs:
        p = Path(root) / rel
        if not p.is_file():
            errs.append(f"{module}: missing path {rel}")
            continue
        if not rel.endswith(module.replace(".", "/") + ".lean"):
            errs.append(f"{module}: path {rel} does not map to module")
        try:
            stripped = strip_lean(read_text(p))
        except SetupError as exc:
            errs.append(f"{module}: cannot read {rel}: {exc}")
            continue
        names = {ns["name"] for ns in namespaces_in_text(stripped)}
        if not any(e in names for e in expected_namespaces):
            errs.append(f"{module}: {rel} namespaces {sorted(names)} lack {expected_namespaces}")
    return errs


CP9_POSITIVE_CLAIM_PATTERNS = [
    ("c-source/weak-memory/concurrency proof claim",
     re.compile(r"\b(?:is|are|provides?|constitutes?|establishes?)\s+(?:a\s+|an\s+)?(?:C-source|weak-memory|concurrency|linearizability|progress|fairness)\s+(?:proof|claim)\b", re.I)),
    ("proves the C implementation",
     re.compile(r"\bproves?\s+the\s+C\s+(?:implementation|code|state machine)\b", re.I)),
    ("isolates Lean ABI/GC",
     re.compile(r"\bisolates?\s+(?:the\s+)?Lean(?:'s)?\s+(?:ABI|GC)(?:\s*(?:/|,|and)\s*(?:GC|ABI|refcount|reference counting))?", re.I)),
    ("discharges an obligation",
     re.compile(r"\bdischarges?\s+(?:an?|the|any|all|no|none of the)\s+(?:eight\s+)?obligations?\b", re.I)),
]
CP9_CLAIM_NEGATION_RE = re.compile(
    r"\b(?:not|no|none|never|undischarged|remains? undischarged)\b", re.I
)


def cp9_sentence_claim_flags(sentence):
    labels = []
    if CP9_CLAIM_NEGATION_RE.search(sentence):
        return labels
    for label, rx in CP9_POSITIVE_CLAIM_PATTERNS:
        if rx.search(sentence):
            labels.append(label)
    return labels


def cp9_scan_positive_claims_on_page(rel, entries):
    blocks = md_parse_entries(entries)
    findings = []
    for b in blocks:
        if b["kind"] == "fence":
            continue
        text = b["text"]
        for start, end in split_sentence_spans(text):
            sentence = text[start:end]
            for label in cp9_sentence_claim_flags(sentence):
                findings.append((rel, b["line"], label, sentence.strip()[:180]))
    return findings


def cp9_path_migration_state(root):
    rootp = Path(root)
    old_existing = [rel for rel in CP9_OLD_PATHS if (rootp / rel).exists()]
    old_family = []
    model_dir = rootp / "LeanIn/Model"
    if model_dir.is_dir():
        old_family = sorted(rel_posix(p, rootp) for p in model_dir.glob("RuntimeContract*.lean"))
    new_missing = [rel for rel in CP9_NEW_PATHS if not (rootp / rel).exists()]
    return old_existing, old_family, new_missing


def cp9_check(root):
    rootp = Path(root)
    pages = {}
    missing_pages = []
    for rel in CP9_REQUIRED_DOCS:
        blocks, text = md_page_blocks(rootp, rel)
        if blocks is None:
            missing_pages.append(rel)
        pages[rel] = {"blocks": blocks, "text": text}
    failures = []
    facts = []

    def record(name, ok, detail=""):
        facts.append((name, 1 if ok else 0))
        if not ok:
            failures.append(f"{name}: {detail}" if detail else name)
        return ok

    def block(pages_map, rel, anchor):
        data = pages_map.get(rel)
        if not data or data["blocks"] is None:
            return None
        return md_blocks_text(data["blocks"], anchor) or None

    def check_block_terms(rel, anchor, terms, label):
        txt = block(pages, rel, anchor)
        if txt is None:
            return False, f"{rel}: missing block anchored by {anchor!r}"
        miss = md_terms_missing(txt, terms)
        if miss:
            return False, f"{rel}: missing {miss}"
        return True, ""

    record("requiredPagesPresent", not missing_pages, f"missing pages: {missing_pages}")

    # CP9 relation 1: package boundary and dependency direction.
    blocks_readme = pages.get("README.md", {}).get("blocks")
    readme_pkg_ok = False
    readme_pkg_detail = "missing README.md"
    if blocks_readme is not None:
        sec = md_find_section(blocks_readme, "Packages and build separation")
        if sec is None:
            readme_pkg_detail = "README.md lacks ### Packages and build separation"
        else:
            specs = [
                ("three packages", r"Lake workspace of three packages"),
                ("root requires only core dir", r"root package `leanin` requires only the sibling path package `«leanin-core»` \(`leanin-core/`\)"),
                ("core no Lake deps", r"`«leanin-core»` has no Lake dependencies beyond Lean \(`Std`/`Init`\)"),
                ("proof package requires core dir", r"`«leanin-core-proofs»` package \(`leanin-core-proofs/`\) requires `«leanin-core»`"),
            ]
            terms = [
                "leanin-core/c/sync_core.c",
                "extern_lib sync_core",
                "LeanInCore.Model.RuntimeContract",
                "LeanInCore.Native.SyncCore",
                "LeanInCore.Sync.Ops",
                "LeanInCoreProofs.Model.SyncCoreConcrete",
                "leanin-core-proofs/C/",
            ]
            miss = md_patterns_missing(sec["text"], specs) + md_terms_missing(sec["text"], terms)
            if not cp9_package_direction_ok(sec["text"]):
                contradictions = cp9_package_direction_contradictions(sec["text"])
                miss.append(
                    "package-direction detector rejected README package section"
                    + (f": {contradictions}" if contradictions else "")
                )
            readme_pkg_ok = not miss
            readme_pkg_detail = f"missing {miss}"
    record("readmePackages", readme_pkg_ok, readme_pkg_detail)

    agents_pkg_ok = False
    agents_pkg_detail = "missing AGENTS.md"
    if pages.get("AGENTS.md", {}).get("blocks") is not None:
        txt = block(pages, "AGENTS.md", "Lake packages and dependency direction:")
        if txt is None:
            agents_pkg_detail = "AGENTS.md lacks Lake packages bullet"
        else:
            specs = [
                ("root requires core dir only", r"root `leanin` requires `«leanin-core»` \(`leanin-core/`\) only"),
                ("proof package requires core dir", r"`«leanin-core-proofs»` \(`leanin-core-proofs/`\) requires `«leanin-core»`"),
                ("normal build excludes proof/Sealean", r"Normal `lake build`/`lake build LeanIn` resolves and builds `«leanin-core»` only and never the proof package or Sealean"),
            ]
            miss = md_patterns_missing(txt, specs)
            contradictions = cp9_package_direction_contradictions(txt)
            if contradictions:
                miss.append(f"package-direction contradiction: {contradictions}")
            agents_pkg_ok = not miss
            agents_pkg_detail = f"missing {miss}"
    record("agentsPackages", agents_pkg_ok, agents_pkg_detail)

    d40_ok = False
    d40_detail = "missing docs/decisions.md"
    blocks_decisions = pages.get("docs/decisions.md", {}).get("blocks")
    if blocks_decisions is not None:
        d40 = md_find_section(blocks_decisions, "D40")
        if d40 is None:
            d40_detail = "docs/decisions.md lacks ### D40"
        else:
            t = d40["text"]
            specs = [
                ("three packages", r"Lake workspace of three packages"),
                ("root -> core only", r"root `leanin` -> `«leanin-core»` only"),
                ("proofs -> core", r"`«leanin-core-proofs»` -> `«leanin-core»`"),
                ("core no Lake deps", r"no Lake dependencies beyond Lean \(`Std`/`Init`\)"),
                ("no reverse proof-to-runtime / Sealean", r"no reverse or proof-to-runtime dependency and no Sealean dependency is added now"),
            ]
            terms = [
                "**Build separation.**",
                "**Loader and closure.**",
                "**Limits.**",
                "**Route target.**",
                "leanin-core/c/sync_core.c",
                "`extern_lib sync_core`",
                "leanin-core/lakefile.lean",
                "`LeanInCore.Native.SyncCore`",
                "`LeanInCore.Sync.Ops`",
                "`LeanInCore.Model.RuntimeContract`",
                "`LeanInCoreProofs.Model.SyncCoreConcrete`",
                "leanin-core-proofs/C/sync-core-*-trace-driver.c",
                "`LeanIn` keeps `LeanIn.Task.Sync`",
                "`WaitGroup`",
                "all scheduler/task/net/pinned/serve policy",
                "`LeanIn.Model.EventLoopSeam`",
            ]
            miss = md_patterns_missing(t, specs) + md_terms_missing(t, terms)
            contradictions = cp9_package_direction_contradictions(t)
            if contradictions:
                miss.append(f"package-direction contradiction: {contradictions}")
            d40_ok = not miss
            d40_detail = f"missing {miss}"
    record("decisionsD40", d40_ok, d40_detail)

    d41_last_ok = False
    d41_last_detail = "missing decisions register"
    if blocks_decisions is not None:
        d_headings = [
            b for b in blocks_decisions
            if b["kind"] == "heading" and b["level"] == 3 and re.match(r"D[0-9]+\b", b["title"])
        ]
        if not d_headings:
            d41_last_detail = "no ### D headings found"
        else:
            last = d_headings[-1]
            d41_last_ok = last["title"].startswith("D42")
            d41_last_detail = f"last register heading is {last['title'][:40]!r}, expected D42"
    record("decisionsD42LastEntry", d41_last_ok, d41_last_detail)

    d36_ok = False
    d36_detail = "missing docs/decisions.md"
    d38_ok = False
    d38_detail = "missing docs/decisions.md"
    d14_ok = False
    d14_detail = "missing docs/decisions.md"
    if blocks_decisions is not None:
        d36 = md_find_section(blocks_decisions, "D36")
        if d36 is None:
            d36_detail = "docs/decisions.md lacks ### D36"
        else:
            miss = md_terms_missing(d36["text"], [
                "leanin-core/c/sync_core.c",
                "LeanInCore.Native.SyncCore",
                "LeanInCore.Sync.Ops",
                "leanin-core/lakefile.lean",
                "LeanIn/Task/Sync.lean",
                "**Package placement (D40).**",
                "LeanIn.Task.Sync",
                "no public API change",
                "`«leanin-core»`",
                "`leanin-core/`",
                "`«leanin-core-proofs»`",
                "`leanin-core-proofs/`",
            ])
            d36_ok = not miss
            d36_detail = f"missing {miss}"
        d38 = md_find_section(blocks_decisions, "D38")
        if d38 is None:
            d38_detail = "docs/decisions.md lacks ### D38"
        else:
            miss = md_terms_missing(d38["text"], [
                "leanin-core/LeanInCore/Model/RuntimeContract.lean",
                "LeanInCore.Model.RuntimeContract",
                "LeanInCoreProofs.Model.SyncCoreConcrete",
                "leanin-core-proofs/LeanInCoreProofs/Model/SyncCoreConcrete.lean",
                "excludes the proof package and Sealean from ordinary LeanIn builds",
                "isolates no Lean ABI/GC/refcount/mark-MT and claims no proof",
                "the #263 and #278 formal routes target `leanin-core-proofs`",
            ])
            d38_ok = not miss
            d38_detail = f"missing {miss}"
        d14_txt = md_blocks_text(blocks_decisions, "**Historical note, superseded for the native core (D36).**")
        if not d14_txt:
            d14_detail = "missing D14 historical note"
        else:
            miss = md_terms_missing(d14_txt, ["retained as that history", "leanin-core/c/sync_core.c"])
            d14_ok = not miss
            d14_detail = f"missing {miss}"
    record("decisionsD36Placement", d36_ok, d36_detail)
    record("decisionsD38Split", d38_ok, d38_detail)
    record("decisionsD14HistoricalNote", d14_ok, d14_detail)

    pkg_decl_ok = False
    pkg_decl_detail = ""
    try:
        root_lake = parse_lakefile(rootp / "lakefile.lean")
        core_lake = parse_lakefile(rootp / CORE_LAKEFILE)
        proofs_lake = parse_lakefile(rootp / "leanin-core-proofs/lakefile.lean")
        root_pkgs = [p["name"] for p in root_lake["packages"]]
        core_pkgs = [p["name"] for p in core_lake["packages"]]
        proofs_pkgs = [p["name"] for p in proofs_lake["packages"]]
        root_reqs = sorted((r["name"], r["path"]) for r in root_lake["requires"])
        core_reqs = sorted((r["name"], r["path"]) for r in core_lake["requires"])
        proofs_reqs = sorted((r["name"], r["path"]) for r in proofs_lake["requires"])
        pkg_decl_ok = (
            root_pkgs == ["leanin"]
            and root_reqs == [("«leanin-core»", "leanin-core")]
            and core_pkgs == ["«leanin-core»"]
            and core_reqs == []
            and proofs_pkgs == ["«leanin-core-proofs»"]
            and proofs_reqs == [("«leanin-core»", "../leanin-core")]
        )
        pkg_decl_detail = (
            f"root={root_pkgs}/{root_reqs} core={core_pkgs}/{core_reqs} "
            f"proofs={proofs_pkgs}/{proofs_reqs}"
        )
    except SetupError as exc:
        pkg_decl_detail = str(exc)
    record("packageDeclarationsAgree", pkg_decl_ok, pkg_decl_detail)

    # Equivalent package direction/placement pages.
    equiv_specs = [
        ("glossary", "docs/design/00-glossary.md", "| Lake packages |", [
            "Root `leanin` requires only `«leanin-core»` (`leanin-core/`)",
            "`«leanin-core-proofs»` (`leanin-core-proofs/`) requires `«leanin-core»`",
            "builds separately with no Sealean dependency in this tree and no proof package in the ordinary LeanIn build",
            "The `sync_core` family lives in `leanin-core/`",
            "`LeanIn.Task.Sync` keeps its public API and policy",
        ]),
        ("design13", "docs/design/13-runtime-contract.md", "**Package layout and build separation (D40).**", [
            "Root package `leanin` requires only the sibling path package `«leanin-core»` (`leanin-core/`)",
            "`«leanin-core-proofs»` (`leanin-core-proofs/`) requires `«leanin-core»`",
            "The `sync_core` family places `leanin-core/c/sync_core.c`",
            "`LeanInCore.Native.SyncCore`",
            "`LeanInCore.Sync.Ops`",
            "`LeanInCore.Model.RuntimeContract`",
            "`LeanInCoreProofs.Model.SyncCoreConcrete`",
            "`leanin-core-proofs/C/`",
        ]),
        ("proof-strategy", "docs/proof-strategy.md", "**Package split (D40).**", [
            "root `leanin` requires only the sibling path package `«leanin-core»`",
            "`«leanin-core-proofs»` (`leanin-core-proofs/`) requires `«leanin-core»`",
            "there is no reverse or proof-to-runtime dependency and no Sealean dependency is added",
            "`leanin-core/c/sync_core.c`",
            "`LeanInCore.Native.SyncCore`",
            "`LeanInCore.Sync.Ops`",
            "`LeanInCore.Model.RuntimeContract`",
            "`LeanInCoreProofs.Model.SyncCoreConcrete`",
            "`leanin-core-proofs/C/`",
        ]),
        ("design19", "docs/design/19-runtime-boundary.md", "Under the package split (D40)", [
            "the native seam and abstract contract live in `«leanin-core»`",
            "the concrete models and C trace harnesses live in `«leanin-core-proofs»`",
            "an ordinary LeanIn build does not resolve or build the proof package or Sealean",
        ]),
        ("design20", "docs/design/20-event-loop-seam.md", "Under the package split (D40)", [
            "`LeanIn.Model.EventLoopSeam` stays in the `LeanIn` package",
            "imports the abstract contract `LeanInCore.Model.RuntimeContract` from `«leanin-core»`",
            "the concrete `sync_core` model and C trace drivers live in `«leanin-core-proofs»`",
            "ordinary LeanIn builds do not resolve or build",
        ]),
        ("interface", "docs/interface.md", "The abstract contract lives in the", [
            "The abstract contract lives in the `«leanin-core»` package",
            "`LeanInCore.Model.RuntimeContract`",
            "`leanin-core/LeanInCore/Model/RuntimeContract.lean`",
            "the concrete `sync_core` channel/semaphore/mutex/waiter model lives in the separate `«leanin-core-proofs»` package",
            "`LeanInCoreProofs.Model.SyncCoreConcrete`",
            "`leanin-core-proofs/LeanInCoreProofs/Model/SyncCoreConcrete.lean`",
            "`leanin-core-proofs/C/`",
            "ordinary `lake build`/`lake build LeanIn` resolves and builds `leanin-core` only and never the proof package or Sealean",
        ]),
        ("channels", "docs/channels.md", "The native core source, abstract model", [
            "`leanin-core/c/sync_core.c`",
            "`LeanInCore.Native.SyncCore`",
            "`leanin-core/LeanInCore/Native/SyncCore.lean`",
            "`LeanInCore.Sync.Ops`",
            "`leanin-core/LeanInCore/Sync/Ops.lean`",
            "The native core source, abstract model (`LeanInCore.Model.RuntimeContract`) and generic bindings live in `leanin-core/`",
            "the concrete channel state machine (`LeanInCoreProofs.Model.SyncCoreConcrete`) and its test-only C trace drivers (`leanin-core-proofs/C/`) live in `leanin-core-proofs/`, which an ordinary LeanIn build does not resolve or build",
        ]),
        ("design03", "docs/design/03-synchronization.md", "Three of the four primitives", [
            "`leanin-core/c/sync_core.c`",
            "`LeanInCore.Native.SyncCore`",
            "`leanin-core/LeanInCore/Native/SyncCore.lean`",
            "`LeanInCore.Sync.Ops`",
            "`leanin-core/LeanInCore/Sync/Ops.lean`",
            "built by the `extern_lib sync_core` block in `leanin-core/lakefile.lean`",
            "The package boundary places the native seam, abstract model and generic bindings in `«leanin-core»` and the concrete models and C trace harnesses in `«leanin-core-proofs»` (D40)",
            "ordinary LeanIn builds do not resolve or build the proof package",
        ]),
        ("primitive-theory", "docs/primitive-theory.md", "`LeanIn.Task.Sync.Channel`, `Semaphore` and one-permit `Mutex` hold their hot state", [
            "`leanin-core/c/sync_core.c`",
            "`leanin-core/LeanInCore/Native/SyncCore.lean`",
            "`LeanInCore.Native.SyncCore`",
            "`leanin-core/LeanInCore/Sync/Ops.lean`",
            "`LeanInCore.Sync.Ops`",
            "`leanin-core/lakefile.lean`",
            "The package boundary places the native seam, generic bindings and abstract contract in `«leanin-core»` and the concrete models and C trace harnesses in `«leanin-core-proofs»`",
        ]),
    ]
    eq_fail = []
    for label, rel, anchor, terms in equiv_specs:
        ok, detail = check_block_terms(rel, anchor, terms, label)
        if not ok:
            eq_fail.append(f"{label}: {detail}")
    record("equivalentPackagePages", not eq_fail, "; ".join(eq_fail))

    # CP9 relation 2: build separation and documented commands.
    build_fail = []
    def need_block(rel, anchor, terms, specs=None):
        txt = block(pages, rel, anchor)
        if txt is None:
            build_fail.append(f"{rel}: missing block anchored by {anchor!r}")
            return
        miss = md_terms_missing(txt, terms)
        if specs:
            miss += md_patterns_missing(txt, specs)
        if miss:
            build_fail.append(f"{rel}: missing {miss}")

    need_block("README.md", "A normal `lake build`", [
        "A normal `lake build` or `lake build LeanIn` from the root resolves and builds `«leanin-core»` only",
        "it never resolves or builds `«leanin-core-proofs»`, a Sealean dependency or proof-package modules",
    ])
    need_block("README.md", "nix develop -c lake build", [
        "# the library and its sync-core dependency (not the proof package)",
    ])
    need_block("README.md", "nix develop -c bash -c 'cd leanin-core && lake build'", [
        "nix develop -c bash -c 'cd leanin-core && lake build'",
        "# the core package standalone",
        "nix develop -c bash -c 'cd leanin-core-proofs && lake build'",
        "# concrete models, proofs and trace harnesses",
    ])
    need_block("AGENTS.md", "Lake packages and dependency direction:", [
        "builds separately",
        "core standalone `nix develop -c bash -c 'cd leanin-core && lake build'`",
        "proof package `nix develop -c bash -c 'cd leanin-core-proofs && lake build'`",
        "Normal `lake build`/`lake build LeanIn` resolves and builds `«leanin-core»` only and never the proof package or Sealean",
    ])
    need_block("docs/decisions.md", "**Build separation.**", [
        "A normal `lake build` or `lake build LeanIn` resolves and builds `«leanin-core»` only and never resolves or builds `«leanin-core-proofs»`, a Sealean dependency or proof-package modules",
        "the proof package builds separately with `nix develop -c bash -c 'cd leanin-core-proofs && lake build'`",
        "the core package builds standalone with `nix develop -c bash -c 'cd leanin-core && lake build'`",
        "the root manifest carries the path entry name `\"«leanin-core»\"`",
    ])
    need_block("docs/proof-strategy.md", "**Package split (D40).**", [
        "A normal `lake build` or `lake build LeanIn` resolves and builds `«leanin-core»` only and never `«leanin-core-proofs»` or proof-package modules",
        "the proof package builds separately with `nix develop -c bash -c 'cd leanin-core-proofs && lake build'`",
        "the core standalone with `nix develop -c bash -c 'cd leanin-core && lake build'`",
    ])
    need_block("docs/design/13-runtime-contract.md", "**Package layout and build separation (D40).**", [
        "A normal `lake build` or `lake build LeanIn` resolves and builds `«leanin-core»` only and never resolves or builds `«leanin-core-proofs»`, a Sealean dependency or proof-package modules",
        "the proof package builds separately with `nix develop -c bash -c 'cd leanin-core-proofs && lake build'`",
        "the core package builds standalone with `nix develop -c bash -c 'cd leanin-core && lake build'`",
    ])
    need_block("docs/design/10-using.md", "The separate proof package builds with", [
        "The separate proof package builds with `nix develop -c bash -c 'cd leanin-core-proofs && lake build'`",
        "its concrete models, proofs and trace harnesses are not in the ordinary LeanIn build graph",
    ])
    need_block("docs/design/00-glossary.md", "| Lake packages |", [
        "builds separately with no Sealean dependency in this tree and no proof package in the ordinary LeanIn build",
    ])
    need_block("docs/design/19-runtime-boundary.md", "Under the package split (D40)", [
        "an ordinary LeanIn build does not resolve or build the proof package or Sealean",
    ])
    need_block("docs/design/20-event-loop-seam.md", "Under the package split (D40)", [
        "ordinary LeanIn builds do not resolve or build",
    ])
    need_block("docs/interface.md", "The abstract contract lives in the", [
        "ordinary `lake build`/`lake build LeanIn` resolves and builds `leanin-core` only and never the proof package or Sealean",
    ])
    need_block("docs/channels.md", "The native core source, abstract model", [
        "which an ordinary LeanIn build does not resolve or build",
    ])
    need_block("docs/design/03-synchronization.md", "Three of the four primitives", [
        "ordinary LeanIn builds do not resolve or build the proof package",
    ])

    command_dirs = []
    command_fail = []
    for rel in CP9_COMMAND_PAGES:
        data = pages.get(rel)
        if not data or data["blocks"] is None:
            command_fail.append(f"missing page {rel}")
            continue
        command_dirs.extend(cp9_extract_cd_commands(data["text"]))
    command_fail.extend(cp9_command_binding_errors(rootp, command_dirs))
    for rel, anchor in [
        ("README.md", "nix develop -c bash -c 'cd leanin-core && lake build'"),
        ("AGENTS.md", "Lake packages and dependency direction:"),
        ("docs/decisions.md", "**Build separation.**"),
        ("docs/proof-strategy.md", "**Package split (D40).**"),
        ("docs/design/13-runtime-contract.md", "**Package layout and build separation (D40).**"),
    ]:
        txt = block(pages, rel, anchor) or ""
        for required_cmd in ["cd leanin-core && lake build", "cd leanin-core-proofs && lake build"]:
            if required_cmd not in txt:
                command_fail.append(f"{rel}: missing documented command {required_cmd!r}")
    for rel in CP9_COMMAND_PAGES:
        data = pages.get(rel)
        if not data or data["blocks"] is None:
            continue
        for b in data["blocks"]:
            if b["kind"] != "fence":
                continue
            for line in b["text"].splitlines():
                if "lake build" in line and "leanin-core-proofs" in line and "cd leanin-core-proofs" not in line:
                    command_fail.append(f"{rel}: command places proof package in root/default build: {line.strip()}")
    record("buildSeparationPages", not build_fail, "; ".join(build_fail))
    record("documentedCommands", not command_fail, "; ".join(command_fail))

    # CP9 relation 3: sync_core source and model placement and module/path bindings.
    pair_errs = cp9_module_pair_errors(rootp, CP9_MODULE_PAIRS)
    sync_paths = sorted(
        rel_posix(p, rootp) for p in walk_files(rootp, pruned=True)
        if p.is_file() and p.name == "sync_core.c"
    )
    sync_unique = sync_paths == [CORE_SYNC_C]
    core_lake_ok = False
    core_lake_detail = ""
    try:
        core_l = parse_lakefile(rootp / CORE_LAKEFILE)
        counts, blocks_ex = lakefile_extern_lib_blocks(core_l["stripped"])
        facts_ex = sync_core_block_facts(blocks_ex.get("sync_core", ""))
        file_block_ex = blocks_ex.get("file_core", "")
        file_ex_ok = (
            counts.get("file_core") == 1
            and re.search(r'pkg\.dir\s*/\s*"c"\s*/\s*"file_core\.c"', file_block_ex) is not None
            and re.search(r'pkg\.buildDir\s*/\s*"lib"\s*/\s*nameToStaticLib\s+"file_core"', file_block_ex) is not None
            and re.search(r'"?-pthread"?', file_block_ex) is None
        )
        core_lake_ok = (
            counts == {"sync_core": 1, "file_core": 1}
            and facts_ex["sourceExact"] == 1
            and facts_ex["archiveExact"] == 1
            and file_ex_ok
        )
        core_lake_detail = f"counts={counts} block={facts_ex} fileCoreBlock={file_ex_ok}"
    except SetupError as exc:
        core_lake_detail = str(exc)
    drivers_ok = all((rootp / d).is_file() and (rootp / d).stat().st_size > 0 for d in [CHANNEL_DRIVER_NEW, SEMAPHORE_DRIVER_NEW])
    pages_bind_fail = []
    bind_pages = [
        ("README.md", "The repository is a Lake workspace of three packages", [CORE_SYNC_C, "LeanInCore.Model.RuntimeContract", "LeanInCore.Native.SyncCore", "LeanInCore.Sync.Ops", "LeanInCoreProofs.Model.SyncCoreConcrete", "leanin-core-proofs/C/"]),
        ("README.md", "`Task.Sync.Channel`, `Semaphore` and `Mutex` are backed", [CORE_SYNC_C, "`leanin-core/LeanInCore/Native/SyncCore.lean`", "`leanin-core/LeanInCore/Sync/Ops.lean`", "`leanin-core-proofs/LeanInCoreProofs/Model/SyncCoreConcrete.lean`", "`leanin-core-proofs/C/`"]),
        ("AGENTS.md", "Lake packages and dependency direction:", ["leanin-core/c/sync_core.c", "LeanInCore.Native.SyncCore", "leanin-core/LeanInCore/Native/SyncCore.lean", "LeanInCore.Sync.Ops", "leanin-core/LeanInCore/Sync/Ops.lean", "LeanInCore.Model.RuntimeContract", "leanin-core/LeanInCore/Model/RuntimeContract.lean", "LeanInCoreProofs.Model.SyncCoreConcrete", "leanin-core-proofs/LeanInCoreProofs/Model/SyncCoreConcrete.lean", "leanin-core-proofs/C/"]),
        ("docs/proof-strategy.md", "The native sync core adds one bounded trusted row (D36).", [CORE_SYNC_C, "`leanin-core/LeanInCore/Native/SyncCore.lean`", "`leanin-core/LeanInCore/Sync/Ops.lean`"]),
        ("docs/proof-strategy.md", "**Package split (D40).**", ["leanin-core/c/sync_core.c", "leanin-core/LeanInCore/Native/SyncCore.lean", "leanin-core/LeanInCore/Sync/Ops.lean", "leanin-core/LeanInCore/Model/RuntimeContract.lean", "leanin-core-proofs/LeanInCoreProofs/Model/SyncCoreConcrete.lean", "leanin-core-proofs/C/"]),
        ("docs/interface.md", "The abstract contract lives in the", ["leanin-core/LeanInCore/Model/RuntimeContract.lean", "leanin-core-proofs/LeanInCoreProofs/Model/SyncCoreConcrete.lean", "leanin-core-proofs/C/"]),
        ("docs/channels.md", "The native core source, abstract model", [CORE_SYNC_C, "leanin-core/LeanInCore/Native/SyncCore.lean", "leanin-core/LeanInCore/Sync/Ops.lean", "LeanInCoreProofs.Model.SyncCoreConcrete", "leanin-core-proofs/C/"]),
        ("docs/design/03-synchronization.md", "Three of the four primitives", [CORE_SYNC_C, "leanin-core/LeanInCore/Native/SyncCore.lean", "leanin-core/LeanInCore/Sync/Ops.lean"]),
        ("docs/design/03-synchronization.md", "keep their hot state and parked-waiter storage in `leanin-core/c/sync_core.c` behind the generic bindings", [CORE_SYNC_C, "LeanInCore.Native.SyncCore", "LeanInCore.Sync.Ops"]),
        ("docs/design/13-runtime-contract.md", "**Package layout and build separation (D40).**", [CORE_SYNC_C, "leanin-core/LeanInCore/Native/SyncCore.lean", "leanin-core/LeanInCore/Sync/Ops.lean", "leanin-core/LeanInCore/Model/RuntimeContract.lean", "leanin-core-proofs/LeanInCoreProofs/Model/SyncCoreConcrete.lean", "leanin-core-proofs/C/"]),
        ("docs/design/14-direct-machine-fast-path.md", "attempt the native ready operation in-step", [CORE_SYNC_C]),
        ("docs/design/17-spsc-refinement.md", "the separate `leanin-core/c/sync_core.c` channel C trace conformance contract", [CORE_SYNC_C]),
        ("docs/design/17-spsc-refinement.md", "module has no import edge to `LeanInCore.Model.RuntimeContract`", ["LeanInCore.Model.RuntimeContract"]),
        ("docs/design/17-spsc-refinement.md", "the concrete SPSC", ["LeanInCore.Model.RuntimeContract"]),
        ("docs/design/19-runtime-boundary.md", "This page adds no public API route", ["leanin-core/LeanInCore/Model/RuntimeContract.lean"]),
        ("docs/design/19-runtime-boundary.md", "`noCSourceProof`", [CORE_SYNC_C]),
        ("docs/design/20-event-loop-seam.md", "Under the package split (D40)", ["leanin-core/LeanInCore/Model/RuntimeContract.lean", "LeanInCore.Model.RuntimeContract", "LeanIn.Model.EventLoopSeam"]),
        ("docs/design/20-event-loop-seam.md", "LeanIn/Model/EventLoopSeam.lean", ["LeanIn/Model/EventLoopSeam.lean"]),
        ("docs/design/15-native-verification-spike.md", "**Package note (2026-12-20).**", ["leanin-core/c/sync_core.c", "leanin-core/", "leanin-core-proofs/"]),
        ("docs/design/16-machine-entry-spike.md", "**Package note (2026-12-20).**", ["leanin-core/c/sync_core.c", "leanin-core/", "leanin-core-proofs/"]),
        ("docs/design/00-glossary.md", "| Lower-layer runtime contract |", ["leanin-core/LeanInCore/Model/RuntimeContract.lean", "leanin-core-proofs/LeanInCoreProofs/Model/SyncCoreConcrete.lean"]),
        ("docs/primitive-theory.md", "`LeanIn.Task.Sync.Channel`, `Semaphore` and one-permit `Mutex` hold their hot state", ["leanin-core/c/sync_core.c", "leanin-core/LeanInCore/Native/SyncCore.lean", "LeanInCore.Native.SyncCore", "leanin-core/LeanInCore/Sync/Ops.lean", "LeanInCore.Sync.Ops"]),
        ("docs/decisions.md", "**Package placement (D40).**", ["`«leanin-core»` package (`leanin-core/`)", "`«leanin-core-proofs»` (`leanin-core-proofs/`)", "LeanIn.Task.Sync"]),
    ]
    for rel, anchor, terms in bind_pages:
        txt = block(pages, rel, anchor)
        if txt is None:
            pages_bind_fail.append(f"{rel}: missing binding block {anchor!r}")
            continue
        miss = md_terms_missing(txt, terms)
        if miss:
            pages_bind_fail.append(f"{rel}: {anchor!r} missing {miss}")
    record("modulePathPairs", not pair_errs, "; ".join(pair_errs))
    record("syncCorePlacement", sync_unique and core_lake_ok and drivers_ok,
           f"paths={sync_paths} core_lake=({core_lake_detail}) drivers={drivers_ok}")
    record("pageModuleBindings", not pages_bind_fail, "; ".join(pages_bind_fail))

    # CP9 relation 4: LeanIn.Task.Sync policy boundary.
    policy_fail = []
    policy_blocks = [
        ("README.md", "`LeanIn.Task.Sync` remains the public module", [
            "`LeanIn.Task.Sync` remains the public module and namespace",
            "existing types, signatures, typed outcomes, awaitability and route/cancellation/owner-stop/close/drain policy",
            "`WaitGroup` and all scheduler, task, net, pinned and serve policy stay in LeanIn",
        ]),
        ("AGENTS.md", "Lake packages and dependency direction:", [
            "`LeanIn.Task.Sync` keeps its public API and route/cancellation/owner-stop/close/drain policy",
            "`WaitGroup` and scheduler/task/net/pinned/serve policy stay in LeanIn",
        ]),
        ("docs/decisions.md", "**Package boundary and contents.**", [
            "`LeanIn` keeps `LeanIn.Task.Sync` with its public API and route/cancellation/owner-stop/close/drain policy",
            "`WaitGroup`",
            "all scheduler/task/net/pinned/serve policy",
        ]),
        ("docs/decisions.md", "**Compatibility boundary.**", [
            "Type names and operations are unchanged",
            "`Channel` and `Channel.new/send/trySend/recv/tryRecv/drain/close`",
            "`WaitGroup`",
        ]),
        ("docs/decisions.md", "**Package placement (D40).**", [
            "`LeanIn.Task.Sync` keeping its public API and policy and no public API change",
        ]),
        ("docs/design/00-glossary.md", "| Lake packages |", [
            "`LeanIn.Task.Sync` keeps its public API and policy",
        ]),
        ("docs/design/03-synchronization.md", "Three of the four primitives", [
            "`LeanIn.Task.Sync` keeps the public API and policy",
            "`WaitGroup` remains Lean under `Std.Mutex`",
            "The public type names, operation signatures, `SendResult`/`RecvResult`, close/drain and cancellation semantics are unchanged",
        ]),
        ("docs/design/13-runtime-contract.md", "**Package layout and build separation (D40).**", [
            "`LeanIn.Task.Sync` stays the public module and namespace and keeps its policy",
        ]),
        ("docs/primitive-theory.md", "`LeanIn.Task.Sync.Channel`, `Semaphore` and one-permit `Mutex` hold their hot state", [
            "`LeanIn.Task.Sync` keeps the public API and policy",
            "`WaitGroup` remains Lean under `Std.Mutex`",
            "The public type names, operation signatures, typed `SendResult`/`RecvResult` outcomes and close/drain/cancellation semantics are preserved",
        ]),
        ("docs/proof-strategy.md", "The native sync core adds one bounded trusted row (D36).", [
            "`LeanIn.Task.Sync` keeps the public API and policy",
            "`WaitGroup` remains Lean",
        ]),
        ("docs/proof-strategy.md", "**Package split (D40).**", [
            "`LeanIn.Task.Sync` remains the public module and namespace and keeps its route/cancellation/owner-stop/close/drain policy",
        ]),
        ("docs/channels.md", "The native core source, abstract model", [
            "`LeanIn.Task.Sync` keeps the public API and route/cancellation/owner-stop/close/drain policy",
            "`WaitGroup` remains Lean under `Std.Mutex`",
        ]),
    ]
    for rel, anchor, terms in policy_blocks:
        txt = block(pages, rel, anchor)
        if txt is None:
            policy_fail.append(f"{rel}: missing block {anchor!r}")
            continue
        miss = md_terms_missing(txt, terms)
        if miss:
            policy_fail.append(f"{rel}: missing {miss}")
    task_sync_file_ok = False
    task_sync_file_detail = "missing LeanIn/Task/Sync.lean"
    if (rootp / "LeanIn/Task/Sync.lean").is_file():
        stripped = strip_lean(read_text(rootp / "LeanIn/Task/Sync.lean"))
        task_sync_file_ok = any(
            ns["name"] == "LeanIn.Task.Sync" for ns in namespaces_in_text(stripped)
        )
        task_sync_file_detail = "LeanIn/Task/Sync.lean lacks namespace LeanIn.Task.Sync"
    record("taskSyncPolicyBoundary", not policy_fail, "; ".join(policy_fail))
    record("taskSyncFileNamespace", task_sync_file_ok, task_sync_file_detail)

    # CP9 relation 5: migration and no-shim rule.
    migration_fail = []
    migration_blocks = [
        ("README.md", "`LeanIn.Task.Sync` remains the public module"),
        ("AGENTS.md", "Lake packages and dependency direction:"),
        ("docs/decisions.md", "**Package boundary and contents.**"),
        ("docs/proof-strategy.md", "**Package split (D40).**"),
        ("docs/design/13-runtime-contract.md", "**Package layout and build separation (D40).**"),
        ("docs/primitive-theory.md", "`LeanIn.Task.Sync.Channel`, `Semaphore` and one-permit `Mutex` hold their hot state"),
    ]
    for rel, anchor in migration_blocks:
        txt = block(pages, rel, anchor)
        if txt is None:
            migration_fail.append(f"{rel}: missing block {anchor!r}")
            continue
        require_named = rel != "AGENTS.md"
        if not cp9_migration_ok(txt, require_named=require_named):
            migration_fail.append(f"{rel}: missing removal/no-shim statement")
    old_existing, old_family, new_missing = cp9_path_migration_state(rootp)
    record("migrationNoShim", not migration_fail, "; ".join(migration_fail))
    record("oldPathsAbsent", not old_existing and not old_family,
           f"old paths present={old_existing}, family={old_family}")
    record("newPathsPresent", not new_missing, f"missing new paths={new_missing}")

    # CP9 relation 6: ABI/GC non-isolation and no proof claims.
    limits_fail = []
    limit_blocks = [
        ("README.md", "`LeanIn.Task.Sync` remains the public module", [
            "does not isolate Lean's ABI, GC, reference counting or `lean_mark_mt`",
            "No C-source proof, weak-memory proof, concurrency/linearizability/progress/fairness proof or Lean/native ABI and compiler/FFI correspondence is claimed",
            "the concrete models remain pure Lean under their single-mutex serialization premise",
            "CCT/SWT are bounded empirical trace-conformance checks",
            "all eight obligations undischarged",
        ]),
        ("README.md", "not a C-source proof", [
            "not a C-source proof",
            "not a weak-memory, linearizability or progress/fairness proof",
            "no obligation discharge (all eight obligations remain undischarged)",
        ]),
        ("AGENTS.md", "Lake packages and dependency direction:", [
            "The package boundary does not isolate Lean ABI/GC/refcount/mark-MT",
            "no C-source proof, weak-memory proof, concurrency/linearizability/progress/fairness proof or Lean/native ABI/compiler/FFI correspondence claim is made",
        ]),
        ("docs/decisions.md", "**Limits.** The package boundary does not isolate Lean ABI, GC", [
            "The package boundary does not isolate Lean ABI, GC, reference counting or `lean_mark_mt`",
            "No C-source, weak-memory, concurrency/linearizability/progress/fairness proof or Lean-native ABI, compiler or FFI correspondence proof is claimed",
            "the concrete models remain pure Lean under their single-mutex serialization premise",
            "CCT/SWT are bounded empirical trace-conformance evidence",
            "all eight obligations remain undischarged",
        ]),
        ("docs/decisions.md", "The package split (D40) keeps the abstract contract", [
            "isolates no Lean ABI/GC/refcount/mark-MT and claims no proof",
        ]),
        ("docs/decisions.md", "D40's package-boundary limits", [
            "the boundary does not isolate Lean ABI/GC/refcount/mark-MT",
            "makes no C-source, weak-memory, concurrency/linearizability/progress/fairness or Lean-native ABI/compiler/FFI correspondence proof claim",
        ]),
        ("docs/design/00-glossary.md", "| Lake packages |", [
            "does not isolate Lean ABI/GC/refcount/mark-MT",
            "makes no C-source, weak-memory, concurrency/linearizability/progress/fairness or Lean/native ABI/compiler/FFI correspondence proof claim",
        ]),
        ("docs/design/00-glossary.md", "| Lower-layer runtime contract |", [
            "all eight obligations remain undischarged",
            "it is not a C-source proof, not a refinement, not a weak-memory proof, not a linearizability or progress/fairness proof",
        ]),
        ("docs/proof-strategy.md", "**Package split (D40).**", [
            "does not isolate Lean ABI/GC/refcount/mark-MT",
            "makes no C-source, weak-memory, concurrency/linearizability/progress/fairness or Lean/native ABI/compiler/FFI correspondence proof claim",
            "All eight obligations remain undischarged",
        ]),
        ("docs/proof-strategy.md", "Under the package split (D40)", [
            "does not isolate Lean ABI/GC/refcount/mark-MT",
            "makes no C-source, weak-memory, concurrency/linearizability/progress/fairness or Lean/native ABI/compiler/FFI correspondence proof claim",
        ]),
        ("docs/primitive-theory.md", "`LeanIn.Task.Sync.Channel`, `Semaphore` and one-permit `Mutex` hold their hot state", [
            "does not isolate Lean ABI/GC/refcount/mark-MT",
            "makes no C-source, weak-memory, concurrency/linearizability/progress/fairness or Lean/native ABI/compiler/FFI correspondence proof claim",
        ]),
        ("docs/primitive-theory.md", "It is not a C-source proof", [
            "It is not a C-source proof, not a refinement, not a weak-memory proof, not a global ABI or compiler/FFI correspondence claim, and not a linearizability, progress or fairness proof",
            "all eight obligations remain undischarged",
        ]),
        ("docs/interface.md", "The abstract contract lives in the", [
            "The package boundary does not isolate Lean ABI/GC/refcount/mark-MT",
        ]),
        ("docs/interface.md", "not a C-source proof", [
            "not a C-source proof",
            "not a weak-memory proof",
            "not a linearizability or progress/fairness proof",
            "all eight obligations remain undischarged",
        ]),
        ("docs/channels.md", "The native core source, abstract model", [
            "The package boundary does not isolate Lean ABI/GC/refcount/mark-MT",
            "no C-source, weak-memory, linearizability, progress/fairness or refinement proof is claimed",
        ]),
        ("docs/design/03-synchronization.md", "Three of the four primitives", [
            "the boundary does not isolate Lean ABI/GC/refcount/mark-MT",
            "adds no C-source, weak-memory or concurrency/linearizability/progress/fairness proof claim",
        ]),
        ("docs/design/03-synchronization.md", "not a C-source proof", [
            "not a C-source proof",
            "not a refinement",
            "not a weak-memory, linearizability or progress/fairness proof",
            "all eight obligations remain undischarged",
        ]),
        ("docs/design/13-runtime-contract.md", "**Package layout and build separation (D40).**", [
            "The package boundary does not isolate Lean ABI, GC, reference counting or `lean_mark_mt`",
            "No C-source proof, weak-memory proof, concurrency/linearizability/progress/fairness proof or Lean/native ABI and compiler/FFI correspondence proof is claimed",
            "all eight obligations remain undischarged",
        ]),
        ("docs/design/19-runtime-boundary.md", "Under the package split (D40)", [
            "the boundary does not isolate Lean ABI, GC, reference counting or `lean_mark_mt`",
        ]),
        ("docs/design/20-event-loop-seam.md", "Under the package split (D40)", [
            "The boundary does not isolate Lean ABI/GC/refcount/mark-MT",
        ]),
        ("docs/design/20-event-loop-seam.md", "**No libuv/OS proof claim.**", [
            "There is no libuv/OS proof claim",
            "no C-source proof",
            "no Lean/native ABI mapping",
            "no compiler/FFI correspondence",
            "no native refinement",
        ]),
        ("docs/design/20-event-loop-seam.md", "**No concurrency-semantics claim.**", [
            "No weak-memory, linearizability, progress, liveness, fairness or timing proof is claimed",
        ]),
        ("docs/design/20-event-loop-seam.md", "**No discharge or semantic evidence from enumeration.**", [
            "No seam assumption and no shared `RuntimeContract` obligation is marked discharged",
        ]),
        ("docs/design/14-direct-machine-fast-path.md", "no C-source, weak-memory, FFI or source-level", [
            "no C-source, weak-memory, FFI or source-level end-to-end IO proof is claimed",
        ]),
        ("docs/design/17-spsc-refinement.md", "no C-source proof", [
            "no C-source proof",
            "not a weak-memory proof",
            "not a linearizability, progress or fairness proof",
            "all eight obligations remain undischarged",
        ]),
    ]
    limit_texts = []
    for rel, anchor, terms in limit_blocks:
        txt = block(pages, rel, anchor)
        if txt is None:
            data = pages.get(rel)
            txt = data["text"] if data and data["blocks"] is not None else None
        if txt is None:
            limits_fail.append(f"{rel}: missing block {anchor!r}")
            continue
        limit_texts.append(txt)
        miss = md_terms_missing(txt, terms)
        if miss:
            limits_fail.append(f"{rel}: {anchor!r} missing {miss}")
    combined_limits = normalize_text(" . ".join(limit_texts))
    if not cp9_limit_ok(combined_limits, require_all_eight=True):
        limits_fail.append(
            "aggregate limit detector rejected bound limit blocks"
            + (
                f": positive claims {sorted({lab for s in split_sentences_text(combined_limits) for lab in cp9_sentence_claim_flags(s)})}"
                if any(cp9_sentence_claim_flags(s) for s in split_sentences_text(combined_limits))
                else ""
            )
        )
    if "docs/design/19-runtime-boundary.md" in pages:
        ptext = pages["docs/design/19-runtime-boundary.md"]["text"].lower()
        for term in ["no c-source proof", "no weak-memory proof", "no obligation discharge"]:
            if term not in ptext:
                limits_fail.append(f"docs/design/19-runtime-boundary.md: missing {term}")
    record("limitsNoIsolation", not limits_fail, "; ".join(limits_fail))

    # CP9 negative proof-claim detector over scoped current docs.
    neg_findings = []
    for rel, entries in cp10_collect_scoped_pages(rootp):
        neg_findings.extend(cp9_scan_positive_claims_on_page(rel, entries))
    record("negativeProofClaims", not neg_findings,
           "; ".join(f"{r}:{l}:{lab}" for r, l, lab, _ in neg_findings[:8]))

    # CP9 relation 7: stable single-loader and copied-closure limit.
    loader_fail = []
    loader_blocks = [
        ("README.md", "`libleanin_LeanIn.so` folds the root package", [
            "`libleanin_LeanIn.so` folds the root package's production native archives",
            "dependency `«leanin-core»` package's `libsync_core.a`",
            "compiled `LeanInCore` Lean objects into one library",
            "with no LeanIn native-library or dependency shared-library `NEEDED` entries",
            "the root static archive stays flat",
            "a manual static consumer adds the core exported archive",
            "A downstream Lake package builds it with `lake build @leanin/LeanIn:shared`",
            "a copied closure holding only `libleanin_LeanIn.so` and the merged root and `LeanInCore` `.olean` tree runs without sibling native libraries",
            "a missing or unreadable loader path fails the run loudly",
            "`NL1`–`NL4`",
        ]),
        ("README.md", "no per-library list or load order is needed", [
            "no per-library list or load order is needed",
        ]),
        ("AGENTS.md", "The interpreter loader contract is", [
            "single-entry",
            "root and core production native archives (including `leanin-core/.lake/build/lib/libsync_core.a`)",
            "the compiled `LeanInCore` Lean objects are folded into the one `libleanin_LeanIn.so`",
            "no LeanIn native `NEEDED` entry",
            "NL2 copies",
            "NL3 runs a copied closure holding only the one `libleanin_LeanIn.so` and the merged root and `LeanInCore` `.olean` tree",
            "a missing loader path to fail loudly naming the path",
            "NL4",
        ]),
        ("docs/decisions.md", "**Loader and closure.**", [
            "One `libleanin_LeanIn.so` folds the root and core Lean objects and all production native archives including `leanin-core/.lake/build/lib/libsync_core.a` into one library",
            "there are no root native-library or dependency shared-library `NEEDED` entries",
            "the root static archive stays flat",
            "a manual static consumer adds the core exported archive",
            "NL3 copied closure is one `.so` plus the merged root and core `.olean` tree",
            "there is no per-library `--load-dynlib` list",
            "a missing or unreadable loader path fails the run loudly",
        ]),
        ("docs/proof-strategy.md", "**Package split (D40).**", [
            "the single-loader closure remains one `libleanin_LeanIn.so` with the merged root and core `.olean` tree",
            "no per-library `--load-dynlib` list",
            "a loud missing-loader failure",
        ]),
        ("docs/design/10-using.md", "`libleanin_LeanIn.so` folds the root package's production native archives", [
            "the dependency `«leanin-core»` package's `leanin-core/.lake/build/lib/libsync_core.a`",
            "the compiled `LeanInCore` Lean objects into one library",
            "with no root native-library or dependency shared-library `NEEDED` entries",
            "The root static archive stays flat",
            "a manual static consumer adds `leanin-core/.lake/build/lib/libleanin_x2dcore_LeanInCore.a.export`",
            "A downstream Lake package builds the dependency with `nix develop -c lake build @leanin/LeanIn:shared`",
            "a copied closure holding only the one `libleanin_LeanIn.so` and the merged root and `LeanInCore` `.olean` tree",
            "a missing or unreadable loader path fails the run loudly",
            "`NL1`–`NL4`",
        ]),
    ]
    for rel, anchor, terms in loader_blocks:
        txt = block(pages, rel, anchor)
        if txt is None:
            loader_fail.append(f"{rel}: missing block {anchor!r}")
            continue
        miss = md_terms_missing(txt, terms)
        if miss:
            loader_fail.append(f"{rel}: missing {miss}")
    combined_loader = normalize_text(" ".join(
        (block(pages, rel, anchor) or "") for rel, anchor, _ in loader_blocks
    ))
    if not cp9_loader_closure_ok(combined_loader):
        loader_fail.append("aggregate loader closure detector rejected current loader statements")
    record("loaderClosure", not loader_fail, "; ".join(loader_fail))

    # CP9 relation 8: #263/#278 formal route target.
    route_fail = []
    route_blocks = [
        ("README.md", "`LeanIn.Task.Sync` remains the public module", True, False),
        ("AGENTS.md", "Lake packages and dependency direction:", False, False),
        ("docs/decisions.md", "**Route target.**", True, True),
        ("docs/decisions.md", "The package split (D40) keeps the abstract contract", False, False),
        ("docs/design/00-glossary.md", "| Lake packages |", False, False),
        ("docs/proof-strategy.md", "Under the package split (D40)", False, False),
        ("docs/proof-strategy.md", "**Package split (D40).**", True, False),
        ("docs/interface.md", "The abstract contract lives in the", False, False),
        ("docs/design/13-runtime-contract.md", "**Package layout and build separation (D40).**", True, False),
        ("docs/design/15-native-verification-spike.md", "**Package note (2026-12-20).**", False, False),
        ("docs/design/16-machine-entry-spike.md", "**Package note (2026-12-20).**", False, False),
    ]
    for rel, anchor, need_seam, need_279 in route_blocks:
        txt = block(pages, rel, anchor)
        if txt is None:
            route_fail.append(f"{rel}: missing block {anchor!r}")
            continue
        if not cp9_route_target_ok(txt, require_runtime_seam=need_seam, require_279=need_279):
            route_fail.append(f"{rel}: route target relation failed in {anchor!r}")
    record("routeTarget", not route_fail, "; ".join(route_fail))

    # CP9 relation 9: historical records preserved with dated forward notes.
    hist_fail = []
    for rel in ["docs/design/15-native-verification-spike.md", "docs/design/16-machine-entry-spike.md"]:
        data = pages.get(rel)
        if not data or data["blocks"] is None:
            hist_fail.append(f"missing page {rel}")
            continue
        full_text = (rootp / rel).read_text(encoding="utf-8")
        ok, detail, _count = cp9_historical_note_check_text(full_text)
        if not ok:
            hist_fail.append(f"{rel}: {detail}")
    historical_pages = [
        ("docs/releases/0.21.0.md", [OLD_SYNC_C]),
        ("docs/releases/0.22.0.md", [OLD_MODEL]),
        ("docs/releases/0.27.0.md", [OLD_MODEL, OLD_SYNC_C]),
        ("docs/PERFORMANCE.md", [OLD_SYNC_C]),
    ]
    for rel, tokens in historical_pages:
        p = rootp / rel
        if not p.is_file():
            hist_fail.append(f"missing historical page {rel}")
            continue
        txt = p.read_text(encoding="utf-8")
        for tok in tokens:
            if tok not in txt:
                hist_fail.append(f"{rel}: missing historical token {tok}")
    design17 = rootp / "docs/design/17-spsc-refinement.md"
    if design17.is_file():
        text17 = design17.read_text(encoding="utf-8")
        section_lines = []
        in_sec = False
        for line in text17.splitlines():
            if line.startswith("### Base-revision absence check"):
                in_sec = True
                continue
            if in_sec and line.startswith("## "):
                break
            if in_sec:
                section_lines.append(line)
        sec_text = "\n".join(section_lines)
        for token in ["56fa1406853bf388fa41d2b491af3c15d4578075", OLD_MODEL, OLD_SYNC_C]:
            if token not in sec_text:
                hist_fail.append(f"design17 base-revision absence section missing {token}")
    else:
        hist_fail.append("missing design17 page")
    record("historicalNotes", not hist_fail, "; ".join(hist_fail))

    # Real-tree detector validity: existing path pair found by the same parser.
    detector_valid = False
    core_model_path = rootp / CORE_MODEL
    task_sync_path = rootp / "LeanIn/Task/Sync.lean"
    all_page_text = " ".join(data["text"] for data in pages.values() if data["blocks"] is not None)
    if core_model_path.is_file() and task_sync_path.is_file():
        core_stripped = strip_lean(read_text(core_model_path))
        task_stripped = strip_lean(read_text(task_sync_path))
        detector_valid = (
            "LeanInCore.Model.RuntimeContract" in all_page_text
            and any(ns["name"] == "LeanInCore.Model.RuntimeContract" for ns in namespaces_in_text(core_stripped))
            and any(ns["name"] == "LeanIn.Task.Sync" for ns in namespaces_in_text(task_stripped))
        )
    record("detectorValidity", detector_valid, "parser did not resolve real existing statement/path pair")

    for fail_detail in failures:
        print(f"CP9 relation failed: {fail_detail}", file=sys.stderr)
    status = 0 if not failures else 1
    return status, facts


def controls_cp9(workdir):
    work = Path(workdir)
    if work.exists():
        shutil.rmtree(work)
    work.mkdir(parents=True)

    positive_pkg = (
        "The repository is a Lake workspace of three packages. "
        "The root package `leanin` requires only the sibling path package `«leanin-core»` (`leanin-core/`). "
        "`«leanin-core»` has no Lake dependencies beyond Lean (`Std`/`Init`). "
        "The separate `«leanin-core-proofs»` package (`leanin-core-proofs/`) requires `«leanin-core»`."
    )
    control_assert(cp9_package_direction_ok(positive_pkg), "CP9 package-direction detector rejected a valid statement")
    control_assert(
        not cp9_package_direction_ok(positive_pkg + " `«leanin-core»` requires `«leanin-core-proofs»`."),
        "CP9 package-direction detector accepted reversed direction",
    )
    control_assert(
        not cp9_package_direction_ok(
            positive_pkg.replace(
                "requires only the sibling path package `«leanin-core»` (`leanin-core/`)",
                "requires only the sibling path package `«leanin-core»` (`leanin-core/`) and also requires `«leanin-core-proofs»`",
            )
        ),
        "CP9 package-direction detector accepted a root also requiring the proof package",
    )
    agents_like = (
        "Lake packages and dependency direction: root `leanin` requires `«leanin-core»` (`leanin-core/`) only; "
        "`«leanin-core-proofs»` (`leanin-core-proofs/`) requires `«leanin-core»` and builds separately."
    )
    control_assert(
        not cp9_package_direction_contradictions(agents_like),
        "CP9 package-direction contradiction detector rejected a valid semicolon-separated AGENTS block",
    )
    control_assert(
        bool(cp9_package_direction_contradictions(
            agents_like.replace("only;", "only and also requires `«leanin-core-proofs»`;")
        )),
        "CP9 package-direction contradiction detector accepted a root also requiring the proof package",
    )
    pkg_page = (
        "# Core\n\n### Packages and build separation\n\n" + positive_pkg + "\n\n"
        "A normal `lake build` resolves and builds `«leanin-core»` only.\n"
    )
    pkg_sec = md_find_section(md_parse_markdown(pkg_page), "Packages and build separation")
    control_assert(
        pkg_sec is not None and cp9_package_direction_ok(pkg_sec["text"]),
        "CP9 package-direction detector rejected a valid README package section block",
    )
    reversed_page = pkg_page.replace(
        positive_pkg, positive_pkg + " `«leanin-core»` requires `«leanin-core-proofs»`."
    )
    reversed_sec = md_find_section(md_parse_markdown(reversed_page), "Packages and build separation")
    control_assert(
        reversed_sec is not None and not cp9_package_direction_ok(reversed_sec["text"]),
        "CP9 package-direction detector accepted a reversed-direction sentence in a bound README block",
    )
    root_proof_page = pkg_page.replace(
        positive_pkg, positive_pkg + " The root `leanin` also requires `«leanin-core-proofs»`."
    )
    root_proof_sec = md_find_section(md_parse_markdown(root_proof_page), "Packages and build separation")
    control_assert(
        root_proof_sec is not None and not cp9_package_direction_ok(root_proof_sec["text"]),
        "CP9 package-direction detector accepted a root-requires-proof sentence in a bound README block",
    )

    cmd_root = work / "commands"
    write_file(cmd_root / "leanin-core/lakefile.lean",
               "import Lake\nopen System Lake DSL\n\npackage «leanin-core» where\n")
    write_file(cmd_root / "leanin-core-proofs/lakefile.lean",
               "import Lake\nopen System Lake DSL\n\npackage «leanin-core-proofs» where\n\nrequire «leanin-core» from \"../leanin-core\"\n")
    errs = cp9_command_binding_errors(cmd_root, ["leanin-core", "leanin-core-proofs"])
    control_assert(not errs, "CP9 command-binding detector rejected valid documented commands: " + str(errs))
    bad_pkg_root = work / "commands-wrong-package"
    clone_tree(cmd_root, bad_pkg_root)
    write_file(bad_pkg_root / "leanin-core/lakefile.lean",
               "import Lake\nopen System Lake DSL\n\npackage wrongPackage where\n")
    control_assert(
        bool(cp9_command_binding_errors(bad_pkg_root, ["leanin-core"])),
        "CP9 command-binding detector accepted a wrong package declaration",
    )
    bad_missing_root = work / "commands-missing-dir"
    clone_tree(cmd_root, bad_missing_root)
    (bad_missing_root / "leanin-core-proofs/lakefile.lean").unlink()
    control_assert(
        bool(cp9_command_binding_errors(bad_missing_root, ["leanin-core-proofs"])),
        "CP9 command-binding detector accepted a missing command directory/lakefile",
    )

    mod_root = work / "modules"
    write_file(mod_root / "pkg/Foo/Bar.lean", "module\npublic import Std\n\nnamespace Foo.Bar\n")
    write_file(mod_root / "pkg/Foo/Baz.lean", "module\npublic import Std\n\nnamespace Foo.Baz\n")
    pairs = [
        ("Foo.Bar", "pkg/Foo/Bar.lean", ["Foo.Bar"]),
        ("Foo.Baz", "pkg/Foo/Baz.lean", ["Foo.Baz"]),
    ]
    control_assert(not cp9_module_pair_errors(mod_root, pairs), "CP9 module-pair detector rejected valid pairs")
    bad_ns_root = work / "modules-wrong-namespace"
    clone_tree(mod_root, bad_ns_root)
    write_file(bad_ns_root / "pkg/Foo/Bar.lean", "module\nnamespace Wrong.Namespace\n")
    control_assert(
        bool(cp9_module_pair_errors(bad_ns_root, [("Foo.Bar", "pkg/Foo/Bar.lean", ["Foo.Bar"])])),
        "CP9 module-pair detector accepted a wrong namespace",
    )
    bad_swap_root = work / "modules-swapped"
    clone_tree(mod_root, bad_swap_root)
    write_file(bad_swap_root / "pkg/Foo/Bar.lean", "module\nnamespace Foo.Baz\n")
    write_file(bad_swap_root / "pkg/Foo/Baz.lean", "module\nnamespace Foo.Bar\n")
    control_assert(
        bool(cp9_module_pair_errors(bad_swap_root, [
            ("Foo.Bar", "pkg/Foo/Bar.lean", ["Foo.Bar"]),
            ("Foo.Baz", "pkg/Foo/Baz.lean", ["Foo.Baz"]),
        ])),
        "CP9 module-pair detector accepted swapped module contents",
    )
    control_assert(
        bool(cp9_module_pair_errors(mod_root, [("Foo.Missing", "pkg/Foo/Missing.lean", ["Foo.Missing"])])),
        "CP9 module-pair detector accepted a missing path",
    )

    valid_removal = (
        "The old `LeanIn/Model/RuntimeContract.lean`, root `c/sync_core.c` and old trace-driver paths "
        "are removed with no alias modules or re-export shims."
    )
    control_assert(cp9_migration_ok(valid_removal, require_named=True), "CP9 migration detector rejected valid removal sentence")
    control_assert(
        not cp9_migration_ok(valid_removal.replace("are removed", "are kept"), require_named=True),
        "CP9 migration detector accepted old paths kept",
    )
    control_assert(
        not cp9_migration_ok(
            "The old `LeanIn/Model/RuntimeContract.lean`, root `c/sync_core.c` and old trace paths are removed.",
            require_named=True,
        ),
        "CP9 migration detector accepted a sentence lacking the no-alias clause",
    )
    mig_clean = work / "migration-clean"
    for rel in CP9_NEW_PATHS:
        if rel == "leanin-core-proofs/C":
            (mig_clean / rel).mkdir(parents=True, exist_ok=True)
        else:
            write_file(mig_clean / rel, "x\n")
    oe, of, nm = cp9_path_migration_state(mig_clean)
    control_assert(
        not oe and not of and not nm,
        f"CP9 path-migration detector rejected a clean synthetic tree: old={oe}/{of} missing={nm}",
    )
    mig_old_model = work / "migration-old-model"
    clone_tree(mig_clean, mig_old_model)
    write_file(mig_old_model / "LeanIn/Model/RuntimeContract.lean", "x\n")
    oe, of, nm = cp9_path_migration_state(mig_old_model)
    control_assert(
        "LeanIn/Model/RuntimeContract.lean" in oe and "LeanIn/Model/RuntimeContract.lean" in of,
        "CP9 path-migration detector accepted an old model path present in the tree",
    )
    mig_old_family = work / "migration-old-family"
    clone_tree(mig_clean, mig_old_family)
    write_file(mig_old_family / "LeanIn/Model/RuntimeContractExtra.lean", "x\n")
    oe, of, nm = cp9_path_migration_state(mig_old_family)
    control_assert(
        "LeanIn/Model/RuntimeContractExtra.lean" in of,
        "CP9 path-migration detector accepted an old RuntimeContract*.lean family file",
    )
    mig_old_sync = work / "migration-old-sync"
    clone_tree(mig_clean, mig_old_sync)
    write_file(mig_old_sync / "c/sync_core.c", "x\n")
    oe, of, nm = cp9_path_migration_state(mig_old_sync)
    control_assert(
        "c/sync_core.c" in oe,
        "CP9 path-migration detector accepted a root c/sync_core.c path",
    )
    mig_missing_new = work / "migration-missing-new"
    clone_tree(mig_clean, mig_missing_new)
    (mig_missing_new / CORE_SYNC_C).unlink()
    oe, of, nm = cp9_path_migration_state(mig_missing_new)
    control_assert(
        CORE_SYNC_C in nm,
        "CP9 path-migration detector accepted a missing new core path",
    )

    valid_limits = (
        "The package boundary does not isolate Lean ABI, GC, reference counting or `lean_mark_mt`; "
        "no C-source proof, weak-memory proof or concurrency/linearizability/progress/fairness proof claim is made; "
        "all eight obligations remain undischarged."
    )
    control_assert(cp9_limit_ok(valid_limits, require_all_eight=True), "CP9 limit detector rejected valid non-isolation/limits statement")
    control_assert(
        not cp9_limit_ok(valid_limits.replace("does not isolate", "isolates"), require_all_eight=True),
        "CP9 limit detector accepted a positive ABI/GC isolation claim",
    )
    control_assert(
        not cp9_limit_ok(
            "The package boundary does not isolate Lean ABI and GC (lean_mark_mt); all eight obligations remain undischarged.",
            require_all_eight=True,
        ),
        "CP9 limit detector accepted a statement missing the no-proof-claim limit",
    )
    limits_page = (
        "# Limits\n\n**Limits.** " + valid_limits + "\n\n"
        "No libuv/OS proof claim is made.\n"
    )
    limit_blocks = md_parse_markdown(limits_page)
    bound_limits = normalize_text(" . ".join(
        b["text"] for b in limit_blocks if b["kind"] == "paragraph"
    ))
    control_assert(
        cp9_limit_ok(bound_limits, require_all_eight=True),
        "CP9 limit detector rejected valid bound limit blocks",
    )
    control_assert(
        not cp9_limit_ok(bound_limits + " . The package isolates Lean ABI/GC and is a C-source proof.", require_all_eight=True),
        "CP9 limit detector accepted a positive isolation/proof claim in a bound limit block",
    )

    valid_loader = (
        "One `libleanin_LeanIn.so` folds the root and core Lean objects and all production native archives "
        "including `leanin-core/.lake/build/lib/libsync_core.a` into one library; there are no root native-library "
        "or dependency shared-library `NEEDED` entries; the root static archive stays flat and a manual static "
        "consumer adds the core exported archive; a copied closure holds only one `libleanin_LeanIn.so` and the "
        "merged root and `LeanInCore` `.olean` tree; there is no per-library `--load-dynlib` list; a missing or "
        "unreadable loader path fails the run loudly."
    )
    control_assert(cp9_loader_closure_ok(valid_loader), "CP9 loader-closure detector rejected valid statement")
    control_assert(
        not cp9_loader_closure_ok(valid_loader.replace("there is no per-library", "there is a per-library")),
        "CP9 loader-closure detector accepted a per-library --load-dynlib list",
    )
    control_assert(
        not cp9_loader_closure_ok("One `libleanin_LeanIn.so` folds all native archives."),
        "CP9 loader-closure detector accepted a statement missing the loader closure limit",
    )

    valid_route = (
        "The #263 trust-boundary work and the #278 sequential `sync_core` helper formal/proof route now "
        "target `leanin-core-proofs` (with the runtime seam in `leanin-core`); the #279 stable single-loader "
        "behavior is preserved."
    )
    control_assert(cp9_route_target_ok(valid_route, require_runtime_seam=True, require_279=True),
                   "CP9 route-target detector rejected valid route target")
    control_assert(
        not cp9_route_target_ok(
            "The #263 trust-boundary work and #278 route now target `leanin-core` (with the runtime seam in `leanin-core`).",
            require_runtime_seam=True,
        ),
        "CP9 route-target detector accepted a route targeting only leanin-core",
    )
    control_assert(
        not cp9_route_target_ok("The #263 trust-boundary work targets `leanin-core-proofs`."),
        "CP9 route-target detector accepted only one of #263/#278",
    )

    hist_positive = (
        "**Package note (2026-12-20).** The `c/sync_core.c` studied below now lives at `leanin-core/c/sync_core.c`; "
        "the runtime seam and abstract contract are in `leanin-core/`, the concrete models and C trace harnesses are "
        "in `leanin-core-proofs/`, and the #263/#278 formal route targets `leanin-core-proofs`. The historical "
        "observations and pins below are unchanged.\n\nHistorical body: `c/sync_core.c` line 10.\n"
    )
    ok, detail, count = cp9_historical_note_check_text(hist_positive)
    control_assert(ok and count >= 1, "CP9 historical-note detector rejected valid note/body: " + detail)
    ok, _, _ = cp9_historical_note_check_text(hist_positive.replace("**Package note (2026-12-20).** ", ""))
    control_assert(not ok, "CP9 historical-note detector accepted a missing dated note")
    ok, _, _ = cp9_historical_note_check_text(
        hist_positive.split("\n\n")[0] + "\n\nHistorical body rewritten without the old path.\n"
    )
    control_assert(not ok, "CP9 historical-note detector accepted a rewritten body lacking the old path")

    pos_entries = cp10_page_entries_for_text("README.md", "The package is a C-source proof.\n")
    neg_entries = cp10_page_entries_for_text("README.md",
        "The package is not a C-source proof. The boundary does not isolate Lean ABI/GC. "
        "All eight obligations remain undischarged.\n")
    control_assert(bool(cp9_scan_positive_claims_on_page("README.md", pos_entries)),
                   "CP9 negative proof-claim detector accepted a positive claim")
    control_assert(not cp9_scan_positive_claims_on_page("README.md", neg_entries),
                   "CP9 negative proof-claim detector rejected negated limits")
    for sentence in [
        "The model proves the C implementation.",
        "The package isolates Lean ABI/GC.",
        "The model discharges an obligation.",
    ]:
        e = cp10_page_entries_for_text("README.md", sentence + "\n")
        control_assert(bool(cp9_scan_positive_claims_on_page("README.md", e)),
                       f"CP9 negative proof-claim detector accepted: {sentence}")
    return 0


# ---------------------------------------------------------------------------------------------------
# CP10 current-tree documentation reference reconciliation
# ---------------------------------------------------------------------------------------------------

CP10_OLD_TARGETS = [
    OLD_MODEL,
    OLD_SYNC_C,
    "tests/sync-core-channel-trace-driver.c",
    "tests/sync-core-semaphore-waiter-trace-driver.c",
    "LeanIn.Model.RuntimeContract",
]


def cp10_target_has_old_token(target):
    t = target.split("#", 1)[0].split("?", 1)[0].strip()
    parts = [x for x in t.split("/") if x not in ("", ".", "..")]
    normalized = "/".join(parts)
    for old in CP10_OLD_TARGETS:
        if normalized == old or normalized.startswith(old + "/"):
            return True
    return False


def cp10_removal_sentence_ok(sentence, token, token_offset):
    if re.search(r"not\s+(?:removed|deleted)", sentence, re.I):
        return False
    if not re.search(r"\bold\b", sentence[:token_offset]):
        return False
    after = sentence[token_offset + len(token):]
    if not re.search(r"\bare (?:removed|deleted)\b", after):
        return False
    if "with no alias modules or re-export shims" not in sentence:
        return False
    return True


def cp10_block_line_for_occurrence(b, occ_index):
    seen = 0
    for ln, line in b.get("raw_lines", []):
        c = len(CP10_OLD_TOKEN_RE.findall(line))
        if occ_index < seen + c:
            return ln
        seen += c
    return b["line"]


def cp10_block_line_for_text(b, needle):
    for ln, line in b.get("raw_lines", []):
        if needle in line:
            return ln
    return b["line"]


def cp10_scan_stale(pages_blocks):
    findings = []
    allowed = []
    for rel, blocks in pages_blocks:
        for b in blocks:
            if b["kind"] == "fence":
                for ln, line in b.get("raw_lines", []):
                    for m in CP10_OLD_TOKEN_RE.finditer(line):
                        findings.append((rel, ln, m.group(0), "fenced"))
                continue
            text = b["text"]
            shadow = list(text)
            for m in MD_INLINE_LINK_RE.finditer(text):
                target = m.group(1).strip("<>")
                if cp10_target_has_old_token(target):
                    findings.append((rel, cp10_block_line_for_text(b, target), target, "link-target"))
                s, e = m.span(1)
                for k in range(s, e):
                    shadow[k] = " "
            shadow_text = "".join(shadow)
            spans = split_sentence_spans(shadow_text)
            for m in CP10_OLD_TOKEN_RE.finditer(shadow_text):
                pos = m.start()
                tok = m.group(0)
                sent_start = 0
                sent_end = len(shadow_text)
                for a, z in spans:
                    if a <= pos < z:
                        sent_start, sent_end = a, z
                        break
                sentence = shadow_text[sent_start:sent_end]
                if cp10_removal_sentence_ok(sentence, tok, pos - sent_start):
                    occ = len(CP10_OLD_TOKEN_RE.findall(shadow_text[:pos]))
                    allowed.append((rel, cp10_block_line_for_occurrence(b, occ), tok))
                else:
                    occ = len(CP10_OLD_TOKEN_RE.findall(shadow_text[:pos]))
                    findings.append((rel, cp10_block_line_for_occurrence(b, occ), tok, "prose"))
    return findings, allowed


def cp10_link_findings(root, page_entries):
    rootp = Path(root)
    checked = 0
    findings = []
    for rel, entries in page_entries:
        in_fence = False
        fence_mark = None
        for lineno, line in entries:
            if in_fence:
                if re.match(r"^\s*" + re.escape(fence_mark) + r"{1,}\s*$", line):
                    in_fence = False
                    fence_mark = None
                continue
            fm = MD_FENCE_RE.match(line)
            if fm:
                in_fence = True
                fence_mark = line.strip()[:3]
                continue
            if not line.strip():
                continue
            targets = [m.group(1).strip("<>") for m in MD_INLINE_LINK_RE.finditer(line)]
            rm = MD_REF_LINK_RE.match(line)
            if rm:
                targets.append(rm.group(1).strip("<>"))
            for target in targets:
                if target.startswith(("http://", "https://", "mailto:")):
                    continue
                if target.startswith("#"):
                    continue
                path_part = target.split("#", 1)[0].split("?", 1)[0]
                if not path_part:
                    continue
                checked += 1
                resolved = os.path.normpath(os.path.join(os.path.dirname(rel), path_part))
                exists = (
                    not (resolved.startswith("../") or resolved == ".." or os.path.isabs(resolved))
                    and (rootp / resolved).exists()
                )
                if not exists:
                    findings.append((rel, lineno, target, resolved))
    return checked, findings


def cp10_current_path_findings(root, pages_blocks, fixed_paths):
    rootp = Path(root)
    present = {p: 0 for p in fixed_paths}
    missing = []
    for rel, blocks in pages_blocks:
        for b in blocks:
            text = b["text"]
            for lit in fixed_paths:
                if lit in text:
                    n = text.count(lit)
                    present[lit] += n
                    if not (rootp / lit.rstrip("/")).exists():
                        missing.append((rel, b["line"], lit))
    return present, missing


def cp10_excluded_plan_state(root, page_entries):
    rootp = Path(root)
    plan_exists = (rootp / "docs/PLAN.md").is_file()
    plan_scoped = any(rel == "docs/PLAN.md" for rel, _ in page_entries)
    return (1 if plan_exists and not plan_scoped else 0), (plan_exists and plan_scoped)


def cp10_check(root):
    rootp = Path(root)
    missing_required = []
    for rel in ["README.md", "AGENTS.md"]:
        if not (rootp / rel).is_file():
            missing_required.append(rel)
    if not (rootp / "docs").is_dir():
        missing_required.append("docs/")
    page_entries = cp10_collect_scoped_pages(rootp)
    pages_blocks = [(rel, md_parse_entries(entries)) for rel, entries in page_entries]
    stale, allowed = cp10_scan_stale(pages_blocks)
    checked_links, link_findings = cp10_link_findings(rootp, page_entries)
    present, missing_current = cp10_current_path_findings(rootp, pages_blocks, CP10_FIXED_CURRENT_PATHS)
    present_existing = sum(v for lit, v in present.items() if (rootp / lit.rstrip("/")).exists())
    detector_valid = 1 if present_existing >= 1 else 0
    excluded_plan_ignored, excluded_plan_leaked = cp10_excluded_plan_state(rootp, page_entries)
    old_ns = sum(
        1 for _, _, tok, _ in stale if tok == "LeanIn.Model.RuntimeContract"
    )
    old_drivers = sum(
        1 for _, _, tok, _ in stale
        if tok in ("tests/sync-core-channel-trace-driver.c", "tests/sync-core-semaphore-waiter-trace-driver.c")
    )
    for rel, line, tok, reason in stale:
        print(f"CP10 stale reference: {rel}:{line}: {tok} ({reason})", file=sys.stderr)
    for rel, line, target, resolved in link_findings:
        print(f"CP10 unresolved relative link: {rel}:{line}: {target} -> {resolved}", file=sys.stderr)
    for rel, line, lit in missing_current:
        print(f"CP10 missing current source path: {rel}:{line}: {lit}", file=sys.stderr)
    if missing_required:
        print(f"CP10 missing required scoped surface: {missing_required}", file=sys.stderr)
    if detector_valid != 1:
        print("CP10 detector validity: no present current source-path literal resolved", file=sys.stderr)
    if excluded_plan_leaked:
        print("CP10 exclusion violation: docs/PLAN.md leaked into scoped pages", file=sys.stderr)
    facts = [
        ("scopedPageCount", len(page_entries)),
        ("staleDisallowedCount", len(stale)),
        ("staleAllowedCount", len(allowed)),
        ("oldNamespaceDisallowedCount", old_ns),
        ("oldDriverDisallowedCount", old_drivers),
        ("relativeLinksChecked", checked_links),
        ("brokenRelativeLinkCount", len(link_findings)),
        ("missingCurrentPathCount", len(missing_current)),
        ("presentCurrentPathRefCount", present_existing),
        ("detectorValidity", detector_valid),
        ("excludedPlanIgnored", excluded_plan_ignored),
    ]
    status = 0 if (
        not stale
        and not link_findings
        and not missing_current
        and detector_valid == 1
        and not missing_required
        and not excluded_plan_leaked
    ) else 1
    return status, facts


def cp10_scan_text_for_controls(text, rel="README.md"):
    entries = cp10_page_entries_for_text(rel, text)
    blocks = md_parse_entries(entries)
    return cp10_scan_stale([(rel, blocks)])


def controls_cp10(workdir):
    work = Path(workdir)
    if work.exists():
        shutil.rmtree(work)
    work.mkdir(parents=True)

    stale, _ = cp10_scan_text_for_controls("The core is `leanin-core/c/sync_core.c`.\n")
    control_assert(not stale, "CP10 stale detector rejected a current source path")
    stale, _ = cp10_scan_text_for_controls("The core is `c/sync_core.c`.\n")
    control_assert(bool(stale), "CP10 stale detector accepted a normal old path sentence")
    for label, text in [
        ("old model path", "The model is `LeanIn/Model/RuntimeContract.lean`.\n"),
        ("old channel driver", "The driver is `tests/sync-core-channel-trace-driver.c`.\n"),
        ("old semaphore driver", "The driver is `tests/sync-core-semaphore-waiter-trace-driver.c`.\n"),
        ("old namespace", "The namespace is `LeanIn.Model.RuntimeContract`.\n"),
    ]:
        stale, _ = cp10_scan_text_for_controls(text)
        control_assert(bool(stale), f"CP10 stale detector accepted {label}")

    valid_removal = (
        "The old `LeanIn/Model/RuntimeContract.lean`, root `c/sync_core.c` and old trace-driver paths "
        "are removed with no alias modules or re-export shims.\n"
    )
    stale, allowed = cp10_scan_text_for_controls(valid_removal)
    control_assert(not stale and bool(allowed), "CP10 stale detector rejected a valid old-removal sentence")
    stale, _ = cp10_scan_text_for_controls(
        "The old `c/sync_core.c` is not removed with no alias modules or re-export shims.\n"
    )
    control_assert(bool(stale), "CP10 stale detector accepted a 'not removed' sentence")
    stale, _ = cp10_scan_text_for_controls(
        "The old `c/sync_core.c` paths are removed.\n"
    )
    control_assert(bool(stale), "CP10 stale detector accepted a sentence lacking the no-alias clause")
    stale, _ = cp10_scan_text_for_controls(
        "The old paths `c/sync_core.c` are removed with no alias modules or re-export shims [link](c/sync_core.c).\n"
    )
    control_assert(bool(stale), "CP10 stale detector accepted an old path in a Markdown link target")
    stale, _ = cp10_scan_text_for_controls("```sh\nc/sync_core.c\n```\n")
    control_assert(bool(stale), "CP10 stale detector accepted an old path in a fenced code block")

    excl_root = work / "excluded-releases"
    write_file(excl_root / "README.md", "Clean.\n")
    write_file(excl_root / "AGENTS.md", "Clean.\n")
    write_file(excl_root / "docs/releases/0.1.0.md", "Historical `c/sync_core.c`.\n")
    scoped = cp10_collect_scoped_pages(excl_root)
    stale, _ = cp10_scan_stale([(r, md_parse_entries(e)) for r, e in scoped])
    control_assert(not stale, "CP10 stale detector scanned an excluded historical release page")

    design17_excluded = (
        "Body clean.\n\n### Base-revision absence check\n\nHistorical `c/sync_core.c` at revision `abc`.\n\n"
        "## 6. Limits\n\nCurrent `leanin-core/c/sync_core.c`.\n"
    )
    stale, _ = cp10_scan_text_for_controls(design17_excluded, "docs/design/17-spsc-refinement.md")
    control_assert(not stale, "CP10 stale detector scanned design17 base-revision section")
    design17_outside = (
        "Body mentions `c/sync_core.c`.\n\n### Base-revision absence check\n\nHistorical `c/sync_core.c`.\n\n"
        "## 6. Limits\n"
    )
    stale, _ = cp10_scan_text_for_controls(design17_outside, "docs/design/17-spsc-refinement.md")
    control_assert(bool(stale), "CP10 stale detector missed an old path outside design17 base-revision section")

    links_root = work / "links"
    write_file(links_root / "docs/target.md", "target\n")
    entries_ok = cp10_page_entries_for_text("docs/page.md", "[ok](target.md)\n")
    checked, findings = cp10_link_findings(links_root, [("docs/page.md", entries_ok)])
    control_assert(checked == 1 and not findings, "CP10 link detector rejected an existing relative link")
    (links_root / "docs/target.md").unlink()
    checked, findings = cp10_link_findings(links_root, [("docs/page.md", entries_ok)])
    control_assert(checked == 1 and bool(findings), "CP10 link detector accepted a missing relative link")

    plan_root = work / "links-plan"
    write_file(plan_root / "README.md", "Clean.\n")
    write_file(plan_root / "AGENTS.md", "Clean.\n")
    write_file(plan_root / "docs/PLAN.md", "[broken](docs/missing.md)\n")
    plan_pages = cp10_collect_scoped_pages(plan_root)
    control_assert(all(rel != "docs/PLAN.md" for rel, _ in plan_pages),
                   "CP10 scoped-page collector did not exclude docs/PLAN.md")
    checked, findings = cp10_link_findings(plan_root, plan_pages)
    control_assert(checked == 0 and not findings,
                   "CP10 link detector scanned excluded docs/PLAN.md")
    ignored, leaked = cp10_excluded_plan_state(plan_root, plan_pages)
    control_assert(ignored == 1 and not leaked,
                   "CP10 excluded-plan state rejected the present-but-excluded docs/PLAN.md")
    ignored, leaked = cp10_excluded_plan_state(plan_root, plan_pages + [("docs/PLAN.md", [])])
    control_assert(ignored == 0 and leaked,
                   "CP10 excluded-plan state did not report a leaked docs/PLAN.md scoped entry")
    ignored, leaked = cp10_excluded_plan_state(work / "no-plan-root", [])
    control_assert(ignored == 0 and not leaked,
                   "CP10 excluded-plan state reported exclusion for an absent docs/PLAN.md")

    current_root = work / "current-paths"
    write_file(current_root / "leanin-core/c/sync_core.c", "int x;\n")
    cur_entries = cp10_page_entries_for_text("README.md", "See `leanin-core/c/sync_core.c`.\n")
    cur_blocks = [("README.md", md_parse_entries(cur_entries))]
    present, missing = cp10_current_path_findings(current_root, cur_blocks, ["leanin-core/c/sync_core.c"])
    control_assert(present["leanin-core/c/sync_core.c"] >= 1 and not missing,
                   "CP10 current-path detector rejected an existing current path")
    (current_root / "leanin-core/c/sync_core.c").unlink()
    present, missing = cp10_current_path_findings(current_root, cur_blocks, ["leanin-core/c/sync_core.c"])
    control_assert(bool(missing), "CP10 current-path detector accepted a missing current path")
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
        if cmd == "check-cp6-source":
            status, facts = check_cp6_source(args[0])
            emit(facts)
            sys.exit(status)
        if cmd == "check-cp7":
            status, facts = check_cp7(args[0])
            emit(facts)
            sys.exit(status)
        if cmd == "check-cp9":
            status, facts = cp9_check(args[0])
            emit(facts)
            sys.exit(status)
        if cmd == "check-cp10":
            status, facts = cp10_check(args[0])
            emit(facts)
            sys.exit(status)
        if cmd == "check-cp8-source":
            status, facts = check_cp8_source(args[0])
            emit(facts)
            sys.exit(status)
        if cmd == "cp8-filter-undefined":
            status, facts = cp8_filter_undefined_file(args[0])
            emit(facts)
            sys.exit(status)
        if cmd == "cp8-filter-needed":
            status, facts = cp8_filter_needed_file(args[0])
            emit(facts)
            sys.exit(status)
        if cmd == "cp8-filter-bench":
            status, facts = cp8_filter_bench_file(args[0])
            emit(facts)
            sys.exit(status)
        if cmd == "cp8-member-list":
            status, facts = cp8_member_list_file(args[0])
            emit(facts)
            sys.exit(status)
        if cmd == "cp8-closure":
            status, facts = check_cp8_closure(args[0])
            emit(facts)
            sys.exit(status)
        if cmd == "cp8-root-sync-archive":
            status, facts = cp8_root_sync_archive_absent(args[0])
            emit(facts)
            sys.exit(status)
        if cmd == "native-seam-base-absence":
            status, facts = check_native_seam_base_absence(args[0])
            emit(facts)
            sys.exit(status)
        if cmd == "native-seam-base-validity":
            status, facts = check_native_seam_base_validity(args[0])
            emit(facts)
            sys.exit(status)
        if cmd == "native-seam-base-equivalent":
            status, facts = check_native_seam_base_equivalent(args[0])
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
        if cmd == "controls-cp6":
            controls_cp6(args[0])
            sys.exit(0)
        if cmd == "controls-cp7":
            controls_cp7(args[0])
            sys.exit(0)
        if cmd == "controls-cp9":
            controls_cp9(args[0])
            sys.exit(0)
        if cmd == "controls-cp10":
            controls_cp10(args[0])
            sys.exit(0)
        if cmd == "controls-cp8":
            controls_cp8(args[0])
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
# CP6 — core native seam, generic extern bindings, callback contract and dependency boundary
# =====================================================================================================

run_cp6() {
  local work="$tmp/cp6"
  mkdir -p "$work" || setup_error "cannot create CP6 scratch directory"

  local ctrl_rc=0
  timeout "$watchdog" python3 "$detector_py" controls-cp6 "$work/controls" \
    >/dev/null 2>"$work/controls.err" || ctrl_rc=$?
  if [ "$ctrl_rc" -eq 124 ]; then
    setup_error "CP6 controls exceeded its watchdog ($watchdog s)"
  fi
  [ "$ctrl_rc" -eq 0 ] ||
    setup_error "CP6 parser/declaration/artifact detector controls did not hold" \
      "$(cat "$work/controls.err" 2>/dev/null || true)"
  control_core_forbidden_artifacts "$work/controls-core-artifacts"
  control_sealean_artifacts "$work/controls-sealean-artifacts"

  local facts="$work/source.facts" log="$work/source.err" rc=0
  timeout "$watchdog" python3 "$detector_py" check-cp6-source "$repo_root" \
    >"$facts" 2>"$log" || rc=$?
  if [ "$rc" -eq 124 ]; then
    setup_error "CP6 source detector exceeded its watchdog ($watchdog s)"
  fi
  if [ "$rc" -eq 1 ]; then
    assertion_failed "core native seam/callback contract/dependency boundary relation failed" \
      "$(cat "$log")" "$(cat "$facts")"
  elif [ "$rc" -ne 0 ]; then
    setup_error "CP6 source detector failed" "$(cat "$log")"
  fi

  local scratch="$work/scratch"
  mkdir -p "$scratch" || setup_error "cannot create CP6 build scratch parent"
  copy_tree_no_lake "$repo_root/leanin-core" "$scratch/leanin-core"
  [ -f "$repo_root/LICENSE" ] && { cp -a "$repo_root/LICENSE" "$scratch/" || setup_error "cannot copy LICENSE"; }
  [ -f "$repo_root/NOTICE" ] && { cp -a "$repo_root/NOTICE" "$scratch/" || setup_error "cannot copy NOTICE"; }
  if [ ! -f "$scratch/leanin-core/LeanInCore/Native/SyncCore.lean" ] ||
    [ ! -f "$scratch/leanin-core/LeanInCore/Sync/Ops.lean" ]; then
    setup_error "CP6 affirmative input control: new core module sources must exist in the scratch copy before build"
  fi

  bounded_build "$work/build.log" "$scratch/leanin-core" build

  local olean
  for olean in \
    "LeanInCore.olean" \
    "LeanInCore/Model/RuntimeContract.olean" \
    "LeanInCore/Native/SyncCore.olean" \
    "LeanInCore/Sync/Ops.olean"; do
    [ -f "$scratch/leanin-core/.lake/build/lib/lean/$olean" ] ||
      assertion_failed "standalone core build did not create $olean"
  done

  local post_facts="$work/post-build.facts" post_rc=0
  timeout "$watchdog" python3 "$detector_py" check-core-manifest \
    "$scratch/leanin-core/lake-manifest.json" >"$post_facts" 2>"$work/post-build.err" || post_rc=$?
  if [ "$post_rc" -eq 124 ]; then
    setup_error "CP6 post-build manifest check exceeded its watchdog ($watchdog s)"
  fi
  if [ "$post_rc" -eq 1 ]; then
    assertion_failed "standalone core build changed the zero-package manifest" \
      "$(cat "$work/post-build.err")" "$(cat "$post_facts")"
  elif [ "$post_rc" -ne 0 ]; then
    setup_error "CP6 post-build manifest detector failed" "$(cat "$work/post-build.err")"
  fi
  local artifact_hit
  artifact_hit="$(core_forbidden_artifact "$scratch")"
  [ -z "$artifact_hit" ] ||
    assertion_failed "a LeanInCoreProofs or Sealean package/artifact appeared in the standalone core build" \
      "$artifact_hit"

  emit_record_from_facts "cp6" "$facts" \
    "standaloneBuildExit=0" "coreOleanPresent=1" "coreModelOleanPresent=1" \
    "coreNativeSyncCoreOleanPresent=1" "coreSyncOpsOleanPresent=1" \
    "postBuildManifestEmpty=1" "proofOrSealeanArtifactMatches=0" "controls=ok"
  printf 'core-package-contract: CP6 relations hold\n' >&2
}

# =====================================================================================================
# CP7 — sync_core.c and native-extern path/ownership migration
# =====================================================================================================

run_cp7() {
  local work="$tmp/cp7"
  mkdir -p "$work" || setup_error "cannot create CP7 scratch directory"

  local ctrl_rc=0
  python3 "$detector_py" controls-cp7 "$work/controls" >/dev/null 2>"$work/controls.err" || ctrl_rc=$?
  [ "$ctrl_rc" -eq 0 ] ||
    setup_error "CP7 path/migration detector controls did not hold" \
      "$(cat "$work/controls.err" 2>/dev/null || true)"

  local facts="$work/root.facts" log="$work/root.err" rc=0
  python3 "$detector_py" check-cp7 "$repo_root" >"$facts" 2>"$log" || rc=$?
  if [ "$rc" -eq 1 ]; then
    assertion_failed "sync_core.c path and native-extern migration relation failed" \
      "$(cat "$log")" "$(cat "$facts")"
  elif [ "$rc" -ne 0 ]; then
    setup_error "CP7 detector failed" "$(cat "$log")"
  fi

  emit_record_from_facts "cp7" "$facts" "controls=ok"
  printf 'core-package-contract: CP7 relations hold\n' >&2
}

# =====================================================================================================
# CP8 — single loader, flat static archive and copied closure over the dependency package
# =====================================================================================================

cp8_filter_check() {
  # cp8_filter_check <detector-command> <input-file> <tag> <assertion-message>
  local cmd="$1" input="$2" tag="$3" msg="$4"
  local facts="$tmp/cp8/$tag.facts" log="$tmp/cp8/$tag.err" rc=0
  timeout "$watchdog" python3 "$detector_py" "$cmd" "$input" >"$facts" 2>"$log" || rc=$?
  if [ "$rc" -eq 124 ]; then
    setup_error "CP8 $tag exceeded its watchdog ($watchdog s)"
  fi
  if [ "$rc" -eq 1 ]; then
    assertion_failed "$msg" "$(cat "$log")" "$(cat "$facts")"
  elif [ "$rc" -ne 0 ]; then
    setup_error "CP8 $tag detector failed" "$(cat "$log")"
  fi
}

run_cp8() {
  command -v nm >/dev/null 2>&1 || setup_error "required tool 'nm' is not on PATH"
  command -v readelf >/dev/null 2>&1 || setup_error "required tool 'readelf' is not on PATH"
  command -v ar >/dev/null 2>&1 || setup_error "required tool 'ar' is not on PATH"
  command -v lean >/dev/null 2>&1 || setup_error "required tool 'lean' is not on PATH"

  local work="$tmp/cp8"
  mkdir -p "$work" || setup_error "cannot create CP8 scratch directory"

  local ctrl_rc=0
  timeout "$watchdog" python3 "$detector_py" controls-cp8 "$work/controls" \
    >/dev/null 2>"$work/controls.err" || ctrl_rc=$?
  if [ "$ctrl_rc" -eq 124 ]; then
    setup_error "CP8 controls exceeded its watchdog ($watchdog s)"
  fi
  [ "$ctrl_rc" -eq 0 ] ||
    setup_error "CP8 loader/archive/closure detector controls did not hold" \
      "$(cat "$work/controls.err" 2>/dev/null || true)"

  local facts="$work/source.facts" log="$work/source.err" rc=0
  timeout "$watchdog" python3 "$detector_py" check-cp8-source "$repo_root" \
    >"$facts" 2>"$log" || rc=$?
  if [ "$rc" -eq 124 ]; then
    setup_error "CP8 source detector exceeded its watchdog ($watchdog s)"
  fi
  if [ "$rc" -eq 1 ]; then
    assertion_failed "single loader source composition relation failed" \
      "$(cat "$log")" "$(cat "$facts")"
  elif [ "$rc" -ne 0 ]; then
    setup_error "CP8 source detector failed" "$(cat "$log")"
  fi

  local scratch="$work/scratch"
  mkdir -p "$scratch" || setup_error "cannot create CP8 build scratch parent"
  cp -a "$repo_root/LeanIn" "$scratch/" || setup_error "cannot copy root LeanIn/"
  cp -a "$repo_root/LeanIn.lean" "$scratch/" || setup_error "cannot copy root LeanIn.lean"
  cp -a "$repo_root/c" "$scratch/" || setup_error "cannot copy root c/"
  cp -a "$repo_root/lakefile.lean" "$scratch/" || setup_error "cannot copy root lakefile.lean"
  cp -a "$repo_root/lake-manifest.json" "$scratch/" || setup_error "cannot copy root lake-manifest.json"
  cp -a "$repo_root/lean-toolchain" "$scratch/" || setup_error "cannot copy root lean-toolchain"
  [ -f "$repo_root/LICENSE" ] && { cp -a "$repo_root/LICENSE" "$scratch/" || setup_error "cannot copy LICENSE"; }
  [ -f "$repo_root/NOTICE" ] && { cp -a "$repo_root/NOTICE" "$scratch/" || setup_error "cannot copy NOTICE"; }
  copy_tree_no_lake "$repo_root/leanin-core" "$scratch/leanin-core"
  if [ ! -f "$scratch/leanin-core/c/sync_core.c" ] || [ -e "$scratch/c/sync_core.c" ]; then
    setup_error "CP8 affirmative input control: core sync_core.c must exist and root c/sync_core.c must be absent before build"
  fi
  local pre_facts="$work/prebuild.facts" pre_rc=0
  timeout "$watchdog" python3 "$detector_py" check-cp8-source "$scratch" \
    >"$pre_facts" 2>"$work/prebuild.err" || pre_rc=$?
  if [ "$pre_rc" -eq 124 ]; then
    setup_error "CP8 pre-build input control exceeded its watchdog ($watchdog s)"
  fi
  [ "$pre_rc" -eq 0 ] ||
    setup_error "CP8 affirmative input control: copied root/core lakefiles do not satisfy the source composition" \
      "$(cat "$work/prebuild.err" 2>/dev/null || true)" "$(cat "$pre_facts" 2>/dev/null || true)"

    bounded_build "$work/build.log" "$scratch" build sync_core file_core LeanIn:shared LeanIn:static

  local core_archive="$scratch/leanin-core/.lake/build/lib/libsync_core.a"
  local core_file_archive="$scratch/leanin-core/.lake/build/lib/libfile_core.a"
  local loader="$scratch/.lake/build/lib/libleanin_LeanIn.so"
  local static_archive="$scratch/.lake/build/lib/libleanin_LeanIn.a"
  [ -f "$core_archive" ] ||
    assertion_failed "clean-copy build did not produce the dependency core archive" "$core_archive"
  watched_cmd "ar t core sync_core archive" ar t "$core_archive" >"$work/core-sync-members.txt" ||
    setup_error "ar t failed on $core_archive"
  grep -Fxq 'sync_core.o' "$work/core-sync-members.txt" ||
    assertion_failed "dependency libsync_core.a does not contain sync_core.o" "$(cat "$work/core-sync-members.txt")"
  [ -f "$core_file_archive" ] ||
    assertion_failed "clean-copy build did not produce the dependency file_core archive" "$core_file_archive"
  watched_cmd "ar t core file_core archive" ar t "$core_file_archive" >"$work/core-file-members.txt" ||
    setup_error "ar t failed on $core_file_archive"
  grep -Fxq 'file_core.o' "$work/core-file-members.txt" ||
    assertion_failed "dependency libfile_core.a does not contain file_core.o" "$(cat "$work/core-file-members.txt")"
  cp8_filter_check cp8-root-sync-archive "$scratch" root-sync-archive \
    "root build produced a duplicate libsync_core.a at .lake/build/lib/libsync_core.a"
  [ -f "$loader" ] ||
    assertion_failed "clean-copy build did not produce libleanin_LeanIn.so" "$loader"
  [ -f "$static_archive" ] ||
    assertion_failed "clean-copy build did not produce libleanin_LeanIn.a" "$static_archive"

  watched_cmd "nm undefined loader" nm -D --undefined-only "$loader" >"$work/nm-undefined.txt" ||
    setup_error "nm -D --undefined-only failed on libleanin_LeanIn.so"
  watched_cmd "nm defined loader" nm -D --defined-only "$loader" >"$work/nm-defined.txt" ||
    setup_error "nm -D --defined-only failed on libleanin_LeanIn.so"
  watched_cmd "readelf dynamic loader" readelf -d "$loader" >"$work/readelf-dynamic.txt" ||
    setup_error "readelf -d failed on libleanin_LeanIn.so"

  cp8_filter_check cp8-filter-undefined "$work/nm-undefined.txt" undefined-symbols \
    "libleanin_LeanIn.so has unresolved native or core Lean symbols"
  cp8_filter_check cp8-filter-needed "$work/readelf-dynamic.txt" needed-libraries \
    "libleanin_LeanIn.so declares a LeanIn native or dependency shared-library NEEDED entry"
  cp8_filter_check cp8-filter-bench "$work/nm-defined.txt" benchmark-symbols \
    "libleanin_LeanIn.so carries benchmark-only pinned_cell symbols"

  awk 'NF {print $3}' "$work/nm-defined.txt" | sort -u >"$work/shared-defined.txt"
  awk 'NF {print $NF}' "$work/nm-undefined.txt" | sort -u >"$work/shared-undefined.txt"
  local name rel archive missing unresolved
  for spec in \
    "netuv:.lake/build/lib/libnetuv.a" \
    "pinned_cell:.lake/build/lib/libpinned_cell.a" \
    "lane_handoff_common:.lake/build/lib/liblane_handoff_common.a" \
    "lane_handoff_mpsc:.lake/build/lib/liblane_handoff_mpsc.a" \
    "lane_handoff_spsc:.lake/build/lib/liblane_handoff_spsc.a" \
    "sync_core:leanin-core/.lake/build/lib/libsync_core.a" \
    "file_core:leanin-core/.lake/build/lib/libfile_core.a"; do
    name="${spec%%:*}"
    rel="${spec#*:}"
    archive="$scratch/$rel"
    [ -f "$archive" ] ||
      assertion_failed "production native archive was not produced by the clean build" "$rel"
    watched_cmd "nm archive $name" nm --defined-only "$archive" >"$work/archive-$name-nm.txt" ||
      setup_error "nm --defined-only failed on $rel"
    awk '$2 ~ /^[TDBR]$/ {print $3}' "$work/archive-$name-nm.txt" | sort -u >"$work/archive-$name-symbols.txt"
    missing="$(comm -23 "$work/archive-$name-symbols.txt" "$work/shared-defined.txt")"
    [ -z "$missing" ] ||
      assertion_failed "libleanin_LeanIn.so lacks symbols defined by $rel" \
        "$(printf '%s\n' "$missing" | head -n 12)"
    unresolved="$(comm -12 "$work/archive-$name-symbols.txt" "$work/shared-undefined.txt")"
    [ -z "$unresolved" ] ||
      assertion_failed "libleanin_LeanIn.so leaves $rel symbols unresolved" \
        "$(printf '%s\n' "$unresolved" | head -n 12)"
  done

  watched_cmd "ar t static archive" ar t "$static_archive" >"$work/static-members.txt" ||
    setup_error "ar t failed on libleanin_LeanIn.a"
  cp8_filter_check cp8-member-list "$work/static-members.txt" static-members \
    "root static archive member list is not a flat object member list"

  local closure="$work/closure" arbitrary="$work/arbitrary"
  mkdir -p "$closure/lib" "$arbitrary" || setup_error "cannot create CP8 closure directories"
  cp "$loader" "$closure/lib/libleanin_LeanIn.so" || setup_error "cannot copy loader into closure"
  cp -R "$scratch/.lake/build/lib/lean" "$closure/lib/lean" ||
    setup_error "cannot copy root Lean tree into closure"
  [ -d "$scratch/leanin-core/.lake/build/lib/lean" ] ||
    setup_error "compiled core Lean tree is absent after build"
  cp -R "$scratch/leanin-core/.lake/build/lib/lean/." "$closure/lib/lean/" ||
    setup_error "cannot merge compiled core Lean tree into closure"
  cp8_filter_check cp8-closure "$closure" closure \
    "copied closure contains a sibling native library or lacks a required olean"

  local probe="$work/CorePackageProbe.lean"
  cat >"$probe" <<'LEAN'
import LeanInCore.Native.SyncCore
import LeanInCore.Sync.Ops
import LeanIn.Task.Sync

def main : IO Unit := do
  let port : LeanInCore.Sync.CancelPort :=
    { isSet := pure false
      watch := fun _ => pure none
      unwatch := fun _ => pure () }
  let watched ← LeanInCore.Sync.CancelPort.watchOr port (pure ()) (pure ())
  let watchTag := match watched with
    | none => "none"
    | some _ => "some"
  let ch ← LeanIn.Task.Sync.Channel.new Unit 2
  let recv ← LeanIn.Task.Sync.Channel.tryRecv ch (fun _ => pure ())
  let channelTag := match recv with
    | .empty => "empty"
    | .closed => "closed"
    | .value _ => "value"
  LeanIn.Task.Sync.Channel.close ch
  IO.println s!"loader-core|watch={watchTag}|channel={channelTag}|done=1"
LEAN
  cp "$probe" "$arbitrary/CorePackageProbe.lean" ||
    setup_error "cannot copy the core/loader probe into the unrelated directory"

  local out="" prc=0
  out="$(cd "$arbitrary" && LEAN_PATH="$closure/lib/lean" timeout "$watchdog" \
    lean --load-dynlib="$closure/lib/libleanin_LeanIn.so" --run "$arbitrary/CorePackageProbe.lean" 2>&1)"
  prc=$?
  if [ "$prc" -eq 124 ]; then
    setup_error "CP8 copied-closure probe exceeded its watchdog ($watchdog s)"
  fi
  if [ "$prc" -ne 0 ]; then
    if printf '%s\n' "$out" | grep -Eq 'undefined symbol|symbol lookup error|error loading library'; then
      assertion_failed "single shared loader could not run the core/loader probe" \
        "status=$prc" "$(printf '%s\n' "$out" | tail -n 12)"
    fi
    setup_error "the core/loader probe did not run to its record" \
      "status=$prc" "$(printf '%s\n' "$out" | tail -n 20)"
  fi
  local expected_rec="loader-core|watch=none|channel=empty|done=1" rec_count rec
  rec_count="$(printf '%s\n' "$out" | grep -c '^loader-core|' || true)"
  [ "$rec_count" -eq 1 ] ||
    assertion_failed "copied-closure probe printed $rec_count loader-core record line(s), expected exactly one" \
      "$(printf '%s\n' "$out" | tail -n 20)"
  rec="$(printf '%s\n' "$out" | grep '^loader-core|' | head -n 1)"
  [ "$rec" = "$expected_rec" ] ||
    assertion_failed "copied-closure probe printed a different record" \
      "found:    $rec" "expected: $expected_rec"

  local missing="$closure/lib/missing/libleanin_LeanIn.so" mout="" mrc=0
  mout="$(cd "$arbitrary" && LEAN_PATH="$closure/lib/lean" timeout "$watchdog" \
    lean --load-dynlib="$missing" --run "$arbitrary/CorePackageProbe.lean" 2>&1)"
  mrc=$?
  if [ "$mrc" -eq 124 ]; then
    setup_error "CP8 missing-loader run exceeded its watchdog ($watchdog s)"
  fi
  [ "$mrc" -ne 0 ] ||
    assertion_failed "a missing loader path did not fail the run" "missing=$missing"
  printf '%s\n' "$mout" | grep -Fq "$missing" ||
    assertion_failed "the missing-loader failure did not name the missing path" \
      "missing=$missing" "$(printf '%s\n' "$mout" | tail -n 6)"
  printf '%s\n' "$mout" | grep -Fq 'error loading library' ||
    assertion_failed "the missing-loader failure did not report a library load error" \
      "$(printf '%s\n' "$mout" | tail -n 6)"

  emit_record_from_facts "cp8" "$facts" \
    "coreArchivePresent=1" "rootSyncCoreArchiveAbsent=1" "sharedLoaderPresent=1" \
    "rootStaticArchivePresent=1" "undefinedForbiddenCount=0" "forbiddenNeededCount=0" \
    "benchSymbolCount=0" "archiveMemberListValid=1" "closureSoExact=1" "closureACount=0" \
    "closureRequiredOleansPresent=5" "probeRecordExact=1" "missingLoaderFailedLoudly=1" "controls=ok"
  printf 'core-package-contract: CP8 relations hold\n' >&2
}

# =====================================================================================================
# CP9 — reader-facing package boundary, build separation, limits, route target and historical pointer
# =====================================================================================================

run_cp9() {
  local work="$tmp/cp9"
  mkdir -p "$work" || setup_error "cannot create CP9 scratch directory"

  python3 "$detector_py" controls-cp9 "$work/controls" >/dev/null 2>"$work/controls.err" ||
    setup_error "CP9 documentation detector controls did not hold" \
      "$(cat "$work/controls.err" 2>/dev/null || true)"

  local facts="$work/root.facts" log="$work/root.err" rc=0
  python3 "$detector_py" check-cp9 "$repo_root" >"$facts" 2>"$log" || rc=$?
  if [ "$rc" -eq 1 ]; then
    assertion_failed "reader-facing package boundary/build separation/limits/route/historical-pointer documentation relation failed" \
      "$(cat "$log")" "$(cat "$facts")"
  elif [ "$rc" -ne 0 ]; then
    setup_error "CP9 detector failed" "$(cat "$log")"
  fi

  emit_record_from_facts "cp9" "$facts" "controls=ok" "docsBaseCommit=$docs_base_commit"
  printf 'core-package-contract: CP9 relations hold\n' >&2
}

# =====================================================================================================
# CP10 — current-tree documentation reference reconciliation
# =====================================================================================================

run_cp10() {
  local work="$tmp/cp10"
  mkdir -p "$work" || setup_error "cannot create CP10 scratch directory"

  python3 "$detector_py" controls-cp10 "$work/controls" >/dev/null 2>"$work/controls.err" ||
    setup_error "CP10 documentation reference detector controls did not hold" \
      "$(cat "$work/controls.err" 2>/dev/null || true)"

  local facts="$work/root.facts" log="$work/root.err" rc=0
  python3 "$detector_py" check-cp10 "$repo_root" >"$facts" 2>"$log" || rc=$?
  if [ "$rc" -eq 1 ]; then
    assertion_failed "current-tree documentation reference reconciliation relation failed" \
      "$(cat "$log")" "$(cat "$facts")"
  elif [ "$rc" -ne 0 ]; then
    setup_error "CP10 detector failed" "$(cat "$log")"
  fi

  emit_record_from_facts "cp10" "$facts" "controls=ok" "docsBaseCommit=$docs_base_commit"
  printf 'core-package-contract: CP10 relations hold\n' >&2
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

run_base_native_seam() {
  command -v git >/dev/null 2>&1 ||
    setup_error "git is unavailable; base-native-seam mode requires git and tar for the pinned reference extraction"
  command -v tar >/dev/null 2>&1 ||
    setup_error "tar is unavailable; base-native-seam mode requires git and tar for the pinned reference extraction"

  local root
  if [ -z "$base_root" ]; then
    root="$tmp/base-native-seam-archive"
    mkdir -p "$root" || setup_error "cannot create the isolated base-native-seam archive directory"
    if ! git archive "$native_seam_base_commit" 2>"$tmp/base-native-seam-archive.err" | tar -x -C "$root"; then
      setup_error "could not extract the isolated base-native-seam archive for $native_seam_base_commit" \
        "$(cat "$tmp/base-native-seam-archive.err")"
    fi
  else
    root="$base_root"
    case "$root" in
    /*) ;;
    *) setup_error "--base-root must be an absolute path: $root" ;;
    esac
    [ -d "$root" ] || setup_error "base archive directory is missing: $root"
  fi
  root="$(cd "$root" && pwd -P)" || setup_error "cannot resolve the base-native-seam archive directory"
  case "$root" in
  "$repo_real" | "$repo_real"/*) setup_error "base archive directory lies inside the repository: $root" ;;
  esac

  local reference="$tmp/base-native-seam-reference"
  mkdir -p "$reference" || setup_error "cannot create the isolated base-native-seam reference archive directory"
  if ! git archive "$native_seam_base_commit" 2>"$tmp/base-native-seam-reference.err" | tar -x -C "$reference"; then
    setup_error "could not extract the pinned base-native-seam reference archive for $native_seam_base_commit" \
      "$(cat "$tmp/base-native-seam-reference.err")"
  fi
  reference="$(cd "$reference" && pwd -P)" || setup_error "cannot resolve the base-native-seam reference archive directory"

  local root_diff
  if ! root_diff="$(verify_base_root "$root" "$reference" "$tmp/verify-native-seam-root")"; then
    setup_error "base root differs from the pinned archive of $native_seam_base_commit: $root" "$root_diff"
  fi

  # Same-invocation root-verification controls.
  local clean="$tmp/native-seam-root-control-clean"
  cp -a "$reference" "$clean" || setup_error "cannot copy reference archive for base-native-seam clean control"
  if ! verify_base_root "$clean" "$reference" "$tmp/verify-native-seam-clean" >"$tmp/verify-native-seam-clean.log" 2>&1; then
    setup_error "base-root verification control rejected a clean archive copy" "$(cat "$tmp/verify-native-seam-clean.log")"
  fi
  local mutated="$tmp/native-seam-root-control-mutated-readme"
  cp -a "$reference" "$mutated" || setup_error "cannot copy reference archive for base-native-seam mutated control"
  [ -f "$mutated/README.md" ] || setup_error "base-native-seam reference archive lacks README.md for the mutated control"
  printf 'x' >>"$mutated/README.md" || setup_error "cannot mutate README.md base-native-seam control copy"
  if verify_base_root "$mutated" "$reference" "$tmp/verify-native-seam-mutated" >"$tmp/verify-native-seam-mutated.log" 2>&1; then
    setup_error "base-root verification control accepted a copy with mutated README.md"
  fi
  local added="$tmp/native-seam-root-control-added"
  cp -a "$reference" "$added" || setup_error "cannot copy reference archive for base-native-seam added-file control"
  printf 'x\n' >"$added/added-control-file.txt" || setup_error "cannot create added-file base-native-seam control copy"
  if verify_base_root "$added" "$reference" "$tmp/verify-native-seam-added" >"$tmp/verify-native-seam-added.log" 2>&1; then
    setup_error "base-root verification control accepted a copy with an added file"
  fi

  # Same-invocation absence controls on synthetic core seam/callback additions.
  local rc
  rc="$(native_seam_base_detect native-seam-base-absence "$clean" ctrl-absence-clean)"
  [ "$rc" -eq 0 ] ||
    setup_error "native-seam base absence detector rejected a clean base copy" \
      "$(cat "$tmp/native-seam-base-ctrl-absence-clean.err")" "$(cat "$tmp/native-seam-base-ctrl-absence-clean.facts")"

  local ctrl_native="$tmp/native-seam-control-core-native"
  cp -a "$reference" "$ctrl_native" || setup_error "cannot copy reference for base-native-seam core-native control"
  mkdir -p "$ctrl_native/leanin-core/LeanInCore/Native" ||
    setup_error "cannot create synthetic core Native directory for absence control"
  printf 'module\npublic import Std\nnamespace LeanInCore.Native.SyncCore\nopaque ChanCore : Type\nend LeanInCore.Native.SyncCore\n' \
    >"$ctrl_native/leanin-core/LeanInCore/Native/SyncCore.lean" ||
    setup_error "cannot write synthetic core Native module for absence control"
  rc="$(native_seam_base_detect native-seam-base-absence "$ctrl_native" ctrl-absence-native)"
  [ "$rc" -eq 1 ] ||
    setup_error "native-seam base absence detector behaved opposite on synthetic core Native module control (exit $rc)"

  local ctrl_ops="$tmp/native-seam-control-core-ops"
  cp -a "$reference" "$ctrl_ops" || setup_error "cannot copy reference for base-native-seam core-ops control"
  mkdir -p "$ctrl_ops/leanin-core/LeanInCore/Sync" ||
    setup_error "cannot create synthetic core Sync directory for absence control"
  printf 'module\npublic import Std\nnamespace LeanInCore.Sync\nstructure CancelPort where\n  isSet : BaseIO Bool\nend LeanInCore.Sync\n' \
    >"$ctrl_ops/leanin-core/LeanInCore/Sync/Ops.lean" ||
    setup_error "cannot write synthetic core Sync Ops module for absence control"
  rc="$(native_seam_base_detect native-seam-base-absence "$ctrl_ops" ctrl-absence-ops)"
  [ "$rc" -eq 1 ] ||
    setup_error "native-seam base absence detector behaved opposite on synthetic core Ops module control (exit $rc)"

  local ctrl_syncc="$tmp/native-seam-control-core-sync-c"
  cp -a "$reference" "$ctrl_syncc" || setup_error "cannot copy reference for base-native-seam core-sync-c control"
  mkdir -p "$ctrl_syncc/leanin-core/c" ||
    setup_error "cannot create synthetic core c directory for absence control"
  printf 'int np_sync_synthetic(void) { return 0; }\n' >"$ctrl_syncc/leanin-core/c/sync_core.c" ||
    setup_error "cannot write synthetic core sync_core.c for absence control"
  rc="$(native_seam_base_detect native-seam-base-absence "$ctrl_syncc" ctrl-absence-syncc)"
  [ "$rc" -eq 1 ] ||
    setup_error "native-seam base absence detector behaved opposite on synthetic core c/sync_core.c control (exit $rc)"

  local ctrl_coreextern="$tmp/native-seam-control-core-extern"
  cp -a "$reference" "$ctrl_coreextern" || setup_error "cannot copy reference for base-native-seam core-extern control"
  printf '\nextern_lib sync_core pkg := do\n  let srcJob ← inputFile (pkg.dir / "c" / "sync_core.c") true\n  buildStaticLib (pkg.buildDir / "lib" / nameToStaticLib "sync_core") #[srcJob]\n' \
    >>"$ctrl_coreextern/leanin-core/lakefile.lean" ||
    setup_error "cannot append synthetic core extern_lib block for absence control"
  rc="$(native_seam_base_detect native-seam-base-absence "$ctrl_coreextern" ctrl-absence-coreextern)"
  [ "$rc" -eq 1 ] ||
    setup_error "native-seam base absence detector behaved opposite on synthetic core extern_lib control (exit $rc)"

  # Validator-validity controls: removing base root extern_lib sync_core or adding CancelPort to base Task/Sync.
  rc="$(native_seam_base_detect native-seam-base-validity "$clean" ctrl-validity-clean)"
  [ "$rc" -eq 0 ] ||
    setup_error "native-seam base detector-validity expectation rejected a clean base copy" \
      "$(cat "$tmp/native-seam-base-ctrl-validity-clean.err")" "$(cat "$tmp/native-seam-base-ctrl-validity-clean.facts")"

  local ctrl_remove_rootsync="$tmp/native-seam-control-remove-root-sync"
  cp -a "$reference" "$ctrl_remove_rootsync" ||
    setup_error "cannot copy reference for base-native-seam remove-root-sync control"
  if ! python3 - "$ctrl_remove_rootsync/lakefile.lean" <<'PY'
import re
import sys

path = sys.argv[1]
lines = open(path, encoding="utf-8").read().splitlines(keepends=True)
out = []
i = 0
removed = False
while i < len(lines):
    if re.match(r"^[ \t]*extern_lib[ \t]+sync_core\b", lines[i]):
        i += 1
        while i < len(lines) and (lines[i].startswith(" ") or lines[i].startswith("\t")):
            i += 1
        removed = True
        continue
    out.append(lines[i])
    i += 1
if not removed:
    sys.exit(1)
open(path, "w", encoding="utf-8").write("".join(out))
PY
  then
    setup_error "cannot remove base root extern_lib sync_core for validity control"
  fi
  rc="$(native_seam_base_detect native-seam-base-validity "$ctrl_remove_rootsync" ctrl-validity-remove-rootsync)"
  [ "$rc" -eq 1 ] ||
    setup_error "native-seam base detector-validity expectation behaved opposite on removed root extern_lib sync_core (exit $rc)"

  local ctrl_add_cancelport="$tmp/native-seam-control-add-cancelport"
  cp -a "$reference" "$ctrl_add_cancelport" ||
    setup_error "cannot copy reference for base-native-seam add-cancelport control"
  printf '\nprivate structure CancelPort where\n  isSet : BaseIO Bool\n' \
    >>"$ctrl_add_cancelport/LeanIn/Task/Sync.lean" ||
    setup_error "cannot append synthetic CancelPort to base Task/Sync control"
  rc="$(native_seam_base_detect native-seam-base-validity "$ctrl_add_cancelport" ctrl-validity-add-cancelport)"
  [ "$rc" -eq 1 ] ||
    setup_error "native-seam base detector-validity expectation behaved opposite on added CancelPort (exit $rc)"

  # Equivalent-exposure near-miss controls.
  rc="$(native_seam_base_detect native-seam-base-equivalent "$clean" ctrl-equiv-clean)"
  [ "$rc" -eq 0 ] || setup_error "native-seam base equivalent-exposure detector failed on clean copy" \
    "$(cat "$tmp/native-seam-base-ctrl-equiv-clean.err")"
  expect_fact "native-seam equiv clean control" "$tmp/native-seam-base-ctrl-equiv-clean.facts" "equivalentBoundary" "0"

  local pair_rel pair_tag
  for pair in \
    "ctrl_native|ctrl-equiv-native" \
    "ctrl_ops|ctrl-equiv-ops" \
    "ctrl_coreextern|ctrl-equiv-coreextern"; do
    pair_rel="${pair%%|*}"
    pair_tag="${pair#*|}"
    rc="$(native_seam_base_detect native-seam-base-equivalent "${!pair_rel}" "$pair_tag")"
    [ "$rc" -eq 0 ] || setup_error "native-seam base equivalent-exposure detector failed on $pair_rel" \
      "$(cat "$tmp/native-seam-base-$pair_tag.err")"
    expect_fact "native-seam equiv $pair_rel" "$tmp/native-seam-base-$pair_tag.facts" "equivalentBoundary" "1"
  done

  local ctrl_partial="$tmp/native-seam-control-partial"
  cp -a "$reference" "$ctrl_partial" || setup_error "cannot copy reference for base-native-seam partial control"
  mkdir -p "$ctrl_partial/leanin-core/LeanInCore" ||
    setup_error "cannot create synthetic partial core directory"
  printf 'module\npublic import Std\n' >"$ctrl_partial/leanin-core/LeanInCore/Notes.lean" ||
    setup_error "cannot write synthetic partial core notes module"
  rc="$(native_seam_base_detect native-seam-base-equivalent "$ctrl_partial" ctrl-equiv-partial)"
  [ "$rc" -eq 0 ] || setup_error "native-seam base equivalent-exposure detector failed on partial copy" \
    "$(cat "$tmp/native-seam-base-ctrl-equiv-partial.err")"
  expect_fact "native-seam equiv partial control" "$tmp/native-seam-base-ctrl-equiv-partial.facts" "equivalentBoundary" "0"

  # Role 1: absence-evidence on the verified base-native-seam root.
  rc="$(native_seam_base_detect native-seam-base-absence "$root" role-absence)"
  if [ "$rc" -eq 1 ]; then
    setup_error "base-native-seam archive exposes the intended core seam or differs from the recorded absence observation" \
      "$(cat "$tmp/native-seam-base-role-absence.err")" "$(cat "$tmp/native-seam-base-role-absence.facts")"
  elif [ "$rc" -ne 0 ]; then
    setup_error "native-seam base absence detector failed" "$(cat "$tmp/native-seam-base-role-absence.err")"
  fi
  local ex
  for ex in \
    "coreNativeSyncCorePresent:0" "coreSyncOpsPresent:0" "coreSyncCPresent:0" "coreCDirPresent:0" \
    "coreModulesExact:1" "coreRootPublicImportCount:1" "coreRootPublicImportExact:1" \
    "coreExternLibCount:0" "coreSeamDeclarationCount:0" \
    "rootExternLibSetExact:1" "rootSyncCoreBlockSourceExact:1" \
    "rootProductionNativeLibsIncludesSync:1" "rootSyncCoreLinkSource:root-build-dir" \
    "taskSyncNativeNamespaceCount:1" "taskSyncPrivateOpaqueHandleCount:3" \
    "taskSyncPrivateFastTypeCount:2" "taskSyncPrivateFastCarriesChanWaiter:1" \
    "taskSyncExternCount:25" "taskSyncExternSetExact:1" "taskSyncPrivateExternCount:25" \
    "cancelPortWatchOrCount:0"; do
    expect_fact "base-native-seam absence-evidence" "$tmp/native-seam-base-role-absence.facts" "${ex%%:*}" "${ex#*:}"
  done

  # Role 2: detector-validity-control on the same archive.
  rc="$(native_seam_base_detect native-seam-base-validity "$root" role-validity)"
  if [ "$rc" -eq 1 ]; then
    setup_error "base-native-seam detector-validity control did not resolve its pinned base facts" \
      "$(cat "$tmp/native-seam-base-role-validity.err")" "$(cat "$tmp/native-seam-base-role-validity.facts")"
  elif [ "$rc" -ne 0 ]; then
    setup_error "native-seam base detector-validity control failed" "$(cat "$tmp/native-seam-base-role-validity.err")"
  fi
  for ex in \
    "baseModelNamespaceLine:43" "baseOldModelNamespaceCount:0" \
    "baseTaskSyncExternCount:25" "baseTaskSyncExternSetExact:1" \
    "baseRootSyncCoreExternCount:1" "baseRootSyncCoreSourceExact:1" \
    "baseCoreExternLibCount:0" "baseTaskSyncImportCount:3" "baseTaskSyncImportsExact:1" \
    "baseCancelPortWatchOrCount:0"; do
    expect_fact "base-native-seam detector-validity-control" "$tmp/native-seam-base-role-validity.facts" "${ex%%:*}" "${ex#*:}"
  done

  # Role 3: equivalent-exposure on the same archive.
  rc="$(native_seam_base_detect native-seam-base-equivalent "$root" role-equivalent)"
  if [ "$rc" -ne 0 ]; then
    setup_error "native-seam base equivalent-exposure detector failed" "$(cat "$tmp/native-seam-base-role-equivalent.err")"
  fi
  for ex in \
    "equivalentBoundary:0" "detected:0" \
    "equivalentExposure:core-native-seam-and-callback-contract-absent" \
    "equivalentSurfaceUnderAnotherName:none" \
    "baseNativeBindingsRole:root-private-typed-over-LeanIn" \
    "baseCorePackageModules:1" "baseCoreExternLibs:0" \
    "baseCoreNativeDirPresent:0" "baseCoreSyncDirPresent:0" "baseCoreCDirPresent:0" \
    "baseCoreNativeSyncCoreFilePresent:0" "baseCoreSyncOpsFilePresent:0" \
    "baseTaskPrivateParkOutcomeCount:1" "baseTaskCancelPortWatchOrCount:0" \
    "baseCancelPortContractPresent:0"; do
    expect_fact "base-native-seam equivalent-exposure" "$tmp/native-seam-base-role-equivalent.facts" "${ex%%:*}" "${ex#*:}"
  done

  emit_record_from_facts "core-package-contract" "$tmp/native-seam-base-role-absence.facts" \
    "role=absence-evidence" "baseRoot=$root" "baseRootVerified=1" "baseCommit=$native_seam_base_commit"
  emit_record_from_facts "core-package-contract" "$tmp/native-seam-base-role-validity.facts" \
    "role=detector-validity-control" "baseRoot=$root" "baseRootVerified=1" "baseCommit=$native_seam_base_commit"
  emit_record_from_facts "core-package-contract" "$tmp/native-seam-base-role-equivalent.facts" \
    "role=equivalent-exposure" "baseRoot=$root" "baseRootVerified=1" "baseCommit=$native_seam_base_commit"
  printf 'core-package-contract: base-native-seam absence observation complete (not a scenario red)\n'
  exit 3
}

case "$scenario" in
CP1) run_cp1 ;;
CP2) run_cp2 ;;
CP3) run_cp3 ;;
CP4) run_cp4 ;;
CP5) run_cp5 ;;
CP6) run_cp6 ;;
CP7) run_cp7 ;;
CP8) run_cp8 ;;
CP9) run_cp9 ;;
CP10) run_cp10 ;;
base) run_base ;;
base-native-seam) run_base_native_seam ;;
esac
