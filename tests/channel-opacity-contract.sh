#!/usr/bin/env bash
# OC1 — the public channel boundary. See tests/channel-opacity-contract.md.
#
# A downstream module imports only `LeanIn.Task.Sync`. It must resolve and typecheck the seven public channel
# operations, and it must be refused the representation: the generated constructor and its `state`/`cap`
# members, `ChanState`, and any construction or elimination of a `Channel`. The same invocation runs one
# literal warning detector over the pinned base source's `LeanIn/Task/Sync.lean` (must match) and the
# candidate `LeanIn/Task/Sync.lean` in this tree (must not).
#
# Exit 2 is a setup failure: the generated artifacts could not be removed or were not rebuilt from this tree,
# the target did not build, the positive consumer did not compile, a negative probe failed for a reason other
# than the expected unavailable name, or the warning detector could not run or missed its affirmative control.
# Exit 1 is OC1's own assertion failing. Exit 0 is every assertion holding.
#
# Usage, from the repository root:
#   nix develop -c bash tests/channel-opacity-contract.sh OC1

set -u

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)" || {
  printf 'oc1: setup failure: cannot locate the repository root\n' >&2
  exit 2
}
cd "$repo_root" || {
  printf 'oc1: setup failure: cannot enter %s\n' "$repo_root" >&2
  exit 2
}

case "${1:-}" in
  OC1) ;;
  *)
    printf 'usage: %s OC1\n' "$0" >&2
    exit 2
    ;;
esac

setup_error() {
  printf 'oc1: setup failure: %s\n' "$1" >&2
  shift
  for line in "$@"; do printf '  %s\n' "$line" >&2; done
  exit 2
}

failures=()

tmp="$(mktemp -d)" || setup_error "cannot create a scratch directory"
trap 'rm -rf "$tmp"' EXIT

sync_src="$repo_root/LeanIn/Task/Sync.lean"
[ -f "$sync_src" ] || setup_error "$sync_src is absent"

# The artifact must come from this tree's source, never another tree's. Removing it makes the build below
# reproduce it from `sync_src` rather than accept an inherited or previous-source olean. A removal that leaves
# the artifact behind, or a build that does not rewrite it, would let the consumer resolve a foreign olean, so
# both are setup failures rather than a run worth interpreting.
olean="$repo_root/.lake/build/lib/lean/LeanIn/Task/Sync.olean"
ilean="$repo_root/.lake/build/lib/lean/LeanIn/Task/Sync.ilean"

if ! rm -f -- "$olean" "$ilean"; then
  setup_error "cannot remove the generated LeanIn/Task/Sync artifacts"
fi
for stale in "$olean" "$ilean"; do
  [ ! -e "$stale" ] || setup_error "the generated artifact $stale survived removal"
done

build_stamp="$tmp/build-started"
: >"$build_stamp" || setup_error "cannot create the build stamp"

if ! lake build LeanIn.Task.Sync >"$tmp/build.out" 2>&1; then
  setup_error "LeanIn.Task.Sync did not build" "$(tail -n 20 "$tmp/build.out")"
fi

[ -f "$olean" ] || setup_error "no LeanIn/Task/Sync.olean after a successful build"
[ ! "$olean" -ot "$build_stamp" ] ||
  setup_error "the build did not reproduce LeanIn/Task/Sync.olean from this tree"
printf 'oc1: source sha256 %s\n' "$(sha256sum "$sync_src" | cut -d' ' -f1)"
printf 'oc1: artifact %s\n' "$olean"

# Test-only import support: the interpreter runs imported module initializers while it elaborates a consumer,
# and `Task.Basic` creates its atomic cell through a native extern. Load the built interpreter implementation
# of `AtomicUInt64` (plus the shim providing its C symbol) for the compile probes below.
atomic_obj="$repo_root/.lake/build/ir/LeanIn/Runtime/AtomicUInt64.c.o.export"
netuv_lib="$repo_root/.lake/build/lib/libnetuv.a"
if ! timeout 1800 lake build LeanIn.Runtime.AtomicUInt64:c.o.export netuv >"$tmp/a4-loader-build.log" 2>&1; then
  setup_error "the loader's native dependencies did not build" "$(tail -n 20 "$tmp/a4-loader-build.log")"
fi
[ -f "$atomic_obj" ] ||
  setup_error "missing interpreter object: $atomic_obj" "run: lake build LeanIn.Runtime.AtomicUInt64:c.o.export"
[ -f "$netuv_lib" ] ||
  setup_error "missing socket shim archive: $netuv_lib" "run: lake build LeanIn.Task.Sync"
if ! "${CC:-cc}" -shared -fPIC -o "$tmp/lp-atomic.so" "$atomic_obj" "$netuv_lib" -luv \
    >"$tmp/dynlib.out" 2>&1; then
  setup_error "the fixture's interpreter library did not build" "$(tail -n 20 "$tmp/dynlib.out")"
fi

# --- The warning marker: one detector over the pinned base source, then the candidate ------------------
# The base input is `LeanIn/Task/Sync.lean` at the pre-slice revision, bound by its sha256. Read it from git
# when the object is in this tree's history; an isolated base tree without git history supplies the same file
# as its own source. The detector is the literal this contract names, applied unchanged to both inputs.
base_rev='def0362673e9446ed1b59bbb1736de9772852fc5'
base_sha='bd7cf1ebfdb9793ee4568e22250ff5a0b48e4a500c1055678f17dc3e396e8dbd'
base_src="$tmp/base-LeanIn-Task-Sync.lean"

if git -C "$repo_root" cat-file -e "$base_rev^{commit}" 2>/dev/null; then
  git -C "$repo_root" show "$base_rev:LeanIn/Task/Sync.lean" >"$base_src" 2>"$tmp/base-src.err" ||
    setup_error "cannot read LeanIn/Task/Sync.lean at $base_rev" "$(cat "$tmp/base-src.err")"
else
  candidate_sum="$(sha256sum "$sync_src" | cut -d' ' -f1)"
  if [ "$candidate_sum" = "$base_sha" ]; then
    base_src="$sync_src"
  else
    setup_error "the pinned base source is unavailable" \
      "no $base_rev object in this tree, and this tree's LeanIn/Task/Sync.lean is not the pinned base source"
  fi
fi

observed_base_sum="$(sha256sum "$base_src" | cut -d' ' -f1)"
if [ "$observed_base_sum" != "$base_sha" ]; then
  setup_error "the base input is not the pinned base source" \
    "expected sha256 $base_sha" "observed sha256 $observed_base_sum"
fi

warning_literal='Single-carrier, for now.'

# Only exit 1 means "the literal is absent". Any other nonzero status is the detector failing to read its
# input, which establishes nothing about the candidate: that is a setup failure, not a pass.
base_detector_status=0
grep -Fq -- "$warning_literal" "$base_src" 2>"$tmp/base-detector.err" || base_detector_status=$?
if [ "$base_detector_status" -eq 1 ]; then
  setup_error "the warning detector did not match the pinned base source"
elif [ "$base_detector_status" -ne 0 ]; then
  setup_error "the warning detector failed on the pinned base source (exit $base_detector_status)" \
    "$(cat "$tmp/base-detector.err")"
fi
printf 'oc1: warning control matched the pinned base source (sha256 %s)\n' "$observed_base_sum"

candidate_detector_status=0
grep -Fq -- "$warning_literal" "$sync_src" 2>"$tmp/candidate-detector.err" || candidate_detector_status=$?
case "$candidate_detector_status" in
  0)
    failures+=("warning: $sync_src still carries '$warning_literal'")
    printf 'oc1: FAIL: the candidate still carries the single-carrier warning\n' >&2
    grep -Fn -- "$warning_literal" "$sync_src" | sed 's/^/  /' >&2
    ;;
  1)
    printf 'oc1: candidate carries no single-carrier warning\n'
    ;;
  *)
    setup_error "the warning detector failed on the candidate source (exit $candidate_detector_status)" \
      "$(cat "$tmp/candidate-detector.err")"
    ;;
esac

# --- The positive surface: the seven operations and the type names ----------------------------------
cat >"$tmp/positive.lean" <<'LEAN'
import LeanIn.Task.Sync

#check LeanIn.Task.Sync.Channel
#check LeanIn.Task.Sync.Channel.new
#check LeanIn.Task.Sync.Channel.send
#check LeanIn.Task.Sync.Channel.trySend
#check LeanIn.Task.Sync.Channel.recv
#check LeanIn.Task.Sync.Channel.drain
#check LeanIn.Task.Sync.Channel.tryRecv
#check LeanIn.Task.Sync.Channel.close
#check Std.Mutex

example : IO (LeanIn.Task.Sync.Channel Nat) := LeanIn.Task.Sync.Channel.new Nat 4
example (c : LeanIn.Task.Sync.Channel Nat) : LeanIn.Task.Async LeanIn.Task.Sync.SendResult :=
  LeanIn.Task.Sync.Channel.send c 0
example (c : LeanIn.Task.Sync.Channel Nat) (push : LeanIn.Task.Item → BaseIO Unit) :
    IO LeanIn.Task.Sync.SendResult := LeanIn.Task.Sync.Channel.trySend c 0 push
example (c : LeanIn.Task.Sync.Channel Nat) : LeanIn.Task.Async (LeanIn.Task.Sync.RecvResult Nat) :=
  LeanIn.Task.Sync.Channel.recv c
example (c : LeanIn.Task.Sync.Channel Nat) : LeanIn.Task.Async (List Nat) :=
  LeanIn.Task.Sync.Channel.drain c
example (c : LeanIn.Task.Sync.Channel Nat) (push : LeanIn.Task.Item → BaseIO Unit) :
    IO (LeanIn.Task.Sync.RecvResult Nat) := LeanIn.Task.Sync.Channel.tryRecv c push
example (c : LeanIn.Task.Sync.Channel Nat) : IO Unit := LeanIn.Task.Sync.Channel.close c
example : LeanIn.Task.Sync.SendResult := .sent
example : LeanIn.Task.Sync.SendResult := .full
example : LeanIn.Task.Sync.SendResult := .closed
example : LeanIn.Task.Sync.RecvResult Nat := .value 0
example : LeanIn.Task.Sync.RecvResult Nat := .empty
example : LeanIn.Task.Sync.RecvResult Nat := .closed
LEAN

if ! lake env lean --load-dynlib="$tmp/lp-atomic.so" "$tmp/positive.lean" \
    >"$tmp/positive.out" 2>"$tmp/positive.err"; then
  printf 'oc1: setup failure: the positive consumer did not compile\n' >&2
  sed 's/^/  /' "$tmp/positive.err" >&2
  exit 2
fi
printf 'oc1: positive consumer compiled; seven operations, Channel and Std.Mutex resolved\n'

# --- The negative surface: each probe must be refused for the named reason --------------------------
expect_rejected() {
  local label="$1" expected="$2" file="$3"
  local out rc
  out="$(lake env lean --load-dynlib="$tmp/lp-atomic.so" "$file" 2>&1)"
  rc=$?
  if [ "$rc" -eq 0 ]; then
    failures+=("$label: the consumer resolved the representation (probe compiled)")
    printf 'oc1: FAIL: %s is reachable from a consumer\n' "$label" >&2
    return 0
  fi
  if ! printf '%s\n' "$out" | grep -qF -- "$expected"; then
    printf 'oc1: setup failure: the %s probe failed for an unexpected reason\n' "$label" >&2
    printf '%s\n' "$out" | sed 's/^/  /' >&2
    exit 2
  fi
  printf 'oc1: rejected %s\n' "$label"
}

cat >"$tmp/negative-channel-mk.lean" <<'LEAN'
import LeanIn.Task.Sync
#check LeanIn.Task.Sync.Channel.mk
LEAN
expect_rejected "Channel.mk" 'Unknown constant `LeanIn.Task.Sync.Channel.mk`' \
  "$tmp/negative-channel-mk.lean"

cat >"$tmp/negative-channel-state.lean" <<'LEAN'
import LeanIn.Task.Sync
#check LeanIn.Task.Sync.Channel.state
LEAN
expect_rejected "Channel.state" 'Unknown constant `LeanIn.Task.Sync.Channel.state`' \
  "$tmp/negative-channel-state.lean"

cat >"$tmp/negative-channel-cap.lean" <<'LEAN'
import LeanIn.Task.Sync
#check LeanIn.Task.Sync.Channel.cap
LEAN
expect_rejected "Channel.cap" 'Unknown constant `LeanIn.Task.Sync.Channel.cap`' \
  "$tmp/negative-channel-cap.lean"

cat >"$tmp/negative-chanstate.lean" <<'LEAN'
import LeanIn.Task.Sync
#check LeanIn.Task.Sync.ChanState
LEAN
expect_rejected "ChanState" 'Unknown identifier `LeanIn.Task.Sync.ChanState`' \
  "$tmp/negative-chanstate.lean"

cat >"$tmp/negative-cap-member.lean" <<'LEAN'
import LeanIn.Task.Sync
example (c : LeanIn.Task.Sync.Channel Nat) : Nat := c.cap
LEAN
expect_rejected "Channel.cap member" 'Invalid field notation' "$tmp/negative-cap-member.lean"

cat >"$tmp/negative-state-member.lean" <<'LEAN'
import LeanIn.Task.Sync
example (c : LeanIn.Task.Sync.Channel Nat) :
    Std.Mutex (LeanIn.Task.Sync.ChanState Nat) := c.state
LEAN
expect_rejected "Channel.state member" 'Invalid field notation' "$tmp/negative-state-member.lean"

cat >"$tmp/negative-mutex-chanstate.lean" <<'LEAN'
import LeanIn.Task.Sync
#check (fun (_ : Std.Mutex (LeanIn.Task.Sync.ChanState Nat)) => ())
LEAN
expect_rejected "Std.Mutex (ChanState α)" 'Unknown identifier `LeanIn.Task.Sync.ChanState`' \
  "$tmp/negative-mutex-chanstate.lean"

cat >"$tmp/negative-construct.lean" <<'LEAN'
import LeanIn.Task.Sync
example (m : Std.Mutex (LeanIn.Task.Sync.ChanState Nat)) :
    LeanIn.Task.Sync.Channel Nat := ⟨m, 2⟩
LEAN
expect_rejected "anonymous construction" 'is not an inductive type' "$tmp/negative-construct.lean"

cat >"$tmp/negative-match.lean" <<'LEAN'
import LeanIn.Task.Sync
example (c : LeanIn.Task.Sync.Channel Nat) : Unit :=
  match c with
  | ⟨_, _⟩ => ()
LEAN
expect_rejected "pattern match" 'is not an inductive type' "$tmp/negative-match.lean"

cat >"$tmp/negative-cases.lean" <<'LEAN'
import LeanIn.Task.Sync
example (c : LeanIn.Task.Sync.Channel Nat) : True := by
  cases c
  trivial
LEAN
expect_rejected "cases elimination" 'major premise type is not an inductive type' \
  "$tmp/negative-cases.lean"

# --- Result -----------------------------------------------------------------------------------------
if [ "${#failures[@]}" -ne 0 ]; then
  printf 'oc1: FAIL: %d assertion(s) failed\n' "${#failures[@]}" >&2
  for failure in "${failures[@]}"; do printf '  %s\n' "$failure" >&2; done
  exit 1
fi

printf 'oc1: ok\n'
exit 0
