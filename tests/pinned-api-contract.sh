#!/usr/bin/env bash
# Pinned/shared public API boundary at the Lean compiler. See tests/pinned-api-contract.md.
#
# A downstream consumer imports `LeanIn.Runtime.Net` and writes a `PinnedConn -> Pinned Unit`
# handler against the public instances; the module's opaque tokens and the raw computation behind
# them stay inside it. This fixture compiles consumer probes with `lake env lean`:
#
#   * `compose.lean` must compile: the handler, its failure handler, and the shared constructor are
#     written with the public instances only.
#   * each generated `Pinned.casesOn`/`Pinned.rec` signature, printed alone, may name only the
#     opaque `Pinned.Repr` token, never the raw `Task.EAsync`/`Task.Async`; a rendering control
#     shows that the same printer does print the raw type elsewhere in this run.
#   * each `forbidden-*.lean` probe must be refused with the stated compiler diagnostic: the six
#     private names, the representation field and both opaque tokens, a pinned/shared value built
#     from a raw computation, and a coercion out of one.
#   * `scan.lean` reports every public constant whose arguments include a pinned/shared type and
#     whose result is a raw task computation. It must find only the probe's own planted control.
#
# Exit 2 is a setup failure: the build tree .lake or the scratch directory could not be made, the
# library target did not build, or a refusal probe failed for a reason other than the refusal this
# contract states. Exit 1 is the contract's own outcome.
set -u
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root" || {
  printf 'pinned-api: setup failure — cannot enter %s\n' "$repo_root" >&2
  exit 2
}

readonly scenario="${1:-}"
case "$scenario" in
  PA1) ;;
  *)
    printf 'usage: %s PA1\n' "$0" >&2
    exit 2
    ;;
esac

setup_error() {
  printf 'pinned-api: setup failure — %s\n' "$1" >&2
  shift
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 2
}

emit() { sed 's/^/  /' "$1" >&2; }

# A fresh checkout has no `.lake/` because the build tree is not tracked. Create it before the
# scratch directory so the run reaches the build rather than failing in setup; `mkdir -p` leaves an
# existing build tree untouched.
mkdir -p "$repo_root/.lake" ||
  setup_error "cannot create the build directory .lake"
tmp="$(mktemp -d "$repo_root/.lake/pinned-api-contract.XXXXXX")" ||
  setup_error "cannot create a scratch directory under .lake"
trap 'rm -rf "$tmp"' EXIT

if ! lake build LeanIn.Runtime.Net >"$tmp/build.out" 2>&1; then
  setup_error "the library target LeanIn.Runtime.Net did not build" "$(tail -20 "$tmp/build.out")"
fi

# --- The positive side: a consumer composes a pinned handler through the public instances ----------
cat >"$tmp/compose.lean" <<'LEAN'
import LeanIn.Runtime.Net

open LeanIn.Runtime

/-- The handler a pinned serving route accepts: a pinned connection in, pinned work out. It is
written with the public instances for `do`, failure handling and the `IO` lift. -/
def handler (conn : PinnedConn) : Pinned Unit := do
  let _ := conn
  let n ← (pure (1 : Nat) : Pinned Nat)
  let _ ← (IO.println s!"pinned handler {n}" : IO Unit)
  if n == 1 then
    pure ()
  else
    throw (IO.userError "unreachable")

/-- The same composition through the public failure instance. -/
def guarded (conn : PinnedConn) : Pinned Unit :=
  try
    handler conn
  catch _ =>
    pure ()

/-- The declared shared side is constructible from ordinary work. -/
def sharedValue : Shared Unit :=
  Shared.ofAsync (pure () : LeanIn.Task.Async Unit)

/-- The generated eliminator reaches only the opaque token. -/
noncomputable def onlyToken {α : Type} (p : Pinned α) : Pinned.Repr α :=
  Pinned.rec (motive := fun _ => Pinned.Repr α) (fun repr => repr) p

#check handler
LEAN

if ! lake env lean "$tmp/compose.lean" >"$tmp/compose.out" 2>"$tmp/compose.err"; then
  printf 'pinned-api: PA1 assertion failed — the pinned handler did not compose through the public instances\n' >&2
  emit "$tmp/compose.out"
  emit "$tmp/compose.err"
  exit 1
fi

# --- The generated eliminators expose only the opaque token ----------------------------------------
# The control shows how this printer renders the raw task type, so the `Async` exclusion below is
# an observable absence of that type rather than of a token the printer never emits.
cat >"$tmp/raw-type.lean" <<'LEAN'
import LeanIn.Runtime.Net

#check LeanIn.Runtime.Shared.ofAsync
LEAN
if ! lake env lean "$tmp/raw-type.lean" >"$tmp/raw-type.out" 2>"$tmp/raw-type.err"; then
  setup_error "the raw-type rendering control did not compile" "$(cat "$tmp/raw-type.err")"
fi
if ! grep -q 'Async' "$tmp/raw-type.out"; then
  setup_error "the raw-type rendering control does not print the raw task type" \
    "observed:" "$(cat "$tmp/raw-type.out")"
fi

# Each generated eliminator's printed signature must name the opaque token and no raw task type.
check_eliminator() {
  local name="$1"
  cat >"$tmp/eliminator.lean" <<LEAN
import LeanIn.Runtime.Net

#check LeanIn.Runtime.Pinned.$name
LEAN
  if ! lake env lean "$tmp/eliminator.lean" >"$tmp/eliminator.out" 2>"$tmp/eliminator.err"; then
    setup_error "the Pinned.$name signature probe did not compile" "$(cat "$tmp/eliminator.err")"
  fi
  if ! grep -qF 'Pinned.Repr' "$tmp/eliminator.out"; then
    setup_error "the Pinned.$name signature does not name the opaque token" \
      "observed:" "$(cat "$tmp/eliminator.out")"
  fi
  if grep -q 'Async' "$tmp/eliminator.out"; then
    printf 'pinned-api: PA1 assertion failed — Pinned.%s exposes the raw computation\n' "$name" >&2
    emit "$tmp/eliminator.out"
    exit 1
  fi
  printf 'pinned-api: Pinned.%s signature names Pinned.Repr and no raw task type\n' "$name"
}
check_eliminator casesOn
check_eliminator rec

# --- The private names and the raw escape are refused ----------------------------------------------
# `refuse <label> <probe> <expected>...`: the probe must fail to compile with exactly one
# diagnostic, and every expected substring must appear in it, so the failure is the stated refusal
# rather than a malformed probe or a missing import.
refuse() {
  local label="$1" file="$2" out rc pattern
  shift 2
  out="$(lake env lean "$tmp/$file" 2>&1)"
  rc=$?
  if [ "$rc" -eq 0 ]; then
    printf 'pinned-api: PA1 assertion failed — %s was not refused: the probe compiled\n' "$label" >&2
    printf '  probe: %s\n' "$file" >&2
    printf '%s\n' "$out" | sed 's/^/  /' >&2
    exit 1
  fi
  if [ "$(printf '%s\n' "$out" | grep -c 'error')" -ne 1 ]; then
    setup_error "the $file probe did not fail with exactly one diagnostic" "observed:" "$out"
  fi
  for pattern in "$@"; do
    if ! printf '%s\n' "$out" | grep -qF "$pattern"; then
      setup_error "the $file probe failed for a reason other than the stated refusal" \
        "expected diagnostic: $pattern" "observed:" "$out"
    fi
  done
}

cat >"$tmp/forbidden-mk.lean" <<'LEAN'
import LeanIn.Runtime.Net

#check LeanIn.Runtime.Pinned.mk
LEAN
refuse "Pinned.mk" forbidden-mk.lean 'Unknown constant `LeanIn.Runtime.Pinned.mk`'

cat >"$tmp/forbidden-repr.lean" <<'LEAN'
import LeanIn.Runtime.Net

#check LeanIn.Runtime.Pinned.repr
LEAN
refuse "Pinned.repr" forbidden-repr.lean 'Unknown constant `LeanIn.Runtime.Pinned.repr`'

cat >"$tmp/forbidden-run.lean" <<'LEAN'
import LeanIn.Runtime.Net

#check LeanIn.Runtime.Pinned.run
LEAN
refuse "Pinned.run" forbidden-run.lean 'Unknown constant `LeanIn.Runtime.Pinned.run`'

cat >"$tmp/forbidden-postowner.lean" <<'LEAN'
import LeanIn.Runtime.Net

#check LeanIn.Runtime.PinnedEnv.postOwner
LEAN
refuse "PinnedEnv.postOwner" forbidden-postowner.lean 'Unknown constant `LeanIn.Runtime.PinnedEnv.postOwner`'

cat >"$tmp/forbidden-conn.lean" <<'LEAN'
import LeanIn.Runtime.Net

#check LeanIn.Runtime.PinnedConn.conn
LEAN
refuse "PinnedConn.conn" forbidden-conn.lean 'Unknown constant `LeanIn.Runtime.PinnedConn.conn`'

cat >"$tmp/forbidden-ownerworker.lean" <<'LEAN'
import LeanIn.Runtime.Net

#check LeanIn.Runtime.PinnedConn.ownerWorker
LEAN
refuse "PinnedConn.ownerWorker" forbidden-ownerworker.lean 'Unknown constant `LeanIn.Runtime.PinnedConn.ownerWorker`'

cat >"$tmp/forbidden-repr-field.lean" <<'LEAN'
import LeanIn.Runtime.Net

def forbidden (p : LeanIn.Runtime.Pinned Unit) : LeanIn.Runtime.Pinned.Repr Unit := p.repr
LEAN
refuse "the pinned representation field" forbidden-repr-field.lean 'Field `repr` from structure `LeanIn.Runtime.Pinned` is private'

cat >"$tmp/forbidden-pinned-from-raw.lean" <<'LEAN'
import LeanIn.Runtime.Net

def forbidden (a : LeanIn.Task.Async (Except IO.Error Unit)) : LeanIn.Runtime.Pinned Unit := ⟨a⟩
LEAN
refuse "a pinned value built from a raw computation" forbidden-pinned-from-raw.lean 'Constructor for `LeanIn.Runtime.Pinned` is marked as private'

cat >"$tmp/forbidden-shared-from-raw.lean" <<'LEAN'
import LeanIn.Runtime.Net

def forbidden (a : LeanIn.Task.Async Unit) : LeanIn.Runtime.Shared Unit := ⟨a⟩
LEAN
refuse "a shared value built from its representation field" forbidden-shared-from-raw.lean 'Constructor for `LeanIn.Runtime.Shared` is marked as private'

cat >"$tmp/forbidden-pinned-repr.lean" <<'LEAN'
import LeanIn.Runtime.Net

def forbidden : LeanIn.Runtime.Pinned.Repr Unit := ⟨fun _ => pure ()⟩
LEAN
refuse "the opaque pinned representation token" forbidden-pinned-repr.lean 'is not an inductive type' 'Pinned.reprSpec'

cat >"$tmp/forbidden-shared-repr.lean" <<'LEAN'
import LeanIn.Runtime.Net

def forbidden : LeanIn.Runtime.Shared.Repr Unit := ⟨(pure () : LeanIn.Task.Async Unit)⟩
LEAN
refuse "the opaque shared representation token" forbidden-shared-repr.lean 'is not an inductive type' 'Shared.reprSpec'

# A coercion instance taking a pinned or shared value to a raw task is a public operation the
# argument/result scan cannot see, so the consumer's own `↑` is probed directly.
cat >"$tmp/forbidden-coerce-pinned.lean" <<'LEAN'
import LeanIn.Runtime.Net

def forbidden (p : LeanIn.Runtime.Pinned Unit) : LeanIn.Task.EAsync IO.Error Unit := ↑p
LEAN
refuse "a coercion from pinned work to a raw computation" forbidden-coerce-pinned.lean \
  'Type mismatch' 'LeanIn.Runtime.Pinned Unit' 'LeanIn.Task.EAsync IO.Error Unit'

cat >"$tmp/forbidden-coerce-shared.lean" <<'LEAN'
import LeanIn.Runtime.Net

def forbidden (s : LeanIn.Runtime.Shared Unit) : LeanIn.Task.Async Unit := ↑s
LEAN
refuse "a coercion from shared work to a raw computation" forbidden-coerce-shared.lean \
  'Type mismatch' 'LeanIn.Runtime.Shared Unit' 'LeanIn.Task.Async Unit'

# --- No public operation turns a pinned computation into a raw task -------------------------------
cat >"$tmp/scan.lean" <<'LEAN'
import LeanIn.Runtime.Net
import Lean

open Lean

namespace PinnedApiControl

/-- The affirmative control for the scan: the forbidden shape, written under a public name in this
probe, so the scanner has something it must find. -/
def rawFromPinned (_p : LeanIn.Runtime.Pinned Unit) : LeanIn.Task.EAsync IO.Error Unit :=
  LeanIn.Task.Async.ofIO (pure (Except.ok ()))

end PinnedApiControl

/-- Report every public constant whose arguments include a pinned/shared type and whose result is a
raw task computation. `_private` constants are outside the published surface. -/
elab "#pinnedApiScan" : command => do
  let env ← getEnv
  let pinnedHeads : List Name :=
    [``LeanIn.Runtime.Pinned, ``LeanIn.Runtime.Pinned.Repr,
     ``LeanIn.Runtime.Shared, ``LeanIn.Runtime.Shared.Repr,
     ``LeanIn.Runtime.PinnedConn, ``LeanIn.Runtime.PinnedEnv]
  let mentionsPinned (e : Expr) : Bool :=
    e.getUsedConstants.any (fun n => pinnedHeads.contains n)
  let rec binderDomains : Expr → List Expr
    | .forallE _ d b _ => d :: binderDomains b
    | _ => []
  let rec resultType : Expr → Expr
    | .forallE _ _ b _ => resultType b
    | e => e
  let isRawTask (e : Expr) : Bool :=
    match e.getAppFn.constName? with
    | some n => n == ``LeanIn.Task.Async || n == ``LeanIn.Task.EAsync
    | none => false
  let mut hits : Array Name := #[]
  for (n, ci) in env.constants.toList do
    if !(n.toString.startsWith "_private") then
      if (binderDomains ci.type).any mentionsPinned && isRawTask (resultType ci.type) then
        hits := hits.push n
  logInfo m!"pinned-api-scan|count={hits.size}"
  for n in hits do
    logInfo m!"pinned-api-scan|hit={n}"

#pinnedApiScan
LEAN

if ! lake env lean "$tmp/scan.lean" >"$tmp/scan.out" 2>"$tmp/scan.err"; then
  setup_error "the public-surface scan probe did not compile" "$(cat "$tmp/scan.err")"
fi
scan_count="$(grep -o 'pinned-api-scan|count=[0-9]*' "$tmp/scan.out" | sed 's/.*=//' | head -1)"
scan_hits="$(grep -o 'pinned-api-scan|hit=[^ ]*' "$tmp/scan.out" || true)"
hit_lines="$(printf '%s\n' "$scan_hits" | grep -c 'pinned-api-scan|hit=' || true)"
if [ -z "$scan_count" ] || [ "$scan_count" != "$hit_lines" ]; then
  setup_error "the public-surface scan did not report its hits consistently" \
    "observed:" "$(cat "$tmp/scan.out")"
fi
if ! printf '%s\n' "$scan_hits" | grep -qF 'pinned-api-scan|hit=PinnedApiControl.rawFromPinned'; then
  setup_error "the public-surface scan did not find its affirmative control" \
    "observed:" "$(cat "$tmp/scan.out")"
fi
if printf '%s\n' "$scan_hits" | grep -q 'pinned-api-scan|hit=LeanIn'; then
  printf 'pinned-api: PA1 assertion failed — a public operation returns a raw task from a pinned computation\n' >&2
  printf '%s\n' "$scan_hits" | sed 's/^/  /' >&2
  exit 1
fi
other_hits="$(printf '%s\n' "$scan_hits" | grep -vF 'pinned-api-scan|hit=PinnedApiControl.rawFromPinned' || true)"
if [ -n "$other_hits" ]; then
  printf 'pinned-api: PA1 assertion failed — the scan found a raw-task conversion beyond its control\n' >&2
  printf '%s\n' "$other_hits" | sed 's/^/  /' >&2
  exit 1
fi

printf '%s\n' "$scan_hits"
printf 'pinned-api: PA1 ok — the handler composes through the public instances; the private names, the raw escape and both opaque tokens are refused; the eliminators name only the token; the scan found only its planted control\n'
exit 0
