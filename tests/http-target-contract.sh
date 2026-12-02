#!/usr/bin/env bash
#
# Behaviour check for the HTTP build-target contract stated in `tests/http-target-contract.md`.
#
# A plain `lake build` must not compile `LeanIn.Http.Server`; an explicit `lake build LeanIn.Http` must. Both
# are observed in one fresh build copy, because a build tree carried over from another run could already hold
# the artifact and hide what the default target compiles.
#
# Usage, from the repository root:
#   nix develop -c bash tests/http-target-contract.sh HT1
#
# Exit status: 0 both statements hold; 1 an assertion failed; 2 setup error.

set -uo pipefail

setup_error() {
  printf 'http-target-contract: SETUP ERROR: %s\n' "$1" >&2
  if [[ $# -gt 1 ]]; then
    printf '  %s\n' "$2" >&2
  fi
  exit 2
}

cd "$(dirname "$0")/.." || setup_error "cannot enter the repository"
repo="$PWD"

mode="${1:-HT1}"
case "$mode" in
HT1) ;;
*) setup_error "usage: $0 HT1" ;;
esac

artifact=.lake/build/lib/lean/LeanIn/Http/Server.olean

# The check builds the tree it was given. A missing manifest or a missing local dependency checkout would send
# Lake to the network, which the contract excludes, so both are setup rather than an observation.
[[ -f lakefile.lean ]] || setup_error "lakefile.lean is absent"
[[ -f lake-manifest.json ]] || setup_error "lake-manifest.json is absent"
[[ -f LeanIn/Http.lean ]] || setup_error "LeanIn/Http.lean is absent"
[[ -d .lake/packages ]] || setup_error ".lake/packages is absent; resolved local dependencies are required (no fetch)"

work="$(mktemp -d)" || setup_error "cannot create a temporary directory"
trap 'rm -rf "$work"' EXIT

echo "HT1: source root: $repo"
echo "HT1: fresh build copy: $work"

# Copy the given tree: its sources, manifest and resolved local dependencies, but not this tree's
# `.lake/build` (whose oleans would mask what the default target compiles) and not the elaborated-config
# cache, so the lakefile is read for this tree.
if ! tar -C "$repo" \
  --exclude='./.lake/build' \
  --exclude='./.lake/config' \
  --exclude='./.git' \
  --exclude='./.direnv' \
  -cf - . 2>"$work/copy.err" | tar -C "$work" -xf - 2>>"$work/copy.err"; then
  cat "$work/copy.err" >&2
  setup_error "cannot create the fresh build copy"
fi

[[ -e "$work/$artifact" ]] && setup_error "the fresh build copy already contains $artifact"
[[ -d "$work/.lake/packages" ]] || setup_error "the fresh build copy lost .lake/packages"
echo "HT1: the fresh copy holds no $artifact"

# --- When, first build: the documented default target ---------------------------------------------
echo "HT1: default build: lake build"
if ! (cd "$work" && lake build) >"$work/default-build.log" 2>&1; then
  cat "$work/default-build.log" >&2
  setup_error "the default lake build failed before its artifact state could be observed"
fi
default_has_server=no
[[ -f "$work/$artifact" ]] && default_has_server=yes

echo "HT1: default build finished: $(tail -1 "$work/default-build.log")"
echo "HT1: default build produced $(cd "$work" && find .lake/build/lib/lean -type f -name '*.olean' | wc -l) oleans"
echo "HT1: default build compiled these LeanIn.Http oleans:"
http_oleans="$(cd "$work" && find .lake/build/lib/lean/LeanIn/Http -maxdepth 1 -type f -name '*.olean' 2>/dev/null | sort)"
if [[ -n "$http_oleans" ]]; then
  printf '%s\n' "$http_oleans"
else
  echo "  (none)"
fi
echo "HT1: after the default build, $artifact: $default_has_server"

# --- When, second build: the optional target, through the same detector ---------------------------
echo "HT1: optional build: lake build LeanIn.Http"
if ! (cd "$work" && lake build LeanIn.Http) >"$work/optional-build.log" 2>&1; then
  cat "$work/optional-build.log" >&2
  setup_error "the optional LeanIn.Http build failed"
fi
optional_has_server=no
[[ -f "$work/$artifact" ]] && optional_has_server=yes
echo "HT1: optional build finished: $(tail -1 "$work/optional-build.log")"
echo "HT1: optional build produced $(cd "$work" && find .lake/build/lib/lean -type f -name '*.olean' | wc -l) oleans"
echo "HT1: after the optional build, $artifact: $optional_has_server"

status=0
if [[ "$default_has_server" == no ]]; then
  echo "HT1: passed - a plain lake build did not compile LeanIn.Http.Server"
else
  echo "HT1: FAILED - a plain lake build compiled LeanIn.Http.Server ($artifact is present)" >&2
  status=1
fi
if [[ "$optional_has_server" == yes ]]; then
  echo "HT1: passed - lake build LeanIn.Http compiled LeanIn.Http.Server"
else
  echo "HT1: FAILED - lake build LeanIn.Http did not compile LeanIn.Http.Server ($artifact is absent)" >&2
  status=1
fi
exit "$status"
